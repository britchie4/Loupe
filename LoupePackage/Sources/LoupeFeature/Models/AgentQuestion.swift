import Foundation

/// Works out whether an agent's message asks the person something. A question brings a
/// notification, the menu bar's coral dot and a "Question for you" label, so a question mark
/// that's only part of a link, some code or a quoted label shouldn't count. When it could go
/// either way, it counts: a missed question leaves the note stuck, with nobody aware of it.
public enum AgentQuestion {

    public static func isAsked(in message: String) -> Bool {
        let text = Array(masked(message))
        return text.indices.contains { index in
            switch text[index] {
            case "？", "؟":
                return true
            case "?":
                return endsQuestion(text, at: index)
            case quotedQuestion:
                // `Renamed it to "Save?"` reports something; `Should it say "Save?"` asks
                return endsSentence(text, after: index) && startsLikeQuestion(text, before: index)
            default:
                return false
            }
        }
    }

    /// Stands in for quoted text or code that ends with a question mark
    private static let quotedQuestion: Character = "\u{E000}"
    /// Stands in for any other quoted text, code or link
    private static let quoted: Character = "X"

    // MARK: Leaving out links, code and quotes

    /// The message with links, code and quoted text swapped for one character each
    private static func masked(_ message: String) -> String {
        var text = message
        // A link stops before punctuation, which belongs to the sentence around it
        replace(#"(?:[a-z][a-z0-9+.-]*://|www\.)\S*[^\s?!.,;:)\]"'”’`]"#, in: &text)
        for pattern in [#"```[\s\S]*?```"#, #"`[^`\n]*`"#, #""[^"\n]*""#, #"“[^”\n]*”"#, #"‘[^’\n]*’"#, #"(?<!\w)'[^'\n]*'(?!\w)"#] {
            replace(pattern, in: &text)
        }
        return text
    }

    private static func replace(_ pattern: String, in text: inout String) {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let inside = text[range].trimmingCharacters(in: CharacterSet(charactersIn: "\"“”‘’'` \n"))
            text.replaceSubrange(range, with: String(inside.hasSuffix("?") ? quotedQuestion : quoted))
        }
    }

    // MARK: Reading the sentence around a question mark

    private static func endsQuestion(_ text: [Character], at index: Int) -> Bool {
        if endsSentence(text, after: index) { return true }
        // "Is it blue? or green" still asks; "is now a String? so it can be empty" doesn't
        guard let next = text[(index + 1)...].first, next.isWhitespace else { return false }
        return startsLikeQuestion(text, before: index)
    }

    /// Whether nothing follows but closing punctuation, or a new sentence does
    private static func endsSentence(_ text: [Character], after index: Int) -> Bool {
        let rest = text[(index + 1)...].drop { "?!.)]*_\"”’'".contains($0) }
        guard let next = rest.first else { return true }
        // `value?.count` carries straight on, so it's code
        guard next.isWhitespace else { return false }
        guard let start = rest.first(where: { !$0.isWhitespace }) else { return true }
        return next.isNewline || !start.isLowercase
    }

    /// Whether the sentence, or a clause in it, opens the way a question does
    private static func startsLikeQuestion(_ text: [Character], before index: Int) -> Bool {
        let sentence = text[..<index].split(omittingEmptySubsequences: true) { ".!?\n".contains($0) }.last ?? []
        return sentence.split { ",:;—–(".contains($0) }.contains { clause in
            let words = String(clause).lowercased().split { $0.isWhitespace || "-*•>#".contains($0) }
            return words.first.map { questionWords.contains(String($0)) } ?? false
        }
    }

    /// "When" is left out: it usually opens a statement ("When it closes, it asks…")
    private static let questionWords: Set<String> = [
        "who", "whose", "what", "which", "where", "why", "how", "is", "are", "was", "were", "do", "does", "did",
        "can", "could", "should", "would", "will", "shall", "may", "have", "has", "want", "ok", "okay", "any",
    ]
}
