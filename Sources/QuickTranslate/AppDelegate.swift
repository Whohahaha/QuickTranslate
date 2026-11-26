import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let monitor = DoubleCopyMonitor()
    private let forceClick = ForceClickMonitor()
    private let popup = PopupController()
    private let settings = SettingsWindowController()
    private var targetItems: [NSMenuItem] = []
    private var loginItem: NSMenuItem!
    private var lookupID = 0
    private var forceClickItem: NSMenuItem!
    private var forceRetryTimer: Timer?
    private var trustTimer: Timer?
    private var permissionItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupEditMenu()
        monitor.onTrigger = { [weak self] baseline in self?.handleDoubleCopy(baseline: baseline) }
        popup.onOpenSettings = { [weak self] in self?.settings.show() }
        forceClick.onForceClick = { [weak self] point in
            // 用力按：直接从前台 app 取光标下的词或选区，不经过剪贴板
            guard let self else { return }
            self.lookupID += 1
            let id = self.lookupID
            Task { @MainActor in
                guard let t = await TextUnderCursor.findAsync(at: point),
                      id == self.lookupID else { return }        // 已被更新的一次用力按取代
                self.popup.show(text: t.text, anchor: t.anchor)
            }
        }

        if Permissions.isTrusted {
            monitor.start()
            startForceClick()
        } else {
            showPermissionGuide()
            waitForTrust()
        }
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "QuickTranslate")

        let menu = NSMenu()
        menu.delegate = self
        permissionItem = NSMenuItem(title: "", action: #selector(openPermissionSettings), keyEquivalent: "")
        permissionItem.target = self
        menu.addItem(permissionItem)
        forceClickItem = NSMenuItem(title: "", action: #selector(openInputMonitoringSettings), keyEquivalent: "")
        forceClickItem.target = self
        menu.addItem(forceClickItem)
        let howto = NSMenuItem(title: "用力按单词，或选中文字后连按两次 ⌘C", action: nil, keyEquivalent: "")
        howto.isEnabled = false
        menu.addItem(howto)
        menu.addItem(.separator())

        let targetMenu = NSMenu()
        for t in [TargetLang.en, .de] {
            let item = NSMenuItem(title: t.displayName, action: #selector(selectTarget(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = t.rawValue
            targetMenu.addItem(item)
            targetItems.append(item)
        }
        let targetRoot = NSMenuItem(title: "中文默认译为", action: nil, keyEquivalent: "")
        targetRoot.submenu = targetMenu
        menu.addItem(targetRoot)

        let test = NSMenuItem(title: "翻译剪贴板内容", action: #selector(testPopup), keyEquivalent: "")
        test.target = self
        menu.addItem(test)
        let prefs = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        loginItem = NSMenuItem(title: "登录时自动启动", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 QuickTranslate", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        updatePermissionItem()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updatePermissionItem()
        updateForceClickItem()
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        for item in targetItems {
            item.state = (item.representedObject as? String) == AppSettings.zhTarget.rawValue ? .on : .off
        }
    }

    @objc private func selectTarget(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let t = TargetLang(rawValue: raw) {
            AppSettings.zhTarget = t
        }
    }

    @objc private func openSettings() { settings.show() }

    /// 用力按需要「输入监控」权限；没有时在菜单里提示，并定时重试，授权后自动生效。
    private func startForceClick() {
        forceClick.start()
        guard !forceClick.isRunning, forceRetryTimer == nil else { return }
        forceRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.forceClick.start()
                if self.forceClick.isRunning { timer.invalidate(); self.forceRetryTimer = nil }
            }
        }
    }

    private func updateForceClickItem() {
        let ok = forceClick.isRunning || !Permissions.isTrusted
        forceClickItem.isHidden = ok
        forceClickItem.title = "⚠︎ 用力按查词需要「输入监控」权限…（点此打开设置）"
    }

    @objc private func openInputMonitoringSettings() {
        CGRequestListenEventAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法更改登录项"
            alert.informativeText = error.localizedDescription + "\n\n可在「系统设置 → 通用 → 登录项」中手动添加 QuickTranslate。"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    /// 无主菜单的 accessory app 默认没有 ⌘V/⌘C/⌘A，设置窗口里粘贴 key 需要它。
    private func setupEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func updatePermissionItem() {
        if Permissions.isTrusted && monitor.isRunning {
            permissionItem.title = "✓ 双击 ⌘C 已启用"
        } else {
            permissionItem.title = "⚠︎ 需要辅助功能权限…（点此打开设置）"
        }
    }

    @objc private func openPermissionSettings() {
        if !Permissions.isTrusted { Permissions.requestPrompt() }
        Permissions.openAccessibilitySettings()
    }

    @objc private func testPopup() {
        // 菜单关闭后再弹，避免菜单收起时抢走 key 状态
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.showClipboard()
        }
    }

    // MARK: - 触发

    /// 只有在两次 ⌘C 之间（或之后 0.45 s 内）剪贴板确实被写入过才翻译；
    /// 否则说明前台 app 没复制到东西（例如没选中文字），旧剪贴板内容不能发给云端。
    private func handleDoubleCopy(baseline: Int, attempt: Int = 0) {
        if NSPasteboard.general.changeCount != baseline {
            // 看到变化的这一刻就取出文本，之后不再重读剪贴板（防止被别的程序替换）
            if let text = Self.clipboardText() { popup.show(text: text) }
        } else if attempt < 15 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.handleDoubleCopy(baseline: baseline, attempt: attempt + 1)
            }
        }
    }

    private func showClipboard() {
        if let text = Self.clipboardText() { popup.show(text: text) }
    }

    /// 剪贴板里的纯文本；图片、文件等非文本返回 nil（静默忽略）。
    private static func clipboardText() -> String? {
        // 密码管理器写入的内容会带 Concealed/Transient 标记（nspasteboard.org 约定）：绝不发往云端
        let sensitive: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                                      "org.nspasteboard.AutoGeneratedType"]
        let types = Set(NSPasteboard.general.types?.map(\.rawValue) ?? [])
        guard types.isDisjoint(with: sensitive) else { return nil }
        guard let text = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    // MARK: - 权限引导

    private func showPermissionGuide() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "QuickTranslate 需要辅助功能权限"
        alert.informativeText = """
        为了识别「连按两次 ⌘C」，QuickTranslate 需要监听全局按键。

        请在「系统设置 → 隐私与安全性 → 辅助功能」中打开 QuickTranslate 的开关。授权后无需重启，app 会自动生效。

        QuickTranslate 只判断是否按下 ⌘C，不记录其他按键。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            Permissions.requestPrompt()
            Permissions.openAccessibilitySettings()
        }
    }

    /// 每秒检查一次，授权后立即开始监听。
    private func waitForTrust() {
        trustTimer?.invalidate()
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, Permissions.isTrusted else { return }
                timer.invalidate()
                self.trustTimer = nil
                self.monitor.start()
                self.startForceClick()
                self.updatePermissionItem()
            }
        }
    }
}
