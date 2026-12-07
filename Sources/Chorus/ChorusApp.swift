import SwiftUI
import AppKit
import Combine
import Carbon.HIToolbox

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// Held for the app's lifetime so macOS won't put us into App Nap. Critical for keeping
    /// background WKWebViews responsive to streaming AI responses — otherwise WebContent
    /// processes get throttled when the window is occluded and the page JS doesn't process
    /// SSE chunks until the window is brought to the front again.
    /// Deliberately does NOT prevent system sleep — see the options below and SleepGuard.
    private var antiNapToken: NSObjectProtocol?

    /// Menu-bar status item (built manually — SwiftUI's MenuBarExtra doesn't reliably render
    /// alongside this app's AppKit lifecycle setup).
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var cancellables = Set<AnyCancellable>()
    private var lastStatusSinging: Bool?
    private var lastObservedMenuBarSetting: Bool?
    private var lastObservedBridgeSetting: (enabled: Bool, port: UInt16)?

    private lazy var idleStatusIcon: NSImage = {
        let img = ChorusGlyph.circle(size: 18, filled: true, singing: false)
        img.accessibilityDescription = "Chorus"
        return img
    }()

    private lazy var singingStatusIcon: NSImage = {
        let img = ChorusGlyph.circle(size: 18, filled: true, singing: true)
        img.accessibilityDescription = "Chorus"
        return img
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Force "regular" foreground app status — required for SPM-built executables
        // that lack a proper Info.plist. Without this, WKWebView can't receive keyboard input.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // Apply saved appearance (System / Light / Dark) before windows show.
        AppearanceManager.apply(UserDefaults.standard.string(forKey: "appearance") ?? "light")

        // NOT `.userInitiated`: that option bundles IdleSystemSleepDisabled, so simply having
        // Chorus open stopped the Mac from ever idle-sleeping (caught holding it for 62 hours).
        // This variant keeps App Nap away — the whole point — and leaves sleep alone; SleepGuard
        // blocks sleep for the minutes an answer is actually in flight.
        antiNapToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled],
            reason: "Keep AI streaming alive when Chorus is in the background"
        )

        // Wire up global hotkey for the quick input window
        HotkeyManager.shared.onTrigger = {
            QuickInputWindowController.shared.toggle()
        }

        let storedKey  = UserDefaults.standard.object(forKey: "hotkeyKeyCode")    as? Int ?? Int(kVK_ANSI_C)
        let storedMods = UserDefaults.standard.object(forKey: "hotkeyModifiers") as? Int ?? Int(cmdKey | shiftKey)
        HotkeyManager.shared.register(
            keyCode: UInt32(storedKey),
            modifiers: UInt32(storedMods)
        )

        // Touch the store once so its init() wires up the completion script handler bridge
        _ = WebViewStore.shared
        // Keeper window must exist and be ordered in BEFORE any ⌘H (see prepareKeeper's doc).
        WebViewStore.shared.prepareKeeper()

        // Local agent bridge — no-op unless the user turned it on in Settings.
        let initialBridge = (enabled: AgentBridge.shared.isEnabled, port: AgentBridge.shared.port)
        lastObservedBridgeSetting = initialBridge
        AgentBridge.shared.syncWithSetting()

        // Defer non-critical background subsystems (Sparkle updater + memory heartbeat) past
        // Frame 0 so the main window and initial panels become interactive immediately.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            _ = UpdateManager.shared
            MemoryHeartbeat.shared.start()
        }

        // Debug probes, reachable from outside the app ONLY while the `debugHooksEnabled`
        // default is on (it is off for everyone unless set by hand). Lets a site's automation be
        // exercised without sending real messages. Debug builds only: a release build doesn't
        // contain them at all, so nothing outside the app can drive a shipped copy.
#if DEBUG
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smiletalker.chorus.debug.powerHold"),
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard UserDefaults.standard.bool(forKey: "debugHooksEnabled") else { return }
                SleepGuard.shared.sync(pendingBatches: 1)
                clog("[probe] sleep hold engaged=\(SleepGuard.shared.isHolding) — releasing in 8s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    SleepGuard.shared.sync(pendingBatches: 0)
                    clog("[probe] sleep hold released=\(!SleepGuard.shared.isHolding)")
                }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smiletalker.chorus.debug.fillComposer"),
            object: nil, queue: .main) { note in
            MainActor.assumeIsolated {   // fills the composer only — sending stays a real click
                guard UserDefaults.standard.bool(forKey: "debugHooksEnabled"), let text = note.object as? String else { return }
                clog("[probe] fill composer")
                NotificationCenter.default.post(name: .chorusDebugFillComposer, object: text)
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smiletalker.chorus.debug.newChatAll"),
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {   // the menu-bar menu's New chat, for scripted screenshots
                guard UserDefaults.standard.bool(forKey: "debugHooksEnabled") else { return }
                clog("[probe] new chat in every visible panel")
                self.mbNewChatAll()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smiletalker.chorus.debug.fakeStreaming"),
            object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard UserDefaults.standard.bool(forKey: "debugHooksEnabled") else { return }
                let key = (note.object as? String) ?? "chatgpt"
                clog("[probe] fake streaming on \(key)")
                WebViewStore.shared.debugFakeStreaming(key: key)
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smiletalker.chorus.debug.geminiUploadProbe"),
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard UserDefaults.standard.bool(forKey: "debugHooksEnabled") else { return }
                WebViewStore.shared.debugProbeGeminiUpload()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.smiletalker.chorus.debug.geminiClearAttachments"),
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard UserDefaults.standard.bool(forKey: "debugHooksEnabled") else { return }
                WebViewStore.shared.debugClearGeminiAttachments()
            }
        }
#endif

        // Keeper triggers for the two window-level paths that hide pages WITHOUT hiding the app:
        // minimize (yellow button) and close (red button, app stays in the menu bar). Restore is
        // driven by applicationDidBecomeActive/didUnhide + windowDidDeminiaturize below.
        NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification,
                                               object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow, WebViewStore.shared.windowHostsPanels(w) else { return }
                clog("APP window miniaturized")
                WebViewStore.shared.adoptIntoKeeper()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification,
                                               object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard note.object is NSWindow else { return }
                clog("APP window deminiaturized")
                WebViewStore.shared.restoreFromKeeper()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow, WebViewStore.shared.windowHostsPanels(w) else { return }
                clog("APP main window closing — adopting panels into keeper")
                WebViewStore.shared.adoptIntoKeeper()
                // The always-present keeper means AppKit never sees "last window closed", so the
                // quit-on-close behavior (menu-bar icon disabled) must be triggered manually.
                if !(UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true) {
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            }
        }

        // Request notification permission at launch only for users who have finished onboarding —
        // first-run users get asked from the welcome sheet's Get Started button instead, right
        // after the guide explains what the notification is for (context → better grant rate).
        if UserDefaults.standard.bool(forKey: "welcomeSeen") {
            CompletionNotifier.shared.requestAuthorizationIfNeeded()
        }

        // Menu bar: build the status item, keep its icon in sync with streaming state, and
        // add/remove it live when the user toggles the setting.
        lastObservedMenuBarSetting = showMenuBarIcon
        syncMenuBarVisibility()
        // Both publishers are delivered on the main run loop, so the work is genuinely on the
        // main actor — assumeIsolated lets us call the @MainActor helpers without an async hop.
        WebViewStore.shared.$streamingKeys
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateStatusIcon() } }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated {
                guard let self else { return }
                let showBar = self.showMenuBarIcon
                if self.lastObservedMenuBarSetting != showBar {
                    self.lastObservedMenuBarSetting = showBar
                    self.syncMenuBarVisibility()
                }
                let bridge = (enabled: AgentBridge.shared.isEnabled, port: AgentBridge.shared.port)
                if self.lastObservedBridgeSetting?.enabled != bridge.enabled
                    || self.lastObservedBridgeSetting?.port != bridge.port {
                    self.lastObservedBridgeSetting = bridge
                    AgentBridge.shared.syncWithSetting()   // toggling or changing port updates it live
                }
            } }
            .store(in: &cancellables)
    }

    // Timestamp app active-state transitions — cheap, and lining them up against completion logs
    // is how the minimize-freeze was proven. Kept as permanent diagnostics. Hide/unhide also
    // drive the keep-alive keeper window (see WebViewStore.adoptIntoKeeper).
    func applicationDidResignActive(_ n: Notification)  { clog("APP resignActive (another app frontmost)") }
    func applicationDidBecomeActive(_ n: Notification) {
        clog("APP becomeActive (Chorus frontmost)")
        WebViewStore.shared.restoreFromKeeper()   // covers unhide, deminiaturize and reopen paths
    }
    func applicationDidHide(_ n: Notification) {
        clog("APP didHide (⌘H — windows ordered out)")
        WebViewStore.shared.adoptIntoKeeper()
    }
    func applicationDidUnhide(_ n: Notification) {
        clog("APP didUnhide")
        WebViewStore.shared.restoreFromKeeper()
    }

    // Dock-icon click. The 2px keeper counts as a "visible window", which turns AppKit's default
    // reopen behavior (deminiaturize/unhide the main window) into a NO-OP — after minimizing, the
    // window looked permanently gone. Handle reopen ourselves and tell AppKit to stand down.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        clog("APP reopen (Dock click) — restoring main window manually")
        for w in NSApp.windows where w.isMiniaturized { w.deminiaturize(nil) }
        if let win = NSApp.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) }) {
            win.makeKeyAndOrderFront(nil)
        } else {
            // Window was closed (menu-bar mode) — reopen via the app itself so SwiftUI recreates it.
            NSWorkspace.shared.open(Bundle.main.bundleURL)
        }
        WebViewStore.shared.restoreFromKeeper()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // When the menu-bar icon is shown, keep running there after the window closes (so the
        // status icon + global hotkey stay usable). Otherwise quit on last window close.
        !(UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Backstop: persist each panel's current conversation URL so we can reopen it next launch.
        WebViewStore.shared.saveAllSessionURLs()
        VoteStore.shared.commitPending()   // flush the current round's pick before quitting
    }

    // MARK: - Menu bar

    private var showMenuBarIcon: Bool {
        UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true
    }

    private func syncMenuBarVisibility() {
        if showMenuBarIcon {
            if statusItem == nil { setupStatusItem() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            lastStatusSinging = nil
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self

        let status = NSMenuItem(title: L("menubar.idle"), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)                                   // index 0 — refreshed on open
        menu.addItem(.separator())
        menu.addItem(action(L("menu.newChat"), #selector(mbNewChatAll)))
        menu.addItem(action(L("menu.reloadAll"), #selector(mbReloadAll)))
        menu.addItem(.separator())
        menu.addItem(action(L("menubar.open"), #selector(mbOpenMain)))
        menu.addItem(action(L("menu.settings"), #selector(mbOpenSettings)))
        menu.addItem(.separator())
        menu.addItem(action(L("menu.feedback"), #selector(mbFeedback)))
        menu.addItem(action(L("menu.checkUpdates"), #selector(mbCheckUpdates)))
        menu.addItem(action(L("menubar.quit"), #selector(mbQuit)))

        // Left-click summons the quick input (the valuable, discoverable path); right-click
        // (or control-click) shows this menu of occasional actions. We therefore DON'T assign
        // item.menu permanently — that would make left-click open the menu instead.
        statusMenu = menu
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        lastStatusSinging = nil
        updateStatusIcon()
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRightClick, let menu = statusMenu, let button = statusItem?.button {
            // Temporarily attach the menu so the button pops it, then detach so left-click
            // stays an action (the standard AppKit trick for left-action + right-menu).
            statusItem?.menu = menu
            button.performClick(nil)
            statusItem?.menu = nil
        } else {
            QuickInputWindowController.shared.toggle()
        }
    }

    private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    private func updateStatusIcon() {
        // The brand glyph (app-icon circle character). While any AI is answering it sings — the
        // same open mouth the panels' characters show — and closes it when they're all done.
        let singing = !WebViewStore.shared.streamingKeys.isEmpty
        guard singing != lastStatusSinging else { return }
        lastStatusSinging = singing
        statusItem?.button?.image = singing ? singingStatusIcon : idleStatusIcon
    }

    // Refresh the dynamic status line each time the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let n = WebViewStore.shared.streamingKeys.count
        menu.items.first?.title = n == 0 ? L("menubar.idle") : Lf("menubar.thinking", n)
    }

    private func visibleKeys() -> [String] {
        let hidden = Set((UserDefaults.standard.string(forKey: "hiddenProviders") ?? "")
            .split(separator: ",").map(String.init).filter { !$0.isEmpty })
        let all = ProviderRegistry.builtIn + ProviderRegistry.decode(UserDefaults.standard.string(forKey: "customProviders") ?? "")
        return all.map(\.key).filter { !hidden.contains($0) }
    }

    @objc private func mbNewChatAll() { visibleKeys().forEach { WebViewStore.shared.newChat(key: $0) } }
    @objc private func mbReloadAll()  { visibleKeys().forEach { WebViewStore.shared.reload(key: $0) } }

    @objc private func mbOpenMain() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = NSApp.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) }) {
            win.makeKeyAndOrderFront(nil)
        } else {
            // Window was closed (app still alive in the menu bar) — reopen via the app itself.
            NSWorkspace.shared.open(Bundle.main.bundleURL)
        }
    }

    @objc private func mbOpenSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    @objc private func mbCheckUpdates() { UpdateManager.shared.checkForUpdates() }

    @objc private func mbFeedback() { Feedback.compose() }

    @objc private func mbQuit() { NSApp.terminate(nil) }
}

extension Notification.Name {
    /// Posted by the 使用指引 menu item; ContentView re-presents the welcome sheet.
    static let chorusShowGuide = Notification.Name("chorusShowGuide")
#if DEBUG
    /// Debug probe: put text in the main composer (nothing is sent).
    static let chorusDebugFillComposer = Notification.Name("chorusDebugFillComposer")
#endif
}

@main
struct ChorusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = WebViewStore.shared

    init() {
        // Before any view asks for a font: ChorusFont caches what it builds, and a face built
        // before registration would miss the rounded Chinese cascade for good.
        ChorusFont.register()
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 1200, minHeight: 700)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L("menu.checkUpdates")) { UpdateManager.shared.checkForUpdates() }
                Button(L("menu.guide")) { NotificationCenter.default.post(name: .chorusShowGuide, object: nil) }
            }
            // Help → the feedback email, in place of the "Chorus Help" item (there's no help book,
            // so it could only say help isn't available).
            CommandGroup(replacing: .help) {
                Button(L("menu.feedback")) { Feedback.compose() }
            }
            // ⌘H: a REAL app-hide (NSApp.hide) suspends WebKit at the APPLICATION level — pages
            // freeze even inside the canHide=false keeper window (watchdog logged Δ0 for the whole
            // hidden stretch), so completions/notifications stalled until unhide. Minimizing goes
            // through the window-level path the keeper provably survives, and looks the same to
            // the user. (Dock-menu Hide still performs a real hide — rare path, keeper adopts as
            // a best effort there.)
            CommandGroup(replacing: .appVisibility) {
                Button(L("menu.hide")) {
                    for w in NSApp.windows where w.canBecomeMain && !(w is NSPanel) {
                        w.miniaturize(nil)
                    }
                }
                .keyboardShortcut("h", modifiers: .command)
                Button(L("menu.hideOthers")) { NSApp.hideOtherApplications(nil) }
                    .keyboardShortcut("h", modifiers: [.command, .option])
            }
        }

        Settings {
            SettingsView()
        }
    }
}
