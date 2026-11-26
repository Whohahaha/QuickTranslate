import Foundation
import Security

/// 所有 API key 合在登录钥匙串的「一条」通用密码里（service = local.quicktranslate.apikeys，
/// account = keys，内容是 JSON），每次启动只读一次并缓存在内存。
/// 没有 Team ID 时，钥匙串按具体二进制授权：重新编译后第一次读取会弹 1 次密码框（点「始终允许」）。
enum Keychain {
    static let service = "local.quicktranslate.apikeys"
    private static let combinedAccount = "keys"
    private static let lock = NSLock()
    private static var cache: [String: String]?
    /// --snapshot 时设为 true：完全不碰钥匙串（避免触发密码框）
    nonisolated(unsafe) static var disabled = false
    /// 读取失败（例如在密码框点了拒绝）后 60 秒内不再尝试，免得连续弹框
    private static var failedAt: Date?

    static func get(_ account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return load()?[account]
    }

    /// 返回是否成功；失败时内存和钥匙串里的旧值都保持不变。
    @discardableResult
    static func set(_ value: String?, for account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // 现有内容读不到（例如拒绝了钥匙串访问）时不写，免得覆盖掉没读到的 key
        guard var keys = load() else { return false }
        if let value, !value.isEmpty { keys[account] = value } else { keys[account] = nil }
        guard write(keys) else { return false }
        cache = keys
        return true
    }

    // MARK: 内部（调用方已持有 lock）

    /// nil = 钥匙串里有内容但读取失败（不缓存，下次再试）。
    private static func load() -> [String: String]? {
        if disabled { return [:] }
        if let cache { return cache }
        if let failedAt, Date().timeIntervalSince(failedAt) < 60 { return nil }
        guard let keys = loadFromKeychain() else { failedAt = Date(); return nil }
        failedAt = nil
        return keys
    }

    private static func loadFromKeychain() -> [String: String]? {
        var keys: [String: String] = [:]
        let combined = read(combinedAccount)
        if combined.status == errSecSuccess {
            guard let data = combined.data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return nil }
            keys = obj
        } else if combined.status != errSecItemNotFound {
            return nil
        } else {
            // 迁移旧版本的三条独立记录。只要有一条读失败（例如拒绝访问），就不写合并记录，下次启动重试。
            var allRead = true
            for a in [KeyName.deepL, KeyName.openAI, KeyName.gemini] {
                let (d, status) = read(a)
                if let d, let v = String(data: d, encoding: .utf8), !v.isEmpty { keys[a] = v }
                else if status != errSecItemNotFound { allRead = false }
            }
            guard allRead else { return nil }
            if !keys.isEmpty, write(keys) {
                for a in [KeyName.deepL, KeyName.openAI, KeyName.gemini] { delete(a) }
            }
        }
        cache = keys
        return keys
    }

    private static func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> (data: Data?, status: OSStatus) {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        return (s == errSecSuccess ? out as? Data : nil, s)
    }

    /// 先原地更新，不存在再新增，失败时不会丢掉旧内容。
    private static func write(_ keys: [String: String]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: keys) else { return false }
        let q = base(combinedAccount)
        let s = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if s == errSecSuccess { return true }
        guard s == errSecItemNotFound else { return false }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(_ account: String) {
        SecItemDelete(base(account) as CFDictionary)
    }
}

enum KeyName {
    static let deepL = "deepl"
    static let openAI = "openai"
    static let gemini = "gemini"
}

enum TargetLang: String, CaseIterable {
    case zhHans, en, de

    var deepLCode: String {
        switch self {
        case .zhHans: return "ZH-HANS"
        case .en: return "EN-US"
        case .de: return "DE"
        }
    }
    var displayName: String {
        switch self {
        case .zhHans: return "简体中文"
        case .en: return "English"
        case .de: return "Deutsch"
        }
    }
    var promptName: String {
        switch self {
        case .zhHans: return "Simplified Chinese (简体中文)"
        case .en: return "English"
        case .de: return "German"
        }
    }
}

/// 非机密设置，存 UserDefaults。
enum AppSettings {
    static let defaultOpenAIModel = "gpt-6-luna"
    static let defaultGeminiModel = "gemini-4-hydrogen"
    static let openAIModelSuggestions = ["gpt-6-luna", "gpt-6.1-terra"]
    static let geminiModelSuggestions = ["gemini-4-hydrogen", "gemini-3.1-flash-lite"]

    private static let d = UserDefaults.standard

    static var zhTarget: TargetLang {
        get { TargetLang(rawValue: d.string(forKey: "zhTarget") ?? "") ?? .en }
        set { d.set(newValue.rawValue, forKey: "zhTarget") }
    }
    static var openAIModel: String {
        get { nonEmpty(d.string(forKey: "openAIModel")) ?? defaultOpenAIModel }
        set { d.set(newValue, forKey: "openAIModel") }
    }
    static var openAIEffort: String {
        get { nonEmpty(d.string(forKey: "openAIEffort")) ?? "low" }
        set { d.set(newValue, forKey: "openAIEffort") }
    }
    static var geminiModel: String {
        get { nonEmpty(d.string(forKey: "geminiModel")) ?? defaultGeminiModel }
        set { d.set(newValue, forKey: "geminiModel") }
    }
    /// 弹窗背景的不透明度（0 = 全玻璃，1 = 实色），默认带一点透明
    static var popupOpacity: Double {
        get { d.object(forKey: "popupOpacity") as? Double ?? 0.55 }
        set { d.set(min(max(newValue, 0), 1), forKey: "popupOpacity") }
    }
    /// 用力按（Force Click）查词
    static var forceClickEnabled: Bool {
        get { d.object(forKey: "forceClickEnabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "forceClickEnabled") }
    }
    /// 两次 ⌘C 的最大间隔（秒）
    static var doubleTapInterval: Double {
        get { d.object(forKey: "doubleTapInterval") as? Double ?? 0.4 }
        set { d.set(min(max(newValue, 0.2), 0.8), forKey: "doubleTapInterval") }
    }
    static var geminiThinking: String {
        get { nonEmpty(d.string(forKey: "geminiThinking")) ?? "low" }
        set { d.set(newValue, forKey: "geminiThinking") }
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        return s
    }
}
