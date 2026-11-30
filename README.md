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

- SDK は GitLab の URL と版で参照します（`Package.swift`: `git@gitlab-local:ratran/sstp-sdk.git`、`exact: "0.1.0"`）。解決結果は `Package.resolved` に入っています。このリポジトリだけを取り出してビルドできます。
  - GitLab への SSH 接続が要ります。`gitlab-local` は `~/.ssh/config` の Host 名なので、別の Mac や CI でも同じ Host を設定してください。接続できず SwiftPM のキャッシュも無いときは、解決の段階で失敗します（黙って古い版を使うことはありません）。
  - `scripts/test.sh` と `scripts/build-app.sh` は、コミットされた `Package.resolved` の版だけでビルドします（食い違えば失敗します）。
  - **SDK の版を上げる手順**:
    1. SDK に新しいタグを付けて push する。
    2. 次の 3 か所の版を変える: `Package.swift`、`Tests/MacTestSupport/SDKLocation.swift` の `sdkVersion`、この README の版。
    3. `swift package resolve` を実行する。
    4. 書き換わった `Package.resolved` と一緒にコミットする。
  - **SDK を手元で直しながら試す**: `swift package edit sstp-sdk --path ../sstp-sdk` を使います（`Package.swift` は書き換えません。戻すときは `swift package unedit sstp-sdk`）。注意点が 3 つあります。
    - 編集中は SwiftPM が `Package.resolved` を作業木から外し、`Packages/` に symlink を作ります。**編集中はコミットしないでください**（unedit で戻ります）。
    - 編集が効くのは既定の `.build` だけです。`TEST_SCRATCH_PATH` や `build-app.sh`（`build/swiftpm`）では 0.1.0 のままビルドされます。
    - pin のテストには `SSTP_SDK_ROOT=../sstp-sdk` を渡してください（checkout ではなく手元の木を読ませるため。`scripts/test.sh` はその旨を表示します）。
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
  2. SwiftPM の checkout（`.build/checkouts/sstp-sdk`、`TEST_SCRATCH_PATH` を使うときはその下）。`Package.resolved` の revision と一致するものだけを使います（ビルドに使った木と別の版を読まない）。

ローカルの SoftEther（Docker）に対して、TLS から IPCP までの全段を通すテストもあります。`scripts/local-server/` で SoftEther を起動してから実行します。

```bash
scripts/local-e2e.sh
```

## 自動試験（インストール済みのアプリ、環境変数で実行）

`scripts/app-e2e.sh` が、アプリの VPN 構成を OS の道具（`scutil --nc`）で起動・停止し、トンネル内の DNS、経路、拡張のログを確かめます。出荷版の拡張そのものを試します（probe ビルドの拡張は有効化できないため）。

前提として、初回だけ次を手で行います。

1. アプリを `/Applications` に置いて起動する。
2. 経路が「VPN 内部」の接続先を保存し、1 回接続する。
   - 「すべて」だと T-04b が、「なし」だと T-04a が必ず FAIL になります。
   - 拡張の承認と VPN 構成の追加はここで求められます。
   - appex 版はパスワードもアプリで保存します。
3. アプリを終了する（アプリ側の自動再接続が試験と干渉するため）。
4. パスワードを login キーチェーンに入れる。

```bash
security add-generic-password -s sstp-test -a test -w
```

```bash
SSTP_TEST_PACKAGING=sysex SSTP_TEST_HOST=xxx.vpnazure.net SSTP_TEST_USER=test SSTP_TEST_KEYCHAIN_SERVICE=sstp-test SSTP_TEST_DNS_SERVER=10.255.170.254 scripts/app-e2e.sh
```

- **対象**: T-01、T-02、T-03、T-04a、T-04b、T-07、T-16、T-20。
- **T-16・T-20・T-07 の範囲**: 確かめるのは拡張と OS だけです。アプリは終了させているので、アプリ側の再接続や状態観測は対象外です。
- **sysex（Developer ID 版）**:
  - root 専用ファイルへのパスワードの書き込みに `sudo sstpcred` を使います。最初に sudo のパスワードを求められ、試験中は期限を延長し続けます。
  - T-07 では誤ったパスワードを一時的に入れ、終了時（中断時を含む）に正しい値へ戻します。戻せなかった場合は `RESTORE-FAILED` を出して終了コード 1 で終わります。
- **appex（App Store 版）**: パスワードはアプリのキーチェーンにあり、スクリプトからは書けません。そのため T-01 と T-07 は SKIP です。
- **SKIP になる項目**: T-04c、T-05、T-06 はアプリにその設定が無いので SKIP です。
- **同じ名前の構成**: 両方の版を入れて「SSTP Client」の構成が 2 つある場合は始めません。試さない版の構成を削除してください。
- **パスワードの渡し方**: パイプでだけ渡し、引数、環境変数、出力には出しません。
- **終了コード**: 0 は FAIL なし、1 は FAIL あり、2 は前提不足で未実施です。

## ビルド

```bash
scripts/build-app.sh
```

既定は Developer ID のシステム拡張版です。アプリ拡張版は `SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=dev` を付けてビルドします。各モードの詳細はスクリプトの冒頭にあります。
