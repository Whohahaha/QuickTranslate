import Foundation
import NaturalLanguage

/// 给短词找一个 Wikipedia 条目：简体中文优先，其次英语，最后原文语言；都找不到就打开搜索页。
///
/// 中文维基是同一个站点的简繁两种显示（zh-cn / zh-tw），用 `converttitles` 查询时繁体标题会自动
/// 对上简体条目，所以「简中没有就繁中」在这里就是同一次查询；打开时固定用 /zh-cn/ 显示简体。
/// 外文词通过原文维基条目的跨语言链接（langlinks）找到中文 / 英文条目。
enum WikiLookup {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.timeoutIntervalForResource = 10
        // Wikimedia 要求 API 客户端带可识别的 User-Agent
        c.httpAdditionalHeaders = ["User-Agent": "QuickTranslate/1.0 (https://github.com/Whohahaha/QuickTranslate)"]
        return URLSession(configuration: c)
    }()

    /// `head`：外文词时是词典卡片里的原形（如 Häuser → Haus），先查它，再查原词。
    /// `equivalent`：中文词时是词典卡片给出的外文对应词及其语言，中文维基没有这个标题时用它找。
    static func resolve(term: String, head: String? = nil, equivalent: (text: String, wiki: String)? = nil,
                        chinese: Bool) async -> URL {
        let titles = candidates(chinese ? [term] : [head ?? "", term])
        guard let first = titles.first else { return searchURL(term, chinese: chinese) }

        if chinese {
            if let page = try? await query(wiki: "zh", titles: titles, langlinks: false) {
                return articleURL(wiki: "zh", page: page)
            }
            if let eq = equivalent, case let alt = candidates([eq.text]), !alt.isEmpty,
               let page = try? await query(wiki: eq.wiki, titles: alt, langlinks: true) {
                if let zh = page.langlinks["zh"] { return articleURL(wiki: "zh", title: zh) }
                return articleURL(wiki: eq.wiki, page: page)
            }
            return searchURL(first, chinese: true)
        }

        for wiki in sourceWikis(for: first) {
            guard let page = try? await query(wiki: wiki, titles: titles, langlinks: true) else { continue }
            if let zh = page.langlinks["zh"] { return articleURL(wiki: "zh", title: zh) }
            if wiki == "en" { return articleURL(wiki: "en", page: page) }
            if let en = page.langlinks["en"] { return articleURL(wiki: "en", title: en) }
            return articleURL(wiki: wiki, page: page)
        }
        return searchURL(first, chinese: false)
    }

    /// 先用原样（只去空白）的标题，再用去掉首尾标点的版本，如 "(G)I-dle" 原样就对。
    static func candidates(_ raw: [String]) -> [String] {
        var out: [String] = []
        for r in raw {
            let t = r.trimmingCharacters(in: .whitespacesAndNewlines)
            out += [t, t.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespaces)]
        }
        return unique(out)
    }

    // MARK: - 内部

    struct Page { let title: String; var fragment: String? = nil; let langlinks: [String: String] }

    /// 按原文语言猜几个维基依次查（短词的语言识别不可靠，所以英语、德语总会试一下）。
    static func sourceWikis(for text: String) -> [String] {
        let r = NLLanguageRecognizer()
        r.processString(text)
        var out: [String] = []
        // NLLanguage 的代码大多就是维基的子域名（tr、fr、ja…）；中文另行处理，不存在的子域名查询会失败并被跳过
        if let lang = r.dominantLanguage?.rawValue, lang.count <= 3, !lang.hasPrefix("zh"),
           lang.allSatisfy({ $0.isASCII && $0.isLetter }) { out.append(lang) }
        for w in ["en", "de"] where !out.contains(w) { out.append(w) }
        return out
    }

    /// 返回第一个存在的条目（按 `titles` 的顺序）。
    private static func query(wiki: String, titles: [String], langlinks: Bool) async throws -> Page? {
        var c = URLComponents(string: "https://\(wiki).wikipedia.org/w/api.php")!
        var items = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "formatversion", value: "2"),
            URLQueryItem(name: "redirects", value: "1"),
            URLQueryItem(name: "titles", value: titles.joined(separator: "|")),
        ]
        if wiki == "zh" { items.append(URLQueryItem(name: "converttitles", value: "1")) }
        if langlinks {
            items += [URLQueryItem(name: "prop", value: "langlinks"), URLQueryItem(name: "lllimit", value: "max")]
        }
        guard let url = encoded(c, items) else { return nil }
        let (data, resp) = try await session.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parse(data, titles: titles)
    }

    static func parse(_ data: Data, titles: [String]) -> Page? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let q = root["query"] as? [String: Any],
              let pages = q["pages"] as? [[String: Any]] else { return nil }
        // 输入标题 → 最终标题（大小写规范化、简繁转换、重定向）
        var map: [String: String] = [:]
        for key in ["normalized", "converted", "redirects"] {
            for m in q[key] as? [[String: Any]] ?? [] {
                if let f = m["from"] as? String, let t = m["to"] as? String { map[f] = t }
            }
        }
        func final(_ t: String) -> String {
            var t = t, seen = Set<String>()
            while let n = map[t], seen.insert(t).inserted { t = n }
            return t
        }
        // 重定向到条目中的某一节（tofragment），同一语言打开时带上锚点
        var fragments: [String: String] = [:]
        for m in q["redirects"] as? [[String: Any]] ?? [] {
            if let t = m["to"] as? String, let f = m["tofragment"] as? String, !f.isEmpty { fragments[t] = f }
        }
        var existing: [String: Page] = [:]
        for p in pages where p["missing"] == nil && p["invalid"] == nil && (p["ns"] as? Int) == 0 {
            guard let title = p["title"] as? String else { continue }
            var links: [String: String] = [:]
            for l in p["langlinks"] as? [[String: Any]] ?? [] {
                if let lang = l["lang"] as? String, let t = l["title"] as? String { links[lang] = t }
            }
            existing[title] = Page(title: title, langlinks: links)
        }
        for t in titles {
            let f = final(t)
            if var p = existing[f] {
                // 只有这个输入本身经过了带锚点的重定向才带锚点
                if map[t] != nil, let frag = fragments[f] { p.fragment = frag }
                return p
            }
        }
        return nil
    }

    static func articleURL(wiki: String, page: Page) -> URL {
        let u = articleURL(wiki: wiki, title: page.title)
        guard let f = page.fragment,
              let enc = f.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
        else { return u }
        return URL(string: u.absoluteString + "#" + enc) ?? u
    }

    static func articleURL(wiki: String, title: String) -> URL {
        let path = title.replacingOccurrences(of: " ", with: "_")
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%;+")
        let enc = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        let prefix = wiki == "zh" ? "zh-cn" : "wiki"
        return URL(string: "https://\(wiki).wikipedia.org/\(prefix)/\(enc)")!
    }

    static func searchURL(_ term: String, chinese: Bool) -> URL {
        var c = URLComponents(string: chinese ? "https://zh.wikipedia.org/w/index.php" : "https://en.wikipedia.org/w/index.php")!
        let items = [URLQueryItem(name: "search", value: term)] + (chinese ? [URLQueryItem(name: "variant", value: "zh-cn")] : [])
        return encoded(c, items) ?? c.url!
    }

    /// URLComponents 不转义查询里的 "+"，而 MediaWiki 会把它当空格（"C++" 会变成 "C  "）。
    private static func encoded(_ base: URLComponents, _ items: [URLQueryItem]) -> URL? {
        var c = base
        c.queryItems = items
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url
    }

    private static func unique(_ a: [String]) -> [String] {
        var seen = Set<String>()
        return a.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
