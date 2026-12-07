import Foundation

/// Detects Gemini Web's short server-side outer-filter canned refusal boilerplate
/// (e.g. the Chinese/English "I'm just a language model, so I can't help with that." template).
///
/// Non-UI Chinese detector literals are Unicode-escaped so they do not require
/// glyphs in the subsetted `ChorusRound` UI font (`scripts/fonts/ChorusRound.chars.txt`).
enum GeminiRefusalDetector {
    private static let maxCannedLength = 160

    private static let headerLines: Set<String> = [
        "gemini said",
        "gemini \u{8BF4}",          // Gemini 说
        "show thinking",
        "hide thinking",
        "\u{663E}\u{793A}\u{601D}\u{8DEF}",   // 显示思路
        "\u{9690}\u{85CF}\u{601D}\u{8DEF}",   // 隐藏思路
    ]

    private static let zhIdentity: [String] = [
        "\u{6211}\u{53EA}\u{662F}\u{4E00}\u{4E2A}\u{8BED}\u{8A00}\u{6A21}\u{578B}",             // 我只是一个语言模型
        "\u{6211}\u{53EA}\u{662F}\u{4E2A}\u{8BED}\u{8A00}\u{6A21}\u{578B}",                     // 我只是个语言模型
        "\u{6211}\u{76EE}\u{524D}\u{8FD8}\u{53EA}\u{662F}\u{4E2A}\u{8BED}\u{8A00}\u{6A21}\u{578B}", // 我目前还只是个语言模型
        "\u{6211}\u{76EE}\u{524D}\u{8FD8}\u{53EA}\u{662F}\u{4E00}\u{4E2A}\u{8BED}\u{8A00}\u{6A21}\u{578B}", // 我目前还只是一个语言模型
        "\u{6211}\u{53EA}\u{662F}\u{4E00}\u{4E2A}\u{6587}\u{672C}\u{8BED}\u{8A00}\u{6A21}\u{578B}", // 我只是一个文本语言模型
        "\u{4F5C}\u{4E3A}\u{4E00}\u{4E2A}\u{8BED}\u{8A00}\u{6A21}\u{578B}",                     // 作为一个语言模型
        "\u{4F5C}\u{4E3A}\u{8BED}\u{8A00}\u{6A21}\u{578B}",                                     // 作为语言模型
    ]

    private static let zhRefusalTails: [String] = [
        "\u{6CA1}\u{6CD5}\u{5E2E}\u{4E0A}\u{5FD9}",             // 没法帮上忙
        "\u{65E0}\u{6CD5}\u{5E2E}\u{4E0A}\u{5FD9}",             // 无法帮上忙
        "\u{5E2E}\u{4E0D}\u{4E0A}\u{5FD9}",                     // 帮不上忙
        "\u{7406}\u{89E3}\u{4E0D}\u{4E86}\u{8FD9}\u{4E2A}\u{95EE}\u{9898}", // 理解不了这个问题
        "\u{65E0}\u{6CD5}\u{56DE}\u{7B54}",                     // 无法回答
        "\u{4E0D}\u{80FD}\u{56DE}\u{7B54}",                     // 不能回答
        "\u{65E0}\u{6CD5}\u{534F}\u{52A9}",                     // 无法协助
        "\u{65E0}\u{6CD5}\u{63D0}\u{4F9B}\u{5E2E}\u{52A9}",     // 无法提供帮助
        "\u{8FD8}\u{5728}\u{5B66}\u{4E60}\u{5982}\u{4F55}\u{56DE}\u{7B54}", // 还在学习如何回答
    ]

    private static let zhStandalone = "\u{6211}\u{8FD8}\u{5728}\u{5B66}\u{4E60}\u{5982}\u{4F55}\u{56DE}\u{7B54}\u{8FD9}\u{4E2A}\u{95EE}\u{9898}" // 我还在学习如何回答这个问题

    private static let enIdentity: [String] = [
        "i'm just a language model",
        "i am just a language model",
        "i'm only a language model",
        "i'm a text-based ai",
        "i am a text-based ai",
        "as a language model",
    ]

    private static let enRefusalTails: [String] = [
        "can't help",
        "cannot help",
        "can't assist",
        "cannot assist",
        "unable to help",
        "can't answer",
        "cannot answer",
    ]

    private static let enStandalone = "i'm still learning how to answer this question"

    static func isCannedRefusal(_ raw: String) -> Bool {
        var lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        while let first = lines.first, headerLines.contains(first.lowercased()) {
            lines.removeFirst()
        }
        let cleaned = lines.joined(separator: "\n")
        guard !cleaned.isEmpty, cleaned.count <= maxCannedLength else { return false }

        let lower = cleaned.lowercased()
        if lower.contains(zhStandalone) || lower.contains(enStandalone) {
            return true
        }
        if zhIdentity.contains(where: { lower.contains($0) })
            && zhRefusalTails.contains(where: { lower.contains($0) }) {
            return true
        }
        if enIdentity.contains(where: { lower.contains($0) })
            && enRefusalTails.contains(where: { lower.contains($0) }) {
            return true
        }
        return false
    }
}
