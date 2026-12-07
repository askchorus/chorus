import Foundation
import Network
import AppKit

/// A loopback-only bridge that lets a coding agent (Claude Code, Codex, …) ask the SAME logged-in
/// panels the user broadcasts to, and get every AI's answer back as JSON.
///
/// Why this shape:
/// - It talks to the RUNNING app rather than driving its own headless browser, so it reuses the
///   user's existing sessions, needs no second login, and — the part that matters — everything the
///   agent asks appears in the window where the user can see it and stop it.
/// - It is OFF by default and bound to 127.0.0.1 with a token. Chorus's whole value rests on the
///   user's consumer subscriptions; an endpoint that can drive them has to be opt-in.
/// - Requests are rate limited. A human types one question at a time; an agent in a loop does not,
///   and superhuman cadence against consumer web UIs is exactly what gets accounts flagged.
@MainActor
final class AgentBridge {
    static let shared = AgentBridge()

    private var listener: NWListener?
    private var listeningPort: UInt16?
    private var lastAskAt: Date?

    /// Minimum gap between agent questions. Deliberately slow: this is the guardrail that keeps
    /// the bridge human-paced no matter what loop the agent is running.
    private let minInterval: TimeInterval = 30

    nonisolated static let defaultPort: UInt16 = 8765
    nonisolated static let maxHeaderBytes = 16 * 1024
    nonisolated static let maxBodyBytes = 256 * 1024

    struct AnswerDTO: Codable { let key: String; let name: String; let text: String }
    enum BridgeError: Error { case rateLimited(retryAfter: Int), busy, noPanels, timeout, superseded }

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: "agentBridgeEnabled") }
    var port: UInt16 {
        Self.validatedPort(UserDefaults.standard.object(forKey: "agentBridgePort") as? Int)
    }

    nonisolated static func validatedPort(_ raw: Int?) -> UInt16 {
        guard let raw, (1...65535).contains(raw) else { return defaultPort }
        return UInt16(raw)
    }

    /// Stable per-install secret; the agent passes it as a bearer token.
    var token: String {
        if let t = UserDefaults.standard.string(forKey: "agentBridgeToken"), !t.isEmpty { return t }
        let t = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(t, forKey: "agentBridgeToken")
        return t
    }

    func syncWithSetting() {
        if isEnabled {
            if listener != nil && listeningPort != port {
                stop()
            }
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback   // never reachable from the network
        let listenPort = port
        guard let nwPort = NWEndpoint.Port(rawValue: listenPort),
              let l = try? NWListener(using: params, on: nwPort) else {
            clog("[AgentBridge] could not listen on \(listenPort)")
            return
        }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            MainActor.assumeIsolated {
                let deadline = DispatchWorkItem {
                    clog("[AgentBridge] closing stalled client connection after read timeout")
                    conn.cancel()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: deadline)
                self?.receive(on: conn, buffer: Data(), readTimeout: deadline)
            }
        }
        l.start(queue: .main)
        listener = l
        listeningPort = listenPort
        clog("[AgentBridge] listening on 127.0.0.1:\(listenPort)")
    }

    func stop() {
        guard listener != nil else { return }   // syncWithSetting fires on every defaults change
        listener?.cancel()
        listener = nil
        listeningPort = nil
        clog("[AgentBridge] stopped")
    }

    // MARK: - Minimal HTTP

    private func receive(on conn: NWConnection, buffer: Data, readTimeout: DispatchWorkItem) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { readTimeout.cancel(); return }
            if error != nil {
                readTimeout.cancel()
                conn.cancel()
                return
            }
            var buf = buffer
            if let data { buf.append(data) }
            guard let headerEnd = Self.range(of: "\r\n\r\n", in: buf) else {
                if buf.count > Self.maxHeaderBytes {
                    readTimeout.cancel()
                    MainActor.assumeIsolated {
                        self.send(status: "431 Request Header Fields Too Large", json: ["error": "headers too large"], on: conn)
                    }
                    return
                }
                if done {
                    readTimeout.cancel()
                    conn.cancel()
                } else {
                    MainActor.assumeIsolated { self.receive(on: conn, buffer: buf, readTimeout: readTimeout) }
                }
                return
            }
            let head = String(decoding: buf[..<headerEnd.lowerBound], as: UTF8.self)
            guard let contentLength = Self.contentLength(in: head) else {
                readTimeout.cancel()
                MainActor.assumeIsolated {
                    self.send(status: "400 Bad Request", json: ["error": "invalid Content-Length"], on: conn)
                }
                return
            }
            guard contentLength <= Self.maxBodyBytes else {
                readTimeout.cancel()
                MainActor.assumeIsolated {
                    self.send(status: "413 Payload Too Large", json: ["error": "request body exceeds limit"], on: conn)
                }
                return
            }
            let body = buf[headerEnd.upperBound...]
            guard body.count >= contentLength else {
                if done {
                    readTimeout.cancel()
                    conn.cancel()
                    return
                }
                MainActor.assumeIsolated { self.receive(on: conn, buffer: buf, readTimeout: readTimeout) }
                return
            }
            readTimeout.cancel()
            MainActor.assumeIsolated {
                self.handle(head: head, body: Data(body.prefix(contentLength)), conn: conn)
            }
        }
    }

    private func handle(head: String, body: Data, conn: NWConnection) {
        let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let authed = Self.isAuthorized(head: head, expectedToken: token)

        guard firstLine.hasPrefix("POST /ask ") || firstLine == "POST /ask" else {
            return send(status: "404 Not Found", json: ["error": "unknown endpoint"], on: conn)
        }
        guard authed else {
            return send(status: "401 Unauthorized", json: ["error": "bad or missing token"], on: conn)
        }
        guard let req = try? JSONDecoder().decode(AskRequest.self, from: body),
              !req.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return send(status: "400 Bad Request", json: ["error": "expected {\"prompt\": \"…\"}"], on: conn)
        }

        ask(prompt: req.prompt) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let answers):
                let payload = try? JSONEncoder().encode(["answers": answers])
                self.send(status: "200 OK", raw: payload ?? Data(), on: conn)
            case .failure(let err):
                switch err {
                case .rateLimited(let retry):
                    self.send(status: "429 Too Many Requests",
                              json: ["error": "rate limited — Chorus keeps agent questions human-paced",
                                     "retry_after_seconds": "\(retry)"], on: conn)
                case .busy:       self.send(status: "409 Conflict", json: ["error": "another question is still running"], on: conn)
                case .noPanels:   self.send(status: "409 Conflict", json: ["error": "no AI panels are open in Chorus"], on: conn)
                case .superseded: self.send(status: "409 Conflict", json: ["error": "the question was superseded by a new broadcast in Chorus"], on: conn)
                case .timeout:    self.send(status: "504 Gateway Timeout", json: ["error": "the AIs did not finish in time"], on: conn)
                }
            }
        }
    }

    private struct AskRequest: Codable { let prompt: String }

    // MARK: - The actual ask

    private var inFlight: UUID?

    func ask(prompt: String, completion: @escaping (Result<[AnswerDTO], BridgeError>) -> Void) {
        if let last = lastAskAt {
            let gap = Date().timeIntervalSince(last)
            if gap < minInterval {
                return completion(.failure(.rateLimited(retryAfter: Int((minInterval - gap).rounded(.up)))))
            }
        }
        guard inFlight == nil else { return completion(.failure(.busy)) }

        let store = WebViewStore.shared
        let targets = Set(store.agentTargetKeys())
        guard !targets.isEmpty else { return completion(.failure(.noPanels)) }

        let id = UUID()
        inFlight = id
        lastAskAt = Date()
        AgentActivity.shared.note(prompt: prompt)
        store.broadcast(text: prompt, source: .agent)
        let broadcastId = store.currentBroadcastId

        // Give the panels their usual completion window, then read whatever landed in THIS round.
        // Answers are returned RAW, one per panel: the value of asking several AIs is where they
        // disagree, and pre-digesting that into a summary throws away exactly that signal.
        store.awaitAgentAnswers(targets: targets, broadcastId: broadcastId, timeout: 240) { [weak self] outcome in
            guard let self, self.inFlight == id else { return }
            self.inFlight = nil
            AgentActivity.shared.finish()
            switch outcome {
            case .superseded:
                completion(.failure(.superseded))
            case .completed(let answers):
                completion(answers.isEmpty ? .failure(.timeout)
                                           : .success(answers.map { AnswerDTO(key: $0.key, name: $0.name, text: $0.text) }))
            }
        }
    }

    // MARK: - Response helpers

    private func send(status: String, json: [String: String], on conn: NWConnection) {
        send(status: status, raw: (try? JSONEncoder().encode(json)) ?? Data(), on: conn)
    }

    private func send(status: String, raw: Data, on conn: NWConnection) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(raw.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(raw)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    nonisolated private static func range(of needle: String, in data: Data) -> Range<Data.Index>? {
        data.range(of: Data(needle.utf8))
    }

    /// A negative count would trap in Data.prefix below; malformed counts must not silently
    /// become zero either. Missing Content-Length retains the existing empty-body behavior.
    nonisolated static func contentLength(in head: String) -> Int? {
        for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
            guard let count = Int(value), count >= 0 else { return nil }
            return count
        }
        return 0
    }

    /// Match `Authorization: Bearer <token>` with case-insensitive header/scheme names, while
    /// preserving exact case and full-string equality for the bearer secret itself.
    nonisolated static func isAuthorized(head: String, expectedToken: String) -> Bool {
        guard !expectedToken.isEmpty else { return false }
        var matched = false
        for line in head.split(separator: "\r\n").dropFirst() {
            guard line.lowercased().hasPrefix("authorization:") else { continue }
            let rawValue = line.dropFirst("authorization:".count).trimmingCharacters(in: .whitespaces)
            guard rawValue.lowercased().hasPrefix("bearer ") else { return false }
            let provided = rawValue.dropFirst("bearer ".count).trimmingCharacters(in: .whitespaces)
            guard provided == expectedToken, !matched else { return false }
            matched = true
        }
        return matched
    }
}

/// What the agent is currently asking, so the main window can show it. The user must always be
/// able to see a question asked on their behalf.
@MainActor
final class AgentActivity: ObservableObject {
    static let shared = AgentActivity()
    @Published private(set) var currentPrompt: String?
    func note(prompt: String) { currentPrompt = prompt }
    func finish() { currentPrompt = nil }
}
