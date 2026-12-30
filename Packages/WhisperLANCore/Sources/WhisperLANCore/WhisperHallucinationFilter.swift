import Foundation

/// Whisper frequently hallucinates subtitle credits and non-speech annotations
/// on silence or noise ("字幕制作:贝尔", "（字幕:三马兄）", "（嘆氣）", repeated
/// syllables). Drop only whole-caption matches so ordinary sentences that
/// merely mention 字幕 are preserved.
public enum WhisperHallucinationFilter {
    private static let annotationKeywords = [
        "字幕", "字幕制作", "字幕組", "字幕组", "翻译", "翻譯", "校对", "校對", "时间轴", "時間軸", "压制", "壓制",
        "叹气", "嘆氣", "叹息", "嘆息", "笑声", "笑聲", "掌声", "掌聲", "音乐", "音樂", "静音", "靜音", "沉默",
        "咳嗽", "呼吸", "喘气", "喘氣", "吸气", "吸氣", "呼气", "呼氣", "喷嚏", "噴嚏", "清嗓子", "打字", "键盘", "鍵盤",
        "脚步", "腳步", "关门", "關門", "开门", "開門", "电话", "電話", "铃声", "鈴聲", "噪音", "噪声", "噪聲",
        "背景音乐", "背景音樂", "欢呼", "歡呼", "哭声", "哭聲", "狗叫", "猫叫", "貓叫", "鸟叫", "鳥叫", "风声", "風聲", "雨声", "雨聲",
        "sigh", "sighs", "laughter", "laughs", "music", "applause", "silence", "noise", "typing", "keyboard",
        "cough", "breathing", "sneeze", "clears throat", "background music", "door", "phone ringing", "ringing"
    ]
    private static let creditPrefixes = [
        "字幕制作:", "字幕制作：", "字幕:", "字幕：", "字幕組:", "字幕组:", "字幕組：", "字幕组：",
        "翻译:", "翻译：", "翻譯:", "翻譯：", "校对:", "校对：", "校對:", "校對：", "时间轴:", "时间轴：", "時間軸:", "時間軸：",
        "压制:", "压制：", "壓制:", "壓制：", "subtitle:", "subtitles:", "subtitle by", "subtitles by",
        "captions by", "captioned by", "transcribed by", "transcription by"
    ]
    private static let knownPhrases = [
        "请不吝点赞", "請不吝點贊", "订阅频道", "訂閱頻道", "点赞订阅", "點贊訂閱", "转发打赏", "轉發打賞",
        "明镜与点点", "感谢观看", "感謝觀看", "thanks for watching", "please subscribe", "like and subscribe", "amara.org"
    ]
    private static let repeatedLatin = try? NSRegularExpression(pattern: "^([A-Za-z]{1,5})(?:\\s+\\1){2,}$", options: [.caseInsensitive])

    public static func clean(_ text: String, language: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        let wrapped = (trimmed.hasPrefix("（") && trimmed.hasSuffix("）"))
            || (trimmed.hasPrefix("(") && trimmed.hasSuffix(")"))
            || (trimmed.hasPrefix("【") && trimmed.hasSuffix("】"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
        if wrapped {
            let inner = String(trimmed.dropFirst().dropLast()).lowercased()
            if annotationKeywords.contains(where: { inner.contains($0) }) { return nil }
        }
        if creditPrefixes.contains(where: { lower.hasPrefix($0) }) { return nil }
        if knownPhrases.contains(where: { lower.contains($0) }) { return nil }
        if let repeatedLatin, repeatedLatin.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil {
            return nil
        }
        return trimmed
    }

    public static func isHallucination(_ text: String, language: String) -> Bool {
        clean(text, language: language) == nil
    }
}
