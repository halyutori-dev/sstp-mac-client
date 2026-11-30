# SSTP Client for macOS（SSTP SDK 版）

macOS 用の SSTP VPN クライアントです。SSTP・PPP・認証・Packet Tunnel Provider・接続構成は、SSTP SDK（`sstp-sdk`）のものを使います。このリポジトリにあるのは macOS 固有の部分だけです。

| 部分 | 場所 |
|---|---|
| 画面（SwiftUI / AppKit）と UI 状態モデル | `Sources/SSTPApp`、`Sources/SSTPUI` |
| Provider の入口（Developer ID 配布のシステム拡張 / App Store 配布のアプリ拡張） | `Sources/SSTPTunnelSysex`、`Sources/SSTPTunnelAppex` |
| 開発用 CLI と root 専用の資格情報ツール | `Sources/sstpctl`、`Sources/sstpcred` |
| 配布用の Info.plist と entitlements、署名とバンドルの組み立て | `Resources/`、`scripts/build-app.sh` |

> これは `sstp-mac-client` を SDK 利用の形に作り直したものです。テストが終わったら `sstp-mac-client` をこれで置き換えます。

## SDK との関係

- SDK は隣のディレクトリ（`../sstp-sdk`）を path で参照します（`Package.swift`）。リポジトリを置き換えた後は、GitLab の URL（タグ）に切り替える予定です。
- Provider 本体は SDK の `SSTPTunnelKit` です（ObjC 名 `SSTPPacketTunnelProvider`）。
- 製品の識別子（拡張の bundle ID、App Group、keychain の service、root 専用ファイルの候補）は `SSTPMacIdentity` にあります（SDK は持ちません）。拡張は同じ値を自分の Info.plist から読みます: sysex は `SSTPRootCredentialDirectories`、appex は `SSTPKeychainAccessGroup` / `SSTPKeychainService`。値は既存の資格情報を見つけるためのものなので変えません（golden と plist の一致は `MacIdentityPinTests`、ビルド時の検査は `build-app.sh` の preflight）。
  - 入口の 2 ターゲットは、どちらもこれを principal class にします。
  - システム拡張版は root 専用ファイルの lane を、アプリ拡張版は Data Protection Keychain の lane を使います。
- VPN 構成（providerConfiguration）のキーは、SDK の `SSTPProviderConfiguration` で組み立てて読みます（`TunnelController.providerConfiguration(for:lane:)`。分離前の辞書との一致は golden テストで固定）。例外は開発用の診断 probe（`VPNTunnelProbe`）で、構成が無いときだけ診断用の固定構成を手書きします。
- 自動再接続はアプリ側（`SessionCoordinator`）が行います。Provider 側の自動再接続は有効にしません（`AppSDKContractPinTests` が固定）。

## テスト

```bash
scripts/test.sh
```

`swift test` とシェルスクリプトのテストが走ります。

- アプリ側と、アプリと SDK の契約を固定する pin（`Tests/SSTPMacPinTests`）が含まれます。分離前に SDK の whole-tree pin がアプリも見ていた検査（本番 keychain scope を使わない、注入不能な RNG が無い、など）は、アプリの木に対して `AppWholeTreePinTests` で同じことを確かめます。
- pin は SDK のソースを次の順で探します。見つからなければ失敗します。
  1. 環境変数 `SSTP_SDK_ROOT`（指定したのに SDK でなければ失敗し、ほかの候補へは落ちない）
  2. 隣の `../sstp-sdk`
  3. SwiftPM の checkout

ローカルの SoftEther（Docker）に対して、TLS から IPCP までの全段を通すテストもあります。`scripts/local-server/` で SoftEther を起動してから実行します。

```bash
scripts/local-e2e.sh
```

## ビルド

```bash
scripts/build-app.sh
```

既定は Developer ID のシステム拡張版です。アプリ拡張版は `SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=dev` を付けてビルドします。各モードの詳細はスクリプトの冒頭にあります。
