# ユーザー Keychain / Credential Agent 移行計画

## 0. 文書の位置付け

- 基準コミット: `bfb73b9e4ad27e130cae2a34e7dc0c525fb7b269`
- 基準版: notarized v22 (`0.15.0/22`)
- 状態: **Phase 0 完了、Gate A scaffold + GUI CRUD および Gate B non-secret broker/Agent ping 実装済み／公証済み実機検証 pending**
- 対象: macOS 14 以降、Developer ID 配布、Packet Tunnel Provider System Extension

この計画は v22 の rootFile を直ちに否定しない。v22 は同一 Mac の別 OS ユーザーから
秘密を読めないことを実機で確認した安全な基準版である。一方、一般ユーザーが
ターミナルや `sudo sstpcred` を使わず、ユーザー単位の暗号化 Keychain から
資格情報を利用できる状態を次の製品目標とする。

## 1. 目標と非目標

### 目標

1. GUI だけで資格情報を保存、更新、削除できる。
2. 通常の保存、更新、接続で管理者パスワードや特別なコマンドを要求しない。
3. 資格情報をユーザー単位の Data Protection Keychain に保存する。
4. 別 OS ユーザー、別 UID、偽アプリ、別 bundle からの取得を拒否する。
5. Network Extension の options、provider configuration、status、ログへ秘密を載せない。
6. MS-CHAPv2 の wire behavior、PAP 拒否、既存 SSTP/PPP/MPPE 実装を維持する。
7. v22 rootFile から GUI 主導で移行できる。
8. Keychain、Agent、IPC のどこかが利用不能なら別経路へ落とさず fail closed にする。

### 非目標

- root が完全侵害された状態から接続中の秘密を完全に隠すこと。
- v23 で EAP-TLS、Secure Enclave 証明書認証、SSO を同時導入すること。
- ログイン前接続や Mac ロック中の自動再接続を無条件に維持すること。
- System Keychain、旧 appSupplied、旧 provider-message 経路を復活させること。

ユーザー Keychain へ移しても、MS-CHAPv2 接続時には provider が短時間だけ秘密を扱う。
したがって root 完全侵害は防御対象外と明記し、保存時・ユーザー間・偽クライアント間の
境界を強化する計画とする。

## 2. 先に固定する設計原則

### 2.1 秘密を運ばない Network Extension 面

次を秘密運搬に使用しない。

- `startVPNTunnel(options:)`
- `NETunnelProviderProtocol.providerConfiguration`
- `sendProviderMessage`
- Network Extension status / userInfo
- app-supplied start marker

v19 では credential-bearing start options が別 OS ユーザーから見え、v21 では
public marker 到達後も provider-message が `handleAppMessage` に届かなかった。
到達性と機密性の両方が失敗しているため、新計画の IPC として再採用しない。

Network Extension 構成へ保存してよいものは host、port、SNI、routes、profile UUID、
公開 protocol version、明示的 credential strategy に限る。

### 2.2 まず Apple 純正経路を実測する

Apple は `NEVPNProtocol.passwordReference` を generic-password Keychain item の
persistent reference として定義している。

- [NEVPNProtocol.passwordReference](https://developer.apple.com/documentation/networkextension/nevpnprotocol/passwordreference)
- [NETunnelProviderManager](https://developer.apple.com/documentation/networkextension/netunnelprovidermanager)

ただし、macOS の system extension / root context からユーザー Data Protection Keychain を
読めるか、対象 OS と Developer ID 配布構成での実測はまだない。よって、最初から
system-wide broker を本実装せず、次の二段階で判断する。

```text
Gate A: user DP Keychain + passwordReference が公証済み sysex で成立
  -> Credential Agent は Keychain CRUD と GUI 分離を担当
  -> provider 用の root broker は追加しない

Gate A が不成立
  -> Gate B: per-user Agent + system-wide relay/broker の非秘密 XPC ping
  -> ping が成立した場合だけ credential transport を実装
```

これは「保存できた」と「公証済み provider が利用できた」を分離し、不要な root 常駐
コンポーネントを増やさないための出荷ゲートである。

## 3. 推奨アーキテクチャ

### 3.1 共通部分

```text
SSTPApp (一般ユーザー)
    |
    | authenticated per-user XPC
    v
SSTPCredentialAgent (LaunchAgent / 同じ UID)
    |
    | Security.framework
    v
Data Protection Keychain (ユーザー単位)
```

Credential Agent を `SMAppService.agent(plistName:)` でユーザーごとに登録する。
保存・更新・削除はすべて Agent が行い、GUI アプリは Keychain の秘密を保持し続けない。
Apple は LaunchAgent をログインユーザー単位で登録できることを明記している。

- [SMAppService.register](https://developer.apple.com/documentation/servicemanagement/smappservice/register%28%29)
- [Service Management](https://developer.apple.com/documentation/servicemanagement)

### 3.2 Gate A 成立時（優先構成）

```text
SSTPApp -> Credential Agent -> User DP Keychain
                                |
                                | persistent reference
                                v
                         NETunnelProviderProtocol
                                |
                                v
                      PacketTunnelProvider
```

Agent が作成した item の persistent reference だけを VPN 構成へ設定する。秘密本文は
VPN 構成へ入れない。provider は Apple の参照機構または同じ access group で item を
利用する。別 OS ユーザーで同じ persistent reference を観測しても、秘密を取得できない
ことを独立監査する。

Phase 1 の実装では、Agent の唯一の入口を per-user Mach service
`2U5G544JTD.com.ratrun.sstpclient.credential-agent.xpc` に固定する。App/Agent は相互に Team ID と
完全な bundle ID を含む code-signing requirement を設定し、Agent は peer UID が自身の
`getuid()` と一致することを確認してから接続を resume する。versioned API は
`status(profileID)`, `save(profileID, secret)`, `delete(profileID)` の3操作だけで、未知の
version は拒否する。XPC client の timeout/interruption/invalidation は安全な分類へ変換し、
raw OSStatus や秘密を返さない。

App から Agent へ渡る `Data` の全コピーを受信側から完全に zeroize することは XPC の
copy semantics 上保証できない。Agent/App のローカル mutable buffer は API 呼び出し後に
zeroize するが、この制約を解消したとは扱わない。Credential Agent XPC は Gate A 用の
内部土台であり、現在の production credential strategy へ昇格させない。

### 3.3 Gate A 不成立時（broker 構成）

```text
PacketTunnelProvider (system/root)
    |
    | authenticated system XPC
    v
SSTPCredentialBroker (LaunchDaemon, relay only)
    |
    | authenticated per-user routing
    v
SSTPCredentialAgent (user UID)
    |
    v
User DP Keychain
```

LaunchDaemon は初回だけ macOS の管理者承認を要求する。通常の資格情報保存、更新、削除、
接続では再度管理者権限を要求しない。登録はアプリ内 UI と System Settings で完結させ、
ターミナル操作を要求しない。

broker の責務は peer 認証、UID routing、session binding、replay/expiry 検証、中継だけに
限定する。永続資格情報を保存せず、可能な限り Agent と provider 間の暗号 envelope を
復号しない。

## 4. Keychain 設計

### 4.1 item

| 属性 | 推奨値 |
|---|---|
| class | `kSecClassGenericPassword` |
| service | `com.ratrun.sstpclient.credential.v1` |
| account | profile UUID |
| access group | Credential Agent 専用 group |
| implementation | `kSecUseDataProtectionKeychain = true` |
| accessibility | `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` |
| synchronize | `false` |
| value | password bytes only |

profile UUID を account に使い、username や host を Keychain の検索キーにしない。
username は既存 profile metadata に保持し、取得時に expected username と一致させる。

Gate A の最小実装では、既存の認可済み App Group を共有 access group として使用する。
SSTPCore の `AppGroup.identifier`（現在値 `2U5G544JTD.com.ratrun.sstpclient`）を単一の正とし、
Agent の application-groups / keychain-access-groups、DP Keychain query、Developer ID
profile 検査が同じ値を参照する。専用 group への変更は別途 provisioning 実測後に行う。

```text
2U5G544JTD.com.ratrun.sstpclient
```

Agent に制限付き entitlement を持たせるには、独立 bundle ID、Developer ID provisioning
profile、app-like bundle 構造が必要かを Gate A で確認する。App / Agent / Provider のうち、
実際に Keychain を読む target だけへ access group を与える。

### 4.2 ロック時

既定は `WhenUnlockedThisDeviceOnly` とする。

- ロック中は `credentialUnavailableLocked` で停止する。
- rootFile、System Keychain、appSupplied へ fallback しない。
- GUI には「Mac のロック解除後に再試行」と表示する。
- ディスク、UserDefaults、profile JSON に plaintext cache を作らない。

ロック中の自動再接続を必須にする場合だけ `AfterFirstUnlockThisDeviceOnly` を別の製品判断と
して検討する。再起動、初回 unlock、Fast User Switching を実機測定するまで採用しない。

Touch ID / `.userPresence` は高セキュリティ選択肢にできるが、バックグラウンド再接続と
両立しないため v23 の既定にはしない。

## 5. XPC 認証と protocol binding

XPC 接続が確立しただけでは認証成功とみなさない。各 connection で code-signing
requirement を設定し、Team ID だけでなく bundle ID / entitlement / designated
requirement を確認する。

- [NSXPCConnection.setCodeSigningRequirement](https://developer.apple.com/documentation/foundation/nsxpcconnection/setcodesigningrequirement%28_%3A%29)
- [xpc_connection_set_peer_requirement](https://developer.apple.com/documentation/xpc/xpc_connection_set_peer_requirement)

### 5.1 App -> Agent

- expected Team ID
- expected app bundle ID
- connection UID == Agent UID
- profile ownership == Agent UID
- protocol version と operation allowlist

### 5.2 Provider -> Broker -> Agent

- provider system extension の Team ID / bundle ID / entitlement
- broker の Team ID / bundle ID
- audit token から得た実 UID/eUID
- Agent UID と対象 login session
- Fast User Switching 時の明示的 user selection

要求本文の UID を信用せず、audit token / peer credential から得た値を正とする。

### 5.3 session binding

credential request / response を次へ bind する。

- protocol version
- operation
- profile UUID
- expected VPN username
- authenticated OS UID
- tunnel generation
- session UUID
- 128 bit 以上の random nonce
- request expiry
- provider / Agent peer identity label

古い generation、別 profile、別 UID、別 username、期限切れ、nonce 再利用を拒否する。
同じ request ID の再送を許可する場合は、同じ応答だけを idempotent に返し、新しい秘密を
再配布しない。

### 5.4 既存暗号コードの扱い

`EphemeralCredentialTransport.swift` は全面再利用しない。X25519、ChaChaPoly、上限検査、
nonce、fingerprint、zeroization の考え方とテストは再利用可能だが、次は廃止する。

- `sstp.session.start.v2`
- start options marker
- provider-message wire format
- app 固定 sender / provider 固定 receiver という役割名

新 protocol は domain separation を変更し、UID、profile、generation、session、peer identity を
AEAD associated data に含める。

## 6. GUI と Agent API

### 6.1 GUI 操作

- 保存
- 更新
- 削除
- 保存状態確認（存在 / 不在のみ）
- v22 rootFile migration
- Agent / broker の登録状態確認

SecureField の値は Agent への送信完了後すぐ UI state から除去する。画面、ログ、診断には
秘密、秘密長、Keychain persistent reference、raw `OSStatus` を表示しない。

### 6.2 Agent API（Phase 1 現在実装）

```text
status(profileID, apiVersion) -> safe result + optional private persistent reference
save(profileID, secret, apiVersion) -> safe result + private persistent reference
delete(profileID, apiVersion) -> safe result
```

Phase 1 は profile UUID と version、secret 上限、安全な分類だけを検証する最小契約である。
revision / username binding / migration は後続段階の未実装要件とする。削除は Keychain item の
削除成功を確認するが、この段階では通常 profile metadata と自動連携しない。

GUI へ返すエラーは次の安全な分類に限定する。

- Agent unavailable
- Broker approval required
- Keychain locked
- Credential missing
- Permission denied
- Username mismatch
- Revision conflict
- Migration conflict
- Unsupported configuration

## 7. v22 rootFile からの移行

### 7.1 ユーザーフロー

1. v23 初回起動で migration wizard を表示する。
2. ユーザーが profile と username を確認する。
3. Gate A 構成なら、ユーザーに GUI でパスワードを再入力してもらう。
4. Gate B 構成なら、初回承認済み broker による rootFile import も選択可能にする。
5. Agent が DP Keychain へ保存し、内部で readback / identity を検証する。
6. credential strategy を明示的に `user-keychain-agent` へ更新する。
7. v23 で実接続を成功させる。
8. rootFile 削除を GUI から実行する。

Gate A では一般ユーザーだけで rootFile を読めないため、安全性と単純さを優先して
パスワード再入力を標準とする。rootFile import のためだけに privileged helper を増やさない。

### 7.2 rootFile 削除

- Gate B broker がある場合は GUI から削除する。
- Gate A のみの場合は、v22 rootFile を自動削除できないため、削除を必須条件にするなら
  初回だけ macOS Authorization Services を使う GUI 操作を別途設計する。
- 削除前に v23 接続成功を確認する。
- 削除失敗を credential migration 成功として隠さない。
- APFS snapshot / backup 内の過去コピーは secure delete できないことを文書化する。

### 7.3 rollback / downgrade

- rootFile 保持中だけ v22 rollback が可能。
- rootFile 削除後に v22 へ downgrade した場合は credential unavailable で停止する。
- v23 から rootFile を暗黙再生成しない。
- System Keychain / appSupplied へ fallback しない。
- rootFile の保持期限は beta 開始前に決め、無期限保持しない。

## 8. 実装フェーズ

### Phase 0: threat model / entitlement inventory

対象:

- App / Agent / Provider / optional Broker の bundle ID
- provisioning profile
- access group
- Mach service 名
- code-signing requirement
- user session / Fast User Switching 方針

受入条件:

- 各 target の権限が最小化されている。
- root 完全侵害を非目標として文書化している。
- ロック中・ログアウト中の挙動を製品要件として決めている。

### Phase 1: Gate A — native Keychain reference spike（GUI/XPC scaffold complete /実機判定済み）

秘密を使う前に固定の合成 credential で公証済み実機検証を行う。現在のコードは
DP Keychain item 作成・local probe、共有 group/profile packaging、認証済み XPC CRUD、
App 側 SecureField GUI、Gate A の明示的 `passwordReference` 構成/開始、Provider の安全な分類、
Settings の明示登録 UI を実装済みである。公証済み実機での直接 provider probe まで
完了し、下記の negative feasibility を確定したため、Gate A 成立とは扱わない。

#### 実機判定（build 24）

公証済み build 24 で Gate A を明示実行した結果、provider は system extension
context（euid=0）で起動し、`SecItemCopyMatching` の直後に Security.framework の
securityd 接続失敗が発生した。provider の分類は当初 `internalFailure` だったが、
これは persistent reference の値や Swift の result bridging の失敗を示す証拠ではない。
Apple Security の `errSecNotAvailable`（"No keychain is available"）を
`securityServiceUnavailable` として安全に分類する。

この結果は user DP Keychain が provider の system context から直接利用できないという
Gate A の negative feasibility であり、production rootFile lane の不具合ではない。
Gate A を成立させるには provider が Keychain を直接読むのではなく、認証済みの
per-user Agent/broker 経路を使う必要がある。秘密、persistent reference bytes、raw
OSStatus はログや UI に出さない。

受入条件:

- Agent が DP Keychain item を作成できる。
- app 再起動後も item と persistent reference が有効。
- notarized provider が item を利用できる、または不成立理由を確定できる。
- 別 OS ユーザーから item 本文を取得できない。
- status / `scutil` / logs に秘密本文がない。
- 失敗時に rootFile へ fallback しない。

### Phase 2: Gate B — non-secret authenticated XPC ping

Gate A が不成立の場合だけ実施する。provider -> broker -> Agent -> provider の ping に
nonce、UID、profile UUID、generation だけを含め、username と秘密は使用しない。

実装は global `SMAppService.daemon(plistName:)` broker と per-user Agent の双方向 XPC
で構成する。broker は `Contents/Library/LaunchDaemons` の canonical plist から
bundle-relative `BundleProgram` を起動し、helper本体は `Contents/Library/HelperTools`
に置く。provider は `.privileged` で broker に接続し、App/Agent/provider の exact
Developer ID designated requirement と euid を各境界で検証する。Agent が broker へ
登録するまでの再接続は bounded retry とし、broker は Agent connection の invalidation
時に stale registration を削除する。

Gate B の ping は version、profile UUID、requesting UID、generation、session UUID、
32-byte CSPRNG nonce、expiry のみを運ぶ。broker は UID/profile/generation/session/
nonce/expiry を bind し、最大 256 件の nonce replay cache と 30 秒の有効期限を適用する。
応答は同じ envelope の完全一致を要求し、失敗は安全な分類だけを provider log に出す。
秘密、username、Keychain persistent reference、raw error はこの経路に存在しない。

Gate B の梱包・署名・実機到達性は未検証である。Build 26 は broker が sandbox されて
いなかったため、macOS 26 の `SMAppService` 登録時に拒否された。Build 27 では broker
を sandbox 化し、宣言した Mach service 一つだけに対する
`com.apple.security.temporary-exception.mach-register.global-name` を付与する。
NetworkExtension / Keychain restricted entitlement や広い例外は追加しない。実機では
daemon 登録承認、broker Mach service、Agent 登録、provider privileged 接続の各境界を
別々に確認する。

受入条件:

- 公証済み app / sysex / Agent / broker で ping 成功。
- 別 Team ID、同 Team ID の別 bundle、別 UID を拒否。
- stale generation、nonce replay、期限切れを拒否。
- app 終了、Agent 再起動、broker 再起動後の lifecycle が確定。
- Network Extension options / provider-message に依存しない。

### Phase 3: Keychain CRUD と GUI（Phase 1 の最小範囲を先行実装）

受入条件:

- 保存、更新、削除、競合検出が atomic。
- SecureField の秘密が profile / UserDefaults / log に残らない。
- Mac lock 中は fail closed。
- Agent 再起動後に状態を復元できる。
- ターミナルや `sudo sstpcred` を要求しない。

### Phase 4: provider credential session

受入条件:

- UID/profile/username/generation/session/nonce binding を全経路で検証。
- agent/broker/provider のどこにも永続 plaintext を作らない。
- provider は既存 `CredentialProvider` / `MSCHAPv2Authenticator` を利用する。
- PAP downgrade がない。
- auth 終了、cancel、timeout、crash path で secret buffer を消去する。
- credential transport failure は接続前に停止する。

### Phase 5: migration / rollback

受入条件:

- v22 から GUI だけで migration できる。
- crash / power loss 後に migration を再開できる。
- 複数 root candidate の不一致を拒否する。
- v23 接続成功前に rootFile を削除しない。
- rootFile 削除後の downgrade が fail closed。

### Phase 6: production cutover

受入条件:

- production selectable/default は `user-keychain-agent` のみ。
- rootFile は migration/rollback 期間以外で runtime 選択不可。
- System Keychain / appSupplied / unknown は接続前拒否。
- 公証、staple、Gatekeeper、system extension、Agent、optional broker の更新を実機確認。
- security measurement と release gate を新しい経路へ更新。

## 9. テストマトリクス

| ケース | 期待結果 |
|---|---|
| OS user A が保存 | A の profile item だけ作成 |
| OS user B が A の profile UUID を指定 | UID / ownership mismatch |
| 未署名 client | peer requirement で拒否 |
| 同 Team ID の別 bundle | bundle requirement で拒否 |
| provider / broker / Agent の偽 Mach service | designated requirement で拒否 |
| Mac lock 中 | Keychain locked、fallback なし |
| reboot 後・初回 unlock 前 | fail closed |
| Fast User Switching | request UID の Agent だけ使用 |
| app 終了後 | 仕様どおり Agent が継続、または明示エラー |
| Agent 再起動 | 古い session 無効、新 session が必要 |
| broker 再起動 | stale request 無効 |
| VPN 再接続 | 新 generation / session / nonce |
| response replay | 拒否 |
| cross-profile response | 拒否 |
| username mismatch | 接続前拒否 |
| Keychain item 破損 | decode failure、fallback なし |
| concurrent update | revision conflict |
| update / delete 中 crash | 旧値か新値の一貫した状態 |
| provider credential timeout | tunnel start 失敗、秘密再要求なし |
| app / Agent / broker log | 秘密、secret length、username、raw payload なし |
| `scutil status/show` | 秘密、旧 option key、marker なし |
| PAP 要求 | downgrade せず拒否 |
| MS-CHAPv2 regression | AUTH / MPPE / CALL_CONNECTED が v22 と一致 |
| notarized distribution | Gatekeeper accepted、全 helper identity 一致 |

## 10. 変更対象の目安

### 新規候補

- `Sources/SSTPCore/CredentialAgentProtocol.swift`
- `Sources/SSTPCore/CredentialAgentSession.swift`
- `Sources/SSTPCredentialAgent/`
- `Sources/SSTPCredentialBroker/`（Gate B の場合のみ）
- `Sources/SSTPApp/CredentialAgentClient.swift`
- `Sources/SSTPApp/CredentialAgentStore.swift`
- `Sources/SSTPTunnel/CredentialBrokerClient.swift`（Gate B の場合のみ）
- Agent / broker の Info.plist、entitlements、launchd plist、provisioning profile
- Agent / broker identity と lifecycle の integration tests

### 修正候補

- `Package.swift`
- `Sources/SSTPCore/CredentialStrategy.swift`
- `Sources/SSTPApp/TunnelController.swift`
- `Sources/SSTPApp/ProfileEditorSheet.swift`
- `Sources/SSTPApp/SettingsView.swift`
- `Sources/SSTPApp/CredentialStrategyStore.swift`
- `Sources/SSTPApp/VPNCredentialStore.swift`
- `Sources/SSTPTunnel/PacketTunnelProvider.swift`
- `Sources/SSTPCore/EphemeralCredentialTransport.swift`
- `scripts/build-app.sh`
- `scripts/test.sh`
- `docs/gui.md`
- `docs/limitations.md`
- `docs/security-measurements.md`

`VPNCredentialStore.swift` は Keychain CRUD の土台として参照できるが、そのまま採用しない。
`kSecUseDataProtectionKeychain`、profile UUID account、Agent ownership、lock behavior、競合処理、
secret を返す API の廃止を含む再設計が必要である。

## 11. リリースゲート

1. unit / mutation / negative tests
2. build script と entitlement / provisioning pin
3. 公証済み非秘密 ping
4. 公証済み合成 credential 接続
5. 別 OS ユーザー cross-user audit
6. lock / reboot / Agent crash / broker crash matrix
7. 実 VPN 接続、再接続、210 秒以上の heartbeat
8. `scutil` / unified log / crash report の secret scan
9. migration / rollback / downgrade drill
10. Apple notarization `Accepted`、issues なし、staple / Gatekeeper accepted

Phase 1 または Phase 2 の実機 gate が未成立の間は、credential payload を新 IPC へ載せず、
v22 rootFile を安定版として維持する。

## 12. 未決事項

- Gate A の `passwordReference` が対象 macOS / sysex / Developer ID で成立するか。
- Agent の dedicated Keychain access group に必要な app-like bundle / profile 構成。
- Mac lock 中の再接続を要件にするか。
- Fast User Switching でどのユーザーの profile を許可するか。
- Gate B broker の初回承認、更新、uninstall UX。
- rootFile 保持期限と v22 downgrade のサポート期間。
- optional `.userPresence` を製品設定として提供するか。
- Agent / provider 間の XPC payload に既存 X25519/ChaChaPoly を残すか。
- APFS snapshot / backup 内の旧 rootFile について、製品文書でどこまで要求するか。

これらはコード実装前にすべて決める必要はない。Gate A / Gate B の非秘密実機測定で
プラットフォーム境界を確定し、成立した最小構成だけを production に残す。
