// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "QuickTranslate",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "QuickTranslate",
            path: "Sources/QuickTranslate"
        )
    ]
)
