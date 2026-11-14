import XCTest
import WebKit
@testable import Chorus

final class AgentBridgeRequestTests: XCTestCase {
    func testNegativeBodyLengthIsRejectedBeforeItCanReachDataPrefix() {
        XCTAssertNil(AgentBridge.contentLength(in: "POST /ask HTTP/1.1\r\nContent-Length: -1"))
    }

    func testMalformedOrOverflowingLengthsAreNotTreatedAsAnEmptyBody() {
        for value in ["", "not-a-number", "1.5", "999999999999999999999999999999"] {
            XCTAssertNil(AgentBridge.contentLength(in: "POST /ask HTTP/1.1\r\nContent-Length: \(value)"), value)
        }
    }

    func testValidRequestsKeepTheirBodyLength() {
        XCTAssertEqual(AgentBridge.contentLength(in: "POST /ask HTTP/1.1\r\nContent-Length: 42"), 42)
        XCTAssertEqual(AgentBridge.contentLength(in: "POST /ask HTTP/1.1\r\ncontent-length:  42 \r\nX-Test: value"), 42)
        XCTAssertEqual(AgentBridge.contentLength(in: "POST /ask HTTP/1.1\r\nContent-Length: 0"), 0)
        XCTAssertEqual(AgentBridge.contentLength(in: "POST /ask HTTP/1.1"), 0)
    }

    func testValidatedPortFallsBackToDefaultInsteadOfTrapping() {
        XCTAssertEqual(AgentBridge.validatedPort(nil), 8765)
        XCTAssertEqual(AgentBridge.validatedPort(0), 8765)
        XCTAssertEqual(AgentBridge.validatedPort(-1), 8765)
        XCTAssertEqual(AgentBridge.validatedPort(65_536), 8765)
        XCTAssertEqual(AgentBridge.validatedPort(Int.max), 8765)
        XCTAssertEqual(AgentBridge.validatedPort(1), 1)
        XCTAssertEqual(AgentBridge.validatedPort(8765), 8765)
        XCTAssertEqual(AgentBridge.validatedPort(65_535), 65_535)
    }

    func testBearerAuthorizationPreservesTokenCaseAndRejectsSubstringOrDuplicateHeaders() {
        let mixedToken = "AbCdEf123_Secret"
        XCTAssertTrue(AgentBridge.isAuthorized(
            head: "POST /ask HTTP/1.1\r\nAuthorization: Bearer \(mixedToken)",
            expectedToken: mixedToken
        ))
        XCTAssertTrue(AgentBridge.isAuthorized(
            head: "POST /ask HTTP/1.1\r\nauthorization:   bearer   \(mixedToken)  ",
            expectedToken: mixedToken
        ))
        // Wrong case in secret must fail even though header/scheme are case-insensitive.
        XCTAssertFalse(AgentBridge.isAuthorized(
            head: "POST /ask HTTP/1.1\r\nAuthorization: Bearer \(mixedToken.lowercased())",
            expectedToken: mixedToken
        ))
        // Prefix substring must not pass.
        XCTAssertFalse(AgentBridge.isAuthorized(
            head: "POST /ask HTTP/1.1\r\nAuthorization: Bearer \(mixedToken)extra",
            expectedToken: mixedToken
        ))
        // Empty expected token or duplicate Authorization headers must fail closed.
        XCTAssertFalse(AgentBridge.isAuthorized(
            head: "POST /ask HTTP/1.1\r\nAuthorization: Bearer ",
            expectedToken: ""
        ))
        XCTAssertFalse(AgentBridge.isAuthorized(
            head: "POST /ask HTTP/1.1\r\nAuthorization: Bearer \(mixedToken)\r\nAuthorization: Bearer \(mixedToken)",
            expectedToken: mixedToken
        ))
    }

    @MainActor
    func testAgentBroadcastNeverTriggersPaidAPIPanels() async throws {
        let defaults = UserDefaults.standard
        let oldProviders = defaults.object(forKey: APIProviderRegistry.storeKey)
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldProviders { defaults.set(oldProviders, forKey: APIProviderRegistry.storeKey) }
            else { defaults.removeObject(forKey: APIProviderRegistry.storeKey) }
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }

        let apiProvider = APIProvider(id: "api_test_paid", name: "PaidTest",
                                      baseURL: "http://localhost/v1", model: "paid-model")
        let encoded = try String(data: JSONEncoder().encode([apiProvider]), encoding: .utf8)!
        defaults.set(encoded, forKey: APIProviderRegistry.storeKey)
        defaults.set("", forKey: "hiddenProviders")

        var sentProviderIDs: [String] = []
        let isolatedAPIStore = APIChatStore(storageURL: nil) { provider, _, _ in
            await MainActor.run { sentProviderIDs.append(provider.id) }
        }

        WebViewStore.shared.broadcast(text: "agent question", source: .agent, apiStore: isolatedAPIStore)
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertTrue(sentProviderIDs.isEmpty, "Agent broadcasts must never bill paid API panels")
        XCTAssertTrue(isolatedAPIStore.messages(for: apiProvider.id).isEmpty)
        XCTAssertFalse(SleepGuard.shared.isHolding, "Agent broadcast must not hold sleep waiting on skipped API panels")
    }

    @MainActor
    func testAwaitAgentAnswersFiltersOutTimedOutPanelsStaleDOM() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        store.broadcast(text: "round 1", source: .agent)
        let roundId = store.currentBroadcastId
        // Only chatgpt finishes this round; claude hangs with a stale answer from an earlier turn.
        store.handleAPICompletion(id: "chatgpt")

        let partialDone = expectation(description: "partial round timeout harvests only fresh answers")
        store.awaitAgentAnswers(
            targets: ["chatgpt", "claude"],
            broadcastId: roundId,
            timeout: 0.04,
            pollInterval: 0.01,
            extract: { key, cb in
                cb(key == "chatgpt" ? "Fresh ChatGPT reply" : "Stale Claude reply from previous turn")
            }
        ) { outcome in
            switch outcome {
            case .completed(let answers):
                XCTAssertEqual(answers.map(\.key), ["chatgpt"])
                XCTAssertEqual(answers.first?.text, "Fresh ChatGPT reply")
            case .superseded:
                XCTFail("Expected partial completion, not superseded")
            }
            partialDone.fulfill()
        }
        wait(for: [partialDone], timeout: 1.0)

        // Total timeout (zero panels completed in the new round) must return empty rather than stale DOM.
        store.broadcast(text: "round 2", source: .agent)
        let round2Id = store.currentBroadcastId
        let emptyDone = expectation(description: "all-timeout round returns empty")
        store.awaitAgentAnswers(
            targets: ["claude"],
            broadcastId: round2Id,
            timeout: 0.03,
            pollInterval: 0.01,
            extract: { _, cb in cb("Stale Claude reply from previous turn") }
        ) { outcome in
            switch outcome {
            case .completed(let answers):
                XCTAssertTrue(answers.isEmpty)
            case .superseded:
                XCTFail("Expected empty timeout completion, not superseded")
            }
            emptyDone.fulfill()
        }
        wait(for: [emptyDone], timeout: 1.0)
    }

    @MainActor
    func testAwaitAgentAnswersAbortsWhenSupersededByNewBroadcast() {
        let store = WebViewStore.shared
        store.broadcast(text: "agent round", source: .agent)
        let agentRoundId = store.currentBroadcastId

        let supersededExp = expectation(description: "superseded when user starts a new broadcast")
        store.awaitAgentAnswers(
            targets: ["chatgpt"],
            broadcastId: agentRoundId,
            timeout: 1.0,
            pollInterval: 0.02,
            extract: { _, cb in cb("Contaminated answer") }
        ) { outcome in
            if case .superseded = outcome {
                supersededExp.fulfill()
            } else {
                XCTFail("Expected .superseded when a newer broadcast replaced currentBroadcastId")
            }
        }

        // User sends a new broadcast before the agent round finishes.
        let noopAPIStore = APIChatStore(storageURL: nil) { _, _, _ in }
        store.broadcast(text: "user override", source: .mainWindow, apiStore: noopAPIStore)
        store.handleAPICompletion(id: "chatgpt")

        wait(for: [supersededExp], timeout: 1.0)
    }

    @MainActor
    func testLateAPICompletionFromUserRoundDoesNotContaminateNewAgentRound() async throws {
        let defaults = UserDefaults.standard
        let oldProviders = defaults.object(forKey: APIProviderRegistry.storeKey)
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldProviders { defaults.set(oldProviders, forKey: APIProviderRegistry.storeKey) }
            else { defaults.removeObject(forKey: APIProviderRegistry.storeKey) }
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }

        let apiProvider = APIProvider(id: "api_slow_round_a", name: "SlowAPI",
                                      baseURL: "http://localhost/v1", model: "slow")
        let encoded = try String(data: JSONEncoder().encode([apiProvider]), encoding: .utf8)!
        defaults.set(encoded, forKey: APIProviderRegistry.storeKey)
        defaults.set("", forKey: "hiddenProviders")

        var finishRoundA: CheckedContinuation<Void, Error>?
        let started = expectation(description: "round A API stream started")
        let isolatedAPIStore = APIChatStore(storageURL: nil) { _, _, onDelta in
            await onDelta("Round A answer")
            try await withCheckedThrowingContinuation { cont in
                Task { @MainActor in
                    finishRoundA = cont
                    started.fulfill()
                }
            }
        }

        let store = WebViewStore.shared
        store.broadcast(text: "Question A", source: .mainWindow, apiStore: isolatedAPIStore)
        await fulfillment(of: [started], timeout: 2.0)

        // Agent starts Question B while Question A's API reply is still streaming.
        store.broadcast(text: "Question B", source: .agent, apiStore: isolatedAPIStore)
        XCTAssertTrue(store.answeredLastBroadcast.isEmpty)

        // Question A's API reply finishes during Question B.
        finishRoundA?.resume()
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(isolatedAPIStore.isStreaming(apiProvider.id))
        XCTAssertFalse(store.answeredLastBroadcast.contains(apiProvider.id),
                       "Stale API reply from Question A must not mark Question B as answered")
        XCTAssertFalse(SleepGuard.shared.isHolding,
                       "Finishing Question A's API reply must still drain its pending batch")

        // Also verify a directed `@api` follow-up while an API reply is still streaming keeps the
        // new pending batch alive until the follow-up finishes (sharing currentBroadcastId).
        var continuations: [String: CheckedContinuation<Void, Error>] = [:]
        let twoStarted = expectation(description: "initial + directed API streams started")
        twoStarted.expectedFulfillmentCount = 2
        let directedAPIStore = APIChatStore(storageURL: nil) { _, messages, _ in
            let promptKey = messages.last?.text ?? ""
            try await withCheckedThrowingContinuation { cont in
                Task { @MainActor in
                    continuations[promptKey] = cont
                    twoStarted.fulfill()
                }
            }
        }
        store.broadcast(text: "Initial API round", source: .mainWindow, apiStore: directedAPIStore)
        store.broadcast(text: "Directed API follow-up", source: .quickInput,
                        targets: [apiProvider.id], apiStore: directedAPIStore)
        await fulfillment(of: [twoStarted], timeout: 2.0)
        continuations["Initial API round"]?.resume(throwing: URLError(.cancelled))
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(SleepGuard.shared.isHolding,
                      "Directed API follow-up must not delete its own newly created pending batch")
        continuations["Directed API follow-up"]?.resume()
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(store.answeredLastBroadcast.contains(apiProvider.id))
        XCTAssertFalse(SleepGuard.shared.isHolding)
    }

    @MainActor
    func testSameDomainCustomWebPanelRoutesCompletionByWebViewIdentity() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("chatgpt", forKey: "hiddenProviders")   // built-in chatgpt hidden, custom visible

        let store = WebViewStore.shared
        let customKey = "x_chatgpt_com_test"
        let customWV = WKWebView(frame: .zero)
        store.registerWebViewForTesting(customWV, key: customKey)
        defer { store.removeWebView(key: customKey) }

        store.broadcast(text: "custom same-host test", source: .agent)
        let roundId = store.currentBroadcastId
        // Completion arrives from chatgpt.com inside customWV — must resolve to customKey, not "chatgpt".
        store.handleHostCompletion(webView: customWV, host: "chatgpt.com")

        XCTAssertTrue(store.answeredLastBroadcast.contains(customKey))
        XCTAssertFalse(store.answeredLastBroadcast.contains("chatgpt"))

        let harvested = expectation(description: "harvests same-domain custom panel answer")
        store.awaitAgentAnswers(
            targets: [customKey],
            broadcastId: roundId,
            timeout: 0.1,
            pollInterval: 0.01,
            extract: { key, cb in cb(key == customKey ? "Custom ChatGPT answer" : "") }
        ) { outcome in
            switch outcome {
            case .completed(let answers):
                XCTAssertEqual(answers.map(\.key), [customKey])
                XCTAssertEqual(answers.first?.text, "Custom ChatGPT answer")
            case .superseded:
                XCTFail("Expected custom panel completion")
            }
            harvested.fulfill()
        }
        wait(for: [harvested], timeout: 1.0)
    }

    @MainActor
    func testStaleRoundOrManualWebCompletionDoesNotContaminateCurrentRound() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let key = "x_stale_web_round_test"
        let wv = WKWebView(frame: .zero)
        store.registerWebViewForTesting(wv, key: key)
        defer { store.removeWebView(key: key) }

        store.broadcast(text: "Web Round A", source: .agent)
        let roundAId = store.currentBroadcastId

        // Round B starts before Round A finishes on this web panel.
        store.broadcast(text: "Web Round B", source: .agent)
        let roundBId = store.currentBroadcastId
        XCTAssertNotEqual(roundAId, roundBId)

        // Late completion from Round A drains Round A's batch without marking or draining Round B.
        store.handleHostCompletion(webView: wv, host: "example.com", broadcastId: roundAId)
        XCTAssertFalse(store.answeredLastBroadcast.contains(key))
        XCTAssertTrue(SleepGuard.shared.isHolding, "Round B batch must stay open until Round B finishes")

        // Manual watcher signal clears streaming dot only — never marks answered or drains batches.
        store.handleHostCompletion(webView: wv, host: "example.com", isManual: true)
        XCTAssertFalse(store.answeredLastBroadcast.contains(key))
        XCTAssertTrue(SleepGuard.shared.isHolding)

        // Genuine Round B completion marks answered and drains Round B's batch.
        store.handleHostCompletion(webView: wv, host: "example.com", broadcastId: roundBId)
        XCTAssertTrue(store.answeredLastBroadcast.contains(key))
        XCTAssertFalse(SleepGuard.shared.isHolding)
    }

    @MainActor
    func testSupersededBroadcastReleasesSleepGuardWithoutNeedingCancelledRoundCompletion() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let key = "x_superseded_sleep_test"
        let wv = WKWebView(frame: .zero)
        store.registerWebViewForTesting(wv, key: key)
        defer { store.removeWebView(key: key) }

        // Round A starts, then Round B immediately cancels/replaces it so Round A never reports done.
        store.broadcast(text: "Cancelled Round A", source: .agent)
        store.broadcast(text: "Replacement Round B", source: .agent)
        let roundBId = store.currentBroadcastId
        XCTAssertTrue(SleepGuard.shared.isHolding)

        // Completing ONLY Round B must release SleepGuard immediately (no orphaned Round A batch).
        store.handleHostCompletion(webView: wv, host: "example.com", broadcastId: roundBId)
        XCTAssertFalse(SleepGuard.shared.isHolding,
                       "Superseded Round A batch must not hold SleepGuard after Round B finishes")
    }

    @MainActor
    func testDirectedSidePromptExcludesOverwrittenPanelFromInFlightAgentHarvest() {
        let defaults = UserDefaults.standard
        let oldHidden = defaults.object(forKey: "hiddenProviders")
        defer {
            if let oldHidden { defaults.set(oldHidden, forKey: "hiddenProviders") }
            else { defaults.removeObject(forKey: "hiddenProviders") }
        }
        defaults.set("", forKey: "hiddenProviders")

        let store = WebViewStore.shared
        let noopAPIStore = APIChatStore(storageURL: nil) { _, _, _ in }
        store.broadcast(text: "Agent Question A", source: .agent)
        let roundId = store.currentBroadcastId

        // ChatGPT finishes Question A first while Claude is still thinking.
        store.handleAPICompletion(id: "chatgpt", broadcastId: roundId)

        var currentDOM: [String: String] = [
            "chatgpt": "ChatGPT answer to Question A",
            "claude": "Claude answer to Question A",
        ]
        let harvested = expectation(description: "harvests only unreplaced Claude answer")
        store.awaitAgentAnswers(
            targets: ["chatgpt", "claude"],
            broadcastId: roundId,
            timeout: 1.0,
            pollInterval: 0.02,
            extract: { key, cb in cb(currentDOM[key] ?? "") }
        ) { outcome in
            switch outcome {
            case .completed(let answers):
                XCTAssertEqual(answers.map(\.key), ["claude"],
                               "Panel overwritten by a directed side prompt must be excluded from MCP harvest")
                XCTAssertEqual(answers.first?.text, "Claude answer to Question A")
            case .superseded:
                XCTFail("Expected remaining unreplaced target (claude) to complete")
            }
            harvested.fulfill()
        }

        // User sends a directed side prompt @chatgpt while Claude is still generating Question A.
        store.broadcast(text: "Side follow-up B", source: .quickInput, targets: ["chatgpt"], apiStore: noopAPIStore)
        currentDOM["chatgpt"] = "ChatGPT overwritten answer to Side B"
        store.handleAPICompletion(id: "chatgpt", broadcastId: roundId)
        store.handleAPICompletion(id: "claude", broadcastId: roundId)

        wait(for: [harvested], timeout: 1.0)

        // If ALL agent targets are overwritten by directed side prompts, awaitAgentAnswers reports .superseded.
        store.broadcast(text: "Agent Question C", source: .agent)
        let roundCId = store.currentBroadcastId
        let allSuperseded = expectation(description: "all targets replaced -> superseded")
        store.awaitAgentAnswers(
            targets: ["chatgpt"],
            broadcastId: roundCId,
            timeout: 1.0,
            pollInterval: 0.02,
            extract: { _, cb in cb("Overwritten") }
        ) { outcome in
            if case .superseded = outcome {
                allSuperseded.fulfill()
            } else {
                XCTFail("Expected .superseded when every target was replaced by a directed prompt")
            }
        }
        store.broadcast(text: "Side follow-up D", source: .quickInput, targets: ["chatgpt"], apiStore: noopAPIStore)
        wait(for: [allSuperseded], timeout: 1.0)
    }

    @MainActor
    func testBroadcasterReplacesStaleTextareaDraftAndSupersedesPriorRoundPoll() async throws {
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        final class LoadDelegate: NSObject, WKNavigationDelegate {
            var onFinish: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }
        }
        let nav = LoadDelegate()
        let loaded = expectation(description: "HTML loaded")
        nav.onFinish = { loaded.fulfill() }
        wv.navigationDelegate = nav
        wv.loadHTMLString("""
        <!doctype html><html><body>
          <textarea id="composer" style="width:200px;height:60px;">stale unsent draft</textarea>
          <button id="send" type="submit" style="width:80px;height:30px;">Send</button>
          <script>
            window.__submitted = [];
            document.getElementById('send').addEventListener('click', () => {
              const ta = document.getElementById('composer');
              window.__submitted.push(ta.value);
              ta.value = '';
            });
          </script>
        </body></html>
        """, baseURL: URL(string: "https://custom-ai.example.com/")!)
        await fulfillment(of: [loaded], timeout: 5.0)

        let script1 = Broadcaster.injectionScript(text: "Fresh prompt", broadcastId: "round-1")
        let res1 = try await wv.callAsyncJavaScript(
            "return await (eval(src));",
            arguments: ["src": script1],
            in: nil,
            contentWorld: .page
        )
        XCTAssertEqual(res1 as? String, "sent")

        let stateRaw = try await wv.evaluateJavaScript(
            "JSON.stringify([window.__submitted, window.__chorusPoll !== null && window.__chorusPoll !== undefined, window.__chorusActiveBroadcastId])"
        ) as? String
        let stateArr = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((stateRaw ?? "").utf8)) as? [Any])
        XCTAssertEqual(stateArr.first as? [String], ["Fresh prompt"], "Textarea draft must be replaced, not concatenated")
        XCTAssertEqual(stateArr.dropFirst().first as? Bool, true, "Round 1 completion poll should be active after send")
        XCTAssertEqual(stateArr.last as? String, "round-1")

        // Remove composer temporarily so Round 2 stays in its pre-send wait loop, then immediately
        // verify Round 1's poll was cancelled and watchdogProbeScript flags preSend = true for round-2.
        _ = try await wv.evaluateJavaScript("document.getElementById('composer').remove(); true")
        _ = try await wv.evaluateJavaScript(Broadcaster.injectionScript(text: "Second prompt", broadcastId: "round-2") + ";true")
        try await Task.sleep(nanoseconds: 80_000_000)

        let probeRaw = try await wv.evaluateJavaScript(Broadcaster.watchdogProbeScript()) as? String
        let probeArr = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((probeRaw ?? "").utf8)) as? [Any])
        XCTAssertEqual(probeArr.count, 4)
        XCTAssertEqual(probeArr[2] as? String, "round-2")
        XCTAssertEqual(probeArr[3] as? Bool, true, "Watchdog probe must report pre-send in progress while waiting to send")
        let pollCleared = try await wv.evaluateJavaScript("window.__chorusPoll === null") as? Bool
        XCTAssertEqual(pollCleared, true, "Prior round's completion poll must be cleared immediately when a new round starts")

        // Supersede Round 2 cleanly so the temporary WKWebView stops polling immediately.
        _ = try await wv.evaluateJavaScript("\(Broadcaster.armBroadcastRoundScript(broadcastId: "cleanup")); true")
    }

    func testKeyStoreCreatesOwnerOnlyFileFromBirthAndPrunesEmptyKeys() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("chorus-keystore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("apikeys.json")

        // Setting an empty key for a local provider (e.g. Ollama) should not create an empty key file.
        KeyStore.set("", account: "apikey_local", fileURL: fileURL)
        XCTAssertFalse(fm.fileExists(atPath: fileURL.path))

        KeyStore.set("sk-first", account: "apikey_one", fileURL: fileURL)
        XCTAssertEqual(KeyStore.get(account: "apikey_one", fileURL: fileURL, migrateKeychain: false), "sk-first")

        let perms1 = try fm.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms1, 0o600, "apikeys.json must have 0600 permissions")

        // Overwrite atomically and verify permissions + zero leftover temp files.
        KeyStore.set("sk-second", account: "apikey_one", fileURL: fileURL)
        XCTAssertEqual(KeyStore.get(account: "apikey_one", fileURL: fileURL, migrateKeychain: false), "sk-second")
        let perms2 = try fm.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms2, 0o600)
        let entries = try fm.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(entries, ["apikeys.json"], "No temporary files should remain after atomic rename")

        KeyStore.delete(account: "apikey_one", fileURL: fileURL, deleteFromKeychain: false)
        XCTAssertNil(KeyStore.get(account: "apikey_one", fileURL: fileURL, migrateKeychain: false))
    }

    func testInfoPlistDisablesSuddenAndAutomaticTermination() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("scripts/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["NSSupportsSuddenTermination"] as? Bool, false,
                       "Sudden termination SIGKILLs Chorus before saveAllSessionURLs / VoteStore.commitPending run")
        XCTAssertEqual(plist["NSSupportsAutomaticTermination"] as? Bool, false,
                       "Automatic termination kills menu-bar resident mode when the main window is closed")
    }
}
