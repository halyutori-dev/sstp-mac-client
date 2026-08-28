// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SSTPClient",
    platforms: [.macOS(.v14)],
    products: [
        // プロトコルコア。NetworkExtension を import しない（W1-1 の pin で強制）。
        .library(name: "SSTPCore", type: .static, targets: ["SSTPCore"]),
        // 開発専用の CLI ハーネス。製品バンドルには入れない（W3-1 の pin で強制）。
        .executable(name: "sstpctl", targets: ["sstpctl"]),
    ],
    targets: [
        .target(name: "SSTPCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "sstpctl", dependencies: ["SSTPCore"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPCoreTests", dependencies: ["SSTPCore"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
