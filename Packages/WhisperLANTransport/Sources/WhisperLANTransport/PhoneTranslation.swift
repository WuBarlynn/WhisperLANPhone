import Foundation

/// Translation uses the authenticated channel independently of ASR. One request is
/// outstanding at a time; a reply echoes the exact original text and language pair.
public struct PhoneTranslation: Sendable, Equatable {
    public let original: String
    public let translated: String
    public let source: String
    public let target: String
    public init(original: String, translated: String, source: String, target: String) {
        self.original = original; self.translated = translated; self.source = source; self.target = target
    }
    static func validate(text: String, source: String, target: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 4096,
              [source, target].allSatisfy({ code in
                  !code.isEmpty && code.utf8.count <= 35 && code.utf8.allSatisfy {
                      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
                  }
              }) else { throw TransportError.invalidMessage }
    }
}
