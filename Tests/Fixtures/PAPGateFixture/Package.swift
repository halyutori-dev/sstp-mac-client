// swift-tools-version: 6.0
//
// W1-6 / D3 の compile ゲートを証明するための**別パッケージ**。
// 「`PlaintextPasswordUse` なしでは `PAPClient` を呼べない」は型の性質なので、
// 通常のテストケース（コンパイルが通る前提のもの）では表現できない。
// ここは `swift build` の exit code そのものをオラクルにする。
//
//   PAPGateMissingCapability … capability なしで呼ぶ → **ビルドが失敗しなければならない**
//   PAPGateWithCapability    … capability ありで呼ぶ → ビルドが通らなければならない（decoy）
//
// 本体パッケージのターゲット（`Tests/SSTPCoreTests`）の外にあるので `swift test` からは見えない。
// 駆動するのは `PAPTests.testPAPGateFixture_*`。
import PackageDescription
import Foundation

// path 依存のパッケージ identity は**チェックアウト先のディレクトリ名（小文字化）**であり、
// 親の `Package.swift` が宣言する名前（"SSTPClient"）ではない。ハードコードすると
// リポジトリを別名で clone した場合や隔離ミラーで走らせた場合に壊れるので、実パスから導出する。
let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // .../Tests/Fixtures/PAPGateFixture
    .deletingLastPathComponent()   // .../Tests/Fixtures
    .deletingLastPathComponent()   // .../Tests
    .deletingLastPathComponent()   // リポジトリルート
let repoIdentity = repoRoot.lastPathComponent.lowercased()

let package = Package(
    name: "PAPGateFixture",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: repoRoot.path)],
    targets: [
        .target(name: "PAPGateMissingCapability",
                dependencies: [.product(name: "SSTPCore", package: repoIdentity)],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "PAPGateWithCapability",
                dependencies: [.product(name: "SSTPCore", package: repoIdentity)],
                swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
