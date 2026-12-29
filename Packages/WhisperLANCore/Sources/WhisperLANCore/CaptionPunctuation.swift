import Foundation

/// Display/translation sentences, independent of the bounded PCM inference chunks.
public enum CaptionPunctuation {
    public struct Piece: Sendable, Equatable {
        public let text: String
        public let terminated: Bool
    }
    public static func split(_ text: String, maximumParts: Int = 128) -> [Piece] {
        let chars = Array(text)
        var pieces: [Piece] = [], start = 0, index = 0
        let marks: Set<Character> = [".", "!", "?", "。", "！", "？"]
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}"]
        func isBoundary(at index: Int) -> Bool {
            let c = chars[index]
            guard marks.contains(c) else { return false }
            if c == ".", index > 0, index + 1 < chars.count,
               chars[index - 1].isNumber, chars[index + 1].isNumber { return false }
            if c == "." {
                if index + 1 < chars.count, chars[index + 1].isLetter { return false }
                let word = String(chars[..<index].reversed().prefix(while: { $0.isLetter }).reversed()).lowercased()
                if ["mr", "mrs", "ms", "dr", "prof", "st", "vs"].contains(word) { return false }
                if word.count == 1, index >= 3, chars[index - 2] == ".", chars[index - 3].isLetter { return false }
            }
            return true
        }
        while index < chars.count {
            let boundary = isBoundary(at: index)
            if boundary && pieces.count < max(1, maximumParts) - 1 {
                var end = index + 1
                while end < chars.count && (marks.contains(chars[end]) || closers.contains(chars[end])) { end += 1 }
                let value = String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { pieces.append(Piece(text: value, terminated: true)) }
                start = end; index = end
            } else { index += 1 }
        }
        let tail = String(chars[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            let last = chars.indices.reversed().first { !chars[$0].isWhitespace && !closers.contains(chars[$0]) }
            pieces.append(Piece(text: tail, terminated: last.map { isBoundary(at: $0) } ?? false))
        }
        return pieces
    }
    public static func join(_ first: String, _ second: String) -> String {
        if first.isEmpty { return second }; if second.isEmpty { return first }
        let bothNonASCII = first.last!.unicodeScalars.allSatisfy { !$0.isASCII } && second.first!.unicodeScalars.allSatisfy { !$0.isASCII }
        return first + (bothNonASCII ? "" : " ") + second
    }
}
