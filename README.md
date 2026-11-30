# sstp-sdk

macOS と iOS で使える SSTP（MS-SSTP）VPN クライアントの SDK です。SSTP、PPP（LCP/IPCP）、MS-CHAPv2、Crypto Binding を純 Swift で実装しています。TLS は Network.framework を使い、トンネルは `NEPacketTunnelProvider` で張ります。外部の Swift パッケージには依存しません。

> このリポジトリは、macOS 版クライアント（`sstp-mac-client`）の App Store 系統から分岐したものです。macOS アプリとその配布用スクリプトもまだ同居しており、SDK 本体との分離は今後の作業です。

## SDK のライブラリ

| product | 役割 | 主な型 |
|---|---|---|
| `SSTPCore` | SSTP・PPP・認証・暗号。経路と DNS の導出、再接続の判断 | `SSTPSessionDriver`、`NWTLSTransport`、`CustomRoutePlan`、`TunnelNetworkPlan`、`TunnelReconnectPlanner` |
| `SSTPKeychain` | パスワードを Data Protection Keychain に保存し、`passwordReference` で解決する | `KeychainCredentialStore`、`KeychainScope` |
| `SSTPTunnelKit` | Packet Tunnel Provider 本体（ObjC 名 `SSTPPacketTunnelProvider`）。継承しない | `PacketTunnelProvider` |
| `SSTPKit` | アプリ向けの接続管理 API | `SSTPEnvironment`、`SSTPConfiguration`、`SSTPVPNManager`、`SSTPCredentialStore`、`SSTPConnectionWatcher` |

## できること

- 宛先 CIDR を指定する Split Tunnel と、ドメインを指定する Split DNS。構成は fail-closed で検証し、0.0.0.0/0 相当の範囲や、トンネル外の DNS サーバは拒否する。
- 確立後に切れたセッションを Provider 内で自動的に張り直す（最大 5 回）。認証拒否（691）、資格情報の読み出し失敗、構成の誤りでは張り直さない。
- 識別子（Extension の bundle ID、keychain の access group と service）はホストアプリが渡す。SDK には埋め込まない。
- VPN の構成（providerConfiguration）には秘密もユーザー名も入れない。

制限は次のとおり。

- IPv4 のみ。
- 認証は MS-CHAPv2 のみ。
- iOS Simulator では VPN が動かない（`NETunnelProviderManager` が `IPC failed` を返す）。

## iOS アプリへの組み込み

手順の詳細は [`Samples/iOS/README.md`](Samples/iOS/README.md) にあります。

1. アプリのターゲットに `SSTPKit` を、Packet Tunnel Extension のターゲットに `SSTPTunnelKit` をリンクする。
2. Extension の Info.plist で `NSExtensionPrincipalClass = SSTPPacketTunnelProvider` を指定する。リンクの錨として `_ = PacketTunnelProvider.self` を参照するファイルを 1 つ置く。
3. アプリと Extension の両方の Info.plist に `SSTPKeychainAccessGroup` と `SSTPKeychainService` を書く。アプリには `SSTPTunnelBundleIdentifier` も書く。
4. アプリと Extension の両方に、entitlement の `packet-tunnel-provider` と `keychain-access-groups` を付ける。

```swift
let manager = SSTPVPNManager(environment: try SSTPEnvironment(infoDictionary: Bundle.main.infoDictionary))
let config = SSTPConfiguration(displayName: "OVC", host: "vpn.example.net", username: user,
                               routing: .custom(included: ["10.255.0.0/16"], excluded: []))
var secret = Array(password.utf8)
try manager.credentials.setPassword(&secret, for: config)   // バッファは戻る前にゼロ消去される
try await manager.save(config)
try await manager.connect(config.id)
```

## テスト

```bash
scripts/test.sh
```

上のコマンドで次がまとめて走ります。

- `swift test`（macOS）
- SDK の iOS 向けビルド
- iOS Simulator での単体テスト
- シェルスクリプトのテスト

個別に走らせるには次のスクリプトを使います。

| スクリプト | 内容 |
|---|---|
| `scripts/test-ios-build.sh` | SDK の 4 ライブラリを iOS 向けにビルドする |
| `scripts/test-ios-sim.sh` | 単体テストを iOS Simulator で実行する（XcodeGen が必要） |
| `scripts/local-e2e.sh` | Docker の SoftEther に対して、TLS から IPCP までの全段を通す |

実機テストの手順と結果は [`docs/sdk-ios-device-test.md`](docs/sdk-ios-device-test.md) にあります。設計の背景は `docs/` 以下を参照してください。
