import Foundation
import Combine

/// One turn in an API conversation. `text` grows live while `isStreaming`.
struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, assistant }
    let id = UUID()
    let role: Role
    var text: String
    var imagesBase64: [String] = []   // PNG base64(s) on a user turn (vision); each sent as image_url
    var isStreaming: Bool = false
    var error: String? = nil
}

/// Lightweight observable slice of `APIChatStore` that changes ONLY when a panel starts or
/// stops streaming (twice per reply), so `ContentView` never re-renders on per-token deltas.
@MainActor
final class APIStreamingState: ObservableObject {
    @Published fileprivate(set) var activeIds: Set<String> = []
}

/// Owns the conversation + streaming state for every configured API provider, and drives the
/// OpenAI-compatible streaming requests. One shared instance, mirroring `WebViewStore` so both
/// the main window and the quick-input broadcaster reach the same conversations.
@MainActor
final class APIChatStore: ObservableObject {
    static let shared = APIChatStore()

    /// Observed by `ContentView` headers so token deltas never invalidate the main window.
    let streamingState = APIStreamingState()

    /// providerId → its messages (oldest first). The last message is the streaming reply.
    /// Updated synchronously in memory; `objectWillChange` is coalesced to ~30fps during streaming.
    private(set) var conversations: [String: [ChatMessage]] = [:]
    /// providerIds whose reply is currently streaming — drives the per-panel "thinking" dot.
    private(set) var streaming: Set<String> = []

    private var publishWork: DispatchWorkItem?
    private var lastPublishAt: TimeInterval = 0
    private let publishMinInterval: TimeInterval = 0.032

    private func syncStreamingState() {
        if streamingState.activeIds != streaming {
            streamingState.activeIds = streaming
        }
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

    private var tasks: [String: Task<Void, Never>] = [:]
    /// Only this reply may update a provider or finish its current request. Cancelling a Task
    /// is cooperative: an older request can still return after a replacement has started.
    private var activeReplies: [String: UUID] = [:]
    /// Broadcast round that initiated each reply, so a slow API reply from round A finishing
    /// during round B (e.g. an `.agent` round that skipped APIs) never marks round B answered.
    private var replyRounds: [UUID: String] = [:]
    typealias Stream = (APIProvider, [ChatMessage], @escaping @Sendable (String) async -> Void) async throws -> Void
    private let stream: Stream
    private let persistenceURL: URL?

    private let maxContextMessages = 30   // most-recent messages sent to the model per request
    private static let maxStoredMessages = 100   // messages persisted per provider

    convenience init() {
        self.init(storageURL: Self.storageURL) { provider, messages, onDelta in
            try await APIClient.stream(provider: provider, messages: messages, onDelta: onDelta)
        }
    }

    /// An isolated storage path and transport also let cancellation be exercised without
    /// contacting an AI service or touching the user's saved conversations.
    init(storageURL: URL?, stream: @escaping Stream) {
        persistenceURL = storageURL
        self.stream = stream
        conversations = Self.loadPersisted(from: storageURL)
    }

    func messages(for id: String) -> [ChatMessage] { conversations[id] ?? [] }
    func isStreaming(_ id: String) -> Bool { streaming.contains(id) }

    func seedForTesting(_ id: String, messages: [ChatMessage], isStreaming: Bool = false) {
        conversations[id] = messages
        if isStreaming { streaming.insert(id) } else { streaming.remove(id) }
        syncStreamingState()
        publishImmediately()
    }

    /// Append the user's prompt (optionally with an image, for vision models) and stream the
    /// assistant's reply. Full conversation history is sent each time so the model keeps context.
    func send(to provider: APIProvider, prompt: String, imagesBase64: [String] = [],
              broadcastId: String? = nil) {
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty || !imagesBase64.isEmpty else { return }

        tasks[provider.id]?.cancel()

        var msgs = conversations[provider.id] ?? []
        if let previous = activeReplies[provider.id] {
            // Broadcasts already withdraw replaced panels before creating the new batch; only
            // direct manual sends from APIPanelView (`broadcastId == nil`) need to withdraw here
            // (otherwise a `@model` directed follow-up sharing `currentBroadcastId` would delete
            // the new batch that `broadcast(targets:)` just created).
            if let prevRound = replyRounds.removeValue(forKey: previous), broadcastId == nil {
                WebViewStore.shared.withdrawReplacedAPIRequest(id: provider.id, broadcastId: prevRound)
            }
            if let index = msgs.firstIndex(where: { $0.id == previous }) {
                msgs[index].isStreaming = false
            }
        }
        msgs.append(ChatMessage(role: .user, text: p, imagesBase64: imagesBase64))
        let reply = ChatMessage(role: .assistant, text: "", isStreaming: true)
        msgs.append(reply)
        // Keep in-memory history bounded and drop raw multi-MB PNG base64 from turns older
        // than the LLM context window so long vision sessions never bloat RAM.
        if msgs.count > Self.maxStoredMessages {
            msgs.removeFirst(msgs.count - Self.maxStoredMessages)
        }
        if msgs.count > maxContextMessages {
            let cutoff = msgs.count - maxContextMessages
            for i in 0..<cutoff where !msgs[i].imagesBase64.isEmpty {
                msgs[i].imagesBase64 = []
            }
        }
        activeReplies[provider.id] = reply.id
        if let broadcastId {
            replyRounds[reply.id] = broadcastId
        }
        conversations[provider.id] = msgs
        streaming.insert(provider.id)
        syncStreamingState()
        publishImmediately()
        WebViewStore.shared.setAPIStreaming(provider.id, true)   // so the all-done net waits on us
        persist()   // keep the user turn even if the app quits before the reply lands

        let replyId = reply.id
        // Cap the context sent to the model (most recent turns) so long conversations don't blow
        // up token cost or exceed the context window. The full history stays on screen.
        let history = Array(msgs.dropLast().suffix(maxContextMessages))
        let stream = stream

        tasks[provider.id] = Task { [weak self] in
            do {
                try await stream(provider, history) { [weak self] delta in
                    await self?.append(provider.id, replyId, delta)
                }
                self?.finish(provider.id, replyId, error: nil)
            } catch is CancellationError {
                self?.finish(provider.id, replyId, error: nil)
            } catch {
                // URLSession may throw URLError.cancelled rather than CancellationError.
                self?.finish(provider.id, replyId, error: Task.isCancelled ? nil : APIClient.friendly(error))
            }
        }
    }

    /// Stop an in-flight reply (the panel's stop button).
    func stop(_ providerId: String) {
        tasks[providerId]?.cancel()
        finish(providerId, nil, error: nil)
    }

    /// Clear a panel's conversation (its "new chat").
    func newChat(_ providerId: String) {
        tasks[providerId]?.cancel()
        tasks[providerId] = nil
        if let previous = activeReplies.removeValue(forKey: providerId) {
            replyRounds.removeValue(forKey: previous)
        }
        conversations[providerId] = []
        streaming.remove(providerId)
        syncStreamingState()
        publishImmediately()
        WebViewStore.shared.discardAPIConversation(id: providerId)
        persist()
    }

    // MARK: - Streaming callbacks (main actor)

    private func append(_ providerId: String, _ messageId: UUID, _ delta: String) {
        guard activeReplies[providerId] == messageId,
              var msgs = conversations[providerId],
              let idx = msgs.firstIndex(where: { $0.id == messageId }) else { return }
        msgs[idx].text += delta
        conversations[providerId] = msgs
        scheduleTokenPublish()
    }

    /// Mark the reply finished (success, stop, or error). `messageId == nil` → stop button: just
    /// clear the streaming flag on whatever reply is open.
    private func finish(_ providerId: String, _ messageId: UUID?, error: String?) {
        guard let active = activeReplies[providerId],
              messageId == nil || messageId == active else { return }
        activeReplies[providerId] = nil
        let roundId = replyRounds.removeValue(forKey: active)
        streaming.remove(providerId)
        syncStreamingState()
        tasks[providerId] = nil
        WebViewStore.shared.handleAPICompletion(id: providerId, broadcastId: roundId, isManual: roundId == nil)   // tell the all-done batch we're done
        if var msgs = conversations[providerId],
           let i = msgs.firstIndex(where: { $0.id == active }) {
            msgs[i].isStreaming = false
            if let error { msgs[i].error = error }
            conversations[providerId] = msgs
        }
        publishImmediately()
        persist()   // reply finished → save
    }

    // MARK: - Persistence (lightweight: the current conversation per provider survives a restart)

    /// Text-only on-disk form. Images aren't persisted (base64 would bloat the file and slow
    /// every save); a reloaded turn keeps its text, just not the thumbnail.
    private struct StoredMessage: Codable { let role: String; let text: String }

    private static var storageURL: URL? {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("Chorus", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("api-conversations.json")
    }

    private func persist() {
        guard let url = persistenceURL else { return }
        var out: [String: [StoredMessage]] = [:]
        for (id, msgs) in conversations {
            let stored = msgs
                .filter { !$0.text.isEmpty }   // skip the empty in-flight reply placeholder
                .suffix(Self.maxStoredMessages)   // keep the file bounded
                .map { StoredMessage(role: $0.role == .user ? "user" : "assistant", text: $0.text) }
            if !stored.isEmpty { out[id] = Array(stored) }
        }
        guard let data = try? JSONEncoder().encode(out) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func loadPersisted(from url: URL?) -> [String: [ChatMessage]] {
        guard let url,
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: [StoredMessage]].self, from: data) else { return [:] }
        var convos: [String: [ChatMessage]] = [:]
        for (id, msgs) in stored {
            convos[id] = msgs.map { ChatMessage(role: $0.role == "user" ? .user : .assistant, text: $0.text) }
        }
        return convos
    }
}

/// Stateless OpenAI-compatible streaming client. Works against OpenAI, DeepSeek, Groq,
/// OpenRouter, SiliconFlow, and local Ollama / LM Studio — they all speak the same
/// `/chat/completions` SSE protocol.
enum APIClient {
    /// Dedicated streaming session with a 90s per-chunk idle timeout (resets on every SSE packet)
    /// and 20-minute resource ceiling so half-open proxy sockets fail cleanly instead of hanging.
    private static let streamingSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 90
        cfg.timeoutIntervalForResource = 1200
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()
    /// POST a streaming chat-completions request; `onDelta` is called (off the main actor) for
    /// each content token, `onReasoning` for each token of a reasoning model's thinking (the
    /// `reasoning_content` DeepSeek and others stream before the answer). `forComparison` picks
    /// the thinking effort a comparison uses (see `APIProvider.reasoningFields`). Throws on
    /// transport / HTTP errors and on cancellation.
    static func stream(provider: APIProvider,
                       messages: [ChatMessage],
                       forComparison: Bool = false,
                       onReasoning: (@Sendable (String) async -> Void)? = nil,
                       onDelta: @Sendable @escaping (String) async -> Void) async throws {
        var endpoint = provider.baseURL.trimmingCharacters(in: .whitespaces)
        if endpoint.hasSuffix("/") { endpoint.removeLast() }
        if !endpoint.hasSuffix("/chat/completions") { endpoint += "/chat/completions" }
        guard let url = URL(string: endpoint) else { throw Err.message("Bad base URL") }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let key = provider.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        // Build messages. A user turn with an image uses the multimodal content-array form
        // ({type:text} + {type:image_url, data URL}); everything else is a plain string content.
        let apiMessages: [[String: Any]] = messages.map { m in
            let role = m.role == .user ? "user" : "assistant"
            if m.role == .user, !m.imagesBase64.isEmpty {
                var content: [[String: Any]] = []
                if !m.text.isEmpty { content.append(["type": "text", "text": m.text]) }
                for b64 in m.imagesBase64 where !b64.isEmpty {
                    content.append(["type": "image_url",
                                    "image_url": ["url": "data:image/png;base64,\(b64)"]])
                }
                return ["role": role, "content": content]
            }
            return ["role": role, "content": m.text]
        }
        var body: [String: Any] = [
            "model": provider.model,
            "messages": apiMessages,
            "stream": true,
        ]
        body.merge(provider.reasoningFields(forComparison: forComparison)) { _, new in new }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await streamingSession.bytes(for: req)
        guard let http = response as? HTTPURLResponse else { throw Err.message("No response") }
        guard http.statusCode == 200 else {
            // Drain the (non-SSE) error body so we can show a useful message.
            var raw = ""
            for try await line in bytes.lines { raw += line + "\n"; if raw.count > 4000 { break } }
            throw Err.http(http.statusCode, extractErrorMessage(raw))
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()
            switch parse(line) {
            case .done: return
            case .skip: continue
            case .delta(let content, let reasoning):
                // Apply each token before finishing the request. Fire-and-forget UI Tasks can
                // otherwise leave the final token queued until after the reply is saved.
                if let reasoning { await onReasoning?(reasoning) }
                if let content { await onDelta(content) }
            }
        }
    }

    enum StreamLine: Equatable { case done, skip, delta(content: String?, reasoning: String?) }

    /// One line of the SSE stream: the answer's next piece, the thinking's next piece, the end,
    /// or nothing of interest (comments, keep-alives, role-only deltas).
    static func parse(_ line: String) -> StreamLine {
        guard line.hasPrefix("data:") else { return .skip }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else { return .skip }
        let content = (delta["content"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let reasoning = (delta["reasoning_content"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return content == nil && reasoning == nil ? .skip : .delta(content: content, reasoning: reasoning)
    }

    enum Err: Error { case message(String); case http(Int, String) }

    /// A short, human-readable message for the error bubble.
    static func friendly(_ error: Error) -> String {
        switch error {
        case Err.message(let m): return m
        case Err.http(let code, let m):
            let hint: String
            switch code {
            case 401, 403: hint = L("api.err.auth")
            case 404:      hint = L("api.err.notFound")
            case 429:      hint = L("api.err.rateLimit")
            default:       hint = "HTTP \(code)"
            }
            // A model that doesn't take the thinking setting says so in a 400; say which knob.
            let effortHint = code == 400 && (m.localizedCaseInsensitiveContains("reasoning")
                                             || m.localizedCaseInsensitiveContains("thinking"))
                ? " — " + L("api.err.effort") : ""
            return (m.isEmpty ? hint : "\(hint): \(m)") + effortHint
        case let urlErr as URLError where urlErr.code == .cannotConnectToHost:
            return L("api.err.offline")
        default:
            return (error as NSError).localizedDescription
        }
    }

    /// Pull `error.message` out of a JSON error body if present, else return a trimmed snippet.
    private static func extractErrorMessage(_ raw: String) -> String {
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = json["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return msg
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200).description
    }
}
