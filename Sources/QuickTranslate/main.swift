import AppKit

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--selftest") {
    SelfTest.run(Array(args[(i + 1)...]))
}

if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.run(args[i + 1]) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // 与 LSUIElement 一致：无 Dock 图标
    app.run()
}
