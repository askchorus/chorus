import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The body of an API model's card: its conversation (rendered natively) plus a small input so
/// you can talk to JUST this model, in addition to the unified broadcast. The card chrome
/// (accent bar + slim header) is added by ContentView.
struct APIPanelView: View {
    let provider: APIProvider
    @ObservedObject var store: APIChatStore
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("focusMode") private var focusMode: Bool = true
    @AppStorage("warmWebPages") private var warmWebPages: Bool = true
    @State private var input: String
    @State private var attachedImage: NSImage?       // ⌘V-pasted image for this panel (vision)
    @StateObject private var dictator = SpeechDictator()   // per-panel voice input
    @State private var dictationBase = ""

    @MainActor init(provider: APIProvider, store: APIChatStore? = nil,
         initialInput: String = "", initialAttachedImage: NSImage? = nil) {
        self.provider = provider
        self.store = store ?? .shared
        self._input = State(initialValue: initialInput)
        self._attachedImage = State(initialValue: initialAttachedImage)
    }

    var body: some View {
        VStack(spacing: 0) {
            transcript
            // Focus mode hides the web panels' own input boxes; this panel's goes too, so the
            // composer at the bottom stays the one place to ask (@name reaches just this model).
            if !focusMode { inputBar }
        }
        .background(surface)
    }

    private var transcript: some View {
        let msgs = store.messages(for: provider.id)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if msgs.isEmpty {
                        emptyState
                    } else {
                        ForEach(msgs) { MessageRow(message: $0) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(surface)
            // Follow the streaming reply to the bottom without stacking per-token animation
            // transactions; also snap on a new turn.
            .onChange(of: msgs.last?.text) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: msgs.count) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            // On first appearance (e.g. a restored conversation after relaunch) the messages are
            // already present, so neither onChange fires — jump to the latest explicitly.
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    /// Per-panel input — sends to THIS model only (the conversation keeps its own context).
    /// Supports ⌘V image paste (vision) and voice input; a shared coordinator stops any other mic.
    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let img = attachedImage {
                ZStack(alignment: .topTrailing) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 42, height: 42)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                    Button { attachedImage = nil } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                            .background(Circle().fill(inputFill))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 5, y: -5)
                }
                .padding(.top, 4)
            }
            HStack(spacing: 8) {
                PasteAwareTextField(text: $input,
                                    placeholder: L("api.panel.ask"),
                                    onSubmit: send,
                                    onPasteImage: { attachedImage = $0 })
                    .frame(maxWidth: .infinity)
                    .frame(height: 20)
                Button(action: toggleMic) {
                    InkMicGlyph(recording: dictator.isRecording)
                        .frame(width: 16, height: 16)
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(dictator.permissionDenied ? L("quick.micDenied")
                      : (dictator.isRecording ? L("quick.micStop") : L("quick.mic")))
                Button(action: send) {
                    InkSendButtonLabel(enabled: canSend, size: 26)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
        }
        // Floating rounded input — mirrors the web panels' own composers (rounded box + margin)
        // instead of a flat edge-to-edge bar, so the native API card feels like the others.
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(inputFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .inset(by: 0.5)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .onChange(of: dictator.isRecording) { rec in
            if !rec { DictationCoordinator.shared.ended(dictator) }   // auto-stop / manual stop
        }
    }

    /// Input box fill — almost the SAME cream as the panel surface (#F1E9D9), just a hair lighter
    /// so the rounded composer is defined by its border, not by reading as a white tile (like the
    /// web panels' tinted composers, which sit at their page tone). Scheme-aware.
    private var inputFill: Color {
        colorScheme == .dark
            ? Color(red: 0.18, green: 0.175, blue: 0.165)
            : Color(red: 0.962, green: 0.936, blue: 0.884)
    }

    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachedImage != nil
    }

    private func send() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || attachedImage != nil else { return }
        dictator.stop()
        store.send(to: provider, prompt: t, imagesBase64: attachedImage.flatMap(Self.pngBase64).map { [$0] } ?? [])
        input = ""
        attachedImage = nil
    }

    /// NSImage → base64 PNG, for the vision content payload.
    static func pngBase64(_ image: NSImage) -> String? {
        image.chorusPNGData()?.base64EncodedString()
    }

    private func toggleMic() {
        if dictator.isRecording {
            dictator.stop()
            DictationCoordinator.shared.ended(dictator)
        } else {
            DictationCoordinator.shared.begin(dictator)   // stops any other active mic first
            dictationBase = input.isEmpty ? "" : input + " "
            dictator.start { text in input = dictationBase + text }
        }
    }

    /// The window's surface — what the web panels show too (a tinted page's white is exactly
    /// it), following the warm-tint setting and dark mode.
    private var surface: Color { ChorusTheme.chrome(colorScheme, warm: warmWebPages) }

    private var emptyState: some View {
        VStack(spacing: 8) {
            InkCharacter(kind: .circle, fill: surface)
                .frame(height: 46)
                .opacity(0.82)
                .padding(.bottom, 2)
            Text(provider.model.isEmpty ? provider.name : provider.model)
                .font(.chorus(13.5, .semibold))
                .foregroundColor(.primary.opacity(0.78))
            Text(L("api.panel.waiting"))
                .font(.chorus(12, .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
        .padding(.bottom, 24)
    }
}

/// One message: the user's prompt as a right-aligned chip, the assistant's reply as flowing text
/// (plain while streaming — cheap to update token-by-token — then pretty markdown once finished).
private struct MessageRow: View {
    let message: ChatMessage

    private static let imageCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    static func decode(_ b64: String) -> NSImage? {
        let key = "\(b64.count):\(b64.prefix(48)):\(b64.suffix(48))" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: b64),
              let img = NSImage(data: data) else { return nil }
        let cost = max(data.count, 1024)
        imageCache.setObject(img, forKey: key, cost: cost)
        return img
    }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 36)
                VStack(alignment: .trailing, spacing: 6) {
                    ForEach(message.imagesBase64.indices, id: \.self) { i in
                        if let img = Self.decode(message.imagesBase64[i]) {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 220, maxHeight: 220)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                                )
                        }
                    }
                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.system(size: 14))
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(Color.primary.opacity(0.065)))
                    }
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                if message.text.isEmpty && message.isStreaming {
                    ThinkingDots()
                } else if message.isStreaming {
                    Text(message.text)                 // plain text while streaming (fast)
                        .font(.system(size: 14))
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if !message.text.isEmpty {
                    MarkdownText(text: message.text)   // pretty markdown once the reply is done
                }
                if let err = message.error {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.red.opacity(0.85))
                            .padding(.top, 1.5)
                        Text(err)
                            .font(.system(size: 12.5))
                            .lineSpacing(2)
                            .foregroundColor(.red.opacity(0.90))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.red.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.red.opacity(0.20), lineWidth: 1)
                    )
                }
            }
        }
    }
}

/// Pragmatic markdown: split on ``` fences → code blocks render in a monospaced box; prose blocks
/// render headings with real typographic hierarchy, bullet/numbered lists with hanging indents, and
/// inline markdown (bold / italic / links / `code`) via AttributedString.
struct MarkdownText: View {
    let text: String

    private enum Block {
        case heading(level: Int, title: String)
        case bullet(String)
        case numbered(marker: String, body: String)
        case paragraph(String)
        case code(String)
    }

    private enum RenderedBlock {
        case heading(level: Int, title: AttributedString)
        case bullet(AttributedString)
        case numbered(marker: String, body: AttributedString)
        case paragraph(AttributedString)
        case code(String)
    }

    private final class CachedBlocks {
        let blocks: [RenderedBlock]
        init(_ blocks: [RenderedBlock]) { self.blocks = blocks }
    }

    private static let blockCache: NSCache<NSString, CachedBlocks> = {
        let c = NSCache<NSString, CachedBlocks>()
        c.countLimit = 256
        return c
    }()

    var body: some View {
        let items = cachedBlocks
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, block in
                switch block {
                case .code(let src):
                    Text(src)
                        .font(.system(size: 12.5, design: .monospaced))
                        .lineSpacing(2.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(11)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.055))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                case .heading(let level, let title):
                    Text(title)
                        .font(.system(size: level == 1 ? 17 : (level == 2 ? 15.5 : 14.5), weight: .bold))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, idx == 0 ? 0 : 6)
                case .bullet(let item):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.secondary)
                        Text(item)
                            .font(.system(size: 14))
                            .lineSpacing(3.5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .numbered(let marker, let bodyText):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(marker)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.secondary)
                        Text(bodyText)
                            .font(.system(size: 14))
                            .lineSpacing(3.5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .paragraph(let para):
                    Text(para)
                        .font(.system(size: 14))
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var cachedBlocks: [RenderedBlock] {
        let key = text as NSString
        if let hit = Self.blockCache.object(forKey: key) { return hit.blocks }
        let built: [RenderedBlock] = blocks.map { block in
            switch block {
            case .code(let src): return .code(src)
            case .heading(let level, let title): return .heading(level: level, title: Self.inlineSpan(title))
            case .bullet(let item): return .bullet(Self.inlineSpan(item))
            case .numbered(let marker, let bodyText): return .numbered(marker: marker, body: Self.inlineSpan(bodyText))
            case .paragraph(let para): return .paragraph(Self.inline(para))
            }
        }
        Self.blockCache.setObject(CachedBlocks(built), forKey: key)
        return built
    }

    private var segments: [(isCode: Bool, text: String)] {
        var out: [(Bool, String)] = []
        var inCode = false
        var buf: [String] = []
        func flush() {
            let joined = buf.joined(separator: "\n")
            let t = inCode ? joined.trimmingCharacters(in: .newlines) : joined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append((inCode, t)) }
            buf.removeAll()
        }
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush(); inCode.toggle()
            } else {
                buf.append(line)
            }
        }
        flush()
        return out
    }

    private var blocks: [Block] {
        var out: [Block] = []
        var paraBuf: [String] = []
        func flushPara() {
            let joined = paraBuf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { out.append(.paragraph(joined)) }
            paraBuf.removeAll()
        }
        for seg in segments {
            if seg.isCode {
                flushPara()
                out.append(.code(seg.text))
                continue
            }
            for line in seg.text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    flushPara()
                    continue
                }
                if let r = line.range(of: #"^\s{0,3}(#{1,6})\s+"#, options: .regularExpression) {
                    let hashes = line[r].filter { $0 == "#" }.count
                    let title = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty {
                        flushPara()
                        out.append(.heading(level: hashes, title: title))
                        continue
                    }
                }
                if let r = line.range(of: #"^\s*[-*•]\s+"#, options: .regularExpression) {
                    let body = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty {
                        flushPara()
                        out.append(.bullet(body))
                        continue
                    }
                }
                if let r = line.range(of: #"^\s*\d+[.)]\s+"#, options: .regularExpression) {
                    let marker = String(line[r]).trimmingCharacters(in: .whitespaces)
                    let body = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty {
                        flushPara()
                        out.append(.numbered(marker: marker, body: body))
                        continue
                    }
                }
                paraBuf.append(line)
            }
            flushPara()
        }
        return out
    }

    /// "## Heading" lines as bold lines: preserved for inline fallback & existing unit tests.
    static func headingsAsBold(_ s: String) -> String {
        s.components(separatedBy: "\n").map { line in
            guard let r = line.range(of: #"^\s{0,3}#{1,6}\s+"#, options: .regularExpression) else { return line }
            let title = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
            return title.isEmpty ? line : "**\(title)**"
        }.joined(separator: "\n")
    }

    private static func inlineSpan(_ s: String) -> AttributedString {
        let safe = s.replacingOccurrences(of: "~", with: "\\~")
        let opts = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: safe, options: opts)) ?? AttributedString(s)
    }

    static func inline(_ s: String) -> AttributedString {
        // Neutralize tildes before parsing: the parser reads ~…~ as strikethrough, but in Chinese
        // content tildes are almost always ranges (150万~450万、2~3小时) — and because we parse
        // whole segments, one stray pair struck out entire paragraphs of a summary.
        let safe = headingsAsBold(s).replacingOccurrences(of: "~", with: "\\~")
        let opts = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: safe, options: opts)) ?? AttributedString(s)
    }
}

/// An NSTextField wrapper that intercepts ⌘V: if the clipboard holds an image it fires
/// `onPasteImage` (and pastes nothing as text); otherwise paste proceeds normally. A plain
/// SwiftUI TextField swallows ⌘V in its field editor before any SwiftUI paste hook runs, so
/// image paste needs this. Scoped to the field being edited (`currentEditor`), so with several
/// API panels open only the focused one's field reacts.
struct PasteAwareTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onSubmit: () -> Void
    var onPasteImage: (NSImage) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let tf = PasteInterceptTextField()
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = .systemFont(ofSize: 13)
        tf.placeholderString = placeholder
        tf.delegate = context.coordinator
        tf.cell?.usesSingleLineMode = true
        tf.cell?.wraps = false
        tf.cell?.isScrollable = true
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.onPasteImage = onPasteImage
        return tf
    }

    func updateNSView(_ tf: NSTextField, context: Context) {
        if tf.stringValue != text { tf.stringValue = text }
        tf.placeholderString = placeholder
        (tf as? PasteInterceptTextField)?.onPasteImage = onPasteImage
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let parent: PasteAwareTextField
        init(_ p: PasteAwareTextField) { parent = p }
        func controlTextDidChange(_ note: Notification) {
            if let tf = note.object as? NSTextField { parent.text = tf.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            if sel == #selector(NSResponder.insertNewline(_:)) { parent.onSubmit(); return true }
            return false
        }
    }
}

private final class PasteInterceptTextField: NSTextField {
    var onPasteImage: ((NSImage) -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘V while THIS field is being edited + the clipboard has an image → attach, don't paste.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           currentEditor() != nil,
           let img = NSImage(pasteboard: .general), img.size.width > 0 {
            onPasteImage?(img)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Three softly pulsing dots, shown before the first token arrives.
private struct ThinkingDots: View {
    @State private var animate = false
    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
                    .scaleEffect(animate ? 1.0 : 0.55)
                    .animation(.easeInOut(duration: 0.6).repeatForever().delay(Double(i) * 0.18), value: animate)
            }
        }
        .onAppear { animate = true }
        .padding(.vertical, 4)
    }
}
