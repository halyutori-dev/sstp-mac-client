// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SSTPClient",
    // iOS: SDK のライブラリ（SSTPCore / SSTPKeychain / SSTPTunnelKit / SSTPKit）だけが対象。
    // `scripts/test-ios-build.sh` が generic iOS でのビルドを門にする。macOS 専用の
    // 実行ファイル（SSTPApp・sysex・sstpctl・sstpcred）は iOS 向けにはビルドしない。
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        // プロトコルコア。NetworkExtension を import しない（W1-1 の pin で強制）。
        .library(name: "SSTPCore", type: .static, targets: ["SSTPCore"]),
        // UI 状態モデル。AppKit / SwiftUI を import しない（W4-1 の pin で強制）。
        // swift test で純関数として検証できることが、この分離の目的。
        .library(name: "SSTPUI", type: .static, targets: ["SSTPUI"]),
        // login キーチェーンの資格情報保存の唯一の正。Security のみ import。
        // NetworkExtension / AppKit は import しない。SSTPCore が Keychain を
        // 呼ばない不変条件（DevHarnessPinTests）を守るための分離（計画 A §2.5）。
        .library(name: "SSTPKeychain", type: .static, targets: ["SSTPKeychain"]),
        // SDK: packet tunnel provider 本体（`public final class PacketTunnelProvider`、
        // ObjC 名 `SSTPPacketTunnelProvider`）。ホストアプリの appex（Xcode のターゲット）が
        // 継承せずに principal class として使い、keychain の scope は appex の Info.plist で渡す。
        .library(name: "SSTPTunnelKit", type: .static, targets: ["SSTPTunnelKit"]),
        // SDK: アプリ開発者向けの接続管理 API（構成・資格情報・接続・状態）。
        .library(name: "SSTPKit", type: .static, targets: ["SSTPKit"]),
        // 開発専用の CLI ハーネス。製品バンドルには入れない（W3-1 の pin で強制）。
        .executable(name: "sstpctl", targets: ["sstpctl"]),
        // System キーチェーンに拡張用の資格情報を置く管理ツール。root で実行する。
        // 製品バンドルには入れない（sstpctl と同じ扱い）。
        .executable(name: "sstpcred", targets: ["sstpcred"]),
        // GUI 本体。`scripts/build-app.sh` が .app バンドルに包む。
        .executable(name: "SSTPApp", targets: ["SSTPApp"]),
        // NetworkExtension のシステム拡張（sysex / Developer ID 配布）。バンドルへ
        // 入れる際に `com.ratrun.sstpclient.tunnel` へリネームされる
        // （実行ファイル名 = bundle ID が必須）。
        // ★ product 名は **`SSTPTunnel` のまま据え置く**。`scripts/build-app.sh` の
        //   `--product` 指定と実行ファイル名の付け替え処理がこの名前に依っている。
        //   中身のターゲットだけが `SSTPTunnelSysex`（入口 1 本）に分かれた。
        .executable(name: "SSTPTunnel", targets: ["SSTPTunnelSysex"]),
        // 同じ provider をアプリ拡張（appex / App Store 配布）として包むための入口。
        // エントリポイントはリンカの `-e _NSExtensionMain`（計画 A §2.1 / F5）。
        .executable(name: "SSTPTunnelAppex", targets: ["SSTPTunnelAppex"]),
    ],
    targets: [
        .target(name: "SSTPCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SSTPUI", dependencies: ["SSTPCore"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        // SDK のアプリ向け API。NetworkExtension（NETunnelProviderManager）を import する。
        .target(name: "SSTPKit", dependencies: ["SSTPCore", "SSTPKeychain"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        // Security のみ import。NetworkExtension / AppKit は import しない。
        // SSTPCore が Keychain を呼ばない不変条件（DevHarnessPinTests）を守るための
        // 分離（計画 A §2.5）。
        .target(name: "SSTPKeychain", dependencies: ["SSTPCore"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "sstpctl", dependencies: ["SSTPCore"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // ★ SSTPCore 依存を足した理由: 資格情報ファイルの候補パスと App Group の
        //   識別子を**単一の正**（SSTPCore.CredentialFilePaths / AppGroup）から取るため。
        //   書き手（このツール）と読み手（拡張）が別々にパスを持つと、書いた場所と
        //   読む場所が食い違って「資格情報が無い」に見える壊れ方をする。
        .executableTarget(name: "sstpcred", dependencies: ["SSTPCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "SSTPApp", dependencies: ["SSTPCore", "SSTPUI", "SSTPKeychain"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // provider 本体。SSTPCore に依存し、プロトコルのロジックは v6 の SSTPCore
        // 側に置いて、このターゲットは NE への薄いグルーに保つ。
        //
        // ★ **ライブラリ**ターゲットである理由（計画 A §2.1）: 同じ
        //   `PacketTunnelProvider` を 2 つの入口が使う —
        //   sysex は `NEProvider.startSystemExtensionMode()`（`SSTPTunnelSysex`）、
        //   appex は `NSExtensionMain`（`SSTPTunnelAppex`）。入口だけを
        //   executableTarget に分け、共有部分はここに集める。
        //   ソースの置き場所は `Sources/SSTPTunnel/` のまま**動かさない**
        //   （pin テスト 6 本以上がこのパスを文字列走査している。
        //   `grep -rn 'Sources/SSTPTunnel/' Tests`）。だから target 名と
        //   ディレクトリ名が一致せず、`path:` を明示している。
        //
        // ★ **このターゲットだけ language mode v5**。NetworkExtension SDK は並行性注釈を
        //   持たず、`startTunnel(options:)` の override は v6 では
        //   （async 形でも completion-handler 形でも）region-based isolation checker が
        //   「理解できないパターン」としてコンパイラ内部エラーを出す。ここは SDK への
        //   薄いグルーで、自前の並行性ロジックを持たない。
        //   **SSTPCore / SSTPUI / SSTPApp は v6 のまま**で、不変条件は一切緩めていない。
        .target(name: "SSTPTunnelKit", dependencies: ["SSTPCore", "SSTPKeychain"],
                path: "Sources/SSTPTunnel",
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // sysex の入口 1 本（`main.swift`）。product 名は従来どおり `SSTPTunnel`。
        .executableTarget(name: "SSTPTunnelSysex", dependencies: ["SSTPTunnelKit"],
                          path: "Sources/SSTPTunnelSysex",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // appex の入口 1 本（`Entry.swift`）。
        //
        // ★ `unsafeFlags` はルートパッケージでのみ許される（依存として使われる
        //   パッケージでは SwiftPM が拒否する）。このパッケージは常にルートなので通る。
        //   拒否されたときの退避策は計画 A §6 の表にある。
        //   `-application-extension` は「app extension で使えない API」を
        //   コンパイル時に弾くフラグ。`-e _NSExtensionMain` が実エントリポイント。
        .executableTarget(name: "SSTPTunnelAppex", dependencies: ["SSTPTunnelKit"],
                          path: "Sources/SSTPTunnelAppex",
                          swiftSettings: [.swiftLanguageMode(.v5),
                                          .unsafeFlags(["-application-extension"])],
                          linkerSettings: [
                              .unsafeFlags(["-Xlinker", "-e",
                                            "-Xlinker", "_NSExtensionMain"]),
                          ]),
        // ★ この 2 本は **#filePath 経由でテストが直接読む**データで、バンドル資源
        //   ではない。宣言しないと SwiftPM が「unhandled file」警告を出し続け、
        //   その中に**本当の取りこぼし**が紛れて見えなくなる。だから明示的に除外する。
        .testTarget(name: "SSTPCoreTests", dependencies: ["SSTPCore"],
                    exclude: ["Auth/Golden/secret-surface.api-golden.txt",
                              "Diagnostics/probe-type-names.txt"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPUITests", dependencies: ["SSTPUI", "SSTPCore", "SSTPApp"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        // テスト専用の一時キーチェーン（macOS のみ）。製品からは依存しない。
        .target(name: "SSTPTestSupport", path: "Tests/TestSupport",
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPKitTests", dependencies: ["SSTPKit", "SSTPCore", "SSTPKeychain", "SSTPTestSupport"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPKeychainTests", dependencies: ["SSTPKeychain", "SSTPCore", "SSTPTestSupport"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPTunnelTests", dependencies: ["SSTPTunnelKit"],
                    swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
