# SSTP SDK — iOS サンプル

SDK（`SSTPKit` / `SSTPTunnelKit`）を組み込んだ最小の iOS アプリと Packet Tunnel 拡張です。

## 構成

| ターゲット | 役割 | SDK の利用 |
|---|---|---|
| `SSTPSample`（アプリ） | 構成の入力・保存、パスワードの保存、接続と切断、疎通確認 | `SSTPKit`（`SSTPVPNManager`、`SSTPCredentialStore`、`SSTPConfiguration`） |
| `SSTPSampleTunnel`（appex） | SDK の provider（`SSTPPacketTunnelProvider`）をそのまま principal class にする。継承しない。keychain の scope は Info.plist で渡す | `SSTPTunnelKit` |

識別子（チーム ID、bundle ID、keychain access group）はソースに書きません。`Config/Local.xcconfig` に置き、ビルド設定から Info.plist と entitlements へ展開します。

## ビルドと実機への導入

1. Xcode → Settings → Accounts に、開発チームの Apple Account でサインインする。
2. `Config/Local.xcconfig` を用意する（雛形は `Config/Local.xcconfig.example`）。
3. プロジェクトを生成し、実機向けにビルドする。

   ```bash
   cd Samples/iOS && xcodegen generate
   ```

   ```bash
   xcodebuild -project SSTPSample.xcodeproj -scheme SSTPSample -destination 'id=<UDID>' -derivedDataPath build/dd -allowProvisioningUpdates build
   ```

   初回のビルドで Xcode の自動署名が App ID（`<接頭辞>.sstpsample` と `.tunnel`）を登録し、Network Extensions と Keychain Sharing を有効にした開発用プロファイルを作ります。
4. 導入して起動する。

   ```bash
   xcrun devicectl device install app --device <UDID> build/dd/Build/Products/Debug-iphoneos/SSTPSample.app
   ```

## 使い方

1. ホスト（例: `xxx.vpnazure.net`）、ユーザー名、パスワードを入れて「保存」を押す。初回は iOS が VPN 構成の追加を確認します。
2. 「接続」を押し、状態が `connected` になるのを待つ。
3. 「疎通確認」に、トンネル内の宛先（例: SoftEther SecureNAT の DNS `10.255.170.254`、ポート 53）を入れて確認する。
4. 宛先 CIDR を指定する場合は「経路」で Split Tunnel を有効にし、CIDR（例: `10.255.0.0/16`）と、必要なら Split DNS のドメインを入れる。

パスワードは Data Protection Keychain（このデバイスだけ・最初のロック解除後に読める）に保存され、VPN 構成には永続参照だけが入ります。
