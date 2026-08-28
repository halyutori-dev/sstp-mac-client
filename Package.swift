// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SSTPClient",
    platforms: [.macOS(.v14)],
    products: [
        // プロトコルコア。NetworkExtension を import しない（W1-1 の pin で強制）。
        .library(name: "SSTPCore", type: .static, targets: ["SSTPCore"]),
        // UI 状態モデル。AppKit / SwiftUI を import しない（W4-1 の pin で強制）。
        // swift test で純関数として検証できることが、この分離の目的。
        .library(name: "SSTPUI", type: .static, targets: ["SSTPUI"]),
        // 開発専用の CLI ハーネス。製品バンドルには入れない（W3-1 の pin で強制）。
        .executable(name: "sstpctl", targets: ["sstpctl"]),
        // GUI 本体。`scripts/build-app.sh` が .app バンドルに包む。
        .executable(name: "SSTPApp", targets: ["SSTPApp"]),
    ],
    targets: [
        .target(name: "SSTPCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SSTPUI", dependencies: ["SSTPCore"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "sstpctl", dependencies: ["SSTPCore"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "SSTPApp", dependencies: ["SSTPCore", "SSTPUI"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPCoreTests", dependencies: ["SSTPCore"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPUITests", dependencies: ["SSTPUI"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
