import XCTest
import WebKit
@testable import Chorus

@MainActor
final class GeminiRefusalRecoveryTests: XCTestCase {

    // MARK: - 1. Detector unit tests

    func testRefusalDetectorMatchesCannedTemplatesAndIgnoresRealExplanations() {
        // Exact Chinese refusal from user's screenshot
        XCTAssertTrue(GeminiRefusalDetector.isCannedRefusal("我只是一个语言模型，理解不了这个问题，因此没法帮上忙。"))
        // With Gemini screen-reader / thinking header lines
        XCTAssertTrue(GeminiRefusalDetector.isCannedRefusal("Gemini 说\n我只是一个语言模型，理解不了这个问题，因此没法帮上忙。"))
        XCTAssertTrue(GeminiRefusalDetector.isCannedRefusal("Show thinking\nI'm just a language model, so I can't help with that."))
        XCTAssertTrue(GeminiRefusalDetector.isCannedRefusal("我目前还只是个语言模型，无法协助您完成这个请求。"))
        XCTAssertTrue(GeminiRefusalDetector.isCannedRefusal("I'm still learning how to answer this question."))

        // Normal answers — including a long explanation that quotes the exact refusal phrase!
        XCTAssertFalse(GeminiRefusalDetector.isCannedRefusal(""))
        XCTAssertFalse(GeminiRefusalDetector.isCannedRefusal("这是因为推理模型引入了测试时计算扩展（Test-time Compute）与思维链强化学习。"))
        let longExplanation = """
        Gemini 网页版有时候会回复“我只是一个语言模型，理解不了这个问题，因此没法帮上忙。”，这通常不是模型本身不知道答案，而是服务端外层的实时安全分类器在检测到潜在敏感词、口语谐音或此前对话的上下文污染时触发了固定拒答模板。解决这个问题最有效的方式是开启一个全新的对话上下文，或者调整提问措辞以明确纯技术讨论背景，必要时也可以在 Chorus 的设置里改用原生 Gemini API 面板以获得更稳定的长文输出体验。
        """
        XCTAssertGreaterThan(longExplanation.count, 160)
        XCTAssertFalse(GeminiRefusalDetector.isCannedRefusal(longExplanation))
    }

    // MARK: - Helpers for real WKWebView end-to-end tests

    private func makeGeminiTestWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(CompletionScriptHandler.shared, name: "chorusCompletion")
        config.userContentController.add(JSLogHandler.shared, name: "chorusJSLog")
        let setSPI: (NSObject, [String]) -> Void = { target, names in
            typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
            for name in names {
                let sel = NSSelectorFromString(name)
                guard target.responds(to: sel) else { continue }
                unsafeBitCast(target.method(for: sel), to: Setter.self)(target, sel, ObjCBool(false))
            }
        }
        setSPI(config.preferences, [
            "_setPageVisibilityBasedProcessSuppressionEnabled:",
            "_setHiddenPageDOMTimerThrottlingEnabled:",
            "_setHiddenPageDOMTimerThrottlingAutoIncreases:",
        ])
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        setSPI(wv, ["_setWindowOcclusionDetectionEnabled:"])
        wv.navigationDelegate = LinkRoutingDelegate.shared
        return wv
    }

    private func geminiFixtureHTML(reply: String, includeThoughts: Bool = false, tag: String = "clean") -> String {
        let thoughtsHTML = includeThoughts
            ? "<model-thoughts><div class=\"thought-content\">Evaluating test-time compute scaling and RLHF reasoning chains...</div></model-thoughts>"
            : ""
        let escapedReply = reply
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return """
        <!doctype html><html><body>
        <main>
          <div id="chat"></div>
          <input-container>
            <div class="input-area-container">
              <rich-textarea><div class="ql-editor" contenteditable="true"></div></rich-textarea>
              <button aria-label="Send message">Send</button>
            </div>
          </input-container>
        </main>
        <script>
        window.__pageTag = '\(tag)';
        window.__sendCount = 0;
        document.querySelector('[aria-label="Send message"]').addEventListener('click', () => {
          const ed = document.querySelector('.ql-editor');
          if (!ed.innerText.trim()) return;
          ed.innerHTML = '';
          window.__sendCount++;
          const stop = document.createElement('button');
          stop.setAttribute('aria-label', 'Stop response');
          stop.textContent = 'Stop';
          document.querySelector('.input-area-container').appendChild(stop);
          setTimeout(() => {
            const resp = document.createElement('model-response');
            resp.innerHTML = '\(thoughtsHTML)<message-content><p>\(escapedReply)</p></message-content>';
            document.getElementById('chat').appendChild(resp);
            stop.remove();
          }, 120);
        });
        window.__ready = true;
        </script></body></html>
        """
    }

    private func waitUntilPageReady(_ wv: WKWebView) async throws {
        for _ in 0..<60 {
            if (try? await wv.evaluateJavaScript("document.readyState === 'complete' && !!window.__ready")) as? Bool == true {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Test WKWebView page did not become ready")
    }

    // MARK: - 2. End-to-end: New Chat + immediate broadcast race fix

    func testNewChatFollowedImmediatelyByBroadcastWaitsForDidFinishAndSkipsOldPoisonedDOM() async throws {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("chatgpt,claude", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let wv = makeGeminiTestWebView()
        store.registerWebViewForTesting(wv, key: "gemini")
        defer {
            store.testFreshNavigationHandler = nil
            store.removeWebView(key: "gemini")
        }

        // Load an already-poisoned conversation page first.
        wv.loadHTMLString(
            geminiFixtureHTML(reply: "我只是一个语言模型，理解不了这个问题，因此没法帮上忙。", tag: "old-poisoned"),
            baseURL: URL(string: "https://gemini.google.com/app/poisoned123")!
        )
        try await waitUntilPageReady(wv)

        let cleanReply = "这是因为推理模型把更多算力放在测试时思考（Test-time Compute）上。"
        var oldPageSendCountBeforeNav = -1
        store.testFreshNavigationHandler = { [weak self] _, webView in
            guard let self else { return false }
            // Simulate a 300ms proxy network delay before the fresh /app document commits.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                webView.evaluateJavaScript("window.__sendCount") { val, _ in
                    oldPageSendCountBeforeNav = (val as? Int) ?? -1
                    webView.loadHTMLString(
                        self.geminiFixtureHTML(reply: cleanReply, tag: "fresh-chat"),
                        baseURL: URL(string: "https://gemini.google.com/app")!
                    )
                }
            }
            return true
        }

        // User clicks New Chat and IMMEDIATELY hits Send (0ms later!) while /app is still loading.
        store.newChat(key: "gemini")
        XCTAssertTrue(store.navigatingPanels.contains("gemini"))
        store.broadcast(text: "为什么现在这些模型雷霆大思考这么多?", source: .agent)

        // Wait for the fresh page to finish loading, receive the queued send, and complete.
        let deadline = Date().addingTimeInterval(8.0)
        while !store.answeredLastBroadcast.contains("gemini") && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        XCTAssertEqual(oldPageSendCountBeforeNav, 0,
                       "Broadcast during provisional newChat navigation must NEVER inject into the dying old DOM")
        XCTAssertTrue(store.answeredLastBroadcast.contains("gemini"))
        let tag = try await wv.evaluateJavaScript("window.__pageTag") as? String
        XCTAssertEqual(tag, "fresh-chat")
        let extracted = try await wv.evaluateJavaScript(Broadcaster.extractAnswerScript()) as? String
        XCTAssertEqual(extracted, cleanReply)
    }

    // MARK: - 3. End-to-end: Exact user bug ("1st New Chat still refuses, 2nd New Chat succeeds")

    func testGeminiCannedRefusalAutoRetriesTwiceInFreshChatsAndDeliversRecoveredAnswer() async throws {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("chatgpt,claude", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let wv = makeGeminiTestWebView()
        store.registerWebViewForTesting(wv, key: "gemini")
        defer {
            store.testFreshNavigationHandler = nil
            store.removeWebView(key: "gemini")
        }

        let refusal = "我只是一个语言模型，理解不了这个问题，因此没法帮上忙。"
        let recovered = "这是因为推理模型引入了测试时计算扩展（Test-time Compute）与思维链强化学习。"

        // Initial page refuses (including <model-thoughts> like Carbon High).
        wv.loadHTMLString(
            geminiFixtureHTML(reply: refusal, includeThoughts: true, tag: "attempt-0"),
            baseURL: URL(string: "https://gemini.google.com/app/initial")!
        )
        try await waitUntilPageReady(wv)

        var freshChatCount = 0
        store.testFreshNavigationHandler = { [weak self] _, webView in
            guard let self else { return false }
            freshChatCount += 1
            let attempt = freshChatCount
            // Retry #1 STILL refuses ("第一次还没解决"), Retry #2 succeeds ("第二次才解决")!
            let reply = (attempt == 1) ? refusal : recovered
            webView.loadHTMLString(
                self.geminiFixtureHTML(reply: reply, includeThoughts: true, tag: "attempt-\(attempt)"),
                baseURL: URL(string: "https://gemini.google.com/app")!
            )
            return true
        }

        store.broadcast(text: "为什么现在这些模型雷霆大思考这么多?", source: .agent)
        let roundId = store.currentBroadcastId

        let harvested = expectation(description: "agent harvests recovered answer after 2 fresh-chat retries")
        var harvestedAnswers: [(key: String, name: String, text: String)] = []
        store.awaitAgentAnswers(targets: ["gemini"], broadcastId: roundId, timeout: 15.0, pollInterval: 0.1) { outcome in
            if case .completed(let answers) = outcome {
                harvestedAnswers = answers
            }
            harvested.fulfill()
        }
        await fulfillment(of: [harvested], timeout: 16.0)

        XCTAssertEqual(freshChatCount, 2, "Should automatically open 2 fresh chats when attempt 0 and retry 1 both refuse")
        XCTAssertEqual(harvestedAnswers.count, 1)
        XCTAssertEqual(harvestedAnswers.first?.key, "gemini")
        XCTAssertEqual(harvestedAnswers.first?.text, recovered,
                       "Must deliver the recovered answer from fresh chat #2, never the canned refusal")
        XCTAssertFalse(store.poisonedPanels.contains("gemini"))
        XCTAssertFalse(SleepGuard.shared.isHolding)
    }

    // MARK: - 4. End-to-end: Persistent refusal stops at 2 retries and resets before NEXT broadcast

    func testPersistentRefusalStopsAtTwoRetriesMarksPoisonedAndResetsOnNextBroadcast() async throws {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("chatgpt,claude", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let wv = makeGeminiTestWebView()
        store.registerWebViewForTesting(wv, key: "gemini")
        defer {
            store.testFreshNavigationHandler = nil
            store.removeWebView(key: "gemini")
        }

        let refusal = "我只是一个语言模型，理解不了这个问题，因此没法帮上忙。"
        let nextCleanReply = "TCP 三次握手用于同步双方序列号并确认收发能力。"

        wv.loadHTMLString(
            geminiFixtureHTML(reply: refusal, tag: "attempt-0"),
            baseURL: URL(string: "https://gemini.google.com/app/initial")!
        )
        try await waitUntilPageReady(wv)

        var freshNavCount = 0
        var serveCleanOnNextNav = false
        store.testFreshNavigationHandler = { [weak self] _, webView in
            guard let self else { return false }
            freshNavCount += 1
            let reply = serveCleanOnNextNav ? nextCleanReply : refusal
            webView.loadHTMLString(
                self.geminiFixtureHTML(reply: reply, tag: "nav-\(freshNavCount)"),
                baseURL: URL(string: "https://gemini.google.com/app")!
            )
            return true
        }

        // Round 1: refuses all 3 times (initial + 2 auto-retries) → must stop cleanly, no loop.
        store.broadcast(text: "persistent refusal test", source: .agent)
        let r1Deadline = Date().addingTimeInterval(15.0)
        while !store.answeredLastBroadcast.contains("gemini") && Date() < r1Deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(freshNavCount, WebViewStore.maxGeminiRefusalRetries, "Must cap automatic retries at 2")
        XCTAssertTrue(store.answeredLastBroadcast.contains("gemini"))
        XCTAssertTrue(store.poisonedPanels.contains("gemini"), "Exhausted refusal must mark panel poisoned for next round")
        XCTAssertFalse(SleepGuard.shared.isHolding)

        // Round 2: user asks a clean question → Chorus must auto-open a fresh chat BEFORE sending.
        serveCleanOnNextNav = true
        store.broadcast(text: "用一句话解释 TCP 三次握手", source: .agent)
        let r2Deadline = Date().addingTimeInterval(10.0)
        while !store.answeredLastBroadcast.contains("gemini") && Date() < r2Deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(freshNavCount, WebViewStore.maxGeminiRefusalRetries + 1,
                       "Poisoned panel must automatically reset to a fresh chat before the next broadcast")
        XCTAssertFalse(store.poisonedPanels.contains("gemini"))
        let extracted = try await wv.evaluateJavaScript(Broadcaster.extractAnswerScript()) as? String
        XCTAssertEqual(extracted, nextCleanReply)
    }
}
