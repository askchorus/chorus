import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Carbon.HIToolbox

/// What the comparison sheet shows, as an object the sheet observes itself. Built from the
/// parent's @State values instead, the sheet froze on its first presentation: macOS makes it
/// from a snapshot taken before the presenting transaction (not working, no text), and the
/// streamed changes after that never reached it — a blank sheet for the whole think, then the
/// finished answer in one go. Deferring the presentation a runloop stopped being enough. An
/// observed object is the same reference in any snapshot, and its changes arrive directly.
/// Lightweight status slice observed by `ContentView`'s comparison chip so token-by-token
/// updates in `SummaryModel` never invalidate the main window.
@MainActor
final class SummaryStatus: ObservableObject {
    @Published var streaming = false
    @Published var unseen = false
}

@MainActor
final class SummaryModel: ObservableObject {
    let status = SummaryStatus()

    var text = "" {
        didSet {
            if !coalescingAppend { publishImmediately() }
        }
    }
    var streaming = false {
        didSet {
            if status.streaming != streaming { status.streaming = streaming }
            publishImmediately()
        }
    }
    /// The answers went to the model as [A], [B]… (see SummaryPrompt); this maps them back.
    var names: SummaryPrompt.Names = [:] {
        didSet { publishImmediately() }
    }
    /// A reasoning model's thinking as it streams in — something to watch instead of a blank
    /// wait; folded away under the answer once that starts.
    var thinking = "" {
        didSet {
            if !coalescingAppend { publishImmediately() }
        }
    }
    /// Finished while its window was out of sight: the composer shows "ready".
    var unseen = false {
        didSet {
            if status.unseen != unseen { status.unseen = unseen }
            publishImmediately()
        }
    }
    /// The running comparison, so Stop and a new comparison can end it.
    var task: Task<Void, Never>? = nil
    /// Which comparison is current: gathering the answers takes a moment, and one that was
    /// stopped or overtaken by a newer one mustn't carry on when its answers come back.
    var run = UUID()

    private var coalescingAppend = false
    private var publishWork: DispatchWorkItem?
    private var lastPublishAt: TimeInterval = 0
    private let publishMinInterval: TimeInterval = 0.032

    private var cachedShownInput: String?
    private var cachedShownNames: SummaryPrompt.Names?
    private var cachedShownValue = ""
    private var cachedThinkingInput: String?
    private var cachedThinkingNames: SummaryPrompt.Names?
    private var cachedThinkingValue = ""

    var shown: String {
        if cachedShownInput == text && cachedShownNames == names { return cachedShownValue }
        let val = SummaryPrompt.reveal(text, names: names)
        cachedShownInput = text
        cachedShownNames = names
        cachedShownValue = val
        return val
    }

    var shownThinking: String {
        if cachedThinkingInput == thinking && cachedThinkingNames == names { return cachedThinkingValue }
        let val = SummaryPrompt.reveal(thinking, names: names)
        cachedThinkingInput = thinking
        cachedThinkingNames = names
        cachedThinkingValue = val
        return val
    }

    private func publishImmediately() {
        publishWork?.cancel()
        publishWork = nil
        lastPublishAt = ProcessInfo.processInfo.systemUptime
        objectWillChange.send()
    }

    private func scheduleTokenPublish() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastPublishAt
        if elapsed >= publishMinInterval {
            publishImmediately()
            return
        }
        guard publishWork == nil else { return }
        let delay = publishMinInterval - elapsed
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.publishWork = nil
            self.lastPublishAt = ProcessInfo.processInfo.systemUptime
            self.objectWillChange.send()
        }
        publishWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// All streamed UI updates enter here with the comparison they belong to.
    func append(_ delta: String, for run: UUID, isThinking: Bool = false) {
        guard self.run == run, streaming else { return }
        coalescingAppend = true
        if isThinking { thinking += delta } else { text += delta }
        coalescingAppend = false
        scheduleTokenPublish()
    }

    /// A fresh comparison: whatever was running stops, the old result goes.
    func reset() {
        task?.cancel(); task = nil; run = UUID()
        coalescingAppend = true
        text = ""; thinking = ""; names = [:]
        coalescingAppend = false
        unseen = false
        streaming = false
        publishImmediately()
    }

    func stop() {
        task?.cancel(); task = nil
        streaming = false
        publishImmediately()
    }
}

/// Tactile rounded capsule button used across Chorus sheet headers & footers so modal controls
/// match the warm ink-and-paper surface instead of cold rectangular AppKit push buttons.
private struct SheetChipButton: View {
    let title: String
    var systemImage: String? = nil
    var primary: Bool = false
    var orangeTint: Bool = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(title)
                    .font(.chorus(12, .semibold))
            }
            .foregroundColor(
                primary ? Ink.cream
                    : (orangeTint ? ChorusTheme.brandOrange : Ink.line(scheme).opacity(0.85))
            )
            .padding(.horizontal, 12)
            .frame(height: 27)
            .background(
                CapsuleBox(
                    fill: primary ? ChorusTheme.brandOrange
                        : (orangeTint ? ChorusTheme.brandOrange.opacity(0.12) : Ink.line(scheme).opacity(0.06)),
                    stroke: primary ? ChorusTheme.brandOrange.opacity(0.95)
                        : (orangeTint ? ChorusTheme.brandOrange.opacity(0.32) : Ink.line(scheme).opacity(0.12))
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The "summarize all answers" result — streams in, then renders as markdown.
struct SummarySheet: View {
    @ObservedObject var model: SummaryModel
    let onClose: () -> Void
    var onStop: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var thinkingOpen: Bool

    init(model: SummaryModel, onClose: @escaping () -> Void, onStop: (() -> Void)? = nil,
         initialThinkingOpen: Bool = false) {
        self.model = model
        self.onClose = onClose
        self.onStop = onStop
        self._thinkingOpen = State(initialValue: initialThinkingOpen)
    }

    var body: some View {
        let text = model.shown, streaming = model.streaming, thinking = model.shownThinking
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                SparkleGlyph().fill(ChorusTheme.brandOrange).frame(width: 15, height: 15)
                Text(L("summary.title")).font(.chorus(16, .bold)).foregroundColor(ChorusTheme.brandOrange)
                if streaming {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                }
                Spacer()
                if streaming, let onStop {
                    SheetChipButton(title: L("summary.stop"), orangeTint: true, action: onStop)
                }
                SheetChipButton(title: L("common.close"), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            PaneDivider(vertical: false)
            if streaming && text.isEmpty {
                // The model is thinking — with a reasoner model nothing streams for 10-30s (the
                // thinking isn't surfaced, only the final answer). A small top-left spinner still
                // read as a blank/stuck sheet, so make the working state CENTERED and unmissable.
                VStack(spacing: 14) {
                    Spacer()
                    InkLineup(thinking: true).frame(height: 104)
                    Text(L("summary.working"))
                        .font(.chorus(15.5, .semibold))
                    Text(L("summary.workingHint"))
                        .font(.chorus(12, .medium))
                        .foregroundColor(.secondary)
                    if !thinking.isEmpty {
                        ThinkingTail(text: thinking)
                            .frame(maxWidth: 500)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Ink.line(colorScheme).opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(ChorusTheme.hairline(colorScheme), lineWidth: 1)
                            )
                            .padding(.horizontal, 28)
                            .padding(.top, 4)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !thinking.isEmpty {
                            DisclosureGroup(isExpanded: $thinkingOpen) {
                                Text(thinking)
                                    .font(.system(size: 12)).lineSpacing(2.5).foregroundColor(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 6)
                            } label: {
                                Text(L("summary.thinkingLabel")).font(.chorus(12, .semibold)).foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Ink.line(colorScheme).opacity(0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(ChorusTheme.hairline(colorScheme), lineWidth: 1)
                            )
                        }
                        Group {
                            if streaming {
                                Text(text).font(.system(size: 13.5)).lineSpacing(3.5)   // plain while streaming (fast)
                            } else {
                                MarkdownText(text: text)                                // pretty once done
                            }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(20)
                }
            }
        }
        .frame(minWidth: 460, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
        // The main window's own surface instead of the stark default sheet white — half the
        // "blank screen" feel was the colour itself.
        .background(ChorusTheme.chrome(colorScheme))
    }
}


/// A reasoning model's thinking while it streams: its latest part, kept scrolled to the end.
private struct ThinkingTail: View {
    let text: String

    var body: some View {
        let trimmed = String(text.suffix(1500))
        Group {
            if trimmed.count < 240 && trimmed.components(separatedBy: "\n").count <= 4 {
                Text(trimmed)
                    .font(.system(size: 12)).lineSpacing(3).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(trimmed)
                            .font(.system(size: 12)).lineSpacing(3).foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("end")
                    }
                    .frame(maxHeight: 150)
                    .onChange(of: text) { _ in proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
    }
}

/// The win-rate list: one row per AI, best rate first.
struct StatsRows: View {
    let rows: [StatsSheet.Row]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 15) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(r.name).font(.chorus(13, .semibold))
                        if r.shown < 30 {
                            Text(L("stats.lowSample")).font(.chorus(10, .medium)).foregroundColor(.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .inkChip()
                        }
                        Spacer()
                        Text("\(Int((r.rate * 100).rounded()))%").font(.chorus(13, .bold))
                        Text("· \(r.wins)/\(r.shown)").font(.chorus(11, .medium)).foregroundColor(.secondary)
                    }
                    // Ink bars, the leader's in trophy gold — the same verdict colour as the
                    // trophy that fills these numbers.
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Ink.line(colorScheme).opacity(0.08)).frame(height: 8)
                            if r.wins > 0 {
                                Capsule().fill(i == 0 && r.rate > 0 ? Ink.gold : Ink.line(colorScheme).opacity(0.5))
                                    .frame(width: max(8, geo.size.width * r.rate), height: 8)
                            }
                        }
                    }
                    .frame(height: 8)
                }
            }
        }
    }
}

// MARK: - Share card

struct ShareAnswer { let name: String; let color: Color; let text: String }
struct ShareCardData { let question: String; let answers: [ShareAnswer] }

/// Desktop vs mobile share sizes. Mobile is narrow (reads better forwarded in WeChat/IM on a
/// phone); desktop is wider (better for Twitter / a monitor).
enum ShareCardWidth: CaseIterable {
    case desktop, mobile
    var px: CGFloat { self == .desktop ? 640 : 390 }
    var label: String { self == .desktop ? L("share.sizeDesktop") : L("share.sizeMobile") }
}

/// A warm, branded comparison card rendered to an image: the question on top, then each AI's
/// full answer (accent dot + name + text). Built off the same extraction that powers "summarize",
/// so it works for both web and API panels.
struct ShareCardView: View {
    let question: String
    let answers: [ShareAnswer]
    var width: CGFloat = 640

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !question.trimmingCharacters(in: .whitespaces).isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        Circle().fill(ChorusTheme.brandOrange).frame(width: 24, height: 24)
                        Text("Q")
                            .font(.chorus(13.5, .heavy))
                            .foregroundColor(.white)
                    }
                    .padding(.top, 1)
                    Text(question)
                        .font(.system(size: 18, weight: .bold))
                        .lineSpacing(2.5)
                        .foregroundColor(Ink.ink.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Rectangle()
                    .fill(Ink.ink.opacity(0.10))
                    .frame(height: 1)
            }

            ForEach(answers.indices, id: \.self) { i in
                let a = answers[i]
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        Circle().fill(a.color).frame(width: 9, height: 9)
                        Text(a.name).font(.chorus(14, .bold))
                            .foregroundColor(Ink.ink.opacity(0.88))
                    }
                    Text(a.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 13.5))
                        .foregroundColor(Ink.ink.opacity(0.78))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 11) {
                Rectangle()
                    .fill(Ink.ink.opacity(0.08))
                    .frame(height: 1)
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        ForEach(InkCast.trio, id: \.rawValue) { kind in
                            InkCharacter(kind: kind, fill: Ink.cream)
                                .frame(width: InkCharacter.width(kind, height: 18), height: 18)
                        }
                    }
                    .environment(\.colorScheme, .light)   // the card is always light
                    Text(L("share.brand")).font(.chorus(11.5, .semibold))
                    Spacer()
                }
                .foregroundColor(Ink.ink.opacity(0.48))
            }
            .padding(.top, 2)
        }
        .padding(28)
        .frame(width: width, alignment: .leading)
        .background(
            LinearGradient(colors: ChorusTheme.cardCream,
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
    }
}

/// Preview the rendered card with a desktop/mobile size toggle and copy / save actions. The image
/// is rendered here (not upstream) so switching size re-renders without re-scraping.
struct ShareCardSheet: View {
    let data: ShareCardData?
    let onClose: () -> Void
    @State private var size: ShareCardWidth = .desktop
    @State private var rendered: NSImage? = nil
    @State private var copied = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(ChorusTheme.brandOrange)
                Text(L("share.title")).font(.chorus(16, .bold))
                Spacer()
                SheetChipButton(title: L("common.close"), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 13)
            PaneDivider(vertical: false)

            if data == nil {
                Spacer()
                VStack(spacing: 16) {
                    InkLineup().frame(height: 88)
                    Text(L("share.empty"))
                        .font(.chorus(13, .medium))
                        .lineSpacing(3)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: 340)
                }
                .padding(40)
                Spacer()
            } else {
                Picker("", selection: $size) {
                    ForEach(ShareCardWidth.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .frame(width: 220)
                .padding(.top, 14)
                .padding(.bottom, 10)

                ScrollView {
                    if let rendered {
                        Image(nsImage: rendered)
                            .resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(Ink.ink.opacity(0.10), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.10), radius: 10, y: 4)
                            .frame(maxWidth: size == .mobile ? 390 : .infinity)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 8)
                            .padding(.bottom, 12)
                    }
                }

                PaneDivider(vertical: false)
                HStack(spacing: 10) {
                    Spacer()
                    SheetChipButton(
                        title: copied ? L("share.copied") : L("share.copy"),
                        systemImage: copied ? "checkmark" : "doc.on.doc",
                        orangeTint: copied
                    ) {
                        if let rendered { copy(rendered); copied = true }
                    }
                    .disabled(rendered == nil)
                    SheetChipButton(
                        title: L("share.save"),
                        systemImage: "square.and.arrow.down",
                        primary: true
                    ) {
                        if let rendered { save(rendered) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(rendered == nil)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .frame(width: 700, height: data == nil ? 460 : 760)
        .background(ChorusTheme.chrome(colorScheme))
        .onAppear(perform: render)
        .onChange(of: size) { _ in copied = false; render() }
    }

    @MainActor private func render() {
        guard let data else { rendered = nil; return }
        MemoryHeartbeat.shared.note("share card render width=\(Int(size.px)) answers=\(data.answers.count)")
        let r = ImageRenderer(content: ShareCardView(question: data.question, answers: data.answers, width: size.px))
        r.scale = 2
        rendered = r.nsImage
    }

    private func copy(_ img: NSImage) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([img])
    }

    private func save(_ img: NSImage) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "chorus-card.png"
        panel.begin { resp in
            guard resp == .OK, let url = panel.url,
                  let tiff = img.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: url)
        }
    }
}

// MARK: - First-run welcome

/// A single, prominent welcome card shown once on first launch. One screen, big readable text,
/// three clear steps, warm theme — no per-panel repetition, no multi-step wizard.
struct WelcomeSheet: View {
    let onStart: () -> Void
    private let accent = ChorusTheme.brandOrange
    // Read the live quick-input binding so the card always shows the real shortcut, formatted the
    // same way Settings does (defaults match SettingsView: ⌘⇧C).
    @AppStorage("hotkeyKeyCode") private var hotkeyKeyCode: Int = Int(kVK_ANSI_C)
    @AppStorage("hotkeyModifiers") private var hotkeyModifiers: Int = Int(cmdKey | shiftKey)

    var body: some View {
        let hotkey = formatHotkey(keyCode: hotkeyKeyCode, modifiers: hotkeyModifiers)
        return VStack(spacing: 0) {
            VStack(spacing: 15) {
                InkLineup(hello: true)
                    .frame(height: 104)
                VStack(spacing: 7) {
                    Text(L("welcome.title"))
                        .font(.chorus(27, .bold))
                        .foregroundColor(Ink.ink)
                    Text(L("welcome.subtitle"))
                        .font(.chorus(14.5, .medium))
                        .foregroundColor(Ink.ink.opacity(0.62))
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.top, 34)
            .padding(.bottom, 26)

            VStack(alignment: .leading, spacing: 20) {
                step("person.crop.circle.fill", L("welcome.step1.title"), L("welcome.step1.desc"))
                step("paperplane.fill", L("welcome.step2.title"), L("welcome.step2.desc"))
                step("bolt.fill", L("welcome.step3.title"), Lf("welcome.step3.desc", hotkey))
            }
            .padding(.horizontal, 32)

            Spacer(minLength: 14)

            // The #1 first-launch anxiety is "why am I signing in to three sites inside an
            // unfamiliar app?" — answer it before asking anything of the user.
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Ink.ink.opacity(0.45))
                    .padding(.top, 1.5)
                Text(L("welcome.privacy"))
                    .font(.chorus(11.5, .medium))
                    .lineSpacing(1.5)
                    .foregroundColor(Ink.ink.opacity(0.52))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 34)

            Spacer(minLength: 14)

            // The film's (and the landing page's) button: orange, inked outline, hard shadow.
            Button(action: onStart) {
                Text(L("welcome.start"))
                    .font(.chorus(15.5, .bold))
                    .foregroundColor(Ink.ink)
                    .padding(.bottom, 4)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(
                        CapsuleBox(
                            fill: accent,
                            stroke: Ink.ink,
                            lineWidth: 2,
                            shadowColor: Ink.ink,
                            shadowOffsetY: 4
                        )
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .padding(.horizontal, 32)
            .padding(.bottom, 30)
        }
        .frame(width: 512, height: 560)
        .background(
            LinearGradient(colors: ChorusTheme.cardCream,
                           startPoint: .top, endPoint: .bottom)
        )
        .environment(\.colorScheme, .light)   // this sheet is always the light cream card
    }

    private func step(_ icon: String, _ title: String, _ desc: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(accent.opacity(0.16)).frame(width: 40, height: 40)
                Image(systemName: icon)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundColor(accent)
                    .offset(x: icon == "paperplane.fill" ? -1 : 0,
                            y: icon == "paperplane.fill" ? 1 : 0)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.chorus(15.5, .bold)).foregroundColor(Ink.ink.opacity(0.90))
                Text(desc).font(.chorus(13, .medium)).lineSpacing(2).foregroundColor(Ink.ink.opacity(0.60))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Win-rate stats

/// "Which AI do I like most" dashboard. Computes WIN RATE (wins ÷ rounds where the panel was a
/// contender) live from votes.jsonl — never raw win counts (which favor whoever appears most).
/// Sample-size gated: a leaderboard that screams a winner at n=5 is the real failure mode.
struct StatsSheet: View {
    let onClose: () -> Void
    var overrideRows: [Row]? = nil
    @State private var range: StatRange = .all
    @Environment(\.colorScheme) private var colorScheme

    enum StatRange: CaseIterable {
        case week, month, all
        var label: String { self == .week ? L("stats.range7") : self == .month ? L("stats.range30") : L("stats.rangeAll") }
        var days: Int? { self == .week ? 7 : self == .month ? 30 : nil }
    }

    struct Row: Identifiable {
        let id: String, name: String
        let wins: Int, shown: Int
        var rate: Double { shown == 0 ? 0 : Double(wins) / Double(shown) }
    }

    private func rows() -> [Row] {
        let votes = VoteStore.shared.votesForStats()
        let cutoff = range.days.flatMap { Calendar.current.date(byAdding: .day, value: -$0, to: Date()) }
        let iso = ISO8601DateFormatter()
        var wins: [String: Int] = [:], shown: [String: Int] = [:], names: [String: String] = [:]
        for v in votes {
            if let c = cutoff, let t = iso.date(from: v.ts), t < c { continue }
            guard let w = v.winner else { continue }
            for k in v.contenders { shown[k, default: 0] += 1; if let n = v.names[k] { names[k] = n } }
            wins[w, default: 0] += 1
        }
        // Each AI under the name it has NOW: a vote keeps the name from its day, so a panel renamed
        // since (or an API panel saved as "deepseek") would otherwise show its old spelling.
        let current = Dictionary(ProviderRegistry.all().map { ($0.key, $0.name) }
                                 + APIProviderRegistry.all().map { ($0.id, $0.name) },
                                 uniquingKeysWith: { first, _ in first })
        return shown.keys.map { Row(id: $0, name: current[$0] ?? names[$0] ?? $0, wins: wins[$0] ?? 0, shown: shown[$0] ?? 0) }
            .sorted { ($0.rate, $0.shown) > ($1.rate, $1.shown) }
    }

    var body: some View {
        let data = overrideRows ?? rows()
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TrophyGlyph(won: true).frame(width: 16, height: 15)
                Text(L("stats.title")).font(.chorus(16, .bold))
                Spacer()
                SheetChipButton(title: L("common.close"), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 13)
            PaneDivider(vertical: false)

            Picker("", selection: $range) {
                ForEach(StatRange.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .frame(width: 224)
            .padding(.top, 14)
            .padding(.bottom, 6)

            if data.isEmpty {
                Spacer()
                VStack(spacing: 16) {
                    InkLineup().frame(height: 88)
                    Text(L("stats.empty"))
                        .font(.chorus(13, .medium))
                        .lineSpacing(3)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: 320)
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 28)
                Spacer()
            } else {
                ScrollView {
                    StatsRows(rows: data).padding(18)
                }
                PaneDivider(vertical: false)
                Text(L("stats.disclaimer"))
                    .font(.chorus(11, .medium)).foregroundColor(.secondary)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 460, height: 560)
        .background(ChorusTheme.chrome(colorScheme))
    }
}
