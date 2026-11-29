# セキュリティ測定記録

このファイルの機械判定行は、Developer ID / distribution の出荷ゲートが読む。
`VERDICT` と `RESOLUTION` はそれぞれ 1 行だけ残し、測定をやり直したときは古い行を
追記せず置き換えること。

★ 書き方の規約（`scripts/release-security-gate.sh` が機械的に強制する）:
ゲートが通す形は、行頭の空白を除いて次の 5 つに**完全一致**する行だけである
（`VERDICT` = `READABLE` / `DENIED` / `INCONCLUSIVE`、`RESOLUTION` = `RESOLVED` /
`UNRESOLVED`）。それ以外の行がコロン付きの `VERDICT` / `RESOLUTION` の字面を
含んでいたら、**記録不正として出荷を止める**（exit 2）。
だから散文・凡例・引用・見出し・コード例の中でコロン付きの字面を書いてはならない。
以前はインデントされた判定行を黙って無視していたため、
「インデントした新しい判定 + 行頭に残った古い判定」で出荷が通る穴があった。

## M1 — System キーチェーン秘密の非 root 可読性

合成おとりを本番と同じ service/account 形式で System キーチェーンに置き、秘密値を
標準出力へ出さず、非 root の `security find-generic-password -w` の終了コードだけを
記録する。root 読み出し成功と不在項目の失敗を対照にして、測定器の故障と区別する。

**2026-08-30 に実測した。非 root プロセスが秘密を読めた。**

VERDICT: READABLE
RESOLUTION: RESOLVED

### 2026-09-01 解決証拠（v22 rootFile 出荷 lane）

M1 の `READABLE` は System キーチェーン機構についての歴史的な測定結果として維持する。
製品の資格情報保管・実行経路からこの機構を除去したことを、notarized 実機測定と独立の
読み取り検査で確認した。

* v21 notarized submission `90567805-8c1e-4088-b2dc-32a0b317d54f`、active `0.15.0/21`。
  appSupplied は public marker 到達後も provider-message が一度も
  `handleAppMessage` に届かず未成立だった。
* rootFile は `/var/root/Library/Group Containers/2U5G544JTD.com.ratrun.sstpclient/`
  の候補を provider が読み、`startTunnel completed`、`Connected`、heartbeat を最低180秒確認した。
* rootFile の読み取り監査は root から次の形で実行した。引数は対象 OS ユーザー、VPN ユーザー、
  サービス名を別々に指定した。

  ```
  sudo ./scripts/measure-m1-rootfile-cross-user.py \
    --target-os-user macports --vpn-user test --service 'SSTP Client (spike)'
  ```

  `candidate_read_denied=true`、`identity_drop_ok=true`、`old_key_absent=true`、
  `secret_absent=true`、`marker_absent=true`、`scutil_success=true`、
  `connection_active=true`、`result=true` を得た。秘密、status 本文、ハッシュは表示・保存していない。
  正本は tracked な `scripts/measure-m1-rootfile-cross-user.py` で、tmp 配下の旧パスは互換wrapperである。
* `sstpcred --install-file` は1番目と3番目の候補へ `root:wheel`、0600、ACLなしで保存した。
  2番目は親ディレクトリの metadata 不一致として SKIP になり、provider は1番目を採用した。
* v22 production（sysex 配布）は rootFile 単一 lane。System Keychain と appSupplied は
  UI/runtime から除外し、provider は explicit root-file 以外を接続前に拒否する。暗黙
  fallback はない。appex（App Store 配布。計画 A）では keychainReference lane が別に
  存在する（下記 M3 節、`docs/gui.md` 「keychainReference（appex / App Store 経路）」）。

### 2026-09-01 08:22 JST v22 最終 notarized 実機証拠

* notarized v22（`0.15.0/22`）の system extension が active であることを確認した。
  root-file は `origin=explicit`、承認済み第1候補の読み出し、`CALL_CONNECTED`、
  `startTunnel completed`、`Connected` を確認した。heartbeat は `n=42`、
  `alive_for=210s` まで連続し、同時間帯にSSTP-999/error/faultは無かった。試験接続停止後は
  `Disconnected` へ復帰した。
* canonical な `scripts/measure-m1-rootfile-cross-user.py` を root から実行し、
  `candidate_read_denied`、`identity_drop_ok`、`old_key_absent`、`secret_absent`、
  `marker_absent`、`scutil_success`、`connection_active`、`result` がすべて true だった。
* Apple notarization submission `c7146f8f-e0b3-4699-9541-64c25b7a67ec` は
  `Accepted`、`Ready for distribution`、issuesなしだった。最終ZIPは
  `build/release-v22/SSTPClient-v22-notarized.zip` として生成した。
* 監査結果のboolean出力にはusernameを含めない。秘密値、VPN status本文、ハッシュは
  表示・保存・本記録への掲載をしていない。

### 実測の条件と結果（2026-08-30）

`scripts/measure-m1-keychain-acl.sh` を `sudo` で実行:

| 項目 | 値 |
|---|---|
| 日時 | 2026-08-30 21:55:01 JST |
| macOS | 26.5.1 (25F80) |
| おとり service | `com.ratrun.sstpclient.m1probe` |
| 非 root 実行主体 | `hal-macbookpro-2021`（**管理者ユーザー**） |
| 対照 1 — 不在項目の読み出し | exit 44（非 0。測定器は失敗を検出できる） |
| 対照 2 — root での読み出し | exit 0（測定器は動いている） |
| **本題 — 非 root での読み出し** | **exit 0（読めた）** |

対照が両方成立しているので、この `READABLE` は測定器の故障ではない。

### この結果が意味すること

* 秘密は System キーチェーンにあるが、**root だけの秘密ではない。**
  非 root プロセスから読める。
* したがって `makeAnyApplicationAccess`（`-A` 相当のアプリ制限なし ACL）を
  採用したときの根拠 —「項目は root 専用の System キーチェーンにあるので、
  実質的な露出は root に限られる」— は**偽である**。その記述は訂正した。
* 項目のキーは `(固定 service, username)` で uid を含まないので、
  **この Mac のどの OS ユーザーからでも同じ 1 件に到達できる**。

### 標準ユーザー（非管理者）でも読めた（2026-08-30 22:26 JST）

管理者で読めることと標準ユーザーで読めることは別の問いである。配布物の脅威モデル
（VPN 所有者の隣に標準ユーザーが居る構成）で効くのは後者。この Mac には非管理者の
`macports` (uid 502) が居るので測れた:

```
sudo SSTP_M1_AS_USER=macports ./scripts/measure-m1-keychain-acl.sh
```

| 項目 | 値 |
|---|---|
| 非 root 実行主体 | `macports`（**標準ユーザー・非管理者**） |
| 対照 1 — 不在項目 | exit 44 |
| 対照 2 — root | exit 0 |
| **本題 — 標準ユーザー** | **exit 0（読めた）** |

⇒ **この Mac のどの OS ユーザーからでも、標準の OS ツール 1 本で VPN パスワードを
読み出せる。** cross-user 境界は実質存在しない。これが M1 の確定した結論である。

### 2026-08-31 Path C 実機機能証拠（v18履歴・現行仕様とは分離）

M1 の判定は変わらない。以下は Developer ID 公証済み v18 で Path C の機能を確認した
履歴であり、cross-user 境界を閉じた証拠ではない。

* 公証受理 ID は `df3a4a1b-62e1-472e-bc3d-5dca11ad7985`。Developer ID 公証済み v18 の
  sysex は `activated enabled` になった。
* `app-supplied` を明示選択し、`origin=explicit`、`closesCrossUser=true` を記録した。
  `startVPNTunnel(options:)` の options は present で、資格情報を受領した。
* 拡張側は MS-CHAPv2 `AUTH ok`、`IPCP opened`、`startTunnel completed`、heartbeat を
  記録した。macOS の `scutil` も `Connected` を示した。
* 秘密本文を出力せず、login キーチェーンに
  `service=sstp-live` / `account=test` の項目が存在することを確認した。
* ユーザーの明示承認を受け、旧 System キーチェーンの
  `service=com.ratrun.sstpclient.vpn` / `account=test` を削除した。削除後の lookup は
  `rc=44` だった。
* 削除後に切断して再接続し、別の新セッションで再び Path C の資格情報受領、`AUTH ok`、
  `startTunnel completed`、heartbeat を確認した。再接続後も `scutil Connected` と旧項目
  lookup `rc=44` を確認した。
* ソース v19 では非 System 経路へ保存する前に `passwordReference=nil` とする変更を入れ、
  Focused `CredentialPathPinTests` は 9/9 成功した。これは実装・機能側の履歴であり、
  cross-user 閉鎖の実証ではない。

この履歴は当時の評価を残したもの。後日の v22 rootFile 実機測定による現行経路の
解決証拠は、ファイル冒頭の解決記録に分離している。

### 2026-08-31 Path C 正式 v19 実機 QA（履歴・機能成功／安全性失敗）

v18 の履歴を引き継ぎ、正式 v19 の配布物だけで同じ機能経路を再確認した。Apple 公証は
`Accepted`、提出 ID は `b5b2f9b6-07f0-4c6f-9039-0bcfd9a5031b`、notary log は
`statusSummary=Ready for distribution` かつ `issues=null` だった。最終 notarized ZIP の
最終 notarized ZIP は、cross-user 安全性の失敗を確認したため隔離し、`DO NOT DISTRIBUTE`
として扱う。

* `/Applications/SSTP Client.app` と sysex はともに版 19。sysex は
  `0.15.0/19 activated enabled` だった。旧 16/18 は `terminated` で、再起動時の
  uninstall 待ちになっている。
* 正式版 v19 だけを起動した状態で新規接続した。`startTunnel options=present`、
  `credential strategy=app-supplied origin=explicit closesCrossUser=true`（設定上の記録）、
  options からの資格情報受領、構成の `passwordRef=absent` を確認した。
* 拡張側は `AUTH ok mschapv2`、`IPCP opened`、`CALL_CONNECTED`、
  `startTunnel completed`、heartbeat を記録し、OS の接続状態は `Connected` だった。
* System キーチェーンの `service=com.ratrun.sstpclient.vpn` / `account=test` は
  lookup `rc=44` で不在、login キーチェーンの `service=sstp-live` / `account=test` は
  lookup `rc=0` で存在した。秘密本文、ユーザー名の実値、接続先の実値は記録していない。
* 接続中に別 OS ユーザー側で cross-user probe を実行したところ、内容を出力せずに
  `sstp.credential.v1` の `cross-user-scutil-rc=0`、`credential-field-match-rc=0` を得た。
  したがって、options transport は機能しても cross-user の可視性を閉じていない。
* この結果を受け、VPN を切断し、アプリを終了した。正式 v19 の成果物は隔離状態を維持し、
  `DO NOT DISTRIBUTE` とする。

証拠採取時の `scutil --nc status` は詳細出力を保存せず、接続判定の `Connected` だけを
採用する。詳細には資格情報 transport data が現れ得るためである。今回は別 OS ユーザー側の
probe で一致判定だけを取得した。この結果は OS/XPC を越えた複製を消去できないという既存の
制約（下記「ゼロ消去の限界」）とも整合する。

### 機構（2026-08-30 実測）

```
/Library/Keychains/System.keychain : -rw-r--r--  （world-readable）
/var/db/SystemKey（マスターキー）  : -r--------  （root のみ）
```

ファイルは誰でも読めるがマスターキーは root 専用なので、**ファイルを直接復号している
のではない**。securityd が仲介して可否を決めており、その判定が非 root を通している。

### ★ 撤回した結論: 「ACL では閉じられない」（実験が交絡していた）

`--acl-variants` の最初の版は `-A` あり／なしの 2 つを作り、どちらも
`/usr/bin/security` で読んで「両方読めた ⇒ ACL では閉じられない」と結論した。
**この実験は交絡していたので、結論は撤回する。**

`security(1)` の**既定 ACL は「作成したアプリ」を信頼する**。作成も読み出しも
`/usr/bin/security` だったので、既定 ACL は信頼するアプリに一致した読み手を通した
だけであり、ACL の効果を切り分けていない。

⇒ `--acl-variants` を **ACL の形 × 読み手 の 2×2** に作り直した。読み手は
`/usr/bin/security` と、別コード同一性の自前プログラム
（python3 + Security.framework、sstpcred と同じ legacy API）の 2 種類。
攻撃者は自分のプログラムで読むので、後者が実態に近い。

```
sudo ./scripts/measure-m1-keychain-acl.sh --acl-variants
```

判定は自前読み手の結果で行う:

* `-A` で読めて既定 ACL で読めない ⇒ **ACL が効く**。ACL 再設計が対処になりうる。
  ただし「拡張（root・実体パスが版ごとに変わる）から読める」ことを同時に満たす必要が
  あるので、そこは別途実測する。
* 両方読める ⇒ **ACL では閉じられない**。System キーチェーンに置く設計自体を変える
  必要がある（root 所有 0600 のファイル、provider configuration 経由の受け渡し等）。

この切り分けをしないまま「ACL 再設計」に着手すると、効かない対処に時間を使う。
なお `/usr/bin/security` を別パスへコピーして読み手にする案は使えない
（コード署名でコピーが SIGKILL される。実測 rc=137）。

#### 2×2 版の 1 回目も欠陥があった（2 点。修正済み）

1. **観測が画面に出ないまま結論だけ出た。** 変種ごとの表を関数の stdout に印字し、
   呼び出し側で `$( ... | tail -1 )` で受けていたので、**表がコマンド置換に吸われて
   捨てられていた**。⇒ 機械可読値はファイルへ書き、表は端末へ出すようにした。
   併せて観測値（各 rc）も結論の直前に印字する。
2. **自前読み手の陽性対照が無かった。** framework が読み込めることは確かめていたが、
   読み手が実際に読めることは確かめていなかった。壊れた読み手（関数名の誤り等）は
   python が rc=1 で終わるので「読めず」= 「ACL が効く」= **安全に見える方向**へ倒れる。
   ⇒ root で自前読み手が実際におとりを読めることを先に確かめ、
   **それが立たない限り判定しない**ようにした。

★ 1 回目の観測（`-A` と既定 ACL の両方で自前読み手が読めた）は、
**壊れた測定器では作れない方向**の結果である（故障は「読めず」に倒れる）。
したがって結論そのものは覆らないと考えられるが、根拠が記録に残っていないので
修正版で測り直す。

### 2×2 の結果（2026-08-30、修正版・根拠つき）

```
自前読み手の陽性対照: root で実際に読めた（exit 0）⇒ 読み手は動いている

  -A（本番と同じ形） : security(1)=読めた   自前読み手=読めた
  既定 ACL（-A なし） : security(1)=読めた   自前読み手=読めた

観測値: -A   → security(1) rc=0 / 自前読み手 rc=0
        既定 → security(1) rc=0 / 自前読み手 rc=0
```

⇒ **ACL では閉じられない。** 別コード同一性の読み手でも、`-A` の有無に関係なく
非 root から読めた。陽性対照が立っているので、これは読み手の故障ではない。

### ★ R4-1 の対処方針は無効と確定した

R4-1 は「READABLE なら **ACL を再設計**して解決する」を対処として想定していた。
上の実測で **ACL 再設計は対処にならない**ことが確定した。対処方針そのものを
差し替える必要がある。

### 代替案と、その実現可能性の状態（旧案の比較・履歴）

| 案 | cross-user を閉じるか | 実現可能性 | 失うもの / 制約 |
|---|---|---|---|
| **A. root 所有 0600 のファイル** | 閉じる（root だけが読める） | **高**。権限は直接測れる。`sstpcred` は既に root なので書き込み経路の変更は小さい | キーチェーンの保存時暗号化と Keychain Access からの管理性。平文がディスクに載る（FileVault は全体暗号化だが、バックアップ経路は別途要注意） |
| **B. Data Protection キーチェーン + アクセスグループ** | 閉じる見込み（コード同一性で絞る） | **未確認**。root のシステム拡張が、ユーザ keybag に紐づく data-protection キーチェーンの項目へアクセスできるか。書き込み側の entitlement も要る（`sstpcred` は entitlement を持たない素の root ツールなので、書き込みを署名済みアプリ側へ移す必要がある） | 未確認のまま着手すると、また効かない対処に時間を使う ⇒ **先にスパイクで実測すべき** |
| **C. アプリが接続時に渡す（`startVPNTunnel(options:)`）** | options transport 自体は機能するが、cross-user 閉鎖は未達 | **正式 v19 の実機で機能成立を確認**（2026-08-31、公証・QA済み）。ただし接続中の独立 probe が `cross-user-scutil-rc=0` / `credential-field-match-rc=0` となり、安全性は失敗。v18の機能確認は履歴として上記に残す | **ログインユーザ不在での VPN（on-demand・起動時接続）はできない。** アプリが動いていないと秘密を渡せない。今回の製品は on-demand を無効化しており、明示起動・アプリ主導再接続が要件である |

★ 旧記録にあった `PacketTunnelProvider.swift` の「`startTunnel(options:)` が nil」という
観測は、アプリが `startVPNTunnel()` をオプションなしで呼んでいた時点のものである。OS の
制約ではなく、Path C 実装後の公証済み v18 と正式 v19 の両方で options present と資格情報受領を
実測した。ただし正式 v19 の独立 probe で cross-user 可視性が確認され、採用・出荷の安全証拠には
ならなかった。

## M2 — v22 rootFile 実機解決（現行）

★ 方針転換（2026-08-31）: probe ビルドで測る計画は**原理的に成立しない**と判明した。
`SSTP_PROBES=1` は secure timestamp を外すので notarize できず、notarize されていない
システム拡張は有効化を拒否される（実測: `FAILED CODE_SIGNATURE_INVALID` /
`spctl: rejected source=Unnotarized Developer ID`）。`systemextensionsctl developer` は
SIP 有効下では使えない。⇒ **拡張側の挙動は probe ビルドでは一度も測れない。**

v22では rootFile を唯一の production lane として採用した。v18/v19 の appSupplied
実機結果は機能履歴として保持するが、現行 UI/runtime からは除外し、設定で切り替えない。
rootFile の独立読み取り監査と notarized provider 実機結果を出荷判定の根拠にする。

### 実装したもの

| 要素 | 場所 | 役割 |
|---|---|---|
| 経路の型 | `SSTPCore/CredentialStrategy.swift` | `systemKeychain` / `rootFile` / `appSupplied`。**未知の値は fail-closed 側へ倒す**（漏れる経路を既定にしない） |
| 経路の受け渡し | `providerConfiguration[credentialStrategy]` | アプリ → 拡張。v22 は explicit `root-file` のみ受理 |
| 経路の永続化 | `SSTPApp/CredentialStrategyStore.swift` | App Group のファイル + 読み戻し確認（`UserDefaults` は跨プロセスで消える実測があるので使わない） |
| 切替 UI | `SSTPApp/SettingsView.swift` | rootFile のみを表示（sysex 配布時。appex 配布では keychainReference のみを表示する — `AppPackaging.selectableStrategies`）。legacy lane は選択不可 |
| rootFile の書き手 | `sstpcred --install-file` | 0600 root:wheel で**作成時から**閉じる。temp + atomic rename。**読み戻して検証** |
| rootFile の読み手 | `SSTPTunnel/RootFileCredentials.swift` | 候補を順に試し、権限が 0600 root でないファイルは使わない |
| ファイル形式 | `SSTPCore/CredentialFileRecord.swift` | `ProviderMessage` の framing を再利用（上限・非空検査・username 照合を共有） |
| 旧 appSupplied の運搬/受け | `startVPNTunnel(options:)` / `startTunnel(options:)` | v21でprovider-message未達を確認。v22 production runtimeから除外 |

### 実機記録の読み方と現状

v22出荷版（sysex 配布）の「パスワードの保管場所」は rootFile 単一 lane。旧 lane を設定で
切り替えない。provider は explicit root-file 以外を接続前に拒否し、別経路へ暗黙
fallback しない。appex 配布（計画 A）では keychainReference lane が別に存在する
（末尾の M3 節）。

```
log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' \
  | grep -E '資格情報'
```

* rootFile: `startTunnel completed`、`Connected`、heartbeat と独立監査の全boolean成功を確認する。
* 旧 appSupplied: v21でpublic marker到達後のprovider-message未達を確認したため、現行では使用しない。

### Fable の設計レビューで取り込んだ改善（旧実装の履歴）

| 指摘 | 検証 | 対応 |
|---|---|---|
| `ProviderStatusFile` は**実在しない**（コメント内の幻） | grep で定義 0 件。`docs/gui.md:222` の実測結論「拡張 → アプリの報告経路は**存在しない**」と矛盾していた | `ProviderMessage.swift` の記述を訂正。報告は unified log で行う |
| `stat` → `open` は TOCTOU | 正しい。検査と読み出しの間に差し替えられる | `open(O_RDONLY\|O_NOFOLLOW\|O_CLOEXEC)` → `fstat(fd)` の順に変更。symlink 経由のすり替えも塞いだ |
| 通常ファイル要求が無い | 正しい。FIFO を置かれると read が永久にブロックし「無言で止まる」 | `S_ISREG` を要求 |
| エラー文に**ファイルの先頭バイト**が載る | 正しい。`badVersion(UInt8)` の付随値はファイルの 1 バイト目。生パスワードを誤って置かれたら漏れる | 付随値を落として **case 名だけ**にした |
| 経路間フォールバックを残すな | 正しい。(1) 漏れる経路へ戻りうる (2)「どの経路が動いたか」が曖昧になり比較の記録にならない | v22で死んだ `passwordReference` 経路と旧 appSupplied runtimeを除去し、explicit root-file以外をpinで拒否 |
| `origin=explicit\|fallback` を出せ | 正しい。「設定がそうだった」と「壊れて倒れた」は別の事実 | `CredentialStrategy.Resolution` を追加し、拡張が両方を記録する |
| C の待ちが 20 秒は長い | v20時点の指摘 | v21実機でprovider-message未達を確認し、v22ではlane自体をproductionから除外 |

Fable の推奨のうち**採らなかった**もの:

* **経路を per-profile にする** — 妥当な指摘（案 C は username ごとに項目を持てる）だが、
  今回の目的は「2 案を比べる」ことなので、設定画面で 1 つ切り替える形にした。
  案 A のファイルは 1 組の (username, secret) しか持たないため、username が
  一致しないプロファイルでは**名前付きエラーで失敗する**（黙って別の資格情報を
  使わない）。この制限は `docs/limitations.md` に書く。
* **`fetchLastDisconnectError` で拡張 → アプリの報告を作る** — 有望だが sysex での
  到達性が未確認。今回は unified log を契約とし、`providerFailureReason` は
  空のままにしておく（「経路が見つかるまでは知らないと言う」既存の姿勢のまま）。

### 正直に書く: ゼロ消去の限界（旧 appSupplied の履歴）

旧案 C は `startVPNTunnel(options:)` で秘密を渡す設計だった。アプリ側は自分が作った
バッファをゼロ消去しても、**XPC を越えて OS が保持した複製は消せない**。この設計は
v22 production runtimeから除外され、秘密をstart optionsへ載せる現行仕様は存在しない。

## M2（旧履歴）— 対処案 A / C の可否（probe で測る計画）

以下は v18〜v21 の検討・失敗を再現可能にするための履歴であり、現行 v22 の仕様や
出荷判定を定義しない。現行の rootFile 解決証拠はファイル冒頭にある。

M1 が READABLE で確定し、ACL 再設計が無効と分かったので、残る現実的な案は 2 つ。
どちらも**未確認の前提が 1 つずつ**あり、それを 1 回のビルドと 1 回の接続で両方測れる
ようにした。**推測で採用を決めない。**

### B と D は一次資料で落ちた（再検討しない）

* **B（data-protection キーチェーン）は不可。** Apple DTS の回答:
  「System extensions are effectively `launchd` daemons and, as such, the System
  keychain is the default option. Your code is failing because you're trying to use
  the data protection keychain (`kSecUseDataProtectionKeychain`), which is only
  available to code running in a user context.」
  別の開発者が実測で `errSecNotAvailable` を得ている。
  出典: <https://developer.apple.com/forums/thread/721674>、Apple TN3137。
  ⇒ アプリと拡張が `keychain-access-groups` を持っていても、**読み手である拡張が
  そのキーチェーンを使えない**ので意味がない。
* **D（証明書認証で秘密をなくす）は当面不可。** このサーバの SSTP 認証は PAP と
  MS-CHAPv2 だけで、EAP 分岐が無い。実測 LCP（`docs/live-results.md`）:
  PAP 提案 → Nak → MS-CHAPv2 で確定。PPP の認証方式はサーバが提案するので
  クライアント単独では変えられない。サーバ側が EAP を持つようになれば最善手に戻る。

### M2-1 — 拡張の sandbox は root 専用ファイルを読めるか（案 A の前提）

「root なら任意のパスを読める」は**成り立たない**。システム拡張は root でも sandbox の
中に居る。実測済みの境界:

* 拡張自身の `UserDefaults` の実体は `/var/root/Library/Group Containers/<group>/…`
  になる（`docs/gui.md` 潰れた経路 3）
* root であっても**利用者の** group container へ書くと EPERM
  （同 潰れた経路 4）— POSIX ではなく sysex の sandbox が止めている

候補は `SSTPCore.CredentialFilePaths.candidateDirectories`（**書き手と読み手が同じ
宣言を読む**。別々に持つと、書いた場所と読む場所が食い違って「資格情報が無い」に
見える壊れ方をする）:

1. `/var/root/Library/Group Containers/2U5G544JTD.com.ratrun.sstpclient` — 第 1 候補
2. `/Library/Application Support/com.ratrun.sstpclient`
3. `/var/db/com.ratrun.sstpclient`

### M2-2 — `startVPNTunnel(options:)` は sysex に届くか（v18/v19履歴）

当時、拡張には「アプリからの受け取りを待つ」実装があり、動く transport の有無が
当時は未確認だった。`sendProviderMessage` は実測で届かず（`docs/gui.md` 潰れた経路 2）、
公証済み v18/v19 の `startVPNTunnel(options:)` では options present と資格情報受領を確認した。
しかし v21ではpublic marker後のprovider-message未達を確認し、appSuppliedは現行productionから除外した。

### 旧 probe 測定手順（現在は実施しない）

以下は、probe ビルドが公証・有効化できないと判明する前の手順である。Path C の判定には
使わず、上記の正式 v19 公証済み実機QAを v18/v19 の履歴証拠として参照する。

★ 先に一度だけ: リポジトリを移動したことがあるなら scratch を捨てる。
   scratch の module cache に旧絶対パスが残っていると、ソースが正しくても
   `missing required module 'SwiftShims'` で死ぬ（実測で 2 回踏んだ）。
   build-app.sh はこのエラーを名指しで検出して対処を出すので、迷わない。

```
rm -rf build/swiftpm        # あるいは SSTP_PURGE_STALE_SCRATCH=1 を付ける
```

★ もう一つの罠: **拡張の CFBundleVersion を上げないと OS は古いコピーを動かし続ける。**
   probe を足しても実行されず、「出力が無い」を「読めなかった」と誤読する。
   build-app.sh は組んだ版と OS 側の版が同一なら**署名より前に失敗する**ので、
   気づかないまま進むことはない（override は SSTP_ALLOW_SAME_SYSEX_VERSION=1）。

```
# 1. 拡張の版を上げる（コードを変えたなら必須）。3 つの Info.plist を同時に揃える
#    （ProviderClassNamePinTests が 3 つの一致を要求する。build-app.sh の失敗文も同じ 3 つを案内する）
plutil -replace CFBundleVersion -string "<次の番号>" \
  Resources/SSTPApp/Info.plist Resources/SSTPTunnel/Info.plist \
  Resources/SSTPTunnelAppex/Info.plist

# 2. probe 版を作る（配布不能な別成果物。timestamp は強制的に外れる）
SSTP_PROBES=1 SSTP_SIGN=devid ./scripts/build-app.sh

# 3. sstpcred を probe 定義つきで作る
#    ★ build-app.sh は sstpcred を作らない（製品バンドルに入れない方針なので）。
#      probe サブコマンドは #if SSTP_PROBES の内側にあるので、定義を付けて作る。
swift build -c release --scratch-path build/swiftpm -Xswiftc -DSSTP_PROBES --product sstpcred

# 4. 候補パスへ 0600 root:wheel のマーカーを置く（本番の資格情報には触らない）
sudo ./build/swiftpm/release/sstpcred --probe-credential-paths

# 5. probe 版を /Applications へ置いて拡張を有効化し、接続を 1 回試す
#    （probe 版は別バンドル名なので出荷版と共存できる）

# 6. 拡張のログを読む
log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' \
  | grep -E 'credential-path probe|startTunnel options'

# 7. マーカーを片付ける
sudo ./build/swiftpm/release/sstpcred --probe-credential-paths-clean
```

読み取り方:

| ログ | 意味 |
|---|---|
| `credential-path probe: path=… open=OK read=1` | 旧 probe で、そのパスが**案 A の候補**だったことを示す |
| すべて `open=FAIL errno=1`（EPERM） | 旧 probe では案 A の置き場が無いと判定する想定だった |
| `startTunnel options keys=sstp-probe-marker` | 旧 probe で**案 C の配管が成立**したことを示す |
| `options=nil` のまま | 旧 probe では案 C を不成立と判定する想定だった。正式 v19 実機結果とは異なる |

### 案 A と案 C の選択（履歴）

| | 読める主体 | OS が強制するか | ログイン不在での VPN | 保存時の暗号化 |
|---|---|---|---|---|
| **A** root 専用 0600 ファイル | root のみ | POSIX DAC（カーネル。直接測れる） | 成立する | **失う**（平文。FileVault 依存。バックアップは露出面） |
| **C** 接続時にアプリが渡す | そのユーザのセッション（+ コード同一性 ACL） | login キーチェーンのユーザ分離 | **機能は正式 v19 実機で成立。ただし cross-user 閉鎖は失敗（2026-08-31）** | 保つ |

★ 重要な前提の確認: **この製品は on-demand を意図的に切っている。**
`TunnelController.swift` に
「on-demand は入れない。人が明示的に起動したときだけ動く。」とあり
`isOnDemandEnabled = false`。再接続も完全にアプリ主導（`SessionCoordinator` が
`ReconnectPolicy` を持ち、拡張側に自律再接続は無い）。
⇒ v19 の Path C は採用経路・出荷経路とは認めない。v22では rootFile を採用し、
独立読み取り監査と provider 実機測定を完了している。

### 出荷ゲートへの影響（v19時点の履歴）

System キーチェーン機構の M1 判定は READABLE のままであり、Path C の機能成功だけでは
cross-user の可視性を閉じられなかった。したがって出荷ゲートは未解決として扱い、公証可能な
成果物の生成を停止した。正式 v19 の成果物も `DO NOT DISTRIBUTE` として隔離した。
v22の解決証拠はファイル冒頭に記録している。

### 出荷ゲートの状態（v19時点の履歴）

当時は未解決で、`scripts/release-security-gate.sh` は rc=1 を返した。v19は公証・接続機能には
成功したが、独立 cross-user probe が失敗したためである。現行v22の解決証拠は冒頭に置く。

### 判定値

* `READABLE` — 非 root に秘密が供される。System キーチェーン機構が cross-user readable
  であるという 2026-08-30 の実測結果であり、Path C 解決後もこの機構の判定は変わらない。
* `DENIED` — この測定条件では非 root に秘密が供されなかった。
* `INCONCLUSIVE` — 測定器または許可が不足し、結論を出せなかった。
  当時は未確定のため出荷ゲートを停止した。
* `RESOLUTION` = `RESOLVED` — `READABLE` の機構を偽って DENIED に変えるのではなく、
  製品秘密を unsafe store の保管場所・実行経路から除去し、独立 cross-user probe でも
  可視性が閉じた証拠をこの記録の近くに残した場合だけ設定する。v22 rootFile では、
  冒頭の独立監査と notarized 実機測定がその条件を満たす。

### install 時の挙動（旧 System キーチェーンの履歴）

旧 `sstpcred --install` は M1 の判定に関係なく続行した。現行の導入は
`sstpcred --install-file` による rootFile 保存であり、System キーチェーンを出荷経路にしない。

★ 実装状況を正確に書く（2 段に分かれている）:

* **実装済み** — `--install` は保存の前に、**設計上つねに真な事実**を警告として出す:
  項目のキーが uid を含まないので、この Mac の全 OS ユーザーで資格情報が共有される。
  root 権限の確認より**前**に出るので、非 root の試行でも見える。回帰は
  `scripts/test-sstpcred-warning.sh` が実バイナリを走らせて固定しており、文言だけでなく
  **「未実施の測定を実測したように書いていない」**ことも検査する。
* 現行 v22 では `--install-file` が root:wheel・0600・ACLなしを要求し、rootFile の
  読み取り監査で候補の権限・接続中status・秘密漏洩なしを確認する。

M1 の `READABLE` は System キーチェーンの歴史的事実であり、v22 provider がその項目を
読むことを意味しない。現行 production の sysex 配布は rootFile 単一 lane である
（appex 配布は keychainReference。末尾の M3 節）。

### 測定の実行方法

上の手順は `scripts/measure-m1-keychain-acl.sh` が実行する。

```
sudo ./scripts/measure-m1-keychain-acl.sh
```

このスクリプトは:

* **本番の資格情報に触らない** — service 名を別にしたおとり
  （`com.ratrun.sstpclient.m1probe`）を使う。形（System キーチェーンの
  generic-password + アプリ制限なし ACL）は本番と同じ。
* **秘密値を出力しない** — 読み出しの終了コードだけを見る。おとりの値はランダムで、
  記録にも残らない。
* **対照を 2 つ取る** — root で読めること（測定器が動いている証拠）と、
  不在項目の読み出しが失敗すること（測定器が失敗を検出できる証拠）。
  どちらかが崩れていたら `INCONCLUSIVE` を返す。
  ⇒ **「非 root が読めなかった」を無条件に `DENIED` と読み替えない。**
* **おとりを必ず片付ける**（trap）。
* 貼るべき `VERDICT` / `RESOLUTION` の 2 行と、測定条件（日時・macOS 版・各終了コード）を
  印字する。**このファイルの既存 2 行を置き換える**こと（追記しない — 行が 2 つになると
  出荷ゲートが記録不正として止める）。

`RESOLUTION` に `RESOLVED` を書けるのは、`READABLE` の原因を直して**再測定した人だけ**。
v22では冒頭に独立測定の結果を記録している。

判定表そのものは `--self-check`（root 不要・キーチェーンに触らない）で検査でき、
`scripts/test.sh` がそれを毎回走らせる。

## M3 — keychain-reference lane（appex）の cross-user 測定（枠。まだ未測定）

計画 A（`docs/plan-a-appex-keychain.md`）で追加する `keychainReference` lane は、appex
（利用者権限で動く App Extension）が login キーチェーンの永続参照（`passwordReference`）
を実際に解決できるか（U2）を**実機でしか確認できない**前提を持つ。この節はその測定手順の
**枠**であり、測定はまだ実施していない。以下の手順を実施し、両条件が成立するまで、この節に
結論を書かない（未測定を測定済みに見せない）。

### 測定手順（`docs/appex-device-gate.md` 手順6〜7 と同一。実行はそちら経由で行う）

1. appex（App Store entitlements、`dev` または `appstore` 署名）をビルドし、接続先に
   パスワードを入力・保存してから接続する。
   ```
   log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' --style compact \
     | grep -E 'credential lane|AUTH ok|startTunnel completed'
   ```
   に `lane=keychain-reference` と `AUTH ok` が出ること。`ifconfig` の utun にアドレスが
   載ることも確認する。出なければ U2 は偽で、`status=<OSStatus>` をこの節に記録して
   停止する（計画 B へ切替を検討）。
2. 接続中に**別の OS ユーザー**（例 `macports`）で cross-user 測定を行う:
   ```
   security find-generic-password -s com.ratrun.sstpclient.vpn
   scutil --nc status "SSTP Client" | grep -ci password
   ```
   前者が非 0（別ユーザーの login キーチェーンには無い）、後者が 0 であることの両方が
   成立すること。秘密本文は表示・保存しない。

両方が成立したときにこの節へ追記する記録行の書式は `docs/appex-device-gate.md` 手順7と
`scripts/build-app.sh` 「keychain lane の実測記録」節にある。測定が済んでいない現時点では、
この節にその記録行を書かない。
