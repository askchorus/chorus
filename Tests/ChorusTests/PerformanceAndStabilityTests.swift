import XCTest
import Combine
import WebKit
@testable import Chorus

@MainActor
final class PerformanceAndStabilityTests: XCTestCase {
    private var cancellables = Set<AnyCancellable>()

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// 200 rapid SSE deltas must preserve 100% of text synchronously in `messages(for:)`,
    /// coalesce `APIChatStore.objectWillChange` by >15x, and emit 0 per-token updates on
    /// `streamingState` (only start + finish transitions).
    func testAPIChatStoreCoalescesRapidTokenBurstsAndIsolatesStreamingState() async throws {
        let provider = APIProvider(id: "perf_api_burst", name: "Burst",
                                   baseURL: "http://localhost/v1", model: "fast")
        var storeChanges = 0
        var streamingChanges = 0

        let done = expectation(description: "burst stream completed")
        let store = APIChatStore(storageURL: nil) { _, _, onDelta in
            for i in 0..<200 {
                await onDelta("t\(i) ")
            }
            done.fulfill()
        }

        store.objectWillChange
            .sink { storeChanges += 1 }
            .store(in: &cancellables)
        store.streamingState.objectWillChange
            .sink { streamingChanges += 1 }
            .store(in: &cancellables)

        store.send(to: provider, prompt: "burst")
        await fulfillment(of: [done], timeout: 3.0)
        // Allow finish() on MainActor to settle.
        try await Task.sleep(nanoseconds: 50_000_000)

        let expected = (0..<200).map { "t\($0) " }.joined()
        XCTAssertEqual(store.messages(for: provider.id).last?.text, expected,
                       "Coalescing must never drop or reorder streamed tokens")
        XCTAssertFalse(store.isStreaming(provider.id))
        XCTAssertEqual(streamingChanges, 2,
                       "ContentView's streamingState must fire only on start + finish, never per token")
        XCTAssertLessThanOrEqual(storeChanges, 12,
                                 "200 rapid tokens should coalesce to <=12 store publishes (got \(storeChanges))")
    }

    /// 200 rapid thinking + answer tokens into `SummaryModel` must stay synchronously intact,
    /// emit 0 token-driven updates on `SummaryModel.status`, and coalesce `SummaryModel.objectWillChange`.
    func testSummaryModelCoalescesTokenBurstsAndIsolatesStatusBadge() async throws {
        let model = SummaryModel()
        model.streaming = true
        let run = model.run

        var modelChanges = 0
        var statusChanges = 0
        model.objectWillChange
            .sink { modelChanges += 1 }
            .store(in: &cancellables)
        model.status.objectWillChange
            .sink { statusChanges += 1 }
            .store(in: &cancellables)

        for i in 0..<100 {
            model.append("r\(i)", for: run, isThinking: true)
            model.append("a\(i)", for: run, isThinking: false)
        }

        XCTAssertEqual(model.thinking, (0..<100).map { "r\($0)" }.joined())
        XCTAssertEqual(model.text, (0..<100).map { "a\($0)" }.joined())
        XCTAssertEqual(statusChanges, 0, "Token appends must never invalidate ContentView's SummaryStatus badge")
        XCTAssertLessThanOrEqual(modelChanges, 10,
                                 "200 synchronous appends should coalesce to <=10 publishes (got \(modelChanges))")
        model.stop()
        XCTAssertEqual(statusChanges, 1, "Stopping should flip status.streaming once")
    }

    /// Mid-round WebContent termination must immediately clear stuck streaming + SleepGuard/batch
    /// state, and crash-loop termination (`shouldAutoReload: false`) must surface a Retry error card.
    func testWebContentProcessTerminationClearsStuckStreamingAndSurfacesCrashLoopFailure() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let key = "x_crash_recovery_test"
        let wv = WKWebView(frame: .zero)
        store.registerWebViewForTesting(wv, key: key)
        defer {
            store.removeWebView(key: key)
        }

        store.broadcast(text: "crash test", source: .agent)
        store.seedVisualStateForTesting(streaming: [key], loading: [key])
        XCTAssertTrue(SleepGuard.shared.isHolding)
        XCTAssertTrue(store.streamingKeys.contains(key))

        // First crash: auto-reload path clears streaming + releases pending batch / SleepGuard.
        store.handleWebContentTerminated(wv, shouldAutoReload: true)
        XCTAssertFalse(store.streamingKeys.contains(key), "Crashed panel must not stay singing forever")
        XCTAssertFalse(store.loadingKeys.contains(key))
        XCTAssertFalse(SleepGuard.shared.isHolding, "Crashed panel must release SleepGuard immediately")

        // Second rapid crash (<10s crash-loop guard): must surface user-facing loadErrorCard.
        store.handleWebContentTerminated(wv, shouldAutoReload: false)
        XCTAssertEqual(store.loadErrors[key], L("panel.processTerminated"))

        // Tearing down the panel must clear stale loadErrors so re-showing it starts clean.
        store.removeWebView(key: key)
        XCTAssertNil(store.loadErrors[key])
    }

    /// Queued progressive mounts must materialize synchronously if `agentTargetKeys()` or
    /// `broadcast()` arrives before the staggered async mount timer fires.
    func testProgressiveMountMaterializesSynchronouslyWhenBroadcastArrivesEarly() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let key = "x_progressive_mount_test"
        let provider = Provider(key: key, name: "MountTest", url: URL(string: "about:blank")!, isBuiltIn: false)
        defer { store.removeWebView(key: key) }

        XCTAssertNil(store.cachedWebView(for: key))
        store.scheduleVisibleMounts([provider])
        // Still nil synchronously before the post-Frame-0 async tick.
        XCTAssertNil(store.cachedWebView(for: key))

        // Calling agentTargetKeys() immediately must materialize the queued panel synchronously.
        let targets = store.agentTargetKeys()
        XCTAssertTrue(targets.contains(key))
        XCTAssertNotNil(store.cachedWebView(for: key))
    }

    /// Verifies that `window.__chorusLib` identity persists across `watchdogProbeScript()` calls
    /// (preserving `stopEl` / `lastDeepWalk` caches), `fastWatchdogProbeJS` returns valid 4-element
    /// JSON, and `FocusMode.addJS` works cleanly when injected at `.atDocumentStart`.
    func testBroadcasterIdempotentLibCacheAndFastWatchdogProbe() async throws {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(
            WKUserScript(source: Broadcaster.keepAliveScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.addUserScript(
            WKUserScript(source: FocusMode.addJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.addUserScript(
            WKUserScript(source: Broadcaster.streamingWatcherScript(), injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        final class LoadDelegate: NSObject, WKNavigationDelegate {
            var onFinish: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }
        }
        let nav = LoadDelegate()
        let loaded = expectation(description: "page loaded")
        nav.onFinish = { loaded.fulfill() }
        wv.navigationDelegate = nav
        wv.loadHTMLString("""
        <!doctype html><html><head><title>Test</title></head><body>
          <header data-app-shell-titlebar="true">Header</header>
          <main><div class="markdown">Hello</div></main>
        </body></html>
        """, baseURL: URL(string: "https://chatgpt.com/")!)
        await fulfillment(of: [loaded], timeout: 5.0)

        // FocusMode injected at .atDocumentStart must already be active in <head>.
        let focusDisplay = try await wv.evaluateJavaScript(
            "getComputedStyle(document.querySelector('header')).display"
        ) as? String
        XCTAssertEqual(focusDisplay, "none")

        // Stamp the installed __chorusLib instance and verify watchdogProbeScript() does NOT overwrite it.
        _ = try await wv.evaluateJavaScript("window.__chorusLib.__testStamp = 42; true")
        _ = try await wv.evaluateJavaScript(Broadcaster.watchdogProbeScript())
        let stamp = try await wv.evaluateJavaScript("window.__chorusLib.__testStamp") as? Int
        XCTAssertEqual(stamp, 42, "libScript() must be idempotent so stopEl/lastDeepWalk caches survive watchdog ticks")

        // Compact fastWatchdogProbeJS must return valid 4-element JSON.
        let fastRaw = try await wv.evaluateJavaScript(Broadcaster.fastWatchdogProbeJS) as? String
        let fastArr = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((fastRaw ?? "").utf8)) as? [Any])
        XCTAssertEqual(fastArr.count, 4)
    }

    /// Regression for P1 #1: with 60ms `send-verify` fast-break, a delayed (>1.1s TTFT) shorter
    /// Turn 2 reply on a page that already has a long Turn 1 answer must still be detected as a
    /// fresh turn and complete instead of being shadowed by Turn 1's length.
    func testDelayedSecondTurnShorterReplyStillCompletesAfterFastSendVerify() async throws {
        final class Sink: NSObject, WKScriptMessageHandler {
            var completions = 0
            func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
                guard m.name == "chorusCompletion",
                      let body = m.body as? [String: Any],
                      body["diagnostic"] == nil else { return }
                completions += 1
            }
        }
        let sink = Sink()
        let config = WKWebViewConfiguration()
        config.userContentController.add(sink, name: "chorusCompletion")
        config.userContentController.add(sink, name: "chorusJSLog")
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        final class LoadDelegate: NSObject, WKNavigationDelegate {
            var onFinish: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }
        }
        let nav = LoadDelegate()
        let loaded = expectation(description: "multi-turn page loaded")
        nav.onFinish = { loaded.fulfill() }
        wv.navigationDelegate = nav
        let longTurn1 = String(repeating: "a", count: 1200)
        wv.loadHTMLString("""
        <!doctype html><html><body>
          <div id="chat"><div class="markdown">\(longTurn1)</div></div>
          <div id="prompt-textarea" contenteditable="true"></div>
          <button data-testid="send-button">Send</button>
          <script>
            document.querySelector('[data-testid="send-button"]').addEventListener('click', () => {
              const ed = document.getElementById('prompt-textarea');
              if (!ed.innerText.trim()) return;
              ed.innerHTML = '';
              setTimeout(() => {
                const d = document.createElement('div');
                d.className = 'markdown';
                d.textContent = 'Short turn 2 reply';
                document.getElementById('chat').appendChild(d);
              }, 1100);
            });
          </script>
        </body></html>
        """, baseURL: URL(string: "https://chatgpt.com/")!)
        await fulfillment(of: [loaded], timeout: 5.0)

        wv.evaluateJavaScript(Broadcaster.injectionScript(text: "Turn 2 question", broadcastId: "turn-2"), completionHandler: nil)
        let deadline = Date().addingTimeInterval(6.0)
        while sink.completions == 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(sink.completions, 1, "Delayed shorter Turn 2 reply must still complete")
    }
}
