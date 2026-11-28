import AppKit

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--selftest") {
    SelfTest.run(Array(args[(i + 1)...]))
}

// `--wiki <词>`：打印 Wikipedia 查找结果（不读钥匙串，不打开浏览器）
if let i = args.firstIndex(of: "--wiki") {
    guard i + 1 < args.count else {
        FileHandle.standardError.write("用法：QuickTranslate --wiki <词>\n".data(using: .utf8)!)
        exit(2)
    }
    let term = args[(i + 1)...].joined(separator: " ")
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        print(await WikiLookup.resolve(term: term, chinese: Router.isChinese(term)).absoluteString)
        sem.signal()
    }
    sem.wait()
    exit(0)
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
