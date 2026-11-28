import AppKit
import Combine
import SwiftUI

/// 不激活当前 app 的浮动面板。重写 canBecomeKey 才能收到键盘事件。
final class PopupPanel: NSPanel {
    /// 失去焦点时调用（固定状态下由控制器决定是否忽略）
    var onResignKey: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 440, height: 120),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

// MARK: - 翻译过程（流式 + 引擎回退）

@MainActor
final class PopupModel: ObservableObject {
    let source: String
    @Published private(set) var request: TranslationRequest
    @Published private(set) var result = ""
    @Published private(set) var engine = ""
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var copied = false
    @Published var pinned = false
    @Published var sourceExpanded = false
    @Published private(set) var wikiLoading = false
    /// 原文是短词 / 短语（与是否切到了翻译模式无关）：这时才提供 Wikipedia 入口
    let isShortQuery: Bool
    private var task: Task<Void, Never>?
    private var wikiTask: Task<Void, Never>?
    private var copiedReset: DispatchWorkItem?

    init(text: String) {
        source = text
        request = Router.plan(text)
        isShortQuery = Router.plan(text).mode == .dictionary
    }

    /// 仅用于 --snapshot 预览渲染
    init(preview text: String, result: String, engine: String, error: String? = nil) {
        source = text
        request = Router.plan(text)
        isShortQuery = Router.plan(text).mode == .dictionary
        self.result = result
        self.engine = engine
        self.error = error
    }

    var canSwitchTarget: Bool { request.sourceIsChinese }
    var otherTarget: TargetLang { request.target == .en ? .de : .en }
    var canToggleMode: Bool { Engines.chain(for: request.mode == .dictionary ? .translate : .dictionary).isEmpty == false }

    func start() {
        task?.cancel()
        result = ""; error = nil; engine = ""; isLoading = true; copied = false
        // 只配置了 DeepL 时，短词也走普通翻译
        if request.mode == .dictionary, Engines.chain(for: .dictionary).isEmpty, !Engines.chain(for: .translate).isEmpty {
            request = with(mode: .translate)
        }
        let req = request
        let chain = Engines.chain(for: req.mode)
        task = Task { [weak self] in
            guard !chain.isEmpty else {
                self?.finish(error: "还没有可用的 API key：菜单栏图标 → 设置…（⌘,）")
                return
            }
            var failures: [String] = []
            for provider in chain {
                guard let self, !Task.isCancelled else { return }
                self.engine = provider.name
                var gotOutput = false
                do {
                    for try await chunk in provider.stream(req) {
                        if Task.isCancelled { return }
                        gotOutput = true
                        self.result += chunk
                    }
                    if Task.isCancelled { return }
                    self.finish(error: nil)
                    return
                } catch {
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                    let msg = Self.describe(error, provider: provider.name)
                    if gotOutput {           // 已经输出了一部分，就不换引擎了
                        self.finish(error: msg)
                        return
                    }
                    failures.append(msg)
                }
            }
            if Task.isCancelled { return }
            self?.finish(error: failures.joined(separator: "\n"))
        }
    }

    /// 网络层错误翻成人话；其他错误用 ProviderError 自己的描述。
    static func describe(_ error: Error, provider: String) -> String {
        if let u = error as? URLError {
            switch u.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return "\(provider)：没有网络连接"
            case .timedOut: return "\(provider)：请求超时"
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: return "\(provider)：连不上服务器"
            default: return "\(provider)：网络错误（\(u.code.rawValue)）"
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func finish(error: String?) {
        isLoading = false
        self.error = error
    }

    private func with(target: TargetLang? = nil, mode: Mode? = nil) -> TranslationRequest {
        TranslationRequest(text: request.text, sourceIsChinese: request.sourceIsChinese,
                           target: target ?? request.target, mode: mode ?? request.mode)
    }

    /// 中文原文：在英语和德语之间切换目标语言（保持当前模式）。
    func switchTarget() {
        guard canSwitchTarget else { return }
        request = with(target: otherTarget)
        start()
    }

    /// 词典 ⇄ 翻译
    func toggleMode() {
        guard canToggleMode else { return }
        request = with(mode: request.mode == .dictionary ? .translate : .dictionary)
        start()
    }

    func retry() { start() }

    /// 复制译文。词典模式复制去掉 Markdown 标记后的文本，翻译模式原样复制。
    @discardableResult
    func copyResult() -> Bool {
        guard !result.isEmpty else { return false }
        let text: String
        if request.mode == .dictionary {
            let e = DictionaryEntry.parse(result)
            text = e.isStructured ? e.plainText : String(Self.markdown(result).characters)
        } else {
            text = result
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text.trimmingCharacters(in: .whitespacesAndNewlines), forType: .string)
        copied = true
        copiedReset?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.copied = false }
        copiedReset = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
        return true
    }

    func cancel() { task?.cancel(); task = nil; wikiTask?.cancel(); wikiTask = nil }

    /// 在浏览器里打开对应的 Wikipedia 条目（简中 → 英语 → 原文语言，找不到就打开搜索页）。
    func openWikipedia() {
        guard isShortQuery, !wikiLoading else { return }
        wikiLoading = true
        let term = source, zh = request.sourceIsChinese
        // 词典卡片的 HEAD：外文词时是原形（Häuser → Haus），中文词时是外文对应词。
        // 只在输出完整后使用，流式输出中途的 HEAD 可能只到一半（"App" 而不是 "Apple"）。
        let entry = DictionaryEntry.parse(result)
        let head = (request.mode == .dictionary && !isLoading && entry.isStructured && !entry.head.isEmpty) ? entry.head : nil
        let wiki = request.target == .de ? "de" : "en"
        wikiTask = Task { [weak self] in
            let url = await WikiLookup.resolve(term: term, head: zh ? nil : head,
                                               equivalent: zh ? head.map { ($0, wiki) } : nil, chinese: zh)
            guard let self, !Task.isCancelled else { return }
            self.wikiLoading = false
            NSWorkspace.shared.open(url)
        }
    }

    /// 朗读：词典模式读词条，翻译模式读译文
    func speak() {
        if request.mode == .dictionary {
            let e = DictionaryEntry.parse(result)
            Speaker.speak(e.isStructured ? e.spokenHead : source, language: Speaker.language(for: request))
        } else if !result.isEmpty {
            Speaker.speak(result, language: request.target == .zhHans ? "zh-CN" : request.target == .de ? "de-DE" : "en-US")
        }
    }

    static func markdown(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}

// MARK: - 视图

/// 小键帽，用于快捷键提示
struct KeyCap: View {
    let key: String
    var body: some View {
        Text(key)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(.primary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
    }
}

struct HintItem: View {
    let key: String
    let label: String
    var body: some View {
        HStack(spacing: 3) {
            KeyCap(key: key)
            Text(label)
        }
    }
}

struct PopupContent: View {
    @ObservedObject var model: PopupModel
    let onClose: () -> Void
    let backgroundOpacity: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            sourceView
            Divider().opacity(0.6)
            resultView
            if let err = model.error { errorView(err) }
            hintBar
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
        .frame(width: 460)
        .frame(minHeight: 150, alignment: .top)
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color(nsColor: .windowBackgroundColor).opacity(backgroundOpacity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
    }

    // 顶栏：模式 · 目标语言 · 引擎 · 固定 · 关闭
    private var header: some View {
        HStack(spacing: 6) {
            Button { model.toggleMode() } label: {
                Label(model.request.mode == .dictionary ? "词典" : "翻译",
                      systemImage: model.request.mode == .dictionary ? "book" : "text.alignleft")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(!model.canToggleMode)
            .help(model.canToggleMode ? "切换词典 / 翻译（⌘D）" : "没有可用于另一种模式的引擎")

            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
            if model.canSwitchTarget {
                Button { model.switchTarget() } label: {
                    HStack(spacing: 2) {
                        Text(model.request.target.displayName)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8))
                    }
                    .font(.caption)
                }
                .buttonStyle(.plain)
                .help("改译\(model.otherTarget.displayName)（⇥ Tab）")
            } else {
                Text(model.request.target.displayName).font(.caption).foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
            if model.isLoading && !model.result.isEmpty { ProgressView().controlSize(.mini) }
            Text(model.engine).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)

            if model.isShortQuery {
                Button { model.openWikipedia() } label: {
                    if model.wikiLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "globe").foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .help("在 Wikipedia 查看（⌘I）：简体中文优先，没有就英语")
            }

            Button { model.pinned.toggle() } label: {
                Image(systemName: model.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(model.pinned ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .help(model.pinned ? "取消固定（⌘P）" : "固定：点击别处时不关闭（⌘P）")

            Button(action: onClose) { Image(systemName: "xmark").foregroundStyle(.secondary) }
                .buttonStyle(.borderless)
                .help("关闭（Esc）")
        }
    }

    // 原文：默认折叠，点击展开
    private var sourceView: some View {
        let lines = model.request.mode == .dictionary ? 1 : 2
        return Button { model.sourceExpanded.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(model.source)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(model.sourceExpanded ? 12 : lines)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.source.count > 60 || model.source.contains("\n") {
                    Image(systemName: model.sourceExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
        .help(model.sourceExpanded ? "收起原文" : "展开原文")
    }

    @ViewBuilder
    private var resultView: some View {
        if !model.result.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if model.request.mode == .dictionary {
                        let entry = DictionaryEntry.parse(model.result)
                        if entry.isStructured {
                            DictionaryCard(entry: entry, onSpeak: { model.speak() })
                        } else {   // 模型没按格式输出：按 Markdown 兜底显示
                            Text(PopupModel.markdown(model.result)).font(.body).lineSpacing(3)
                        }
                    } else {
                        Text(model.result).font(.system(size: 14)).lineSpacing(3)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 520)
            .fixedSize(horizontal: false, vertical: true)
        } else if model.isLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.engine.isEmpty ? "准备中…" : "\(model.engine) 处理中…")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private func errorView(_ err: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(err).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            Button("重试") { model.retry() }.controlSize(.small)
                .help("重试（⌘R）")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
    }

    // 底栏：快捷键提示 + 复制按钮
    private var hintBar: some View {
        HStack(spacing: 10) {
            HintItem(key: "esc", label: "关闭")
            if model.canSwitchTarget { HintItem(key: "⇥", label: model.otherTarget == .de ? "德语" : "英语") }
            if model.canToggleMode { HintItem(key: "⌘D", label: model.request.mode == .dictionary ? "整句翻译" : "词典") }
            if model.error != nil { HintItem(key: "⌘R", label: "重试") }
            else if !model.result.isEmpty { HintItem(key: "⌘S", label: "朗读") }
            if model.isShortQuery { HintItem(key: "⌘I", label: "维基") }
            Spacer(minLength: 4)
            Button {
                model.copyResult()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.copied ? "checkmark" : "doc.on.doc")
                    Text(model.copied ? "已复制" : "复制")
                    KeyCap(key: "⌘↩")
                }
            }
            .controlSize(.small)
            .disabled(model.result.isEmpty)
            .help("复制译文（⌘↩）；⇧⌘↩ 复制并关闭")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func splitFirstLine(_ s: String) -> (String, String) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = t.firstIndex(of: "\n") else { return (t, "") }
        return (String(t[..<r]), String(t[t.index(after: r)...]).trimmingCharacters(in: .newlines))
    }
}

// MARK: - 面板管理

/// 被查词语上的淡黄色高亮（仿系统「查询」），不接收鼠标、不抢焦点。
@MainActor
final class HighlightWindow {
    private let window: NSPanel = {
        let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.35).cgColor
        v.layer?.cornerRadius = 3
        w.contentView = v
        return w
    }()

    func show(_ rect: NSRect) {
        window.setFrame(rect.insetBy(dx: -2, dy: -1), display: true)
        window.orderFrontRegardless()
    }

    func hide() { window.orderOut(nil) }
}

@MainActor
final class PopupController {
    private let panel = PopupPanel()
    private let highlight = HighlightWindow()
    private var model: PopupModel?
    private var sizeObserver: AnyCancellable?
    private var clickOutsideMonitor: Any?
    private var keyMonitor: Any?
    var onOpenSettings: (() -> Void)?

    init() {
        panel.onResignKey = { [weak self] in
            guard let self else { return }
            guard self.model?.pinned != true else {
                self.highlight.hide()              // 固定的弹窗保留，但原位置的高亮去掉
                return
            }
            self.close()
        }
    }

    /// `anchor`：被查文字在屏幕上的位置（用力按时有），弹窗贴在它下方并高亮它。
    func show(text: String, anchor: NSRect? = nil) {
        let wasPinned = panel.isVisible && model?.pinned == true
        model?.cancel()
        let m = PopupModel(text: text)
        m.pinned = wasPinned
        model = m
        let content = PopupContent(model: m, onClose: { [weak self] in self?.close() },
                                   backgroundOpacity: AppSettings.popupOpacity)
        panel.contentView = NSHostingView(rootView: content)
        let size = fittingSize()
        if wasPinned {
            // 固定时位置不动，只更新内容
            let old = panel.frame
            panel.setFrame(NSRect(x: old.minX, y: old.maxY - size.height, width: size.width, height: size.height), display: true)
        } else {
            panel.setContentSize(size)
            panel.setFrameOrigin(anchor.map { origin(for: size, below: $0) } ?? origin(for: size))
        }
        if let anchor, anchor.width < 2000 { highlight.show(anchor) } else { highlight.hide() }
        // 内容变化（流式输出）后重新计算高度，保持顶边位置不动
        sizeObserver = m.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.resizeKeepingTop() }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = 1
            }
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        installMonitors()
        m.start()
    }

    func close() {
        highlight.hide()
        removeMonitors()
        sizeObserver = nil
        model?.cancel()
        model = nil
        if panel.isVisible { panel.orderOut(nil) }
    }

    private func fittingSize() -> NSSize {
        guard let v = panel.contentView else { return .zero }
        v.layoutSubtreeIfNeeded()
        return v.fittingSize
    }

    private func resizeKeepingTop() {
        guard panel.isVisible else { return }
        let size = fittingSize()
        let old = panel.frame
        guard abs(size.height - old.height) > 0.5 else { return }
        var frame = NSRect(x: old.minX, y: old.maxY - size.height, width: size.width, height: size.height)
        if let vis = panel.screen?.visibleFrame {
            if frame.minY < vis.minY + 4 { frame.origin.y = vis.minY + 4 }   // 底部放不下就整体上移
            if frame.maxY > vis.maxY - 4 {                                   // 顶栏（关闭/固定按钮）始终可见
                frame.size.height = min(frame.height, vis.height - 8)
                frame.origin.y = vis.maxY - 4 - frame.height
            }
        }
        panel.setFrame(frame, display: true)
    }

    /// 放在鼠标右下方，并限制在鼠标所在屏幕的可见区域内。
    private func origin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 14
        var x = mouse.x + gap
        var y = mouse.y - gap - size.height
        if x + size.width > vis.maxX { x = mouse.x - gap - size.width }
        // 预留流式变高的空间：光标太靠下时放到上方
        if y < vis.minY + 220 { y = mouse.y + gap }
        x = min(max(x, vis.minX + 4), vis.maxX - size.width - 4)
        y = min(max(y, vis.minY + 4), vis.maxY - size.height - 4)
        return NSPoint(x: x, y: y)
    }

    /// 贴在文字下方（像系统「查询」那样）；下方放不下就放到上方。
    private func origin(for size: NSSize, below anchor: NSRect) -> NSPoint {
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) } ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = anchor.minX - 16
        var y = anchor.minY - 6 - size.height
        if y < vis.minY + 220 { y = anchor.maxY + 6 }
        x = min(max(x, vis.minX + 4), vis.maxX - size.width - 4)
        y = min(max(y, vis.minY + 4), vis.maxY - size.height - 4)
        return NSPoint(x: x, y: y)
    }

    private func installMonitors() {
        removeMonitors()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model?.pinned != true else { return }
                self.close()
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    /// 弹窗快捷键。返回 true 表示已处理。
    private func handleKey(_ e: NSEvent) -> Bool {
        guard let m = model else { return false }
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmd = flags.contains(.command), shift = flags.contains(.shift)
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        switch e.keyCode {
        case 53:                                   // Esc
            close(); return true
        case 36 where cmd, 76 where cmd:           // ⌘↩ 复制；⇧⌘↩ 复制并关闭
            if shift && (m.isLoading || m.error != nil) {
                m.copyResult()                     // 还没完整生成：只复制，不关闭（关闭会中断输出）
            } else if m.copyResult(), shift {
                close()
            }
            return true
        case 48 where !cmd && !shift && m.canSwitchTarget:   // Tab 切换英/德（否则保留 Tab 的焦点切换）
            m.switchTarget(); return true
        default: break
        }
        guard cmd, !shift else { return false }
        switch ch {
        case "d": m.toggleMode(); return true
        case "r": m.retry(); return true
        case "p": m.pinned.toggle(); return true
        case "s": m.speak(); return true
        case "i": m.openWikipedia(); return true
        case "w": close(); return true
        case ",": close(); onOpenSettings?(); return true
        default: return false
        }
    }

    private func removeMonitors() {
        if let m = clickOutsideMonitor { NSEvent.removeMonitor(m) }
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        clickOutsideMonitor = nil
        keyMonitor = nil
    }
}
