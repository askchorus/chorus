import XCTest
import SwiftUI
import AppKit
import WebKit
@testable import Chorus

/// Full-surface @2x Retina offscreen AppKit snapshot harness covering every Chorus macOS view,
/// state, Light/Dark appearance, and zh/en localization.
/// Off by default; run with:
///   CHORUS_AUDIT_SNAPSHOTS=/path/to/dir swift test --filter VisualAuditSnapshotTests
@MainActor
final class VisualAuditSnapshotTests: XCTestCase {
    private var outDir: URL?
    private var savedDefaults: [String: Any?] = [:]
    private var savedAppearance: NSAppearance?

    private let defaultKeys = [
        "appLanguage", "appearance", "minimalMode", "warmWebPages", "focusMode",
        "focusSiteControlPanels", "panelColumns", "providerOrder", "hiddenProviders",
        "customProviders", "apiProviders", "welcomeSeen", "autoPasteOnSummon",
        "agentBridgeEnabled", "notifyWaitAllVisible", "customTextChips", "customImageChips",
    ]

    override func setUp() async throws {
        guard let dir = ProcessInfo.processInfo.environment["CHORUS_AUDIT_SNAPSHOTS"] else {
            throw XCTSkip("set CHORUS_AUDIT_SNAPSHOTS=<dir> to render visual audit snapshots")
        }
        let targetDir = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        outDir = targetDir
        savedAppearance = NSApplication.shared.appearance

        for k in defaultKeys {
            savedDefaults[k] = UserDefaults.standard.object(forKey: k)
        }
        UserDefaults.standard.set(true, forKey: "welcomeSeen")
        UserDefaults.standard.set(false, forKey: "autoPasteOnSummon")
        UserDefaults.standard.set(false, forKey: "minimalMode")
        UserDefaults.standard.set(true, forKey: "warmWebPages")
        UserDefaults.standard.set(true, forKey: "focusMode")

        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        ChorusFont.register(from: repo.appendingPathComponent("scripts/fonts"))
    }

    override func tearDown() async throws {
        guard outDir != nil else { return }
        for (k, v) in savedDefaults {
            if let v { UserDefaults.standard.set(v, forKey: k) }
            else { UserDefaults.standard.removeObject(forKey: k) }
        }
        NSApplication.shared.appearance = savedAppearance
        SummaryWindowController.shared.model.reset()
        WebViewStore.shared.seedVisualStateForTesting()
    }

    private func sampleImage(width: CGFloat = 180, height: CGFloat = 120) -> NSImage {
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()
        NSColor(red: 0.96, green: 0.92, blue: 0.85, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSColor(red: 0.85, green: 0.47, blue: 0.22, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: width * 0.2, y: height * 0.2, width: height * 0.6, height: height * 0.6)).fill()
        NSColor(red: 0.14, green: 0.12, blue: 0.10, alpha: 0.85).setStroke()
        let p = NSBezierPath(roundedRect: NSRect(x: width * 0.52, y: height * 0.25, width: width * 0.32, height: height * 0.5),
                             xRadius: 8, yRadius: 8)
        p.lineWidth = 3
        p.stroke()
        img.unlockFocus()
        return img
    }

    private func captureHost<V: View>(
        _ name: String,
        width: CGFloat,
        height: CGFloat? = nil,
        scheme: ColorScheme = .light,
        lang: String = "zh",
        bg: NSColor? = nil,
        scrollFraction: CGFloat? = nil,
        @ViewBuilder _ makeView: () -> V
    ) throws {
        _ = NSApplication.shared
        UserDefaults.standard.set(lang, forKey: "appLanguage")
        UserDefaults.standard.set(scheme == .dark ? "dark" : "light", forKey: "appearance")
        let nsAppearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        NSApplication.shared.appearance = nsAppearance

        let root = makeView().environment(\.colorScheme, scheme)
        let hosting = NSHostingView(rootView: root)
        hosting.appearance = nsAppearance

        let initialH = height ?? 400
        let win = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: width, height: initialH),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.appearance = nsAppearance
        win.backgroundColor = bg ?? ChorusTheme.chromeNS(dark: scheme == .dark)
        win.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: initialH)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        hosting.layoutSubtreeIfNeeded()

        let finalH: CGFloat
        if let h = height {
            finalH = h
        } else {
            let fit = hosting.fittingSize.height
            finalH = max(60, ceil(fit))
            win.setContentSize(NSSize(width: width, height: finalH))
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: finalH)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            hosting.layoutSubtreeIfNeeded()
        }

        if let frac = scrollFraction, let sv = findScrollView(in: hosting), let doc = sv.documentView {
            let maxY = max(0, doc.bounds.height - sv.contentView.bounds.height)
            let y = doc.isFlipped ? maxY * frac : maxY * (1 - frac)
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }

        let pw = Int(width * 2)
        let ph = Int(finalH * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pw,
            pixelsHigh: ph,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            win.close()
            return XCTFail("bitmap alloc failed for \(name)")
        }
        rep.size = NSSize(width: width, height: finalH)

        // Paint optional backdrop so translucent HUD / popover views sit on realistic ground.
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            win.backgroundColor.setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: finalH)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]), let outDir else {
            win.close()
            return XCTFail("png encode failed for \(name)")
        }
        try png.write(to: outDir.appendingPathComponent(name + ".png"))
        win.contentView = nil
        win.close()
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let sv = findScrollView(in: sub) { return sv }
        }
        return nil
    }

    // MARK: - 1. Welcome, Summary, Stats, Share Card Sheets

    func testSheetsAudit() throws {
        // WelcomeSheet (zh/en, light/dark host)
        for lang in ["zh", "en"] {
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"
                try captureHost("01-welcome-\(lang)-\(s)", width: 512, height: 560, scheme: scheme, lang: lang) {
                    WelcomeSheet(onStart: {})
                }
            }
        }

        // SummarySheet — working + thinking tail, and finished (collapsed + expanded thinking)
        for lang in ["zh", "en"] {
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"

                let working = SummaryModel()
                working.streaming = true
                working.thinking = lang == "zh"
                    ? "先对比三家的核心结论：ChatGPT 强调缓存一致性，Claude 给出了状态机证明，Gemini 补充了边缘网络延迟数据……"
                    : "Comparing all three answers: ChatGPT focuses on cache invalidation, Claude gives a state-machine proof, and Gemini adds edge latency numbers…"
                try captureHost("02-summary-working-\(lang)-\(s)", width: 620, height: 520, scheme: scheme, lang: lang) {
                    SummarySheet(model: working, onClose: {}, onStop: {})
                }

                let done = SummaryModel()
                done.names = ["[A]": "ChatGPT", "[B]": "Claude", "[C]": "Gemini"]
                done.thinking = working.thinking
                done.text = lang == "zh"
                    ? """
                    ## 核心共识
                    三家都认为**本地 SQLite WAL + 增量同步**是桌面客户端最稳妥的方案，不需要引入重量级分布式锁。

                    ## 关键分歧与判断
                    - **[A]** 建议每 5 秒轮询一次变更日志，实现最简单但后台唤醒偏多。
                    - **[B]** 推荐基于 `FSEvents` 触发合并写入，兼顾低功耗与实时性（最优）。
                    - **[C]** 给出了完整的冲突合并伪代码（约 150~300 行）：

                    ```swift
                    func merge(local: Record, remote: Record) -> Record {
                        remote.updatedAt > local.updatedAt ? remote : local
                    }
                    ```
                    """
                    : """
                    ## Consensus
                    All three recommend **SQLite WAL with incremental sync** for a native desktop app rather than heavyweight distributed locking.

                    ## Key Differences
                    - **[A]** suggests a 5-second poll loop — simplest to ship, higher idle wakeups.
                    - **[B]** uses `FSEvents` coalescing for near-zero idle power (**best trade-off**).
                    - **[C]** includes a clean last-write-wins merge snippet (~150~300 LOC):

                    ```swift
                    func merge(local: Record, remote: Record) -> Record {
                        remote.updatedAt > local.updatedAt ? remote : local
                    }
                    ```
                    """
                try captureHost("03-summary-done-\(lang)-\(s)", width: 620, height: 560, scheme: scheme, lang: lang) {
                    SummarySheet(model: done, onClose: {}, initialThinkingOpen: scheme == .dark)
                }
            }
        }

        // StatsSheet — empty + populated leaderboard
        let sampleRows: [StatsSheet.Row] = [
            .init(id: "claude", name: "Claude", wins: 24, shown: 42),
            .init(id: "chatgpt", name: "ChatGPT", wins: 15, shown: 42),
            .init(id: "gemini", name: "Gemini", wins: 5, shown: 18),
            .init(id: "api_deepseek", name: "DeepSeek R1", wins: 0, shown: 4),
        ]
        for lang in ["zh", "en"] {
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"
                try captureHost("04-stats-populated-\(lang)-\(s)", width: 460, height: 560, scheme: scheme, lang: lang) {
                    StatsSheet(onClose: {}, overrideRows: sampleRows)
                }
                if lang == "zh" || scheme == .light {
                    try captureHost("04-stats-empty-\(lang)-\(s)", width: 460, height: 560, scheme: scheme, lang: lang) {
                        StatsSheet(onClose: {}, overrideRows: [])
                    }
                }
            }
        }

        // ShareCardView (desktop 640 & mobile 390) + ShareCardSheet (populated & empty, light & dark)
        for lang in ["zh", "en"] {
            let q = lang == "zh" ? "为什么浓缩咖啡放凉之后会觉得更酸？" : "Why does espresso taste noticeably more sour as it cools down?"
            let answers: [ShareAnswer] = lang == "zh" ? [
                .init(name: "Claude", color: ProviderStyle.accent(key: "claude", host: "claude.ai"),
                      text: "主要是感官层面的「热掩蔽效应」：高温时舌头对酸味的受体（TRPM5/PKD2L1）不够敏感，降到 40°C 左右酸味感知达到峰值；同时绿原酸内酯也会缓慢水解出少量奎宁酸。"),
                .init(name: "ChatGPT", color: ProviderStyle.accent(key: "chatgpt", host: "chatgpt.com"),
                      text: "两个原因叠加：一是温度下降让味蕾对果酸的灵敏度上升、苦味感知相对退后；二是挥发性焦糖香气散失后，原本被香气平衡的酸度就突显出来了。"),
                .init(name: "Gemini", color: ProviderStyle.accent(key: "gemini", host: "gemini.google.com"),
                      text: "90% 来自味觉生理变化而非化学变质——刚萃好时 65°C 抑制了酸觉，晾凉到体温附近时柠檬酸与苹果酸最明显，精品浅烘豆尤为突出。"),
            ] : [
                .init(name: "Claude", color: ProviderStyle.accent(key: "claude", host: "claude.ai"),
                      text: "Mostly thermal masking on your tongue: above 55°C, sour taste receptors are muted; as coffee cools toward body temperature (~37–40°C), perceived acidity peaks while chlorogenic lactones also slowly hydrolyze."),
                .init(name: "ChatGPT", color: ProviderStyle.accent(key: "chatgpt", host: "chatgpt.com"),
                      text: "Two effects stack together: cooler temperatures heighten sour receptor sensitivity relative to bitterness, and volatile roasted aromatics evaporate so brightness stands out."),
            ]
            try captureHost("05-sharecard-desktop-\(lang)", width: 640, scheme: .light, lang: lang) {
                ShareCardView(question: q, answers: answers, width: 640)
            }
            try captureHost("05-sharecard-mobile-\(lang)", width: 390, scheme: .light, lang: lang) {
                ShareCardView(question: q, answers: answers, width: 390)
            }
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"
                try captureHost("05-sharesheet-\(lang)-\(s)", width: 700, height: 760, scheme: scheme, lang: lang) {
                    ShareCardSheet(data: ShareCardData(question: q, answers: answers), onClose: {})
                }
            }
        }
        try captureHost("05-sharesheet-empty-zh-light", width: 700, height: 460, scheme: .light, lang: "zh") {
            ShareCardSheet(data: nil, onClose: {})
        }
        try captureHost("05-sharesheet-empty-zh-dark", width: 700, height: 460, scheme: .dark, lang: "zh") {
            ShareCardSheet(data: nil, onClose: {})
        }
    }

    // MARK: - 2. Quick Input Window (All Modes)

    func testQuickInputAudit() throws {
        let lightWall = NSColor(red: 0.86, green: 0.84, blue: 0.80, alpha: 1)
        let darkWall = NSColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1)

        for lang in ["zh", "en"] {
            UserDefaults.standard.set("", forKey: "customTextChips")
            UserDefaults.standard.set("", forKey: "customImageChips")
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"
                let wall = scheme == .dark ? darkWall : lightWall

                // 2a. Empty trio summon
                try captureHost("06-quick-empty-\(lang)-\(s)", width: 640, scheme: scheme, lang: lang, bg: wall) {
                    QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in })
                }

                // 2b. Typed prompt + quick chips
                let typed = lang == "zh" ? "Rust 的 Pin 和 Unpin 到底解决了什么问题？" : "What problem do Pin and Unpin actually solve in Rust?"
                try captureHost("06-quick-typed-\(lang)-\(s)", width: 640, scheme: scheme, lang: lang, bg: wall) {
                    QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in }, initialPrompt: typed)
                }

                // 2c. Image attached + pasted long text + vision chips
                let img = sampleImage()
                let blob = String(repeating: "a", count: 3240)
                try captureHost("06-quick-image-\(lang)-\(s)", width: 640, scheme: scheme, lang: lang, bg: wall) {
                    QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in },
                                   initialPrompt: lang == "zh" ? "看右上角那行小字" : "Check the caption in the top right",
                                   initialImage: img,
                                   initialPastedText: blob)
                }

                // 2d. @Directed chip + MentionPicker
                let target = DirectedPrompt.Target(name: "Claude", ids: ["claude"], key: "claude", host: "claude.ai")
                try captureHost("06-quick-directed-\(lang)-\(s)", width: 640, scheme: scheme, lang: lang, bg: wall) {
                    QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in },
                                   initialDirected: target)
                }
            }
        }

        // 2e. MentionPicker open, Dictionary Hit, Dictionary Miss, /? Help
        let candidates: [DirectedPrompt.Target] = [
            .init(name: "ChatGPT", ids: ["chatgpt"], key: "chatgpt", host: "chatgpt.com"),
            .init(name: "Claude", ids: ["claude"], key: "claude", host: "claude.ai"),
            .init(name: "Gemini", ids: ["gemini"], key: "gemini", host: "gemini.google.com"),
        ]
        try captureHost("06-quick-mention-zh-light", width: 640, scheme: .light, lang: "zh", bg: lightWall) {
            QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in },
                           initialPrompt: "@c", initialPickerOptions: candidates)
        }
        try captureHost("06-quick-dict-hit-zh-light", width: 640, scheme: .light, lang: "zh", bg: lightWall) {
            QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in },
                           initialPrompt: "serendipity",
                           initialDictHit: "serendipity | ˌserənˈdɪpədi |\nnoun\n  ① 意外发现珍奇事物的运气；机缘巧合\n     · a fortunate stroke of serendipity 一次幸运的机缘巧合")
        }
        try captureHost("06-quick-dict-miss-zh-dark", width: 640, scheme: .dark, lang: "zh", bg: darkWall) {
            QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in },
                           initialPrompt: "草台班子", initialDictMiss: "草台班子")
        }
        try captureHost("06-quick-help-zh-light", width: 640, scheme: .light, lang: "zh", bg: lightWall) {
            QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in }, initialPrompt: "/?")
        }
        try captureHost("06-quick-help-en-dark", width: 640, scheme: .dark, lang: "en", bg: darkWall) {
            QuickInputView(onSubmitCompleted: {}, onDismiss: {}, onSizeChange: { _ in }, initialPrompt: "/?")
        }
    }

    // MARK: - 3. APIPanelView (Empty, Rich Conversation, Non-Focus Input Bar)

    func testAPIPanelAudit() throws {
        let provider = APIProvider(id: "api_test_ds", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-reasoner")
        let emptyStore = APIChatStore(storageURL: nil) { _, _, _ in }
        let richStore = APIChatStore(storageURL: nil) { _, _, _ in }
        let b64 = APIPanelView.pngBase64(sampleImage()) ?? ""
        richStore.seedForTesting(provider.id, messages: [
            ChatMessage(role: .user, text: "帮我看下这个圆和方块的配色对比够不够？", imagesBase64: b64.isEmpty ? [] : [b64]),
            ChatMessage(role: .assistant, text: """
            ## 对比度检查
            暖奶油底色（`#F4ECDC`）配深墨色描边（`#221D17`）对比度约 **13.4 : 1**，远超 WCAG AAA 标准。

            - 橙色主按钮（`#DA7738`）配白色箭头清晰醒目
            - 代码块与行内标记示例：

            ```css
            .surface { background: #F1E9D9; color: #221D17; }
            ```
            """),
            ChatMessage(role: .user, text: "如果接口超时会怎样提示？"),
            ChatMessage(role: .assistant, text: "", isStreaming: false, error: "[出错] 请求过多/额度不足"),
            ChatMessage(role: .assistant, text: "", isStreaming: true),
        ], isStreaming: true)

        for scheme in [ColorScheme.light, .dark] {
            let s = scheme == .dark ? "dark" : "light"
            UserDefaults.standard.set(false, forKey: "focusMode")
            try captureHost("07-apipanel-empty-\(s)", width: 400, height: 520, scheme: scheme, lang: "zh") {
                APIPanelView(provider: provider, store: emptyStore)
            }
            try captureHost("07-apipanel-rich-\(s)", width: 420, height: 680, scheme: scheme, lang: "zh") {
                APIPanelView(provider: provider, store: richStore, initialInput: "再补充一下暗色模式", initialAttachedImage: sampleImage(width: 80, height: 80))
            }
        }
        UserDefaults.standard.set(true, forKey: "focusMode")
    }

    // MARK: - 4. Main Window Full Chrome & Composer States

    func testMainWindowAudit() throws {
        let store = WebViewStore.shared
        let registeredKeys = ProviderRegistry.builtIn.map(\.key)
        for key in registeredKeys {
            let wv = WKWebView(frame: .zero)
            wv.setValue(false, forKey: "drawsBackground")
            store.registerWebViewForTesting(wv, key: key)
        }
        defer {
            for key in registeredKeys {
                store.removeWebView(key: key)
            }
        }

        let apiProv = APIProvider(id: "api_ds", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-reasoner-v3.2-exp")
        if let encoded = try? JSONEncoder().encode([apiProv]), let raw = String(data: encoded, encoding: .utf8) {
            UserDefaults.standard.set(raw, forKey: "apiProviders")
        }
        UserDefaults.standard.set("chatgpt,claude,gemini", forKey: "providerOrder")
        UserDefaults.standard.set("", forKey: "hiddenProviders")
        UserDefaults.standard.set(4, forKey: "panelColumns")
        UserDefaults.standard.set("chatgpt", forKey: "focusSiteControlPanels")

        let mockAPIStore = APIChatStore(storageURL: nil) { _, _, _ in }
        mockAPIStore.seedForTesting(apiProv.id, messages: [
            ChatMessage(role: .user, text: "用一句话解释什么是零拷贝（Zero-copy）？"),
            ChatMessage(role: .assistant, text: "**零拷贝**是指数据在内核缓冲区与网卡/磁盘之间直接由 DMA 搬运，省去在内核态与用户态之间来回复制 CPU 字节的开销（如 `sendfile` / `mmap`）。"),
        ], isStreaming: true)

        let roundId = store.currentBroadcastId
        let contenders = ["chatgpt", "claude", apiProv.id]
        VoteStore.shared.pick(winner: "chatgpt", broadcastId: roundId,
                              question: "test", contenders: contenders, names: [:])
        defer {
            if VoteStore.shared.currentWinner == "chatgpt" {
                VoteStore.shared.pick(winner: "chatgpt", broadcastId: roundId,
                                      question: "test", contenders: contenders, names: [:])
            }
        }

        SummaryWindowController.shared.model.reset()
        SummaryWindowController.shared.model.unseen = true

        for lang in ["zh", "en"] {
            store.seedVisualStateForTesting(
                streaming: ["claude"],
                loading: ["claude"],
                errors: [
                    "gemini": lang == "zh"
                        ? "似乎已断开与互联网的连接。（NSURLErrorDomain -1009）"
                        : "The Internet connection appears to be offline. (NSURLErrorDomain -1009)"
                ],
                answered: ["chatgpt", "claude", apiProv.id]
            )
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"
                try captureHost("08-mainwindow-grid-\(lang)-\(s)", width: 1280, height: 760, scheme: scheme, lang: lang) {
                    ContentView(apiStore: mockAPIStore, initialHoveredHeaderKey: "chatgpt")
                        .environmentObject(store)
                }

                // Active composer state: attached image + @DirectedChip + multiline prompt
                let directed = DirectedPrompt.Target(name: "Claude", ids: ["claude"], key: "claude", host: "claude.ai")
                SummaryWindowController.shared.model.unseen = false
                SummaryWindowController.shared.model.streaming = true
                try captureHost("08-mainwindow-composer-active-\(lang)-\(s)", width: 1080, height: 460, scheme: scheme, lang: lang) {
                    ContentView(
                        apiStore: mockAPIStore,
                        initialPrompt: lang == "zh" ? "请结合上面的图表，检查边界条件是否有遗漏" : "Cross-check the chart above for any missed edge cases",
                        initialImages: [sampleImage()],
                        initialDirected: directed
                    )
                    .environmentObject(store)
                }
                SummaryWindowController.shared.model.streaming = false
                SummaryWindowController.shared.model.unseen = true
            }
        }

        // MentionPicker open inside main window composer + LayoutPicker popover strip
        let candidates: [DirectedPrompt.Target] = [
            .init(name: "ChatGPT", ids: ["chatgpt"], key: "chatgpt", host: "chatgpt.com"),
            .init(name: "Claude", ids: ["claude"], key: "claude", host: "claude.ai"),
            .init(name: "Gemini", ids: ["gemini"], key: "gemini", host: "gemini.google.com"),
            .init(name: "DeepSeek", ids: [apiProv.id], key: apiProv.id, host: ""),
        ]
        try captureHost("08-mainwindow-mention-zh-light", width: 960, height: 480, scheme: .light, lang: "zh") {
            ContentView(apiStore: mockAPIStore, initialPrompt: "@", initialPickerOptions: candidates)
                .environmentObject(store)
        }
        try captureHost("08-mainwindow-mention-empty-zh-dark", width: 960, height: 420, scheme: .dark, lang: "zh") {
            ContentView(apiStore: mockAPIStore, initialPrompt: "@zzz", initialPickerOptions: [])
                .environmentObject(store)
        }

        // LayoutPicker 5-preset row (light & dark)
        for scheme in [ColorScheme.light, .dark] {
            let s = scheme == .dark ? "dark" : "light"
            let presets: [(count: Int, cols: Int, rows: Int)] = [(1, 1, 1), (2, 2, 1), (3, 3, 1), (4, 2, 2), (6, 3, 2)]
            try captureHost("08-layoutpicker-\(s)", width: 240, scheme: scheme, lang: "zh") {
                HStack(spacing: 6) {
                    ForEach(presets, id: \.count) { preset in
                        let isCurrent = preset.count == 3
                        LayoutGlyph(cols: preset.cols, rows: preset.rows, side: 17)
                            .frame(width: 34, height: 30)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isCurrent ? Color.primary.opacity(0.10) : .clear)
                            )
                            .foregroundColor(isCurrent ? .primary : .secondary)
                    }
                }
                .padding(10)
                .background(ChorusTheme.chrome(scheme))
            }
        }
    }

    // MARK: - 5. Settings Window (6 Overlapping Slices, Light & Dark, ZH & EN)

    func testSettingsAudit() throws {
        let apiProv = APIProvider(id: "api_ds", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-reasoner")
        if let encoded = try? JSONEncoder().encode([apiProv]), let raw = String(data: encoded, encoding: .utf8) {
            UserDefaults.standard.set(raw, forKey: "apiProviders")
        }
        UserDefaults.standard.set(true, forKey: "agentBridgeEnabled")
        UserDefaults.standard.set(false, forKey: "notifyWaitAllVisible")

        for lang in ["zh", "en"] {
            UserDefaults.standard.set(lang, forKey: "appLanguage")
            UserDefaults.standard.set(defaultChipPrompts().joined(separator: "\n"), forKey: "customTextChips")
            UserDefaults.standard.set(imageChipPrompts().joined(separator: "\n"), forKey: "customImageChips")
            for scheme in [ColorScheme.light, .dark] {
                let s = scheme == .dark ? "dark" : "light"
                let slices: [(String, CGFloat)] = [
                    ("s0", 0.0), ("s1", 0.2), ("s2", 0.4), ("s3", 0.6), ("s4", 0.8), ("s5", 1.0)
                ]
                for (tag, frac) in slices {
                    try captureHost("09-settings-\(tag)-\(lang)-\(s)", width: 520, height: 600, scheme: scheme, lang: lang, scrollFraction: frac) {
                        SettingsView()
                    }
                }
            }
        }
    }
}
