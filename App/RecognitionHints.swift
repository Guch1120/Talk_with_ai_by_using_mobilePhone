import Foundation

/// Picks the words of a conversation that speech recognition gets wrong most: names, loanwords, kanji compounds and
/// English. `SFSpeechRecognitionRequest.contextualStrings` takes up to 100 short phrases.
enum RecognitionHints {
    private static let pattern = "[\\p{Han}々]{2,8}|[\\p{Katakana}ー]{3,16}|[A-Za-z][A-Za-z0-9+#.\\-]{1,20}"

    /// - Parameters:
    ///   - texts: oldest first; words of later texts win when there are too many.
    static func words(texts: [String], limit: Int = 90) -> [String] {
        var words: [String] = []
        for word in texts.reversed().flatMap(matches(in:)) where words.count < limit && !words.contains(word) {
            words.append(word)
        }
        return words
    }

    private static func matches(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
}
