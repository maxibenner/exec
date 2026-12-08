import Foundation

/// The label for collapsed plain-text pastes in the composer and transcript.
public enum PasteBadgeLabel {
    public static func title(for text: String) -> String {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            count += 1
        }
        return "\(count) pasted \(count == 1 ? "word" : "words")"
    }
}
