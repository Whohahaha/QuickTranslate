import AppKit

/// 全局监听 ⌘C，两次间隔 ≤ `interval` 时触发 `onTrigger`。
/// 需要「辅助功能」权限（NSEvent 全局 keyDown 监听依赖它）。
@MainActor
final class DoubleCopyMonitor {
    var interval: TimeInterval { AppSettings.doubleTapInterval }
    /// 参数：第一次 ⌘C 时记录的剪贴板 changeCount，用于确认之后确实发生了复制。
    var onTrigger: ((Int) -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastCopy: TimeInterval = 0
    private var baselineCount = 0

    var isRunning: Bool { globalMonitor != nil }

    func start() {
        stop()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        // 本 app 自己的窗口处于前台时，全局监听收不到事件，所以再加一个本地监听。
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    func stop() {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func handle(_ event: NSEvent) {
        // 按键盘布局解析出的字符判断（Dvorak 等布局下 C 不在 keyCode 8）。
        // `characters` 是按住 ⌘ 时的映射（如「Dvorak–QWERTY ⌘」），前台 app 也是按它识别 Copy。
        let isC = event.characters?.lowercased() == "c" || event.charactersIgnoringModifiers?.lowercased() == "c"
        guard !event.isARepeat else { return }
        guard isC else { lastCopy = 0; return }      // 中间按了别的键（如 ⌘V）就不算连按
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command),
              flags.isDisjoint(with: [.control, .option, .shift]) else {
            lastCopy = 0
            return
        }
        let now = event.timestamp
        if lastCopy > 0, now - lastCopy <= interval {
            lastCopy = 0          // 重置，第三次按下不会再触发
            onTrigger?(baselineCount)
        } else {
            lastCopy = now
            baselineCount = NSPasteboard.general.changeCount
        }
    }
}
