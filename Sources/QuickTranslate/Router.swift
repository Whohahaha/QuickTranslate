import Foundation
import NaturalLanguage

enum Mode { case translate, dictionary }

struct TranslationRequest {
    let text: String
    let sourceIsChinese: Bool
    let target: TargetLang
    let mode: Mode
}

enum Router {
    /// 语言判断 + 模式判断。`target` 为 nil 时按规则自动选目标语言。
    static func plan(_ text: String, target: TargetLang? = nil) -> TranslationRequest {
        let zh = isChinese(text)
        let t = target ?? (zh ? AppSettings.zhTarget : .zhHans)
        return TranslationRequest(text: text, sourceIsChinese: zh, target: t,
                                  mode: isShort(text, chinese: zh) ? .dictionary : .translate)
    }

    static func isChinese(_ text: String) -> Bool {
        var han = 0, kana = 0, letters = 0
        for s in text.unicodeScalars {
            switch s.value {
            case 0x3040...0x30FF: kana += 1; letters += 1
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: han += 1; letters += 1
            default: if CharacterSet.letters.contains(s) { letters += 1 }
            }
        }
        if kana > 0 { return false }                       // 有假名 → 日文
        if letters > 0, Double(han) / Double(letters) >= 0.5 { return true }
        let r = NLLanguageRecognizer()
        r.processString(text)
        return r.dominantLanguage == .simplifiedChinese || r.dominantLanguage == .traditionalChinese
    }

    /// 短词 / 短语启发式：中文 ≤ 6 个汉字；其他语言 ≤ 3 个词。含句末标点或换行一律按句子处理。
    static func isShort(_ text: String, chinese: Bool) -> Bool {
        if text.contains("\n") { return false }
        if text.rangeOfCharacter(from: CharacterSet(charactersIn: "。！？.!?；;")) != nil,
           text.count > 1 { return false }
        if chinese {
            let han = text.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }.count
            return han <= 6 && text.count <= 10
        }
        let words = text.split(whereSeparator: { $0.isWhitespace })
        return words.count <= 3 && text.count <= 40
    }
}

enum Prompts {
    static func translate(_ r: TranslationRequest) -> String {
        """
        You are a professional translator. Translate the user's text into \(r.target.promptName). \
        Output ONLY the translation: no explanations, no quotes, no notes. \
        Preserve paragraphs, line breaks, lists, numbers, names and code. \
        Make it read naturally, the way a skilled native writer would phrase it.
        """
    }

    private static let format = """
    Output ONLY tagged lines, one item per line, in this order. No Markdown, no blank lines, no other text. \
    Omit any line that does not apply.
    HEAD: <the word in dictionary form; for German nouns WITHOUT the article>
    GENDER: <der | die | das — German nouns only>
    IPA: </IPA/ — English or German only>
    POS: <part of speech in Chinese, e.g. 名词 / 及物动词 / 形容词 / 短语 / 习语>
    FORMS: <key forms in Chinese labels, e.g. "复数 die Handschuhe" or "过去式 ging · 完成式 ist gegangen"; omit if regular and unremarkable>
    SENSE: <one meaning in Simplified Chinese>
    ALT: <another equivalent word or phrase> | <how it differs, in Chinese>
    EX: <a natural example sentence>
    EXZH: <Chinese translation of the preceding EX>
    NOTE: <one short usage tip in Chinese, only if genuinely useful>
    """

    static func dictionary(_ r: TranslationRequest) -> String {
        if r.sourceIsChinese {
            return """
            You are a bilingual dictionary for a Chinese native speaker. The user gives a Chinese word or short phrase. \
            HEAD is the single best \(r.target.promptName) equivalent (GENDER/IPA/POS/FORMS describe HEAD). \
            SENSE lines explain in Chinese what HEAD means and its nuance (1–2 lines). \
            Give 0–2 ALT lines with other \(r.target.promptName) equivalents (German nouns with article). \
            EX sentences are in \(r.target.promptName). Give 1–2 EX/EXZH pairs.

            \(format)
            """
        }
        return """
        You are a dictionary for a Chinese native speaker. The user gives a word or short phrase in any language. \
        Give 1–3 SENSE lines, most common first. No ALT lines unless the word is commonly confused with another. \
        EX sentences are in the original language. Give 1–2 EX/EXZH pairs. \
        If the input is a fixed phrase or idiom, treat it as a whole.

        \(format)
        """
    }
}
