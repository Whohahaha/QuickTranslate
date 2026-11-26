import AppKit
import SwiftUI

@MainActor
final class SettingsModel: ObservableObject {
    // key 输入框：留空 = 保持原值
    @Published var deepLKey = ""
    @Published var openAIKey = ""
    @Published var geminiKey = ""
    @Published var hasDeepL = Keychain.get(KeyName.deepL) != nil
    @Published var hasOpenAI = Keychain.get(KeyName.openAI) != nil
    @Published var hasGemini = Keychain.get(KeyName.gemini) != nil

    @Published var openAIModel = AppSettings.openAIModel
    @Published var openAIEffort = AppSettings.openAIEffort
    @Published var geminiModel = AppSettings.geminiModel
    @Published var geminiThinking = AppSettings.geminiThinking
    @Published var zhTarget = AppSettings.zhTarget
    private var lastSavedZhTarget = AppSettings.zhTarget
    @Published var popupOpacity = AppSettings.popupOpacity
    @Published var doubleTapInterval = AppSettings.doubleTapInterval
    @Published var forceClickEnabled = AppSettings.forceClickEnabled {
        didSet { AppSettings.forceClickEnabled = forceClickEnabled }   // 开关立即生效
    }

    @Published var testResult: [String: String] = [:]
    @Published var saved = false
    @Published var saveError: String?
    private var testIDs: [String: UUID] = [:]

    @discardableResult
    func save() -> Bool {
        var failed: [String] = []
        if !write(&deepLKey, KeyName.deepL) { failed.append("DeepL") }
        if !write(&openAIKey, KeyName.openAI) { failed.append("OpenAI") }
        if !write(&geminiKey, KeyName.gemini) { failed.append("Gemini") }
        saveError = failed.isEmpty ? nil : "写入钥匙串失败：\(failed.joined(separator: "、"))（输入框内容已保留）"
        AppSettings.openAIModel = openAIModel.trimmingCharacters(in: .whitespaces)
        AppSettings.openAIEffort = openAIEffort
        AppSettings.geminiModel = geminiModel.trimmingCharacters(in: .whitespaces)
        AppSettings.geminiThinking = geminiThinking
        if zhTarget != lastSavedZhTarget {        // 只在表单里改过才写，免得覆盖菜单栏的选择
            AppSettings.zhTarget = zhTarget
            lastSavedZhTarget = zhTarget
        }   // 只在表单里改过才写，免得覆盖菜单栏的选择
        AppSettings.popupOpacity = popupOpacity
        AppSettings.doubleTapInterval = doubleTapInterval
        refresh()
        saved = failed.isEmpty
        return failed.isEmpty
    }

    /// 输入框非空才写；写成功才清空输入框。
    private func write(_ input: inout String, _ name: String) -> Bool {
        let v = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return true }
        guard Keychain.set(v, for: name) else { return false }
        input = ""
        return true
    }

    func remove(_ name: String) {
        saveError = Keychain.set(nil, for: name) ? nil : "从钥匙串删除 key 失败，旧 key 仍然有效"
        refresh()
    }

    private func refresh() {
        hasDeepL = Keychain.get(KeyName.deepL) != nil
        hasOpenAI = Keychain.get(KeyName.openAI) != nil
        hasGemini = Keychain.get(KeyName.gemini) != nil
    }

    /// 先保存，再用一个短词测试该引擎。
    func test(_ which: String) {
        guard save() else { return }
        let provider: TranslationProvider
        let req: TranslationRequest
        switch which {
        case KeyName.deepL:
            provider = DeepLProvider()
            req = TranslationRequest(text: "Good morning, how are you?", sourceIsChinese: false, target: .zhHans, mode: .translate)
        case KeyName.openAI:
            provider = OpenAIProvider()
            req = TranslationRequest(text: "Hello", sourceIsChinese: false, target: .zhHans, mode: .translate)
        default:
            provider = GeminiProvider()
            req = TranslationRequest(text: "Hello", sourceIsChinese: false, target: .zhHans, mode: .translate)
        }
        testResult[which] = "测试中…"
        let start = Date()
        let id = UUID()
        testIDs[which] = id
        Task {
            var out = ""
            do {
                for try await c in provider.stream(req) { out += c }
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                guard testIDs[which] == id else { return }     // 已被更新的测试取代
                testResult[which] = "✓ \(out.prefix(40))（\(ms) ms）"
            } catch {
                guard testIDs[which] == id else { return }
                testResult[which] = "✗ " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("API key（保存在钥匙串，输入框留空则不改）") {
                keyRow("DeepL", text: $model.deepLKey, has: model.hasDeepL, name: KeyName.deepL)
                keyRow("OpenAI", text: $model.openAIKey, has: model.hasOpenAI, name: KeyName.openAI)
                keyRow("Gemini", text: $model.geminiKey, has: model.hasGemini, name: KeyName.gemini)
            }
            Section("GPT（短词词典首选；长文本 DeepL 失败时的备用）") {
                modelField($model.openAIModel, suggestions: AppSettings.openAIModelSuggestions)
                Picker("推理强度", selection: $model.openAIEffort) {
                    ForEach(["none", "low", "medium"], id: \.self) { Text($0) }
                }
            }
            Section("Gemini（GPT 失败时的备用）") {
                modelField($model.geminiModel, suggestions: AppSettings.geminiModelSuggestions)
                Picker("思考等级", selection: $model.geminiThinking) {
                    ForEach(["low", "medium", "high"], id: \.self) { Text($0) }
                }
            }
            Section("语言") {
                Picker("中文默认译为", selection: $model.zhTarget) {
                    Text("English").tag(TargetLang.en)
                    Text("Deutsch").tag(TargetLang.de)
                }
            }
            Section("用力按查词") {
                Toggle("在触控板上用力按单词（或选区）时查词", isOn: $model.forceClickEnabled)
                VStack(alignment: .leading, spacing: 6) {
                    Text("系统默认也会在用力按时弹出「查询」。想只弹 QuickTranslate，请在「触控板 → 光标与点按」里把「查询与数据检测器」改成「用三指轻点」或关闭；同时保持「用力点按和触觉反馈」打开。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("打开触控板设置…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension")!)
                    }
                    .controlSize(.small)
                }
            }
            Section("外观与触发") {
                LabeledContent("弹窗背景不透明度") {
                    HStack {
                        Slider(value: $model.popupOpacity, in: 0...1)
                        Text("\(Int(model.popupOpacity * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                LabeledContent("两次 ⌘C 最大间隔") {
                    HStack {
                        Slider(value: $model.doubleTapInterval, in: 0.25...0.7, step: 0.05)
                        Text(String(format: "%.2f 秒", model.doubleTapInterval)).monospacedDigit().frame(width: 56, alignment: .trailing)
                    }
                }
            }
            Section("快捷键") {
                shortcut("用力按", "查光标下的单词；按在选区上则翻译整段选区")
                shortcut("⌘C ⌘C", "在任意 app 中翻译选中的文字（快速连按两次）")
                shortcut("esc", "关闭弹窗（也可点击弹窗外部）")
                shortcut("⌘↩", "复制译文")
                shortcut("⇧⌘↩", "复制译文并关闭")
                shortcut("⇥", "中文原文：在英语 / 德语之间切换")
                shortcut("⌘D", "在词典解释 / 整句翻译之间切换")
                shortcut("⌘R", "重新翻译")
                shortcut("⌘S", "朗读单词 / 译文（系统离线语音）")
                shortcut("⌘P", "固定弹窗（点击别处不关闭，可拖动）")
                shortcut("⌘,", "打开设置")
            }
            HStack {
                if let e = model.saveError { Text(e).foregroundStyle(.red).font(.caption) }
                else if model.saved { Text("已保存").foregroundStyle(.secondary) }
                Spacer()
                Button("保存") { model.save() }.keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 680)
        .onChange(of: model.openAIModel) { model.saved = false }
        .onChange(of: model.geminiModel) { model.saved = false }
        .onChange(of: model.openAIEffort) { model.saved = false }
        .onChange(of: model.geminiThinking) { model.saved = false }
        .onChange(of: model.zhTarget) { model.saved = false }
        .onChange(of: model.popupOpacity) { model.saved = false }
        .onChange(of: model.doubleTapInterval) { model.saved = false }
        .onChange(of: model.deepLKey) { model.saved = false }
        .onChange(of: model.openAIKey) { model.saved = false }
        .onChange(of: model.geminiKey) { model.saved = false }
    }

    private func shortcut(_ keys: String, _ text: String) -> some View {
        HStack {
            HStack(spacing: 3) { let parts = keys.split(separator: " ").map(String.init)
                ForEach(parts.indices, id: \.self) { KeyCap(key: parts[$0]) } }
                .frame(width: 80, alignment: .leading)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func keyRow(_ label: String, text: Binding<String>, has: Bool, name: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SecureField(label, text: text, prompt: Text(has ? "已保存 ••••••" : "未设置"))
                Button("测试") { model.test(name) }
                    .disabled(!has && text.wrappedValue.isEmpty)
                if has {
                    Button(role: .destructive) { model.remove(name) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("删除已保存的 key")
                }
            }
            if let r = model.testResult[name] {
                Text(r).font(.caption).foregroundStyle(r.hasPrefix("✗") ? .red : .secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func modelField(_ binding: Binding<String>, suggestions: [String]) -> some View {
        HStack {
            TextField("模型", text: binding)
            Menu {
                ForEach(suggestions, id: \.self) { s in Button(s) { binding.wrappedValue = s } }
            } label: { Image(systemName: "list.bullet") }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if let w = window, w.isVisible {           // 已打开：保留未保存的输入
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        // 每次重新打开都重新读取设置（菜单栏里可能改过默认语言）
        let controller = NSHostingController(rootView: SettingsView(model: SettingsModel()))
        if let w = window {
            w.contentViewController = controller
        } else {
            let w = NSWindow(contentViewController: controller)
            w.title = "QuickTranslate 设置"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
