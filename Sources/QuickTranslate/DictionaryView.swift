import AVFoundation
import NaturalLanguage
import SwiftUI

/// 词典模式的结构化结果。模型按「TAG: 内容」逐行输出，边流式边解析。
struct DictionaryEntry {
    struct Example { var text: String; var translation: String = "" }
    struct Alternative { var word: String; var note: String }

    var head = ""
    var gender = ""          // der / die / das
    var ipa = ""
    var pos = ""
    var forms = ""
    var senses: [String] = []
    var alternatives: [Alternative] = []
    var examples: [Example] = []
    var note = ""
    /// 无法识别的行（模型没按格式输出时兜底显示）
    var extra: [String] = []

    var isStructured: Bool { !head.isEmpty || !senses.isEmpty }

    static func parse(_ raw: String) -> DictionaryEntry {
        var e = DictionaryEntry()
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { e.extra.append(line); continue }
            let tag = line[..<colon].trimmingCharacters(in: .whitespaces).uppercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch tag {
            case "HEAD": e.head = value
            case "GENDER": e.gender = normalizeGender(value)
            case "IPA": e.ipa = value
            case "POS": e.pos = value
            case "FORMS": e.forms = value
            case "SENSE": e.senses.append(value)
            case "ALT":
                let parts = value.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                e.alternatives.append(Alternative(word: parts.first ?? value, note: parts.count > 1 ? parts[1] : ""))
            case "EX": e.examples.append(Example(text: value))
            case "EXZH":
                if e.examples.isEmpty { e.examples.append(Example(text: "")) }
                e.examples[e.examples.count - 1].translation = value
            case "NOTE": e.note = value
            default: e.extra.append(line)
            }
        }
        return e
    }

    private static func normalizeGender(_ v: String) -> String {
        switch v.lowercased() {
        case "der", "m", "masc", "maskulin", "阳性": return "der"
        case "die", "f", "fem", "feminin", "阴性": return "die"
        case "das", "n", "neut", "neutrum", "中性": return "das"
        default: return v.lowercased().hasPrefix("der") ? "der" : v.lowercased().hasPrefix("die") ? "die" : v.lowercased().hasPrefix("das") ? "das" : ""
        }
    }

    /// 复制用的纯文本
    var plainText: String {
        var lines: [String] = []
        lines.append([gender, head].filter { !$0.isEmpty }.joined(separator: " ")
                     + (ipa.isEmpty ? "" : " \(ipa)") + (pos.isEmpty ? "" : " \(pos)"))
        if !forms.isEmpty { lines.append(forms) }
        for (i, s) in senses.enumerated() { lines.append("\(i + 1). \(s)") }
        for a in alternatives { lines.append("· \(a.word)" + (a.note.isEmpty ? "" : "：\(a.note)")) }
        for ex in examples {
            lines.append("例：\(ex.text)")
            if !ex.translation.isEmpty { lines.append("　　\(ex.translation)") }
        }
        if !note.isEmpty { lines.append("用法：\(note)") }
        lines += extra
        return lines.joined(separator: "\n")
    }

    /// 朗读用：德语名词带冠词
    var spokenHead: String { [gender, head].filter { !$0.isEmpty }.joined(separator: " ") }
}

/// 系统自带的离线语音朗读
@MainActor
enum Speaker {
    private static let synth = AVSpeechSynthesizer()

    static func speak(_ text: String, language: String?) {
        guard !text.isEmpty else { return }
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        if let language, let v = AVSpeechSynthesisVoice(language: language) { u.voice = v }
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.9
        synth.speak(u)
    }

    /// 词条语言：中文原文时是目标语言，否则检测原文
    static func language(for r: TranslationRequest) -> String? {
        if r.sourceIsChinese { return r.target == .de ? "de-DE" : "en-US" }
        let rec = NLLanguageRecognizer()
        rec.languageHints = [.english: 0.4, .german: 0.4, .french: 0.05, .spanish: 0.05]
        rec.processString(r.text)
        switch rec.dominantLanguage {
        case .german?: return "de-DE"
        case .english?: return "en-US"
        case let l?: return l.rawValue
        default: return nil
        }
    }
}

// MARK: - 词典卡片

struct DictionaryCard: View {
    let entry: DictionaryEntry
    let onSpeak: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headRow
            if !entry.pos.isEmpty || !entry.forms.isEmpty { tagRow }
            if !entry.senses.isEmpty { senses }
            if !entry.alternatives.isEmpty { alternatives }
            if !entry.examples.isEmpty { examples }
            if !entry.note.isEmpty { noteBox }
            if !entry.extra.isEmpty {
                Text(entry.extra.joined(separator: "\n")).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var headRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !entry.gender.isEmpty {
                Text(entry.gender)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Self.genderColor(entry.gender)))
                    .alignmentGuide(.firstTextBaseline) { $0[.firstTextBaseline] }
            }
            Text(entry.head)
                .font(.system(size: entry.head.count > 18 ? 19 : 24, weight: .semibold))
                .textSelection(.enabled)
            if !entry.ipa.isEmpty {
                Text(entry.ipa)
                    .font(.system(size: 14, design: .serif))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if !entry.head.isEmpty {
                Button(action: onSpeak) {
                    Image(systemName: "speaker.wave.2.fill").font(.system(size: 14))
                }
                .buttonStyle(.borderless)
                .help("朗读（⌘S）")
            }
        }
    }

    private var tagRow: some View {
        HStack(spacing: 6) {
            if !entry.pos.isEmpty { chip(entry.pos, tint: .accentColor) }
            if !entry.forms.isEmpty { chip(entry.forms, tint: .secondary) }
        }
    }

    private func chip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(tint == .secondary ? Color.secondary : tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill((tint == .secondary ? Color.primary : tint).opacity(0.09)))
            .textSelection(.enabled)
    }

    private var senses: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(entry.senses.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.accentColor.opacity(0.13)))
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    Text(entry.senses[i]).font(.system(size: 15))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var alternatives: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionLabel("近义 / 其他说法")
            ForEach(entry.alternatives.indices, id: \.self) { i in
                let a = entry.alternatives[i]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(a.word).font(.callout.weight(.semibold))
                    if !a.note.isEmpty { Text(a.note).font(.callout).foregroundStyle(.secondary) }
                }
                .textSelection(.enabled)
            }
        }
    }

    private var examples: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("例句")
            ForEach(entry.examples.indices, id: \.self) { i in
                let ex = entry.examples[i]
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.5)).frame(width: 3)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ex.text).font(.system(size: 14)).italic()
                        if !ex.translation.isEmpty {
                            Text(ex.translation).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                }
            }
        }
    }

    private var noteBox: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lightbulb.fill").foregroundStyle(.yellow).font(.callout)
            Text(entry.note).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.10)))
    }

    private func sectionLabel(_ s: String) -> some View {
        Text(s).font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
    }

    static func genderColor(_ g: String) -> Color {
        switch g {
        case "der": return Color(red: 0.20, green: 0.45, blue: 0.90)
        case "die": return Color(red: 0.90, green: 0.30, blue: 0.35)
        case "das": return Color(red: 0.20, green: 0.65, blue: 0.40)
        default: return .gray
        }
    }
}
