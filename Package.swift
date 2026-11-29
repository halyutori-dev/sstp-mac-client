// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SSTPClient",
    platforms: [.macOS(.v14)],
    products: [
        // プロトコルコア。NetworkExtension を import しない（W1-1 の pin で強制）。
        .library(name: "SSTPCore", type: .static, targets: ["SSTPCore"]),
        .library(name: "SSTPCredentialBrokerSupport", type: .static, targets: ["SSTPCredentialBrokerSupport"]),
        // UI 状態モデル。AppKit / SwiftUI を import しない（W4-1 の pin で強制）。
        // swift test で純関数として検証できることが、この分離の目的。
        .library(name: "SSTPUI", type: .static, targets: ["SSTPUI"]),
        // 開発専用の CLI ハーネス。製品バンドルには入れない（W3-1 の pin で強制）。
        .executable(name: "sstpctl", targets: ["sstpctl"]),
        // System キーチェーンに拡張用の資格情報を置く管理ツール。root で実行する。
        // 製品バンドルには入れない（sstpctl と同じ扱い）。
        .executable(name: "sstpcred", targets: ["sstpcred"]),
        // GUI 本体。`scripts/build-app.sh` が .app バンドルに包む。
        .executable(name: "SSTPApp", targets: ["SSTPApp"]),
        // Gate A の per-user Credential Agent。通常の production credential
        // lane では選択されず、明示 probe のみが DP Keychain/reference を測る。
        .executable(name: "SSTPCredentialAgent", targets: ["SSTPCredentialAgent"]),
        .executable(name: "SSTPCredentialBroker", targets: ["SSTPCredentialBroker"]),
        // NetworkExtension のシステム拡張。バンドルへ入れる際に
        // `com.ratrun.sstpclient.tunnel` へリネームされる（実行ファイル名 = bundle ID が必須）。
        .executable(name: "SSTPTunnel", targets: ["SSTPTunnel"]),
    ],
    targets: [
        .target(name: "SSTPCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        // Security.framework を凍結 Core から分離し、Agent/Provider 専用にする。
        .target(name: "SSTPCredentialAgentSupport",
                dependencies: ["SSTPCore"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SSTPCredentialBrokerSupport",
                dependencies: ["SSTPCore"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SSTPUI", dependencies: ["SSTPCore"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "sstpctl", dependencies: ["SSTPCore"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // ★ SSTPCore 依存を足した理由: 資格情報ファイルの候補パスと App Group の
        //   識別子を**単一の正**（SSTPCore.CredentialFilePaths / AppGroup）から取るため。
        //   書き手（このツール）と読み手（拡張）が別々にパスを持つと、書いた場所と
        //   読む場所が食い違って「資格情報が無い」に見える壊れ方をする。
        .executableTarget(name: "sstpcred", dependencies: ["SSTPCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "SSTPApp", dependencies: ["SSTPCore", "SSTPUI", "SSTPCredentialAgentSupport"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "SSTPCredentialAgent",
                          dependencies: ["SSTPCore", "SSTPCredentialAgentSupport", "SSTPCredentialBrokerSupport"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // Gate B's global LaunchDaemon broker. It has no restricted
        // NetworkExtension or Keychain entitlement and carries no secrets.
        .executableTarget(name: "SSTPCredentialBroker",
                          dependencies: ["SSTPCredentialBrokerSupport"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // SSTPCore に依存する。プロトコルのロジックは v6 の SSTPCore 側に置き、
        // このターゲットは NE への薄いグルーに保つ（下の v5 の理由と同じ方針）。
        //
        // ★ **このターゲットだけ language mode v5**。NetworkExtension SDK は並行性注釈を
        //   持たず、`startTunnel(options:)` の override は v6 では
        //   （async 形でも completion-handler 形でも）region-based isolation checker が
        //   「理解できないパターン」としてコンパイラ内部エラーを出す。ここは SDK への
        //   薄いグルー 2 ファイルで、自前の並行性ロジックを持たない。
        //   **SSTPCore / SSTPUI / SSTPApp は v6 のまま**で、不変条件は一切緩めていない。
        //   本物の provider を入れる際は、ロジックは v6 の SSTPCore 側に置き、
        //   このターゲットは呼び出すだけに保つ。
        .executableTarget(name: "SSTPTunnel",
                          dependencies: ["SSTPCore", "SSTPCredentialAgentSupport", "SSTPCredentialBrokerSupport"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // ★ この 2 本は **#filePath 経由でテストが直接読む**データで、バンドル資源
        //   ではない。宣言しないと SwiftPM が「unhandled file」警告を出し続け、
        //   その中に**本当の取りこぼし**が紛れて見えなくなる。だから明示的に除外する。
        .testTarget(name: "SSTPCoreTests",
                    dependencies: ["SSTPCore", "SSTPCredentialAgentSupport", "SSTPCredentialBrokerSupport"],
                    exclude: ["Auth/Golden/secret-surface.api-golden.txt",
                              "Diagnostics/probe-type-names.txt"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPUITests", dependencies: ["SSTPUI", "SSTPCore", "SSTPApp"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "SSTPTunnelTests", dependencies: ["SSTPTunnel"],
                    swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
