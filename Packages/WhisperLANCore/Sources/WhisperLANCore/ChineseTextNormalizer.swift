import Foundation

/// Whisper's multilingual models often emit Traditional Chinese for Mandarin.
/// The product displays Simplified Chinese, and the translation request must
/// use the same normalized text as the caption/spans, so normalize once at the
/// decoder boundary. The transform preserves UTF-8 byte lengths for CJK
/// characters used here, keeping segment byte ranges stable.
public enum ChineseTextNormalizer {
    public static func simplified(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }) else {
            return text
        }
        return text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }
    public static func normalized(_ text: String, language: String) -> String {
        language == RecognitionLanguage.chinese ? simplified(text) : text
    }
}
