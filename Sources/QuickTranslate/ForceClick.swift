import AppKit
import ApplicationServices
import NaturalLanguage
import os

/// 用力按（Force Click）查到的内容。`anchor` 为文字在屏幕上的位置（Cocoa 坐标，左下角原点）。
struct LookupTarget {
    let text: String
    let anchor: NSRect?
    let isSelection: Bool
}

let forceLog = Logger(subsystem: "local.quicktranslate", category: "force")

/// 全局识别用力按（Force Click）。需要辅助功能 + 输入监控权限。
///
/// 实测（macOS 27, 2026-11-26）：其他 app 的压力数据不会以 NSEvent.pressure 送到全局监听，
/// 而是以 CGEvent 手势事件（type 29，字段 110 = 32 即 force）出现；NSEvent(cgEvent:) 转换后是 .pressure，stage 1→2。
/// 必须用 listenOnly 的 event tap：defaultTap 是过滤器，会插在每次点按的路径上，曾导致「轻点来点按」失效。
@MainActor
final class ForceClickMonitor {
    var onForceClick: ((NSPoint) -> Void)?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var fired = false

    private static let gestureType: UInt32 = 29
    private static let hidTypeField = CGEventField(rawValue: 110)!
    private static let hidTypeForce: Int64 = 32

    var isRunning: Bool { tap != nil }

    func start() {
        stop()
        let mask: CGEventMask = (1 << CGEventMask(Self.gestureType))
            | (1 << CGEventMask(CGEventType.leftMouseUp.rawValue))
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<ForceClickMonitor>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated {
                switch type.rawValue {
                case CGEventType.tapDisabledByTimeout.rawValue, CGEventType.tapDisabledByUserInput.rawValue:
                    if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
                case CGEventType.leftMouseUp.rawValue:
                    me.fired = false
                case ForceClickMonitor.gestureType:
                    // 只处理 force 子类型，其余手势（滚动、缩放…）直接忽略
                    guard event.getIntegerValueField(ForceClickMonitor.hidTypeField) == ForceClickMonitor.hidTypeForce,
                          let ns = NSEvent(cgEvent: event), ns.type == .pressure else { break }
                    me.handlePressure(stage: ns.stage)
                default:
                    break
                }
            }
            return Unmanaged.passUnretained(event)
        }
        let ref = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: callback, userInfo: ref) else {
            forceLog.error("event tap creation failed (input monitoring permission?)")
            return
        }
        tap = t
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        tapSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        forceLog.notice("force click tap started (listenOnly)")
    }

    func stop() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        tap = nil; tapSource = nil
    }

    private func handlePressure(stage: Int) {
        if stage >= 2, !fired {
            fired = true                           // 一次按压只触发一次，松开（stage 0）后复位
            guard AppSettings.forceClickEnabled else { return }
            onForceClick?(NSEvent.mouseLocation)
        } else if stage == 0 {
            fired = false
        }
    }
}

/// 通过辅助功能接口取光标下的单词（或光标所在的选区）。
/// 原生文本控件走 AXRangeForPosition；网页（Safari / Chromium / Electron）走 AXTextMarker。
/// 跨进程调用可能阻塞，所以在后台线程执行；`primaryHeight` 由主线程传入。
enum TextUnderCursor {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var electronEnabled: Set<pid_t> = []
    nonisolated(unsafe) private static var primaryHeight: CGFloat = 0

    @MainActor
    static func findAsync(at cocoaPoint: NSPoint) async -> LookupTarget? {
        let h = NSScreen.screens.first?.frame.maxY ?? 0
        return await Task.detached(priority: .userInitiated) {
            lock.withLock { primaryHeight = h }
            return find(at: cocoaPoint)
        }.value
    }

    static func find(at cocoaPoint: NSPoint) -> LookupTarget? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.4)
        let p = toAX(cocoaPoint)
        var elRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &elRef)
        guard err == .success, let el = elRef else {
            forceLog.notice("no AX element at point (err \(err.rawValue, privacy: .public))")
            return nil
        }
        AXUIElementSetMessagingTimeout(el, 0.4)
        enableChromiumAccessibility(for: el)
        let role = attr(el, kAXRoleAttribute) as? String ?? "?"
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        if let t = rangeBased(el, p) {
            forceLog.notice("lookup ok via range: app=\(app, privacy: .public) role=\(role, privacy: .public) len=\(t.text.count, privacy: .public)")
            return t
        }
        if let t = markerBased(el, p) {
            forceLog.notice("lookup ok via marker: app=\(app, privacy: .public) role=\(role, privacy: .public) len=\(t.text.count, privacy: .public)")
            return t
        }
        forceLog.notice("lookup found no text: app=\(app, privacy: .public) role=\(role, privacy: .public)")
        return nil
    }

    // MARK: 原生文本（NSTextView、备忘录、邮件、Pages…）

    private static func rangeBased(_ el: AXUIElement, _ p: CGPoint) -> LookupTarget? {
        var point = p
        guard let pv = AXValueCreate(.cgPoint, &point),
              let hitV = param(el, kAXRangeForPositionParameterizedAttribute, pv),
              let hit = cfRange(hitV) else { return nil }

        // 用力按在选区上 → 查整个选区
        if let selV = attr(el, kAXSelectedTextRangeAttribute), let sel = cfRange(selV), sel.length > 0,
           hit.location >= sel.location, hit.location < sel.location + sel.length,
           let s = string(el, sel)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return LookupTarget(text: s, anchor: bounds(el, sel), isSelection: true)
        }

        // 取前后各约 50 个字符，用分词器找到光标所在的词（中文也能正确切词）
        var total = hit.location + 50
        if let n = attr(el, kAXNumberOfCharactersAttribute) as? Int { total = n }
        let start = max(0, hit.location - 50)
        let end = min(total, hit.location + 50)
        guard end > start, let ctx = string(el, CFRange(location: start, length: end - start)),
              let wr = wordRange(in: ctx, utf16Offset: hit.location - start) else { return nil }
        let word = (ctx as NSString).substring(with: wr)
        let r = CFRange(location: start + wr.location, length: wr.length)
        return LookupTarget(text: word, anchor: bounds(el, r), isSelection: false)
    }

    // MARK: 网页（WebKit / Chromium 的 text marker 接口）

    private static func markerBased(_ el: AXUIElement, _ p: CGPoint) -> LookupTarget? {
        var point = p
        guard let pv = AXValueCreate(.cgPoint, &point),
              let marker = param(el, "AXTextMarkerForPosition", pv) else { return nil }

        // 选区：沿父节点找 AXSelectedTextMarkerRange，且光标落在选区范围内
        var node: AXUIElement? = el
        for _ in 0..<8 {
            guard let n = node else { break }
            if let sel = attr(n, "AXSelectedTextMarkerRange"),
               let s = param(n, "AXStringForTextMarkerRange", sel) as? String,
               !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let b = axRect(param(n, "AXBoundsForTextMarkerRange", sel)), b.insetBy(dx: -2, dy: -2).contains(p) {
                return LookupTarget(text: s.trimmingCharacters(in: .whitespacesAndNewlines), anchor: toCocoa(b), isSelection: true)
            }
            node = attr(n, kAXParentAttribute).map { $0 as! AXUIElement }
        }

        // 单词：左右两个方向的词范围里，选包含光标的那个
        for key in ["AXRightWordTextMarkerRangeForTextMarker", "AXLeftWordTextMarkerRangeForTextMarker"] {
            guard let range = param(el, key, marker),
                  let s = param(el, "AXStringForTextMarkerRange", range) as? String else { continue }
            let word = s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard !word.isEmpty, word.rangeOfCharacter(from: .letters) != nil else { continue }
            let b = axRect(param(el, "AXBoundsForTextMarkerRange", range))
            if let b, !b.insetBy(dx: -2, dy: -2).contains(p) { continue }
            return LookupTarget(text: word, anchor: b.map(toCocoa), isSelection: false)
        }
        return nil
    }

    /// Electron / Chromium 默认不生成辅助功能树；设置 AXManualAccessibility 后才有（第一次按可能还拿不到）。
    private static func enableChromiumAccessibility(for el: AXUIElement) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success else { return }
        lock.lock()
        let isNew = electronEnabled.insert(pid).inserted
        lock.unlock()
        guard isNew else { return }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    // MARK: 分词

    /// 返回 utf16Offset 所在词的 NSRange；落在空白或标点上返回 nil。
    static func wordRange(in text: String, utf16Offset: Int) -> NSRange? {
        let ns = text as NSString
        guard utf16Offset >= 0, utf16Offset < ns.length else { return nil }
        let tok = NLTokenizer(unit: .word)
        tok.string = text
        var found: NSRange?
        tok.enumerateTokens(in: text.startIndex..<text.endIndex) { r, _ in
            let nr = NSRange(r, in: text)
            if NSLocationInRange(utf16Offset, nr) { found = nr; return false }
            return nr.location <= utf16Offset
        }
        guard let found, ns.substring(with: found).rangeOfCharacter(from: .letters) != nil else { return nil }
        return found
    }

    // MARK: AX 小工具

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static func param(_ el: AXUIElement, _ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, arg, &v) == .success ? v : nil
    }

    private static func cfRange(_ v: CFTypeRef) -> CFRange? {
        guard CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &r) ? r : nil
    }

    private static func axRect(_ v: CFTypeRef?) -> CGRect? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &r), r.width > 0, r.height > 0 else { return nil }
        return r
    }

    private static func string(_ el: AXUIElement, _ r: CFRange) -> String? {
        var range = r
        guard let rv = AXValueCreate(.cfRange, &range) else { return nil }
        return param(el, kAXStringForRangeParameterizedAttribute, rv) as? String
    }

    private static func bounds(_ el: AXUIElement, _ r: CFRange) -> NSRect? {
        var range = r
        guard let rv = AXValueCreate(.cfRange, &range) else { return nil }
        return axRect(param(el, kAXBoundsForRangeParameterizedAttribute, rv)).map(toCocoa)
    }

    // AX 用左上角原点（以主屏为基准），Cocoa 用左下角原点
    private static func toAX(_ p: NSPoint) -> CGPoint { CGPoint(x: p.x, y: primaryHeight - p.y) }
    private static func toCocoa(_ r: CGRect) -> NSRect {
        NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
}
