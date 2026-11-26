import Foundation

protocol TranslationProvider {
    var name: String { get }
    var isConfigured: Bool { get }
    /// 逐段产出文本（流式）。
    func stream(_ r: TranslationRequest) -> AsyncThrowingStream<String, Error>
}

enum ProviderError: LocalizedError {
    case noKey(String)
    case http(provider: String, status: Int, message: String)
    case api(provider: String, message: String)
    case empty(String)

    var errorDescription: String? {
        switch self {
        case .noKey(let p): return "\(p)：未设置 API key"
        case .empty(let p): return "\(p)：返回为空"
        case .api(let p, let m): return "\(p)：\(m)"
        case .http(let p, let s, let m):
            let hint: String
            switch s {
            case 401, 403: hint = "API key 无效或无权限"
            case 404: hint = "模型不存在或不可用"
            case 429: hint = "请求太频繁或额度用尽"
            case 456: hint = "本月额度已用完"
            case 500...599: hint = "服务端暂时不可用"
            default: hint = "HTTP \(s)"
            }
            let detail = m.isEmpty ? "" : "（\(m.prefix(160))）"
            return "\(p)：\(hint)\(detail)"
        }
    }
}

// MARK: - HTTP / SSE helpers

private let session: URLSession = {
    let c = URLSessionConfiguration.default
    c.timeoutIntervalForRequest = 30
    c.timeoutIntervalForResource = 90
    return URLSession(configuration: c)
}()

private func jsonRequest(_ url: URL, headers: [String: String], body: [String: Any]) throws -> URLRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    return req
}

/// 从错误响应体里尽量提取一句人能看懂的 message。
private func errorMessage(from data: Data) -> String {
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
        if let m = obj["message"] as? String { return m }
    }
    return String(data: data.prefix(300), encoding: .utf8) ?? ""
}

enum SSEEvent { case text(String), done, ignore }

/// 读取 SSE 流，把每个 `data:` 行解析成 JSON 交给 handler。
/// 必须收到 handler 报告的完成事件才算成功，否则视为输出不完整。
private func sseStream(provider: String, request: URLRequest,
                       handler: @escaping @Sendable ([String: Any]) throws -> [SSEEvent]) -> AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { cont in
        let task = Task {
            do {
                let (bytes, resp) = try await session.bytes(for: request)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status != 200 {
                    var data = Data()
                    for try await b in bytes { data.append(b); if data.count > 8000 { break } }
                    throw ProviderError.http(provider: provider, status: status, message: errorMessage(from: data))
                }
                var produced = false, completed = false
                for try await line in bytes.lines {
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    guard let d = payload.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    for ev in try handler(obj) {
                        switch ev {
                        case .text(let t) where !t.isEmpty: produced = true; cont.yield(t)
                        case .done: completed = true
                        default: break
                        }
                    }
                }
                if !produced { throw ProviderError.empty(provider) }
                if !completed { throw ProviderError.api(provider: provider, message: "连接中断，输出可能不完整") }
                cont.finish()
            } catch {
                cont.finish(throwing: error)
            }
        }
        cont.onTermination = { _ in task.cancel() }
    }
}

// MARK: - DeepL

struct DeepLProvider: TranslationProvider {
    let name = "DeepL"
    var key: String? { Keychain.get(KeyName.deepL) }
    var isConfigured: Bool { key != nil }

    func stream(_ r: TranslationRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    guard let key else { throw ProviderError.noKey(name) }
                    // Free 版的 key 以 ":fx" 结尾
                    let host = key.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
                    let req = try jsonRequest(URL(string: "https://\(host)/v2/translate")!,
                                              headers: ["Authorization": "DeepL-Auth-Key \(key)"],
                                              body: ["text": [r.text], "target_lang": r.target.deepLCode])
                    let (data, resp) = try await session.data(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        throw ProviderError.http(provider: name, status: status, message: errorMessage(from: data))
                    }
                    let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    let text = ((obj?["translations"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
                    if text.isEmpty { throw ProviderError.empty(name) }
                    cont.yield(text)
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - OpenAI (Responses API, streaming)

struct OpenAIProvider: TranslationProvider {
    var name: String { "GPT · \(AppSettings.openAIModel)" }
    var isConfigured: Bool { Keychain.get(KeyName.openAI) != nil }

    func stream(_ r: TranslationRequest) -> AsyncThrowingStream<String, Error> {
        let name = self.name
        guard let key = Keychain.get(KeyName.openAI) else {
            return AsyncThrowingStream { $0.finish(throwing: ProviderError.noKey(name)) }
        }
        let body: [String: Any] = [
            "model": AppSettings.openAIModel,
            "instructions": r.mode == .dictionary ? Prompts.dictionary(r) : Prompts.translate(r),
            "input": r.text,
            "stream": true,
            "store": false,
            "reasoning": ["effort": AppSettings.openAIEffort],
            "max_output_tokens": 6000,
        ]
        do {
            let req = try jsonRequest(URL(string: "https://api.openai.com/v1/responses")!,
                                      headers: ["Authorization": "Bearer \(key)"], body: body)
            return sseStream(provider: name, request: req) { obj in
                switch obj["type"] as? String {
                case "response.output_text.delta":
                    return [.text((obj["delta"] as? String) ?? "")]
                case "response.completed":
                    return [.done]
                case "error":
                    throw ProviderError.api(provider: name, message: (obj["message"] as? String) ?? "未知错误")
                case "response.incomplete":
                    let reason = ((obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String
                    throw ProviderError.api(provider: name, message: "输出不完整（\(reason ?? "unknown")）")
                case "response.failed":
                    let msg = ((obj["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                    throw ProviderError.api(provider: name, message: msg ?? "请求失败")
                default:
                    return [.ignore]
                }
            }
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }
}

// MARK: - Gemini (streamGenerateContent, SSE)

struct GeminiProvider: TranslationProvider {
    var name: String { "Gemini · \(AppSettings.geminiModel)" }
    var isConfigured: Bool { Keychain.get(KeyName.gemini) != nil }

    func stream(_ r: TranslationRequest) -> AsyncThrowingStream<String, Error> {
        let name = self.name
        guard let key = Keychain.get(KeyName.gemini) else {
            return AsyncThrowingStream { $0.finish(throwing: ProviderError.noKey(name)) }
        }
        let model = AppSettings.geminiModel
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": r.mode == .dictionary ? Prompts.dictionary(r) : Prompts.translate(r)]]],
            "contents": [["role": "user", "parts": [["text": r.text]]]],
            "generationConfig": ["thinkingConfig": ["thinkingLevel": AppSettings.geminiThinking.uppercased()]],
        ]
        let enc = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        do {
            let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(enc):streamGenerateContent?alt=sse")!
            let req = try jsonRequest(url, headers: ["x-goog-api-key": key], body: body)
            return sseStream(provider: name, request: req) { obj in
                if let e = obj["error"] as? [String: Any] {
                    throw ProviderError.api(provider: name, message: (e["message"] as? String) ?? "未知错误")
                }
                guard let cand = (obj["candidates"] as? [[String: Any]])?.first else { return [.ignore] }
                let parts = ((cand["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
                let text = parts.filter { ($0["thought"] as? Bool) != true }
                                .compactMap { $0["text"] as? String }.joined()
                var events: [SSEEvent] = [.text(text)]
                if let reason = cand["finishReason"] as? String {
                    guard reason == "STOP" else {
                        throw ProviderError.api(provider: name, message: "输出不完整（\(reason)）")
                    }
                    events.append(.done)
                }
                return events
            }
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }
}

// MARK: - 引擎链

enum Engines {
    /// 长文本：DeepL → GPT → Gemini；短词：GPT → Gemini。未配置 key 的跳过。
    static func chain(for mode: Mode) -> [TranslationProvider] {
        let all: [TranslationProvider] = mode == .translate
            ? [DeepLProvider(), OpenAIProvider(), GeminiProvider()]
            : [OpenAIProvider(), GeminiProvider()]
        return all.filter(\.isConfigured)
    }
}
