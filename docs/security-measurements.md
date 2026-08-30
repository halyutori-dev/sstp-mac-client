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
RESOLUTION: UNRESOLVED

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

### 代替案と、その実現可能性の状態

| 案 | cross-user を閉じるか | 実現可能性 | 失うもの / 制約 |
|---|---|---|---|
| **A. root 所有 0600 のファイル** | 閉じる（root だけが読める） | **高**。権限は直接測れる。`sstpcred` は既に root なので書き込み経路の変更は小さい | キーチェーンの保存時暗号化と Keychain Access からの管理性。平文がディスクに載る（FileVault は全体暗号化だが、バックアップ経路は別途要注意） |
| **B. Data Protection キーチェーン + アクセスグループ** | 閉じる見込み（コード同一性で絞る） | **未確認**。root のシステム拡張が、ユーザ keybag に紐づく data-protection キーチェーンの項目へアクセスできるか。書き込み側の entitlement も要る（`sstpcred` は entitlement を持たない素の root ツールなので、書き込みを署名済みアプリ側へ移す必要がある） | 未確認のまま着手すると、また効かない対処に時間を使う ⇒ **先にスパイクで実測すべき** |
| **C. アプリが接続時に渡す（`startVPNTunnel(options:)`）** | 閉じる（秘密をユーザのログインキーチェーンに置ける） | **中**。API は存在する。現状 `TunnelController.swift:236` が `startVPNTunnel()` を**オプションなし**で呼んでいるだけで、「options が nil」は OS の制約ではない | **ログインユーザ不在での VPN（on-demand・起動時接続）ができなくなる。** アプリが動いていないと秘密を渡せない。加えて拡張が System キーチェーンへフォールバックしないようにする必要がある（残すと穴が残る） |

★ `PacketTunnelProvider.swift` の「`startTunnel(options:)` が nil であることを実測済み」
という記述は観測として正しいが、**OS が nil を返す**という意味に読まれうる。
実際はアプリが `startVPNTunnel()` をオプションなしで呼んでいるためである。
案 C はこの記述だけを根拠に閉じてはならない。

## M2 — 対処案 A / C を**両方とも出荷版に実装した**（比較は実機で行う）

★ 方針転換（2026-08-31）: probe ビルドで測る計画は**原理的に成立しない**と判明した。
`SSTP_PROBES=1` は secure timestamp を外すので notarize できず、notarize されていない
システム拡張は有効化を拒否される（実測: `FAILED CODE_SIGNATURE_INVALID` /
`spctl: rejected source=Unnotarized Developer ID`）。`systemextensionsctl developer` は
SIP 有効下では使えない。⇒ **拡張側の挙動は probe ビルドでは一度も測れない。**

そこで**両案を出荷版に実装し、設定 1 つで切り替えて比べる**形にした。
「測定」と「実装」が同じコードになるので、測るために別物を作る必要がない。

### 実装したもの

| 要素 | 場所 | 役割 |
|---|---|---|
| 経路の型 | `SSTPCore/CredentialStrategy.swift` | `systemKeychain` / `rootFile` / `appSupplied`。**未知の値は fail-closed 側へ倒す**（漏れる経路を既定にしない） |
| 経路の受け渡し | `providerConfiguration[credentialStrategy]` | アプリ → 拡張で**実測で届く唯一の経路**（`sendProviderMessage` は届かない） |
| 経路の永続化 | `SSTPApp/CredentialStrategyStore.swift` | App Group のファイル + 読み戻し確認（`UserDefaults` は跨プロセスで消える実測があるので使わない） |
| 切替 UI | `SSTPApp/SettingsView.swift` | 選んだ経路の性質（cross-user を閉じるか / ログイン不在で動くか）を**そのまま**表示する |
| 案 A の書き手 | `sstpcred --install-file` | 0600 root:wheel で**作成時から**閉じる。temp + atomic rename。**読み戻して検証** |
| 案 A の読み手 | `SSTPTunnel/RootFileCredentials.swift` | 候補を順に試し、**どのパスで読めたかを記録**。権限が 0600 root でないファイルは使わない（注入経路になる） |
| ファイル形式 | `SSTPCore/CredentialFileRecord.swift` | `ProviderMessage` の framing を再利用（上限・非空検査・username 照合を共有） |
| 案 C の運搬 | `TunnelController` → `startVPNTunnel(options:)` | `ProviderMessage.optionsKey` に framing 済みバイト列。秘密は `String` に載せない |
| 案 C の受け | `PacketTunnelProvider.startTunnel(options:)` | 既にある `inbox` へ入れる（受け皿は元からあり、動く transport が無かっただけ） |

### 比べ方（実機）

出荷版（notarize 済み）を 1 つ作れば、設定画面の「パスワードの保管場所」で切り替えて
両方試せる。拡張はどちらを使ったか・成功したか・失敗した理由をログに残す:

```
log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' \
  | grep -E '資格情報'
```

* 案 A: `資格情報ファイルの試行: <path> OK | <path> unreadable(errno=1) | …`
  ⇒ `OK` が付いたパスが sysex の sandbox が通す置き場。全部 errno なら案 A は不成立。
* 案 C: `options から資格情報を受け取った user.len=… secret.len=…`
  ⇒ これが出れば `startVPNTunnel(options:)` は sysex に届く。出なければ案 C は不成立。

### Fable の設計レビューで取り込んだ改善（Opus 5 が一次資料で検証したもの）

| 指摘 | 検証 | 対応 |
|---|---|---|
| `ProviderStatusFile` は**実在しない**（コメント内の幻） | grep で定義 0 件。`docs/gui.md:222` の実測結論「拡張 → アプリの報告経路は**存在しない**」と矛盾していた | `ProviderMessage.swift` の記述を訂正。報告は unified log で行う |
| `stat` → `open` は TOCTOU | 正しい。検査と読み出しの間に差し替えられる | `open(O_RDONLY\|O_NOFOLLOW\|O_CLOEXEC)` → `fstat(fd)` の順に変更。symlink 経由のすり替えも塞いだ |
| 通常ファイル要求が無い | 正しい。FIFO を置かれると read が永久にブロックし「無言で止まる」 | `S_ISREG` を要求 |
| エラー文に**ファイルの先頭バイト**が載る | 正しい。`badVersion(UInt8)` の付随値はファイルの 1 バイト目。生パスワードを誤って置かれたら漏れる | 付随値を落として **case 名だけ**にした |
| 経路間フォールバックを残すな | 正しい。(1) 漏れる経路へ戻りうる (2)「どの経路が動いたか」が曖昧になり比較の記録にならない | 死んだ `passwordReference` 経路を削除し、待ち受けを `appSupplied` 限定に。pin で復活を止める |
| `origin=explicit\|fallback` を出せ | 正しい。「設定がそうだった」と「壊れて倒れた」は別の事実 | `CredentialStrategy.Resolution` を追加し、拡張が両方を記録する |
| C の待ちが 20 秒は長い | 正しい。options 経由なら `startTunnel` 入口で同期的に届いている | 2 秒へ短縮 |

Fable の推奨のうち**採らなかった**もの:

* **経路を per-profile にする** — 妥当な指摘（案 C は username ごとに項目を持てる）だが、
  今回の目的は「2 案を比べる」ことなので、設定画面で 1 つ切り替える形にした。
  案 A のファイルは 1 組の (username, secret) しか持たないため、username が
  一致しないプロファイルでは**名前付きエラーで失敗する**（黙って別の資格情報を
  使わない）。この制限は `docs/limitations.md` に書く。
* **`fetchLastDisconnectError` で拡張 → アプリの報告を作る** — 有望だが sysex での
  到達性が未確認。今回は unified log を契約とし、`providerFailureReason` は
  空のままにしておく（「経路が見つかるまでは知らないと言う」既存の姿勢のまま）。

### 正直に書く: ゼロ消去の限界

案 C は `startVPNTunnel(options:)` で秘密を渡す。アプリ側は自分が作ったバッファを
ゼロ消去するが、**XPC を越えて OS が保持した複製は消せない**。消せるのは自分の
バッファまでで、それ以上は主張しない。

## M2（旧）— 対処案 A / C の可否（probe で測る計画。上記のとおり成立しなかった）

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

### M2-2 — `startVPNTunnel(options:)` は sysex に届くか（案 C の前提）

拡張には**既に「アプリからの受け取りを待つ」実装がある**
（`PacketTunnelProvider` の `inbox.wait(until:)`、最大 20 秒）。動く transport が
無いだけである。`sendProviderMessage` は実測で届かない（`docs/gui.md` 潰れた経路 2）。
`NETunnelProviderSession.startVPNTunnel(options:)` は**一度も試していない** —
アプリが `startVPNTunnel()` をオプションなしで呼んでいたため。

ここで渡すのは**非秘密のマーカーだけ**。「届くか」が未確定のまま秘密を載せる経路は
作らない。

### 測定の手順（1 回のビルド + 1 回の接続で両方測れる）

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
# 1. 拡張の版を上げる（コードを変えたなら必須）
plutil -replace CFBundleVersion -string "<次の番号>" \
  Resources/SSTPTunnel/Info.plist Resources/SSTPApp/Info.plist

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
| `credential-path probe: path=… open=OK read=1` | そのパスは**案 A の置き場になる** |
| すべて `open=FAIL errno=1`（EPERM） | 案 A は置き場が無い ⇒ 案 C か、root XPC helper へ |
| `startTunnel options keys=sstp-probe-marker` | **案 C の配管が成立**する |
| `options=nil` のまま | 案 C は配管ごと不成立 ⇒ 案 A へ倒す |

### 案 A と案 C の選択（測定後の判断）

| | 読める主体 | OS が強制するか | ログイン不在での VPN | 保存時の暗号化 |
|---|---|---|---|---|
| **A** root 専用 0600 ファイル | root のみ | POSIX DAC（カーネル。直接測れる） | 成立する | **失う**（平文。FileVault 依存。バックアップは露出面） |
| **C** 接続時にアプリが渡す | そのユーザのセッション（+ コード同一性 ACL） | login キーチェーンのユーザ分離 | **不成立** | 保つ |

★ 重要な前提の確認: **この製品は on-demand を意図的に切っている。**
`TunnelController.swift` に
「on-demand は入れない。人が明示的に起動したときだけ動く。」とあり
`isOnDemandEnabled = false`。再接続も完全にアプリ主導（`SessionCoordinator` が
`ReconnectPolicy` を持ち、拡張側に自律再接続は無い）。
⇒ **「ログイン不在での VPN」は満たすべき要件ではない。** したがって
両方の配管が成立するなら **案 C が優先**である（機械全体で共有される秘密を
置き場所ごと無くせるうえ、保存時の暗号化も保てる）。
案 A は、案 C の配管が成立しなかった場合の受け皿。

### 出荷ゲートへの影響

解決するまで出荷ゲートは notarize 可能な成果物の生成を止め続ける。
`RESOLUTION` に `RESOLVED` を書けるのは、対処を入れて**再測定**した後だけ。
現状は「未解決だが、未解決のまま出荷される経路は無い」状態である。

### 出荷ゲートの状態

`READABLE` かつ `RESOLUTION` が解決済みでないので、**notarize 可能な成果物の生成は
停止する**（`scripts/release-security-gate.sh` が rc=1 を返す）。これは正しい挙動。
`RESOLVED` を書けるのは、原因を解消して**再測定**した後だけ。

### 判定値

* `READABLE` — 非 root に秘密が供される。OS ユーザー間の境界を満たさないため、ACL
  を再設計し、実測で解決を確認するまで Developer ID / distribution の出荷を止める。
  **← 2026-08-30 の実測はこれ。**
* `DENIED` — この測定条件では非 root に秘密が供されなかった。
* `INCONCLUSIVE` — 測定器または許可が不足し、結論を出せなかった。
  未確定のため出荷ゲートは停止する。
* `RESOLUTION` = `RESOLVED` — `READABLE` の原因を解消した証拠をこの記録の近くに残した
  場合だけ設定する。説明文を書き換えただけでは出荷ゲートを通してはならない。

### install 時の挙動（出荷ゲートとは別）

`sstpcred --install` は M1 の判定に**関係なく続行する**。復旧経路
（新しい資格情報を保存する唯一の手段）を塞がないためで、配布物の出荷ゲートとは別の話。

★ 実装状況を正確に書く（2 段に分かれている）:

* **実装済み** — `--install` は保存の前に、**設計上つねに真な事実**を警告として出す:
  項目のキーが uid を含まないので、この Mac の全 OS ユーザーで資格情報が共有される。
  root 権限の確認より**前**に出るので、非 root の試行でも見える。回帰は
  `scripts/test-sstpcred-warning.sh` が実バイナリを走らせて固定しており、文言だけでなく
  **「未実施の測定を実測したように書いていない」**ことも検査する。
* **未実装** — 測定に基づく分岐。すなわち「install 時に非 root 可読性を実測し、
  `READABLE` なら実測値を添えて警告、**判定不能なら die**（`--allow-unverified-acl`
  明示時のみ続行）」は存在しない。これは WP12（M1 の実測結果が出てから着手する
  条件付き work package）の仕事で、M1 が未実測の間は着手できない。

つまり現状の警告は「測っていないので、この Mac 上の任意のプロセスから読めるものとして
扱え」という趣旨であり、`READABLE` を観測したことの報告ではない。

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
測定スクリプトは常に `UNRESOLVED` を出す（自分で解決を主張しない）。

判定表そのものは `--self-check`（root 不要・キーチェーンに触らない）で検査でき、
`scripts/test.sh` がそれを毎回走らせる。
