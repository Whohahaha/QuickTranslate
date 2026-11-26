import AppKit
import SwiftUI

/// `QuickTranslate --snapshot <输出目录>`：把几种弹窗状态渲染成 PNG，用于检查布局（不联网）。
enum Snapshot {
    @MainActor
    static func run(_ dir: String) -> Never {
        _ = NSApplication.shared
        Keychain.disabled = true
        let cases: [(String, PopupModel)] = [
            ("dictionary", PopupModel(preview: "Handschuh", result: """
            HEAD: Handschuh
            GENDER: der
            IPA: /ˈhantʃuː/
            POS: 名词
            FORMS: 复数 die Handschuhe
            SENSE: 手套
            EX: Im Winter trage ich immer warme Handschuhe.
            EXZH: 冬天我总是戴暖和的手套。
            NOTE: 字面意思是“手鞋”（Hand + Schuh），日常多用复数。
            """, engine: "GPT · gpt-6-luna")),
            ("dictionary-zh", PopupModel(preview: "一石二鸟", result: """
            HEAD: zwei Fliegen mit einer Klappe schlagen
            POS: 习语
            SENSE: 一举两得，做一件事同时达成两个目的
            ALT: zwei Ziele auf einmal erreichen | 直白说法，书面语
            EX: Mit dieser Reise schlagen wir zwei Fliegen mit einer Klappe.
            EXZH: 这次旅行让我们一举两得。
            """, engine: "GPT · gpt-6-luna")),
            ("translate-zh", PopupModel(preview: "今天天气很好，我们去公园散步吧。顺便买点咖啡。",
                                        result: "The weather is lovely today, so let's take a walk in the park and grab some coffee on the way.",
                                        engine: "DeepL")),
            ("error", PopupModel(preview: "Die Bahn hat heute wegen eines Streiks fast alle Verbindungen gestrichen.", result: "",
                                 engine: "Gemini · gemini-4-hydrogen",
                                 error: "DeepL：没有网络连接\nGPT · gpt-6-luna：没有网络连接")),
        ]
        for (name, m) in cases {
            let view = PopupContent(model: m, onClose: {}, backgroundOpacity: AppSettings.popupOpacity)
                .padding(20).background(Color(white: 0.75))
            let host = NSHostingView(rootView: view)
            host.frame.size = host.fittingSize
            let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
            do {
                guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
                try png.write(to: url)
                print(url.path)
            } catch {
                print("写入失败 \(url.path)：\(error.localizedDescription)"); exit(1)
            }
        }
        exit(0)
    }
}
