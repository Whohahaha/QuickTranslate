import Foundation

/// `QuickTranslate.app/Contents/MacOS/QuickTranslate --selftest [engine…]`
/// 用钥匙串里已保存的 key，对每个引擎跑几条样例并打印结果和耗时（不打印 key）。
enum SelfTest {
    static func run(_ args: [String]) -> Never {
        let wanted = Set(args)
        let samples: [(String, TargetLang?)] = [
            ("serendipity", nil),
            ("Handschuh", nil),
            ("一石二鸟", .de),
            ("Die Bahn hat heute wegen eines Streiks fast alle Verbindungen gestrichen.", nil),
            ("今天天气很好，我们去公园散步吧。", .en),
        ]
        let engines: [(String, TranslationProvider)] = [
            ("deepl", DeepLProvider()), ("openai", OpenAIProvider()), ("gemini", GeminiProvider()),
        ].filter { wanted.isEmpty || wanted.contains($0.0) }

        let unknown = wanted.subtracting(["deepl", "openai", "gemini"])
        if !unknown.isEmpty { print("未知引擎：\(unknown.sorted())（可选 deepl / openai / gemini）"); exit(2) }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ran = 0
        nonisolated(unsafe) var failed = false
        Task {
            for (id, p) in engines {
                print("===== \(p.name) =====")
                guard p.isConfigured else { print("（未配置 key，跳过）\n"); continue }
                for (text, target) in samples {
                    var r = Router.plan(text, target: target)
                    if id == "deepl" {   // DeepL 只能做普通翻译
                        r = TranslationRequest(text: r.text, sourceIsChinese: r.sourceIsChinese, target: r.target, mode: .translate)
                    }
                    ran += 1
                    let t0 = Date()
                    var first: TimeInterval?
                    var out = ""
                    do {
                        for try await c in p.stream(r) {
                            if first == nil { first = Date().timeIntervalSince(t0) }
                            out += c
                        }
                        let total = Date().timeIntervalSince(t0)
                        print("▶ \(text)  [\(r.mode == .dictionary ? "词典" : "翻译") → \(r.target.rawValue)]  首字 \(ms(first)) / 总 \(ms(total))")
                        print(out.trimmingCharacters(in: .whitespacesAndNewlines))
                    } catch {
                        failed = true
                        print("▶ \(text)  ✗ \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
                    }
                    print("")
                }
            }
            sem.signal()
        }
        sem.wait()
        if ran == 0 { print("没有跑任何样例（key 都没配置？）") }
        exit(failed || ran == 0 ? 1 : 0)
    }

    private static func ms(_ t: TimeInterval?) -> String {
        guard let t else { return "-" }
        return "\(Int(t * 1000)) ms"
    }
}
