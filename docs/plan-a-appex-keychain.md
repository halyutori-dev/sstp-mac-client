# 計画 A: App Store 配布 + appex + キーチェーン保存 — 実装・テスト計画

作成 2026-09-08。**この文書は Opus / Sonnet 級のモデルが単独で実行できるように書いてある。**
読み手は本リポジトリを初めて開く前提。曖昧な判断は残さず、判断が要る箇所はこの文書が決めている。
この文書に無い判断が必要になったら、推測で進めず作業を止めて利用者に聞くこと。

> **2026-09-12 追記**: この計画の §2.5/§2.6（ファイル型 login キーチェーン、保存トグル、
> `ProfileCommitTransaction`、`kSecMatchSearchList`）は 2026-09-09 以降の Data Protection
> 方式で置き換えられた。現行は `docs/appstore-credential-implementation.md` を正とする。
> 本文（以下）は書き換えず、履歴としてそのまま残す。

---

## 0. 目的・スコープ・用語

### 目的

Windows 標準 SSTP クライアントと同じく、**パスワードを暗号化された保管場所（利用者の
login キーチェーン）に保存し、GUI から接続できる**状態にする。現行 v22 は root 専用の
平文ファイル（rootFile）を `sudo sstpcred --install-file` で置く方式で、暗号化保存と GUI 保存を
持たない（`docs/limitations.md` 「現行 rootFile の制限」）。

### 用語

| 語 | 意味 |
|---|---|
| **sysex** | システム拡張。現行 v22 の形。`Contents/Library/SystemExtensions/*.systemextension`。root で動く。Developer ID 配布向け |
| **appex** | アプリ拡張（App Extension）。`Contents/PlugIns/*.appex`。**利用者権限**で動く。App Store 配布向け |
| **provider** | `PacketTunnelProvider`（`Sources/SSTPTunnel/PacketTunnelProvider.swift`）。sysex でも appex でも同じクラスを使う |
| **lane / 経路** | 拡張がパスワードをどこから得るか。型は `SSTPCore.CredentialStrategy` |
| **rootFile** | 現行 lane。`/var/root/...` の 0600 平文ファイル |
| **keychainReference** | 本計画で追加する lane。アプリが login キーチェーンに保存した項目の**永続参照**を `NETunnelProviderProtocol.passwordReference` に載せ、appex がそれを解決する |
| **一時キーチェーン** | テスト専用に `SecKeychainCreate` で temp dir に作るファイル型キーチェーン。login キーチェーンには触れない |
| **pin テスト** | ソースを文字列走査して不変条件を固定するテスト（例 `Tests/SSTPCoreTests/Diagnostics/CredentialPathPinTests.swift`）。実装を変えると赤になるので、**同じ change set で pin も更新する** |
| **利用者ゲート** | この Mac からは自動化できず、利用者（リポジトリ所有者）の操作が要る作業 |

### スコープ

含む:
1. `keychainReference` lane（SSTPCore / App / provider）
2. プロファイル編集画面でのパスワード入力・保存・削除
3. appex パッケージング（`build-app.sh` の `SSTP_PACKAGING=appex`）と App Store 向け署名モードの**枝**（署名そのものは利用者ゲート）
4. 3 層のテスト（`swift test` / シェルテスト / 署名済みセルフテスト）と実機ゲートの手順書
5. docs の同期

含まない（別計画）: IPv6、EAP、HTTP プロキシ、on-demand、OS ユーザーごとの分離、ログイン項目。
sysex（Developer ID）の出荷経路は**残す**。本計画は appex を追加するもので、sysex を消さない。

### 実行時の規律（リポジトリの既定に従う）

* `~/.claude/CLAUDE.md` の 11 ステップ（TDD → `/self-audit` → `/audit-loop`）。本計画は
  **FULL モード**（「実装」「セキュリティ」「認証」を含む）。
* テストは `bash scripts/test.sh` で回す（`swift test` の scratch 問題を吸収している）。
  素の `swift test` が `missing required module 'SwiftShims'` で死ぬときは
  `TEST_SCRATCH_PATH=/tmp/sstp-test bash scripts/test.sh`。
* 秘密（パスワード）は `String` にしない。`[UInt8]` か `SecretBytes` で持ち、使い終わったらゼロ消去。
  ログ・エラー文・テスト名に値を出さない。テストの秘密値は `synthetic-pw-DO-NOT-LEAK` 系の合成値だけ。
* 文書の散文に `VERDICT:` / `RESOLUTION:` という字面を書かない（出荷ゲートが記録不正として止める。
  `docs/security-measurements.md` 冒頭の規約）。

---

## 1. 実測済みの事実（再測定不要）

2026-09-08、この Mac（macOS 26.5、Xcode 26.6、Swift 6.3.3）で実測した。計画はこれを前提にする。

| # | 事実 | 根拠 |
|---|---|---|
| F1 | 非署名プロセス（`swift test` と同じ立場）から `SecKeychainCreate` で一時キーチェーンを作り、`kSecUseKeychain` 指定で `SecItemAdd`（`kSecReturnPersistentRef`）→ `kSecValuePersistentRef` だけで `SecItemCopyMatching` → `SecKeychainDelete` が**全部 status 0** で通る | 実測 |
| F2 | ファイル型キーチェーンでは `kSecAttrAccessGroup` は**黙って無視される**（status 0 だが属性は nil）。⇒ `swift test` では access group の意味論は検証できない | 実測 |
| F3 | 非署名プロセスで `kSecUseDataProtectionKeychain` は −34018（entitlement 無し） | 実測 |
| F4 | `keychain-access-groups` entitlement を ad-hoc / Apple Development で**素の Mach-O** に付けると exec 時に SIGKILL（exit 137）。provisioning profile を埋め込める **.app バンドル**でしか動かない | 実測 3 通り |
| F5 | `swiftc -application-extension` フラグは存在し、`-Xlinker -e -Xlinker _NSExtensionMain` でのリンクが通る（`LC_MAIN` あり、`_NSExtensionMain` は Foundation.tbd から解決） | 実測 |
| F6 | この Mac の署名 ID: `Developer ID Application: RYOSUKE KATO (2U5G544JTD)` のみがチーム 2U5G544JTD。**Apple Development / Apple Distribution の 2U5G544JTD 用証明書は無い** | `security find-identity -v -p codesigning` |
| F7 | sysex（root）から `passwordReference` を解決すると −25300（`errSecItemNotFound`）。root と利用者のキーチェーン領域が違う | `docs/gui.md` 「潰れた経路 1」 |
| F8 | 現行の app / tunnel entitlements（distribution・development の両方）は `keychain-access-groups = 2U5G544JTD.com.ratrun.sstpclient` を既に持つ | `Resources/SSTPApp/app.entitlements:47` ほか |
| F9 | `scripts/test.sh` は実行テスト件数の下限 `FLOOR`（既定 22）を assert する。件数が増える方向は問題ない | `scripts/test.sh:5` |
| F10 | **`./scripts/build-app.sh`（adhoc）はこの Mac では `--verify-symbols` で exit 137 になり失敗する。** adhoc 署名のまま制限付き entitlement（NE・`system-extension.install`・`keychain-access-groups`）を付けたバイナリを実行すると F4 と同じ理由で殺される。Developer ID 用 profile は main checkout の `tmp/` にあり、`SSTP_PROFILE_DIR=/Users/hal-macbookpro-2021/Development/sstp-mac-client/tmp ./scripts/build-app.sh` なら devid モードで exit 0（出荷ゲートも rc=0、`--verify-symbols` PASS） | WP0 実測 2026-09-08 |
| F11 | WP0 ベースライン: `TESTS_EXECUTED=554 TESTS_FAILED=0`。devid ビルドの成果物は 9 ファイル（`build/.wp0-layout.txt`） | WP0 実測 2026-09-08 |
| F12 | **devid（Developer ID + 有効な `keychain-access-groups` + 埋め込み profile）で署名した sysex アプリでも、ファイル型 login キーチェーンの項目は `kSecAttrAccessGroup` を返さない**（`--keychain-selftest` は adhoc と同じ `SKIPPED` / exit 3）。F2 は一時キーチェーンに限らない。`kSecUseDataProtectionKeychain` を使わない限り属性は付与も返却もされない。⇒ L3 の「属性に group が入る」オラクルはファイル型キーチェーンでは成立せず、appex から読めるかは U2（実機）でしか決まらない。dev / appstore 署名での挙動はこの Mac では測れない（F6） | WP5 実測 2026-09-08 |

F10 の帰結（決定）: sysex のビルドオラクルは **devid モード**（上の `SSTP_PROFILE_DIR` 付き）で取る。
appex は Developer ID profile で署名できないので adhoc で組む必要があり、WP4 で `build-app.sh` の adhoc モードを
「認可されない entitlement を除いた entitlements で署名し、署名後検証もその**不在**を検査する」形に変える。
**WP4 実測（2026-09-08）: 3 キーでは足りず `com.apple.security.app-sandbox` も落とす必要があった** — ad-hoc + sandbox では
`--verify-symbols` が全項目 OK を印字したあと exit で固まる（SIGKILL ではなくハング）。よって adhoc で落とすのは 4 キー
（adhoc は「GUI の見た目確認用」と script 冒頭で宣言されているので、制限付き entitlement を持つ意味が無い）。
`--verify-symbols` はどのモードでも実行する。

### 未検証の前提（実装前に確認する / 実機でしか決まらない）

| # | 前提 | 確認方法 | 確認する WP |
|---|---|---|---|
| U1 | macOS の NE **appex** は Mac App Store 配布のアプリでのみ許可され、Developer ID 配布では sysex が必須 | **確認済み（2026-09-08）**。Apple TN3134 の macOS 行: app extension = 「App Store only」、system extension = 制限なし。原文と URL は §7。追加確認は不要 | — |
| U2 | appex（利用者権限・sandbox）が、同じ team の sandboxed アプリが `kSecAttrAccessGroup` 付きで作った login キーチェーン項目を `passwordReference` 経由で読める | **実機でしか決まらない**（F7 の対になる測定）。provider は失敗時に `OSStatus` を名指しでログする | WP7（利用者ゲート） |
| U3 | appex の Info.plist で `NSExtensionPrincipalClass` に `@objc(名前)` で固定した ObjC クラス名を指定して pluginkit がロードする | 実機。ビルド時は `nm` でクラスシンボルの存在を確認する（§4 WP4 のオラクル） | WP7 |

`kSecAttrAccessible` は**付けない**（決定）。これは data-protection キーチェーン用の属性で、本計画の保管先はファイル型の
login キーチェーンであり（F3）、appex は利用者がログインしている間しか動かないので必要もない。
`KeychainCredentialStore.swift` に `kSecAttrAccessible` が現れないことを pin する（WP1）。

---

## 2. 設計（決定事項。変えない）

### 2.1 パッケージング二重化

```
Package.swift
  SSTPTunnelKit   (.target,           path: Sources/SSTPTunnel, exclude: ["main.swift"])  ← provider 本体。v5 モード
  SSTPTunnelSysex (.executableTarget, path: Sources/SSTPTunnelSysex)  ← main.swift 1 本。product 名は従来どおり "SSTPTunnel"
  SSTPTunnelAppex (.executableTarget, path: Sources/SSTPTunnelAppex)  ← Entry.swift 1 本。-e _NSExtensionMain
```

* provider のソースは **`Sources/SSTPTunnel/` に置いたまま**にする（pin テスト 6 本がこのパスを文字列走査している。
  `grep -rn 'Sources/SSTPTunnel/' Tests` で一覧できる）。
* `PacketTunnelProvider` に `@objc(SSTPPacketTunnelProvider)` を付け、sysex の `NEProviderClasses` と appex の
  `NSExtensionPrincipalClass` の両方で `SSTPPacketTunnelProvider` を指す。モジュール名に依存させない。
* `Tests/SSTPTunnelTests` の `@testable import SSTPTunnel` → `SSTPTunnelKit`。`Package.swift` の testTarget 依存も同じ。
* 実行ファイル名・bundle ID は据え置き: sysex 実行ファイル `com.ratrun.sstpclient.tunnel`、appex bundle ID も
  `com.ratrun.sstpclient.tunnel`（アプリ `com.ratrun.sstpclient` を接頭辞に持つので appex の規則を満たす）。
* **CFBundleVersion を 22 → 23 に上げる**（`Resources/SSTPApp/Info.plist`、`Resources/SSTPTunnel/Info.plist`、新設
  `Resources/SSTPTunnelAppex/Info.plist` の 3 つ）。理由: sysex の `NEProviderClasses` 値が変わり、OS は同版の sysex を
  入れ替えない（`scripts/build-app.sh` 「拡張のバージョン」節）。

### 2.2 `build-app.sh` の新しい入力

| 環境変数 | 値 | 意味 |
|---|---|---|
| `SSTP_PACKAGING` | `sysex`（既定）/ `appex` | 拡張の形。appex では `Contents/PlugIns/com.ratrun.sstpclient.tunnel.appex` を組み、`Contents/Library/SystemExtensions` は作らない |
| `SSTP_SIGN` | 既存 `devid` / `adhoc` に加え **`dev`** / **`appstore`** | `dev` = Apple Development 証明書 + 開発 profile（ローカル実機用、配布不可、出荷ゲートは skip）。`appstore` = Apple Distribution 証明書 + App Store profile + `productbuild` で .pkg（出荷ゲート適用） |
| `SSTP_ENTITLEMENTS` | 既存 `distribution` / `development` に加え **`appstore`** | `Resources/SSTPApp/app-appstore.entitlements` と `Resources/SSTPTunnelAppex/appex.entitlements` を使う |

組合せの規則（`build-app.sh` が最初に検査して違反は `die`）:

* `SSTP_PACKAGING=appex` は `SSTP_ENTITLEMENTS=appstore` **のみ**。`SSTP_SIGN` は `adhoc` / `dev` / `appstore`。
* `SSTP_PACKAGING=sysex` は従来どおり（`appstore` entitlements / `appstore` 署名は拒否）。
* appex では `--verify-symbols` の実行は従来どおり行う。sysex 版の検査（`systemextensionsctl list` の版比較、
  `NEMachServiceName` 検査）は **appex では行わない**。

profile ファイル名（`PROFILE_DIR` は既存の `SSTP_PROFILE_DIR`、既定 `tmp/`）:

| モード | app | 拡張 |
|---|---|---|
| `dev` | `SSTPClient_Dev.provisionprofile` | `SSTPClient_Tunnel_Dev.provisionprofile` |
| `appstore` | `SSTPClient_AppStore.provisionprofile` | `SSTPClient_Tunnel_AppStore.provisionprofile` |

### 2.3 アプリが自分の形を知る方法

`build-app.sh` が app の `Info.plist` に `SSTPPackaging` = `sysex` / `appex` を書き込む（`plutil -replace`）。
アプリ側は新設 `Sources/SSTPApp/AppPackaging.swift`:

```swift
enum AppPackaging: String { case sysex, appex
    /// Info.plist に無い・壊れている → sysex（現行の挙動を黙って変えない）
    static var current: AppPackaging { ... }
}
```

appex のとき: `SystemExtensionInstaller` の UI（設定画面「インストール / 有効化」「無効化」）を出さず、
起動時の `installer.refreshInstalledState()` も呼ばない。既定 lane は `keychainReference`。
sysex のとき: 現行どおり（既定 lane は `rootFile`）。

### 2.4 `CredentialStrategy` の変更（`Sources/SSTPCore/CredentialStrategy.swift`）

```swift
case keychainReference = "keychain-reference"   // 追加
public static let availableCases: [CredentialStrategy] = [.rootFile, .keychainReference]
```

* `resolve(configuration:)`: 明示扱いにするのは `.rootFile` と `.keychainReference` の 2 つ。
  それ以外（legacy / 未知 / 欠損）は従来どおり `.rootFile` へ `wasExplicit=false` で倒す。
* `closesCrossUserBoundary`: `.keychainReference` は **true**（login キーチェーンは OS ユーザー単位）。
* `worksWithoutLoggedInUser`: `.keychainReference` は **false**。
* `displayName`: 「ログインキーチェーン（appex）」（Codex 第三者監査 round 2 指摘 3 で変更。
  「このユーザーのみ」は U2 未測定の断定だったため）。

### 2.5 キーチェーン項目の形（アプリと appex の**唯一の正**）

新設 `Sources/SSTPKeychain/KeychainCredentialStore.swift`。**新しいライブラリターゲット `SSTPKeychain`**（`import Security` と
`import SSTPCore`（`AppGroup.identifier` のため）のみ。NetworkExtension / AppKit は import しない）に置く。
SSTPCore には置かない: `DevHarnessPinTests.testProductModuleReadsNoKeychainAndMintsNoPAPConsent` が
「SSTPCore は Keychain を直接呼ばない」を pin しており、この不変条件は守る（WP1 実施時に確定した決定）。
`SSTPApp` と拡張ターゲットが `SSTPKeychain` に依存する。テストは `Tests/SSTPKeychainTests/`（新 testTarget）。

| 属性 | 値 |
|---|---|
| `kSecClass` | `kSecClassGenericPassword` |
| `kSecAttrService` | `"com.ratrun.sstpclient.vpn"`（既存 `VPNCredentialStore.service` と同じ文字列。定義はこのファイルへ移し、`VPNCredentialStore` は削除する） |
| `kSecAttrAccount` | **`profile.id.uuidString`**（username ではない。同じ username の別接続先を区別し、username 変更で孤児を作らない） |
| `kSecAttrGeneric` | username の UTF-8 バイト（provider が `proto.username` と照合するため） |
| `kSecAttrLabel` | `"SSTP Client – <username>"`（Keychain Access での可読性のみ。照合には使わない。WP1 で接続名ではなく username に確定 — `store` は接続名を受け取らず、接続名の変更で label が古くなる drift を避ける） |
| `kSecAttrAccessGroup` | `AppGroup.identifier`（production のみ。一時キーチェーンでは付けない。F2） |
| `kSecValueData` | パスワードのバイト列 |

API（すべて `static`。秘密は `[UInt8]` で受け、戻る前に呼び出し側のバッファをゼロ消去）:

```swift
public struct KeychainScope: Sendable {
    /// nil = 既定の検索リスト（production）。テストは一時キーチェーンを渡す。
    public var keychain: SecKeychain?
    /// production は AppGroup.identifier。一時キーチェーンでは nil。
    public var accessGroup: String?
    public static let production = KeychainScope(keychain: nil, accessGroup: AppGroup.identifier)
}
public enum KeychainCredentialStore {
    public static func store(profileID: UUID, username: String, secret: inout [UInt8],
                             scope: KeychainScope) throws -> Data          // 永続参照。既存は削除→追加で置き換え
    public static func persistentReference(profileID: UUID, scope: KeychainScope) throws -> Data?
    /// UI の「保存済み」表示にだけ使う。`try?` で全エラーを false に読み替えるので
    /// **検証には使わない**（Codex 第三者監査 round 2 指摘 2）。
    public static func hasCredential(profileID: UUID, scope: KeychainScope) -> Bool
    /// 検証用。確認そのものが失敗したら throw する（fail-closed）。
    public static func credentialExists(profileID: UUID, scope: KeychainScope) throws -> Bool
    /// `SecItemDelete` の status を確認し、削除後に残存を再確認する
    /// （Codex 第三者監査 round 2 指摘 2 で throws に変更）。
    public static func delete(profileID: UUID, scope: KeychainScope) throws
    /// provider 用。username 不一致・不在・空は名指しの error。値はログに出さない。
    public static func resolve(persistentReference: Data, expectedUsername: String,
                               scope: KeychainScope) throws -> (username: String, secret: [UInt8])
}
public enum KeychainCredentialError: Error, Equatable {
    case notFound, empty, usernameMismatch(expectedLength: Int, foundLength: Int),
         status(OSStatus, operation: String), noPersistentReference,
         notDeleted   // delete 後も項目が残っていた（round 2 指摘 2）
}
```

`resolve` の照合: `kSecReturnAttributes` + `kSecReturnData` を同時に取り、`kSecAttrGeneric` を
`expectedUsername` の UTF-8 と比較。不一致なら秘密をゼロ消去して `usernameMismatch`。

### 2.6 アプリ側の配線

* `ProfileEditorSheet` の 2 ページ目を lane で分岐:
  * `keychainReference`: `SecureField("パスワード")` + `Toggle("パスワードをキーチェーンに保存する")`
    （既定 **on**。off で保存すると保存済みパスワードは削除され、接続時に「保存されていません」で止まる）+
    既存項目があるときは「保存済み（更新するには入力）」表示と `Button("保存したパスワードを削除")`。
    「この接続先を保存」で **プロファイル保存 → その profileID でキーチェーン保存** の順に行う。
    入力バッファは保存直後にゼロ消去し、`@State` の文字列も空にする。
    後段（キーチェーン保存）が失敗したら前段（プロファイル保存）を巻き戻す
    （`ProfileCommitTransaction`。Codex 第三者監査 round 2 指摘 1）: 既存プロファイルは
    シートを開いた時点の値で再度保存、新規プロファイルは
    `SessionCoordinator.removeProfile(id:)`（新設。選択とは独立、キーチェーンには触れない）
    で消す。巻き戻し自体の失敗も区別して表示し、どちらの失敗でもシートは閉じない。
  * `rootFile`: 現行の sudo コマンド案内をそのまま残す。
* `SessionCoordinator.removeSelectedProfile()`: 削除する profileID の項目を `KeychainCredentialStore.delete`
  する（throws。Codex 第三者監査 round 2 指摘 2 — status を確認し、削除・確認そのものの失敗を区別して表示）。
* `TunnelController.connect`: lane が `.keychainReference` のとき
  `KeychainCredentialStore.persistentReference(profileID:)` を取り、nil なら
  `throw Failure.start("パスワードが保存されていません")`。取れたら `proto.passwordReference = ref`。
  それ以外の lane は従来どおり `proto.passwordReference = nil`。**代入箇所は「nil 代入 1 箇所 + 参照代入 1 箇所」**。
* `SessionCoordinator.startSession` の catch: エラー文が「パスワードが保存されていません」を含むとき
  `store.failed(.unexpected(detail: <その理由文>))` で描き（理由文はそのまま画面に出る）、`beginEditingSelectedProfile(startingAt: .credential)` で
  2 ページ目を開く。**WP2 実施時の決定**: `TunnelStore` に `configBlocked(reason:)` ミューテータは存在せず、それを足すのは凍結面 `SSTPUI` の
  契約変更になるので行わない。既存の `TunnelUIError.configurationBlocked` は「macOS が VPN 構成の追加を許可しませんでした」という
  別症状の文言なので流用しない。
* `CredentialSetupInstructions.command / explanation / logLine`（`Sources/SSTPApp/ProfileEditorSheet.swift` 末尾の enum）に
  `.keychainReference` 分岐を足す。文言は次で固定（テストの期待値もこの文字列）:
  * `command`: `"（この画面で保存します。ターミナル操作は不要です）"`
  * `explanation`: `"パスワードはこの Mac のログインキーチェーンに保存されます。設計上このユーザーだけが読める領域ですが、別の OS ユーザーから読めないことは実機で測定中です。接続のたびにアプリが拡張へ参照を渡します。"`
    （最終 self-audit で修正: 当初の「このユーザーだけが読めます」は U2 未測定の断定だったので、`SettingsView` と同じ非断定の文言に揃えた）
  * `logLine`: `"資格情報はログインキーチェーンの保存項目から拡張が読みます。"`

### 2.7 provider 側の配線（`Sources/SSTPTunnel/PacketTunnelProvider.swift`）

`startTunnel` の guard を次に置き換える:

```swift
guard resolution.wasExplicit,
      strategy == .rootFile || strategy == .keychainReference else { ...badConfiguration("資格情報経路は root-file / keychain-reference のみ有効です") }
if strategy == .keychainReference {
    guard geteuid() != 0 else { ...badConfiguration("keychain-reference lane は appex（利用者権限）専用") }   // sysex で選ばれたら fail-closed（F7）
    guard proto.passwordReference != nil else { ...badConfiguration("passwordReference が無い") }
}
```

`runSession` 内の資格情報取得を lane で分岐: `.rootFile` は既存 `RootFileCredentials.resolve`、
`.keychainReference` は `KeychainCredentialStore.resolve(persistentReference:expectedUsername:scope: .production)` →
`InMemoryCredential`（`Sources/SSTPTunnel/CredentialInbox.swift`）に包む。ログは
`credential lane=keychain-reference status=<OSStatus or ok> user.len=<n>` の形だけ。**経路間フォールバックは書かない**。

---

## 3. テスト戦略（3 層 + 実機）

| 層 | 走らせ方 | 何を証明するか | 証明できないこと |
|---|---|---|---|
| L1 `swift test` | `bash scripts/test.sh` | `KeychainCredentialStore` の往復・拒否・ゼロ消去（一時キーチェーン）。`CredentialStrategy` の fail-closed。pin の更新。UI ロジック | access group の意味論（F2）、appex の実ロード |
| L2 シェル | `scripts/test-build-app-shell.sh` ほか（`test.sh` が呼ぶ） | `build-app.sh` の appex 配置・plist・エントリポイント・出荷ゲートの適用/skip 判定（adhoc で実行） | 署名の正しさ |
| L3 署名済みセルフテスト | 署名済み .app の `SSTPApp --keychain-selftest` | production scope で store → 参照解決 → 削除の往復が組み上がったバイナリで動くこと。**属性に group が入る検査は F12 によりファイル型キーチェーンでは成立しない**（adhoc/devid とも `SKIPPED` exit 3 を期待値にする。dev/appstore は観測して記録し、exit 1（実失敗）だけを止める） | appex 側から読めるか（U2）、access group の意味論 |
| L4 実機 | §5 の手順（利用者ゲート） | appex が `passwordReference` を解決して `AUTH ok`。別 OS ユーザーから読めない | — |

L1 の一時キーチェーン helper は `Tests/SSTPKeychainTests/Support/TemporaryKeychain.swift` に置く:
`SecKeychainCreate(path, pwLen, pw, false, nil, &kc)` → `SecKeychainUnlock` → 使用 → `SecKeychainDelete`。
`XCTestCase.tearDown` で必ず削除。パスは `FileManager.default.temporaryDirectory/sstp-tests-<UUID>/t.keychain-db`。
`SecKeychainCreate` は deprecated 警告が出るが、`Package.swift` は warnings-as-errors ではない。消えたら L1 が赤で知らせる。

**pin: テストのクエリが login キーチェーンに触れないこと。** `KeychainCredentialStore` の全 `SecItem*` 呼び出しは
`scope.keychain` が非 nil なら `kSecUseKeychain` / `kSecMatchSearchList` を必ず付ける実装にし、
テストは `KeychainScope.production` を **一切使わない**。pin は `CredentialPathPinTests` に次の形で足す
（`Self.repositoryRoot` は同ファイルの既存ヘルパ）:

```swift
func testTestsNeverUseTheProductionKeychainScope() throws {
    let testsRoot = Self.repositoryRoot.appendingPathComponent("Tests")
    let files = try FileManager.default.subpathsOfDirectory(atPath: testsRoot.path)
        .filter { $0.hasSuffix(".swift") }
    XCTAssertGreaterThanOrEqual(files.count, 10, "走査対象が少なすぎる（空振り）")
    var sawTheStore = false
    for rel in files {
        let text = try String(contentsOf: testsRoot.appendingPathComponent(rel), encoding: .utf8)
        if text.contains("KeychainCredentialStore.") { sawTheStore = true }
        XCTAssertFalse(text.contains("KeychainScope.production"),
                       "\(rel) が production scope を使っている（login キーチェーンに触れる）")
    }
    XCTAssertTrue(sawTheStore, "KeychainCredentialStore を使うテストが 1 つも無い（pin が空振り）")
}
```

この関数自身は文字列 `KeychainScope.production` を**含んでしまう**ので、ファイル名を `CredentialPathPinTests.swift` と比較して
自分自身を走査から除外する 1 行を入れる（`if rel.hasSuffix("CredentialPathPinTests.swift") { continue }`）。

---

## 4. 作業パッケージ（この順で。各 WP の末尾で `/self-audit` → `/audit-loop`）

各 WP は「赤テスト → 実装 → 緑 → オラクル → 完了条件」。**オラクルの出力を読んで完了を判断する。**
モデル欄は目安（Sonnet で詰まったら Opus に上げる）。

### WP0 — ベースライン確認 + 前提の一次資料確認（Sonnet, low）

1. `git status` がクリーンなこと。ブランチ名を記録。
2. `bash scripts/test.sh` を回し `TESTS_EXECUTED=<N> TESTS_FAILED=0` を記録（N は以後の下限）。
3. `./scripts/build-app.sh`（引数なし）を回して exit 0 を確認し、成果物のファイル一覧を保存する:
   `find "build/SSTP Client.app" -type f | sed 's|^build/SSTP Client.app/||' | sort > build/.wp0-layout.txt`
   （WP2 / WP4 の「sysex の挙動が変わっていない」判定の基準。`build/` は `.gitignore` 済みなのでコミットに入らない）。
4. 完了条件: 上 3 つが記録されている。コード変更なし（U1 は §1 のとおり確認済みなので再調査しない）。

### WP1 — `KeychainCredentialStore`（SSTPCore）と `CredentialStrategy` 拡張（Sonnet, medium）

赤テスト（`Tests/SSTPKeychainTests/KeychainCredentialStoreTests.swift`、一時キーチェーン使用）:

* `testStoreReturnsPersistentReferenceThatResolvesToTheSameSecretAndUsername`
* `testStoreReplacesAnExistingItemForTheSameProfileID`（2 回 store → resolve は 2 回目の値。件数 1）
* `testResolveRejectsUsernameMismatchWithoutReturningTheSecret`（error の付随値は長さのみ）
* `testResolveOfUnknownReferenceIsNotFound`（別の一時キーチェーンで作った参照 / でたらめな Data）
* `testEmptySecretIsRejectedBeforeTouchingTheKeychain`
* `testDeleteThenHasCredentialIsFalseAndReferenceIsNil`
* `testCallerBufferIsZeroedAfterStore`（`inout [UInt8]` が全 0）
* `testDifferentProfilesWithTheSameUsernameAreIndependent`
* `testTheStoreNeverSetsTheDataProtectionOnlyAccessibleAttribute`（`Sources/SSTPKeychain/KeychainCredentialStore.swift` を読み、
  コメントを落とした本文に `kSecAttrAccessible` が 0 回。§1 末尾の決定の pin）

`CredentialStrategyTests` の更新:
* `availableCases == [.rootFile, .keychainReference]`、`allCases.count == 4`
* `testUnknownValuesFallClosedNotToTheLeakyPath` はそのまま緑のはず（倒れ先は rootFile）
* `testExplicitValuesAreHonoured` に `"keychain-reference"` → `.keychainReference`、`wasExplicit == true` を追加
* `.keychainReference.closesCrossUserBoundary == true`、`.worksWithoutLoggedInUser == false`

pin 更新（同 change set）: `CredentialPathPinTests.testProductionCredentialLaneIsRootFileOnly` を
`testProductionCredentialLanesAreRootFileAndKeychainReferenceOnly` に改名し、
`availableCases: [CredentialStrategy] = [.rootFile, .keychainReference]` と `parsed == .rootFile || parsed == .keychainReference`
を assert する形へ。`CredentialPathPinTests.testTheAppGroupIdentifierIsDeclaredOnlyOnceInSources` は
`AppGroup.identifier` の参照であれば通る（リテラルを書かない）。

実装: §2.4、§2.5。`Sources/SSTPApp/VPNCredentialStore.swift` は削除する。唯一の利用者
`Sources/SSTPApp/VPNCredentialCommand.swift`（`#if SSTP_PROBES` 内の legacy `--set-credential`。username を
account にする旧形式で、profileID を持たない）は**書き換えず削除する**。削除に伴い次を同じ change set で行う
（それぞれ pin が守っているので、漏れると `test.sh` が名指しで赤になる）:

1. `Sources/SSTPApp/main.swift` の `if commandLineArguments.contains("--set-credential") { ... }` ブロック（89〜93 行付近）を消す
2. `Sources/SSTPApp/ProbeFlags.swift` の `ProbeFlags.all` から `"--set-credential"` を消す（`LaunchSwitchTests.testProbeFlagListMatchesWhatTheSourcesActuallyReference`）
3. `Tests/SSTPCoreTests/Diagnostics/probe-type-names.txt` から `VPNCredentialCommand` の行を消す（`ProbeSymbolPinTests` と `build-app.sh` の両方がこのファイルを読む）
4. `Sources/SSTPApp/VPNTunnelProbe.swift` 81 行付近のコメント「`--set-credential` が載せた passwordReference」を
   「WP2 の keychainReference lane が載せた passwordReference」に直す

オラクル: `bash scripts/test.sh` 緑、`TESTS_EXECUTED` が WP0 の N 以上。
完了条件: 上記テスト全緑。`grep -rn 'VPNCredentialStore\|VPNCredentialCommand\|set-credential' Sources Tests scripts` が 0 件。

### WP2 — アプリ側: パスワード入力・保存・削除・接続配線（Opus, medium）

赤テスト:

* `Tests/SSTPUITests/CredentialSetupInstructionsTests.swift`: `.keychainReference` の command / explanation / logLine を追加
  （既存 3 経路の期待値は変えない）
* `Tests/SSTPCoreTests/Diagnostics/CredentialPathPinTests.swift`
  * `testNonSystemCredentialStrategiesClearLegacyPasswordReferenceBeforeSaving` → 改名
    `testPasswordReferenceIsSetOnlyForTheKeychainReferenceLane`: `proto.passwordReference = nil` がちょうど 1 箇所、
    `proto.passwordReference = ` の代入合計がちょうど 2 箇所、両方が `let selectedStrategy = credentialStrategy` の後、
    `try await manager.saveToPreferences()` の前
  * 新規 `testTestsNeverUseTheProductionKeychainScope`: `Tests/` 配下に `KeychainScope.production` が 0 件（走査対象が 1 ファイル以上あることも assert）
  * 新規 `testProfileRemovalDeletesTheKeychainItem`: `SessionCoordinator.swift` の `removeSelectedProfile` 本文に
    `KeychainCredentialStore.delete(` が含まれる
* `Tests/SSTPUITests/ProfilePersistencePinTests.swift` があるので同じ流儀で、`ProfileEditorSheet.swift` に `SecureField(` が
  **`keychainReference` 分岐の中にだけ**あることを pin（コメントを落とした本文で `case .keychainReference` の後に現れる）
* `LaunchSwitchTests.testProbeFlagListMatchesWhatTheSourcesActuallyReference` は argv を増やすと赤になる。
  WP5 で `--keychain-selftest` を足すときに `ProbeFlags.all` **ではなく** `--verify-symbols` と同じ「出荷版に残る入口」
  として除外リストへ追加する（`LaunchSwitchTests.swift:151` の `found.remove("--verify-symbols")` の隣）

実装: §2.6。`AppPackaging.swift` 新設（§2.3）。`CredentialStrategyStore.current` の既定値を
`AppPackaging.current == .appex ? .keychainReference : .rootFile` にする（保存済みの値があればそれを優先。
legacy 値の rootFile 移行ロジックは据え置き）。

**lane の選択肢は packaging で絞る**（WP1 の self-audit 指摘: `availableCases` に `.keychainReference` を足した時点で
sysex ビルドの Settings から未配線 lane を選んで永続化でき、接続不能に詰まる状態が作れた）。`AppPackaging.swift` に
`selectableStrategies` 相当（sysex → `[.rootFile]`、appex → `[.keychainReference]`）を置き、`SettingsView` のピッカーと
`CredentialStrategyStore.save` の受理判定はそれを使う（合わない lane は保存拒否・理由文字列）。keychainReference の説明文は
「設計上このユーザーの login キーチェーンのみが読めます（別 OS ユーザーからの読み取り不可は実機で測定中）」とし、
U2 未測定のうちは断定しない。`Tests/SSTPUITests` に sysex/appex の 2 ケースを pin。

オラクル（機械的に判定できるものだけを完了条件にする）:
1. `bash scripts/test.sh` が `TESTS_FAILED=0` で、`TESTS_EXECUTED` が WP0 の N 以上。
2. `SSTP_PROFILE_DIR=/Users/hal-macbookpro-2021/Development/sstp-mac-client/tmp ./scripts/build-app.sh`（devid, sysex。F10）が exit 0 で、
   成果物の構造（`find "build/SSTP Client.app" -type f | sed 's|^build/SSTP Client.app/||' | sort`）が
   `build/.wp0-layout.txt` と `diff` で一致。
3. 画面の見た目（SecureField が 2 ページ目に出る、保存済み表示）は**利用者ゲート**。モデルは確認しない。
   利用者向けの確認手順は「probe ビルド（`SSTP_PROBES=1 ./scripts/build-app.sh`）の実行ファイルを
   `"build/SSTP Client (probes).app/Contents/MacOS/SSTPApp" --ui-sheet-credential` で起動すると 2 ページ目が開いた状態で立ち上がる」
   （`Sources/SSTPApp/DevSwitches.swift:39` の既存 DevSwitch。出荷ビルドでは無効）。これを `docs/appex-device-gate.md`（WP7）の冒頭に 1 行添える。

完了条件: 上の 1 と 2。

### WP3 — provider 側: keychainReference の解決（Sonnet, medium）

赤テスト:

* `CredentialPathPinTests.testThereIsNoCrossStrategyFallbackInTheExtension`: guard 文の期待文字列を
  §2.7 の新しい guard に更新。**`PersistentRefCredentials(` と `SystemKeychainCredentials` の禁止はそのまま**
  （新実装は `KeychainCredentialStore.resolve(` を呼ぶ。別名のクラスを作らない）
* 新規 `testKeychainReferenceLaneRefusesToRunAsRoot`: provider 本文に `geteuid() != 0` の guard がある
* 新規 `testProviderNeverLogsTheKeychainSecret`: `RootFileCredentials` と同じ流儀で、`KeychainCredentialStore.resolve` の
  戻り値の `secret` が `log.` 行に補間されていないこと（`CredentialPathPinTests.testTheRootFileReaderNeverLogsFileContents`
  を雛形にする）

実装: §2.7。

オラクル: `bash scripts/test.sh` 緑。`swift build -c release --scratch-path build/swiftpm --product SSTPTunnel` 成功。
完了条件: 上記。

### WP4 — appex パッケージング（Opus, high）

Package.swift（§2.1）:

```swift
.target(name: "SSTPTunnelKit", dependencies: ["SSTPCore"], path: "Sources/SSTPTunnel",
        exclude: ["main.swift"], swiftSettings: [.swiftLanguageMode(.v5)]),
.executableTarget(name: "SSTPTunnelSysex", dependencies: ["SSTPTunnelKit"], path: "Sources/SSTPTunnelSysex",
        swiftSettings: [.swiftLanguageMode(.v5)]),
.executableTarget(name: "SSTPTunnelAppex", dependencies: ["SSTPTunnelKit"], path: "Sources/SSTPTunnelAppex",
        swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-application-extension"])],
        linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
```
products: `.executable(name: "SSTPTunnel", targets: ["SSTPTunnelSysex"])`、`.executable(name: "SSTPTunnelAppex", targets: ["SSTPTunnelAppex"])`。
`main.swift` は `Sources/SSTPTunnelSysex/main.swift` へ `git mv`（内容は現行のまま + 先頭に `import SSTPTunnelKit` と
`_ = PacketTunnelProvider.self`）。`Sources/SSTPTunnelAppex/Entry.swift`:

```swift
import SSTPTunnelKit
// エントリポイントはリンカの -e _NSExtensionMain。この main は呼ばれないが、
// executableTarget に @main が要るので置く。クラス参照は provider がリンクから落ちないための錨。
@main struct AppexEntry { static func main() { _ = PacketTunnelProvider.self } }
```
`PacketTunnelProvider` を `public` にし `@objc(SSTPPacketTunnelProvider)` を付ける。`unsafeFlags` はルートパッケージでは許可される
（依存として使われる場合のみ拒否）。

新規リソース:
* `Resources/SSTPTunnelAppex/Info.plist`: `CFBundleIdentifier=com.ratrun.sstpclient.tunnel`、`CFBundleExecutable=SSTPTunnelAppex`、
  `CFBundlePackageType=XPC!`、`CFBundleVersion=23`、`CFBundleShortVersionString=0.15.0`、`LSMinimumSystemVersion=14.0`、
  `NSExtension = { NSExtensionPointIdentifier = com.apple.networkextension.packet-tunnel; NSExtensionPrincipalClass = SSTPPacketTunnelProvider }`。
  `NEMachServiceName` は入れない。
* `Resources/SSTPTunnelAppex/appex.entitlements`: app-sandbox、network.client、application-groups、
  `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`、keychain-access-groups。
  **`<plist>` の内側に XML コメントを置かない**（既存 entitlements ファイル冒頭の規律 1）。
* `Resources/SSTPApp/app-appstore.entitlements`: `app-development.entitlements` から
  `com.apple.developer.system-extension.install` を**外した**もの。
* `Resources/SSTPTunnel/Info.plist`: `NEProviderClasses` の値を `SSTPPacketTunnelProvider` に、`CFBundleVersion=23`。
  `Resources/SSTPApp/Info.plist`: `CFBundleVersion=23`。

`scripts/build-app.sh`:
1. 冒頭で `PACKAGING="${SSTP_PACKAGING:-sysex}"` と組合せ検査（§2.2）。
2. `swift build` の product を `PACKAGING` で切替（`SSTPTunnel` / `SSTPTunnelAppex`）。
   `scripts/test-build-app-shell.sh` ケース 1 は「swift build が 2 プロダクト分呼ばれた」を数えている。appex でも 2 回のまま。
3. appex 配置: `APPEX="$APP/Contents/PlugIns/$TUNNEL_ID.appex"`、`Contents/MacOS/SSTPTunnelAppex`、`Contents/Info.plist`。
4. 検査（appex のとき）: `CFBundlePackageType == XPC!`、`NSExtensionPointIdentifier` 一致、
   `nm "$APPEX/Contents/MacOS/SSTPTunnelAppex" | grep -q '_OBJC_CLASS_\$_SSTPPacketTunnelProvider'`（U3 のビルド時オラクル）、
   `otool -l ... | grep -q LC_MAIN`、`nm -u ... | grep -q _NSExtensionMain`。sysex 側でも `nm | grep _OBJC_CLASS_\$_SSTPPacketTunnelProvider` を足す。
5. 署名順: appex → app（内側から）。`dev` / `appstore` では profile を `$APP/Contents/embedded.provisionprofile` と
   `$APPEX/Contents/embedded.provisionprofile` に置く。`appstore` の最後に
   `productbuild --component "$APP" /Applications --sign "3rd Party Mac Developer Installer: RYOSUKE KATO ($TEAM)" "$OUT_DIR/SSTPClient.pkg"`。
6. `SSTPPackaging` を app Info.plist へ書く（§2.3）。
7. adhoc の署名（F10 の決定）: `MODE=adhoc` のとき、選ばれた entitlements ファイルを一時コピーし
   `plutil -remove 'com\.apple\.developer\.networking\.networkextension'`、`plutil -remove 'com\.apple\.developer\.system-extension\.install'`、
   `plutil -remove 'keychain-access-groups'`、`plutil -remove 'com\.apple\.security\.app-sandbox'` で 4 キーを落としたものを
   `codesign --entitlements` に渡す（app・拡張の両方。app-sandbox が要る理由は §1 F10 の帰結）。
   既存の「署名後の entitlements を読み出して検証する」ステップは、adhoc では逆に **4 キーが無いこと**を PASS 条件にする。
   `--verify-symbols` は全モードで実行し exit 0 を要求する（これで adhoc の exit 137 が消える。消えなければ他の原因なので `die`）。
8. 出荷ゲート: `MODE` が `devid` または `appstore` のとき適用。`appstore` ではさらに `docs/security-measurements.md` に
   行頭空白を除いて `KEYCHAIN_LANE: MEASURED-DENIED` と完全一致する行が **ちょうど 1 行** あることを要求し、無ければ `die`
   （keychainReference lane の cross-user 測定が済むまで App Store 成果物を作らせない。§5 で利用者が記録する）。
   `adhoc` / `dev` は skip。

シェルテスト（`scripts/test-build-app-shell.sh`）追加ケース: `appex_adhoc`（skipped）、`appex_dev`（skipped）、
`appex_appstore_without_record`（die を期待。exit 非 0 かつ出力に `KEYCHAIN_LANE`）、`appex_appstore_with_record`（一時 fixture の
記録で applied）、`sysex_with_appstore_entitlements`（組合せ違反で die）。既存 5 ケースは据え置き。

オラクル: `bash scripts/test.sh` 緑。`SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=adhoc ./scripts/build-app.sh` が exit 0 で、
`find "build/SSTP Client.app/Contents/PlugIns" -name '*.appex'` が 1 件、上記 `nm` / `otool` 検査が PASS 行として出る。
sysex 側は `SSTP_PROFILE_DIR=/Users/hal-macbookpro-2021/Development/sstp-mac-client/tmp ./scripts/build-app.sh`（devid）が exit 0 で
レイアウトが `build/.wp0-layout.txt` と一致し、さらに `./scripts/build-app.sh`（adhoc, sysex）も exit 0（F10 の修正の確認）。
完了条件: 上記 + `Tests/SSTPTunnelTests` が `SSTPTunnelKit` で緑。

### WP5 — 署名済みセルフテスト `--keychain-selftest`（Sonnet, low）

`Sources/SSTPApp/main.swift` に `--verify-symbols` と同じ形で追加。中身: `KeychainScope.production` で
`store → persistentReference → resolve（username 一致）→ kSecReturnAttributes で kSecAttrAccessGroup == AppGroup.identifier → delete`。
service は production と同じだが account は `selftest-<UUID>` で本番項目に触れない。値は出さず、各段の status だけ印字。
`SecItemAdd` が −34018 / −25291 系で失敗したら `SKIPPED (unsigned or no profile)` を印字して **exit 3**（PASS を印字しない）。
`build-app.sh` は `MODE` が `dev` / `appstore` のときだけこれを実行し exit 0 を要求、`adhoc` では exit 3 を期待して記録する。
`LaunchSwitchTests` の除外リストに `--keychain-selftest` を追加（WP2 参照）。

オラクル（モデルの完了条件）: adhoc ビルドで `SKIPPED` + exit 3 が出ること（F4 の向き）。
`dev` 署名での exit 0 は**利用者ゲート**（§5 手順 4）で、モデルの完了条件には含めない。

### WP6 — docs 同期（Sonnet, low）

* `docs/gui.md` 「資格情報の置き場所（v22 出荷仕様）」に「keychainReference（appex / App Store）」節を追加。
  「潰れた経路 1」は sysex 限定の事実として文言を直す（appex では未検証と書く。U2）。
* `docs/limitations.md` 「現行 rootFile の制限」に「appex 配布では keychainReference が代替」を 1 段落追加。
* `docs/security-measurements.md` に「M3 — keychain-reference lane（appex）」節の**枠**を追加。測定手順（§5）だけ書き、
  判定行 `KEYCHAIN_LANE: ...` は**まだ書かない**（未測定を測定済みに見せない）。散文で `VERDICT:` / `RESOLUTION:` を書かない。
* `docs/next-gate-networkextension.md` に「App Store 経路に必要なもの」（§5 の 1〜3）を追記。
* 古い断定の掃除: `grep -rn 'root-file のみ\|rootFile のみ\|単一 lane\|rootFile 単一' docs Sources Tests` を実行し、
  appex を考慮した文に直す（sysex については従来どおり真なので、「sysex では」と限定する形でよい）。

オラクル: `bash scripts/test.sh` 緑（`RouteScopePresentationTests` 等の doc 連動 pin が生きている）。
`bash scripts/release-security-gate.sh docs/security-measurements.md; echo rc=$?` が現行と同じ rc。

### WP7 — 実機ゲート手順書（利用者ゲート。モデルは手順を用意し、実行は利用者）

§5 をそのまま `docs/appex-device-gate.md` として置く。モデルの完了条件は「手順書が存在し、§5 の各コマンドが
コピペで動く形（プレースホルダは `<...>` で明示）」。

---

## 5. 実機ゲート（利用者の操作。この Mac からモデルは実行できない）

前提: F6 のとおり、この Mac には 2U5G544JTD の Apple Development / Distribution 証明書が無い。

1. Apple Developer ポータル: App ID `com.ratrun.sstpclient` と `com.ratrun.sstpclient.tunnel` に
   **Network Extensions** capability（appex 用 `packet-tunnel-provider`）を有効化。
2. Xcode → Settings → Accounts で 2U5G544JTD の **Apple Development** 証明書と **Apple Distribution** 証明書を作成。
   `security find-identity -v -p codesigning | grep 2U5G544JTD` に両方が出ること。
3. 開発 profile 2 本（app / appex）を作成し `tmp/SSTPClient_Dev.provisionprofile`、`tmp/SSTPClient_Tunnel_Dev.provisionprofile` へ。
   `security cms -D -i <profile> | plutil -p - | grep -A3 networkextension` に `packet-tunnel-provider`（サフィックス無し）が出ること。
4. ビルド: `SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=dev ./scripts/build-app.sh`。
   `--keychain-selftest` が exit 0 または exit 3（SKIPPED、F12。どちらも
   `build-app.sh` は成功扱い。観測した rc を手順 7 の記録に添える）（L3）。
5. `cp -R "build/SSTP Client.app" /Applications/` → 起動 → `pluginkit -m -i com.ratrun.sstpclient.tunnel` に出る。
6. 接続先を追加し、パスワードを入力・保存 → 接続。
   `log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' --style compact | grep -E 'credential lane|AUTH ok|startTunnel completed'`
   に `lane=keychain-reference` と `AUTH ok` が出る。`ifconfig` の utun にアドレスが載る。
   出なければ U2 が偽。`status=<OSStatus>` を `docs/security-measurements.md` M3 節に記録して停止（計画 B へ切替を検討）。
7. cross-user 測定（接続中に別 OS ユーザー、例 `macports` で）:
   `security find-generic-password -s com.ratrun.sstpclient.vpn` → 非 0（別ユーザーの login キーチェーンには無い）。
   `scutil --nc status "SSTP Client" | grep -ci password` → 0。秘密本文は表示・保存しない。
   両方成立したら `docs/security-measurements.md` M3 節に行頭から `KEYCHAIN_LANE: MEASURED-DENIED` を 1 行書く。
8. App Store: App Store Connect にレコード作成 → App Store profile 2 本を `tmp/` へ →
   `SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=appstore ./scripts/build-app.sh` →
   `xcrun altool` ではなく Transporter か `xcrun notarytool` 不要の App Store アップロード（`xcrun altool --upload-app` は非推奨。Transporter.app を使う）。

---

## 6. リスクと停止条件

| リスク | 兆候 | 対処 |
|---|---|---|
| U2 が偽（appex から参照が解けない） | §5 手順 6 で `status=-25300` 等 | 計画 B（sysex + `NEMachServiceName` XPC）へ。本計画の WP1〜3 は B でも再利用できる（保存側は同じ） |
| `unsafeFlags` を SwiftPM が拒否 | `swift build` が `unsafeFlags` エラー | ルートパッケージでは通るはず。通らなければ `-application-extension` を外し（機能には不要）、リンカフラグは `build-app.sh` 側で `swiftc` を直接呼ぶ形に退避 |
| provider クラスがリンクから落ちる | WP4 の `nm` 検査 FAIL | `Entry.swift` / `main.swift` の `_ = PacketTunnelProvider.self` が残っているか確認。残っていて落ちるなら `-Xlinker -ObjC` を追加 |
| pin テストの改名漏れ | `test.sh` 赤 | 赤の理由を読み、実装ではなく pin の期待値を §4 の指示どおりに更新。**実装をテストに合わせて緩めない** |
| sysex の挙動が変わる | `./scripts/build-app.sh`（引数なし）の成果物が変わる | `SSTP_PACKAGING` 既定は sysex。差分が出たら WP4 を見直す |
| `SecKeychainCreate` が将来消える | L1 が赤 | 一時キーチェーン helper のみ差し替え。production は `SecKeychain*` を使っていない |

各 WP で同じ赤を 2 回直せなかったら止めて利用者に報告する（推測修正を重ねない）。

---

## 7. 参照

* 本リポジトリ: `docs/security-measurements.md`（M1 / M2 の履歴）、`docs/gui.md`（潰れた経路 1〜4）、
  `docs/limitations.md`、`docs/next-gate-networkextension.md`
* Apple TN3134 "Network Extension provider deployment"
  <https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment>
  （2026-09-08 取得。"Deploying a packet tunnel provider" の macOS 行: *app extension — 10.11 — App Store only* /
  *system extension — 10.15 — 制限なし*。本文: "If a macOS row doesn't mention the "App Store only" restriction,
  the provider supports both App Store distribution and direct distribution using Developer ID signing."）
* Apple "Network Extensions Entitlement"
  <https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension>
  （値 `packet-tunnel-provider` と `packet-tunnel-provider-systemextension`。後者の説明: "... when signed with a Developer ID profile."）
  ページは JS 描画なので、機械で読むときは同じパスの
  `https://developer.apple.com/tutorials/data/documentation/.../*.json` を取る。
* Apple: NEVPNProtocol.passwordReference、NETunnelProviderProtocol（API リファレンス）
* 実測ログ（2026-09-08）: §1 の F1〜F5。スクリプトはセッションの scratchpad にあり、リポジトリには入れていない。
  再現するなら §1 の記述どおりに 40 行程度の Swift を書けばよい。
