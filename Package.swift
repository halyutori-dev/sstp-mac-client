// swift-tools-version: 6.0
import PackageDescription

// SSTP Client for macOS — SSTP SDK（sstp-sdk）を使う macOS アプリ。
//
// ★ SSTP・PPP・認証・provider 本体・接続管理は SDK のもの（SSTPCore / SSTPKeychain /
//   SSTPTunnelKit / SSTPKit）を使う。このパッケージが持つのは macOS 固有の部分だけ:
//     * 製品の識別子（SSTPMacIdentity。SDK は持たない）
//     * 画面（SSTPApp）と UI 状態モデル（SSTPUI）
//     * provider の入口 2 本（sysex = Developer ID 配布、appex = App Store 配布）
//     * 開発用 CLI（sstpctl）と root 専用の資格情報ツール（sstpcred）
// ★ SDK は GitLab の URL と厳密な版（タグ）で参照する。解決結果は Package.resolved に残す
//   （SDKDependencyPinTests が固定）。SDK を手元で直しながら試すときは
//   `swift package edit sstp-sdk --path ../sstp-sdk` を使う（manifest は書き換えない）。
let package = Package(
    name: "SSTPMacClient",
    platforms: [.macOS(.v14)],
    products: [
        // 開発専用の CLI ハーネス。製品バンドルには入れない（W3-1 の pin で強制）。
        .executable(name: "sstpctl", targets: ["sstpctl"]),
        // root 専用 0600 ファイルに拡張用の資格情報を置く管理ツール。root で実行する。
        // 製品バンドルには入れない（sstpctl と同じ扱い）。
        .executable(name: "sstpcred", targets: ["sstpcred"]),
        // GUI 本体。`scripts/build-app.sh` が .app バンドルに包む。
        .executable(name: "SSTPApp", targets: ["SSTPApp"]),
        // NetworkExtension のシステム拡張（sysex / Developer ID 配布）。バンドルへ
        // 入れる際に `com.ratrun.sstpclient.tunnel` へリネームされる
        // （実行ファイル名 = bundle ID が必須）。product 名は `SSTPTunnel` のまま
        // （`scripts/build-app.sh` の `--product` 指定がこの名前に依っている）。
        .executable(name: "SSTPTunnel", targets: ["SSTPTunnelSysex"]),
        // 同じ provider をアプリ拡張（appex / App Store 配布）として包むための入口。
        .executable(name: "SSTPTunnelAppex", targets: ["SSTPTunnelAppex"]),
    ],
    dependencies: [
        .package(url: "git@gitlab-local:ratran/sstp-sdk.git", exact: "0.1.0"),
    ],
    targets: [
        // macOS アプリの識別子（拡張の bundle ID・App Group・keychain の service・root 専用ファイルの候補）。
        // 以前は SDK にあった。SDK は製品の識別子を持たない（拡張は Info.plist から読む）。
        .target(name: "SSTPMacIdentity",
                dependencies: [.product(name: "SSTPCore", package: "sstp-sdk"),
                               .product(name: "SSTPKeychain", package: "sstp-sdk")],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        // UI 状態モデル。AppKit / SwiftUI を import しない（W4-1 の pin で強制）。
        .target(name: "SSTPUI",
                dependencies: [.product(name: "SSTPCore", package: "sstp-sdk")],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "sstpctl",
                          dependencies: [.product(name: "SSTPCore", package: "sstp-sdk")],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // ★ SSTPMacIdentity 依存の理由: 資格情報ファイルの候補パスと App Group の識別子と keychain の
        //   service を**単一の正**（SSTPMacIdentity。sysex の Info.plist も同じ値）から取るため。
        .executableTarget(name: "sstpcred",
                          dependencies: ["SSTPMacIdentity", .product(name: "SSTPCore", package: "sstp-sdk"),
                                         .product(name: "SSTPKeychain", package: "sstp-sdk")],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "SSTPApp",
                          dependencies: ["SSTPUI", "SSTPMacIdentity",
                                         .product(name: "SSTPCore", package: "sstp-sdk"),
                                         .product(name: "SSTPKeychain", package: "sstp-sdk"),
                                         .product(name: "SSTPKit", package: "sstp-sdk")],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // sysex の入口 1 本（`main.swift`）。provider は SDK の SSTPTunnelKit。
        .executableTarget(name: "SSTPTunnelSysex",
                          dependencies: [.product(name: "SSTPTunnelKit", package: "sstp-sdk")],
                          path: "Sources/SSTPTunnelSysex",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // appex の入口 1 本（`Entry.swift`）。エントリポイントはリンカの `-e _NSExtensionMain`。
        // ★ `unsafeFlags` はルートパッケージでのみ許される。このパッケージは常にルート
        //   （SDK 側には unsafeFlags が無いので、SDK は依存として使える）。
        .executableTarget(name: "SSTPTunnelAppex",
                          dependencies: [.product(name: "SSTPTunnelKit", package: "sstp-sdk")],
                          path: "Sources/SSTPTunnelAppex",
                          swiftSettings: [.swiftLanguageMode(.v5),
                                          .unsafeFlags(["-application-extension"])],
                          linkerSettings: [
                              .unsafeFlags(["-Xlinker", "-e",
                                            "-Xlinker", "_NSExtensionMain"]),
                          ]),
        // テスト専用: SDK のソースの場所（SDKLocation）とソース走査（SourceScan）。製品からは依存しない。
        .target(name: "MacTestSupport", path: "Tests/MacTestSupport",
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPUITests",
                    dependencies: ["SSTPUI", "SSTPApp", "MacTestSupport", "SSTPMacIdentity",
                                   .product(name: "SSTPCore", package: "sstp-sdk"),
                                   .product(name: "SSTPKeychain", package: "sstp-sdk")],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        // macOS アプリ ⇄ SDK の provider・資格情報の lane・開発ハーネスの契約を、両方の
        // ソースを読んで固定する pin（以前は SDK の SSTPCoreTests にあった）。SDK のソースは
        // `SDKLocation` が探す（SSTP_SDK_ROOT → SwiftPM の checkout。checkout は Package.resolved の revision であること）。
        .testTarget(name: "SSTPMacPinTests",
                    dependencies: ["MacTestSupport", "SSTPMacIdentity",
                                   .product(name: "SSTPCore", package: "sstp-sdk"),
                                   .product(name: "SSTPKeychain", package: "sstp-sdk")],
                    exclude: ["probe-type-names.txt"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
