# 計画 B: 設計・実装の問題の解消（外部の振る舞い・UI は変えない）— 監査結果と修正計画

作成 2026-10-04。対象は private-v8.7 / build37 のソース（未コミットの作業ツリー）。
**この文書は Opus / Sonnet 級のモデルが単独で実行できるように書いてある。** 読み手は本リポジトリを初めて開く前提。
判断が要る箇所はこの文書が決めている。ここに無い判断が必要になったら、推測で進めず作業を止めて利用者に聞くこと。

> **2026-10-04 実行結果**: §4 の WP1〜WP21 を Opus/Sonnet のサブエージェントで実行し、lead（Fable）が WP ごとに独立再検証（4 バンドル合計のテスト件数・字面ゴールデン・grep）と self-auditor（6 回）で確認した。WP22 は不実施（WP20/21 に吸収）。最終: テスト 880 → 932（skipped 3・failures 0）、シェルテスト 68 → 115、字面ゴールデン差分は各 WP の「許す差分」のみ。各 WP の「実装時の記録」に計画との差異を残した。§5（承認待ち）は未実施。コミットは未実施（`build/backups/` に baseline と WP ごとの zip）。実機ゲート §2.4 と WP19 の目視は未実施。
>
> 前作 `docs/plan-a-appex-keychain.md` と同じ読者・同じ規律。現行の実装履歴は
> `docs/appstore-credential-implementation.md`、残っている既知の限界は同文書の
> 「2026-10-01〜04」節と `tmp/FABLE-APPSTORE-PRIVATE-V8.7-DEVICE-RESULT.md`。

---

## 0. 読む前に

### 0.1 この計画が約束すること・しないこと

* **約束する**: 下の §4 の各 WP（作業単位）を終えても、アプリの外から見える振る舞いと画面は変わらない。
  同じ操作で同じ画面・同じラダー文言・同じ NE 呼び出し・同じタイミング。変わるのは内部の構造・テストの形・コメントだけ。
* **約束しない**: §5 に挙げた項目は**直すと振る舞いが変わる**（不具合の修正を含む）。それらは WP に含めない。
  利用者が §5 の項目ごとに「直す／直さない」を決めてから、別の作業として行う。
* 監査の範囲は、未コミットの変更集合（v8 の資格情報 lane・appex パッケージング・自動再接続）とその隣接コード。
  コミット済みの中核（`SSTPCore` の transport / PPP / SSTP 状態機械）は今回の範囲外で、別の監査が要る。
  例外は 2 つだけ。WP6: `SSTPSessionFailure`（`SessionLadder.swift`）に省略可能なフィールドを 1 つ足し、init に既定値付きの引数を 1 つ足し、`SSTPSessionDriver.swift` の **CHAP 応答を受ける catch 1 箇所**（`deliver` の `.chap` 分岐、`session.receive(payload)` の catch。2026-10-04 実装時は :626-634。計画の初稿が指した :519-523 は `MSCHAPv2Authenticator.init` の catch で、691 はそこへ届かない）でその値を渡す。WP9: `Seam.swift` に関数を 1 つ足す。SSTPCore のそれ以外の行は触らない。

### 0.2 用語

| 語 | 意味 |
|---|---|
| **SC** | `Sources/SSTPApp/SessionCoordinator.swift`（1189 行。画面と NE の間。MainActor） |
| **TC** | `Sources/SSTPApp/TunnelController.swift`（NE の単一の駆動点。1 秒ごとに `loadAllFromPreferences`） |
| **PTP** | `Sources/SSTPTunnel/PacketTunnelProvider.swift`（拡張。`ProviderLifecycleState` / `ProviderLifecycleContext` を含む） |
| **pin テスト** | ソースを**文字列走査**して不変条件を固定するテスト。実装の字面を変えると赤になる。本計画の最大の障害物（§2.3） |
| **挙動テスト** | 入力（偽の NE 状態など）を与え、出力（`store.state`・ラダー）を assert するテスト。pin の置き換え先 |
| **ホットファイル** | SC・TC・PTP。複数の WP が触るので、**同時に 1 つの WP だけ**が触る（§3.2） |
| **利用者ゲート** | この Mac から自動化できず、利用者（リポジトリ所有者）の操作が要る作業 |
| **lane / 経路** | 拡張がパスワードをどこから得るか。`SSTPCore.CredentialStrategy`。現行は `rootFile`（sysex・root 専用ファイル）と `keychainReference`（appex・Data Protection キーチェーンの永続参照） |
| **sysex / appex** | システム拡張（root・Developer ID 配布）／アプリ拡張（利用者権限・App Store 配布）。同じ `PacketTunnelProvider` を 2 つの入口ターゲットから使う |
| **署名モード** | `SSTP_SIGN=adhoc / dev / devid / appstore`。`SSTP_ENTITLEMENTS=development / distribution / appstore` は entitlements の変種 |
| **世代（generation）** | (拡張) `ProviderLifecycleState` が start ごとに増やす番号。古い start のコールバックを無効にする。(ジャーナル) 資格情報項目の UUID。保存し直すたびに新しい世代を作り、公開後に旧世代を消す |
| **ラダー** | SC が持つ画面向けのログ行（`append(...)`）。利用者が読む唯一の経緯の窓なので文言は UI |
| **tick** | SC `syncFromTunnel()` の 1 回（1 秒ごと）。テストでは手で呼ぶ |
| **epoch** | SC の再接続エピソード番号。cancel 済みの待機タスクが遅れて再開しても、epoch が古ければ何もしない |
| **vanish（消えた開始）** | 開始要求が戻ったあと 5 秒間、NE の状態変化を一度も観測しなかった開始。ネットワークが無いとき NE は 2 ms で disconnected に戻すので、1 秒の tick では見えない |
| **691** | MS-CHAPv2 の認証拒否コード。拡張は NSError code 691 で、アプリは `ProviderFailureCode.authenticationRejected` で扱う |
| **SSTP-101** | 画面のエラー番号。`TunnelUIError.offline`（インターネットに接続されていません）。SSTP-999 は `.unexpected` |
| **heartbeat** | 拡張が 5 秒ごとに出す生存ログ（`startHeartbeat`）。NE の keepalive ではない |
| **ジャーナル / reconcile** | `CredentialJournal`: 資格情報の世代の記録。`reconcile` はディスクの profile とキーチェーンの実在から記録の状態を決め直す処理（`CredentialReconciler` / `CredentialIntegrityModel`） |
| **probe / `SSTP_PROBES`** | 検証用の CLI 経路。`#if SSTP_PROBES` でのみコンパイルされ、出荷形には入らない |
| **M1** | `build-app.sh` 内の「キーチェーン ACL 計測」ステップの名前（Apple M1 とは無関係） |
| **profile** | 2 つの意味がある。`ConnectionProfile`（接続先の保存設定）と Apple の provisioning profile（WP7 / WP20 / S18）。文脈で区別する |
| **Fable / Opus / Sonnet** | Claude のモデル系列。本計画は Fable が作成し、Opus / Sonnet が実行する |

### 0.3 実行時の規律（必ず守る）

* `~/.claude/CLAUDE.md` の 11 ステップ（TDD → `/self-audit` → `/audit-loop`）。本計画は **FULL モード**（「実装」「リファクタ」を含む）。
  WP ごとに `/self-audit` → `/audit-loop <session_id>` を回す。
* テストは `TEST_SCRATCH_PATH=/tmp/sstp-test bash scripts/test.sh` で回す（素の `swift test` は `missing required module 'SwiftShims'` で死ぬことがある）。
  基準は **880 件・失敗 0・既知スキップ 3**。件数が減る WP は、減る理由（削除した pin の一覧）を完了報告に書く。
* **先にテストを書いて赤を確認してから実装する。** 赤にならないテストは検証していない。
* 既存テストを**緩めない・黙って消さない**。本計画が名指しで「置き換える」と書いた pin だけを、置き換え先の挙動テストが緑になった**後**に削除する（§4 各 WP の「pin への影響」）。
* 秘密（パスワード）は `String` にしない。ログ・エラー文・テスト名・コミット文・チャットに値を出さない。テストの秘密は合成値（`synthetic-…`）だけ。
  本物のキーチェーン・VPN 構成・証明書・プロファイルに触らない（`scripts/test.sh` の範囲内だけで作業する）。
* 接続・切断・アプリ終了・拡張の再登録・`--keychain-selftest` の実行・署名ビルド（`scripts/build-app.sh`）は、効果を説明して利用者の承認を得てから。
  `git reset` / `clean` / 既存変更の破棄 / コミット / マージ / 公証 / 提出はしない。**コミットは WP ごとに利用者が行う**（実行者は WP の完了報告で「コミットしてください」と依頼する。§2.1）。
* 新しい文書・成果物を作るとき、既存の同名ファイルを上書きしない（番号付きの新名で作る）。ソースファイルを編集すること自体は作業なので当然行う。削除はゴミ箱へ（恒久削除しない）。
* 文書の散文に `VERDICT:` / `RESOLUTION:` という字面を書かない（出荷ゲートが止める）。
* シェル（Bash ツール）で変数名 `path` を使わない（zsh が PATH と結びつける）。`log show` は `/usr/bin/log show` と書く。
* 完了報告は「実機で確認した／単体テストだけ／未検証」を成果物ごとに分けて書く。§2.4 の実機ゲートは**利用者にしかできない**。

---

## 1. 監査の結論（要約）

4 系統（アプリの接続層 / 拡張 / 永続化と資格情報 / ビルドゲートと画面）を読み、指摘を 1 件ずつ grep と実コードで裏取りした。

| 系統 | 振る舞いを変えずに直せる（→ §4 WP） | 振る舞いが変わる（→ §5 承認待ち） |
|---|---|---|
| アプリの接続層（SC / TC / `NetworkPathWatcher` / `ReconnectPolicy`） | 注入不能で直接テストできない構造、13 個のフラグに散った状態、重複した中止分岐、文字列で分岐する失敗判定、未使用コード 8 件、古いコメント | 再接続を止めた後に画面が「再接続中」で残る経路、中止後の開始要求の失敗が現在の画面を上書きする経路、`.invalid→.disconnected` のエッジの誤読、ほか |
| 拡張（PTP / `CredentialInbox` / `KeychainCredentialStore`） | 「一度だけ」の印が 4 つに増えた lifecycle、未使用 API 4 つと未使用フィールド 5 つ（テストがそれを固定している）、秘密の寿命・ゼロ消去の慣用句の不揃い、691 判定の文字列一致 | 畳んだ世代が「現在」のまま残り読み取りループが復活する競合、接続後の設定再適用の失敗が握り潰される経路、同じ失敗の多重ログ |
| 永続化・資格情報（`CredentialJournal` 等） | 「移行済みか」「どの項目を持つか」の述語が 10 箇所に再実装、保存の読み戻し検証が 3 回実装、長い関数、二重の問い合わせ構築 | **孤児判定の述語が実際の保存キーと食い違い、旧形式プロファイルの生きた資格情報を利用者の確認付きで消せる**（P1）、`previousGeneration` の取りこぼし、ほか |
| ビルドゲート・画面 | **署名後の entitlement 検査が部分一致で、2 変種で誤って PASS する**（ゲートの正しさ。アプリの振る舞いではない）、絶対に通らない分岐とそれを固定する pin、定数の多重綴り、SwiftUI の `body` 内のファイル I/O、判断ロジックが view に居る | 変種と profile の整合検査の追加（いま許している組合せを拒否する）、`WindowGroup` の二重ウインドウ |

件数: WP 22 本（§4）、承認待ち 23 件（§5）、却下 30 件超（§6）。

---

## 2. 挙動を保存するためのオラクル（WP に着手する前に用意する）

「振る舞いを変えない」は宣言ではなく**検査**にする。次の 4 つを WP ごとに通す。

### 2.1 基準点（利用者ゲート・最初に 1 回）

作業ツリーは 88 件が未コミットで、v8 の実装と v8.7 の修正が混ざっている。この上にリファクタを積むと WP 単位で戻せない。
**利用者が最初に現状をコミット（またはタグ）する。** 実行者はコミットしない。以後の比較はすべてこの基準点に対して行う。

```bash
git -C <worktree> rev-parse HEAD   # 基準点の SHA を完了報告に残す
```

### 2.2 字面のゴールデン（WP ごとに差分ゼロ）

画面に出る文字列は UI そのものなので、変更前に抽出して保存し、WP の後に diff する。出力先はスクラッチ（リポジトリに入れない）。

```bash
G=/tmp/sstp-golden; mkdir -p "$G"; export LC_ALL=C
# ★ grep は必ず /usr/bin/grep と書く。Claude のシェルでは素の `grep` が ugrep の関数で、UTF-8 の 1 文字
#   （"—" など）を {2,} から除外する。/usr/bin/grep はバイト数で数える。混ぜると偽の差分が出る。
# アプリ側の全文字列リテラル（ラダー文言・画面文言・エラー文言を含む）。多重集合（件数付き）。
#   ファイル単位ではなく SSTPApp 全体で取る: 文字列が view から表示型へ移っても集合は変わらない。
/usr/bin/grep -ohE '"[^"]{2,}"' Sources/SSTPApp/*.swift | sort | uniq -c > "$G/app-strings.txt"
# store への遷移呼び出しの**メソッド名の集合**（件数でも引数でもない。重複分岐を 1 つにまとめると件数は減り、
#   変数名を変えると引数の字面は変わるが、呼ぶメソッドの集合は変わらない）
/usr/bin/grep -ohE 'store\.[a-zA-Z]+\(' Sources/SSTPApp/SessionCoordinator.swift | sort -u > "$G/sc-store.txt"
# 拡張のログ文言（多重集合）。PTP には `log.notice("""…""")` の複数行ログが 10 箇所あるので、
#   1 行用の grep では本文が取れない。perl で """…""" と "…" の両方を取る。
perl -0777 -ne 'while (/log\.(?:notice|error)\((""".*?"""|"[^"]*")/sg) { print "$1\n--\n" }' \
  Sources/SSTPTunnel/*.swift > "$G/ptp-log.txt"
# TunnelUIError の case と、アプリへ渡す NSError の code（数値は ProviderFailureClassification.swift の enum にある。
#   ProviderFailureNSError.swift には数値リテラルが無いので、そちらを grep しても空になる）
/usr/bin/grep -ohE 'case [a-zA-Z]+' Sources/SSTPUI/UIState.swift | sort > "$G/ui-errors.txt"
/usr/bin/grep -ohE 'case [a-zA-Z]+ = [0-9]+' Sources/SSTPCore/Transport/ProviderFailureClassification.swift | sort > "$G/ns-codes.txt"
/usr/bin/grep -c . "$G"/*.txt   # ★ どのファイルも 0 行であってはならない（0 行のゴールデンは何も検証しない）
```

2026-10-04 に現コードで 1 回実行した結果: `app-strings` 745 行、`sc-store` 10 行、`ptp-log` 108 行（33 件）、`ui-errors` 46 行、`ns-codes` 7 行。
`ptp-log` の抽出は補間の中に `"` があると手前で切れる（指紋であって全文ではない）が、決定的なので diff には使える。

WP の後に同じコマンドを `$G.after` へ出して `diff -r "$G" "$G.after"`。**差分は空**でなければならない。
例外は各 WP の「許す差分」に書いた行だけ。差分が出たら、まず「許す差分」に当たるかを見て、当たらなければ WP を戻す（利用者に報告してから）。
このオラクルは**字面の集合**しか見ない。呼び出しの**順序**（どの状態でどの文言が出るか）は WP11 の挙動テストが見る。両方で初めて「変えていない」と言える。

### 2.3 pin テストの地図（実行者の最大の落とし穴）

ソース文字列を読む pin テストは 39 ファイルある。ホットファイルを読むものは次のとおり（`grep -rhoE '"Sources/[A-Za-z/]+\.swift"' Tests | sort | uniq -c`）:
SC を読むテストファイルは 6（`CredentialPathPinTests`, `CredentialLaneUIPinTests`, `ProviderFailureWiringPinTests`, `ReconnectAbortOnAuthenticationRejectionTests`, `ReconnectAttemptVanishedTests`, `ReconnectNetworkWaitTests`）、TC を読むのは 3（前 3 つ）、PTP を読むのは `CredentialPathPinTests` と `ProviderFailureNSErrorTests` が中心。主なもの:

| pin テスト | 読む対象 | 固定している字面の例 | 置き換え先 |
|---|---|---|---|
| `Tests/SSTPUITests/ReconnectNetworkWaitTests.swift`（16 テスト・24 assert） | SC | `"} else if let offline = Self.vanishedStartError(networkSatisfied: network.isSatisfied) {"`、`if isRetry, let attempt = reconnectAttemptInFlight {` の 5 行リテラル | WP11 の挙動テスト |
| `ReconnectAttemptVanishedTests.swift`（8・9） | SC | `"guard startVanished || (lastSyncedStatus != nil && lastSyncedStatus != .disconnected)"` | WP11 |
| `ReconnectAbortOnAuthenticationRejectionTests.swift`（9・9） | SC / `ReconnectPolicy` | `abortReconnectForAuthenticationRejection()`、`store.failed(.reconnectGaveUp)` | WP11 |
| `ProviderFailureWiringPinTests.swift`（4・10） | SC / TC | `fetchLastDisconnectError`、`previousStatus != .disconnected` | WP11（SC 部分）。TC 部分は残す |
| `CredentialLaneUIPinTests.swift`（20・68） | TC / SC / 画面 | `coordinator.contains("CredentialLaneMessages.notStored")`、`SecureField(` の個数 | WP5 / WP19 で**個別に**更新 |
| `Tests/SSTPCoreTests/Diagnostics/CredentialPathPinTests.swift` | PTP / TC / lane | `inbox.clear()` が 3 回以上、`for i in buffer.indices { buffer[i] = 0 }`、`passwordReference` 代入の個数 | WP3 / WP9 で更新 |
| `Tests/SSTPTunnelTests/ProviderFailureNSErrorTests.swift` | PTP | `lifecycle.withTeardownCurrent(generation,`、`// MARK: - stopTunnel` で本文を切る | WP8 で更新。**`// MARK: - stopTunnel` は動かさない** |
| `ProviderClassNamePinTests.swift`、`KeychainSelfTestPinTests.swift`、`AppPackagingTests.swift` | plist / `build-app.sh` | 3 plist の `CFBundleVersion` 一致、self-test の分岐 | WP7 / WP21 |

規則: **pin を消すのは、その pin が守っていた意味を挙動テストが引き受けたと確認できた後だけ。** 各 WP に「どの pin を、何に置き換えるか」の表がある。
置き換え先が無い pin（構造規則そのもの。例「`ReconnectPolicy` に時計を持たせない」）は残す。

### 2.4 実機ゲート（利用者ゲート・最後に 1 回）

単体テストは NE を動かせない。§4 を終えたら、**利用者の承認を得て実行者が**開発署名ビルドを作り（コマンドは下の文書にある。署名 ID とプロファイルは利用者のもの）、build37 と同じ 5 場面を**利用者が**実機で確認する:
短い Wi-Fi 断（約 15 秒）／長い断（約 2 分）／待機中に「中止」／Wi-Fi なしで手動接続（SSTP-101）／利用者の切断（自動再接続が起きない）。
ビルド手順と「どの拡張が動いたかを UUID で確かめる」手順は `docs/appstore-credential-implementation.md` の 2026-10-01〜04 節と
`~/.claude/projects/.../memory/verify-which-appex-ran-by-uuid.md` に従う。CFBundleVersion は 3 plist 同時に 38 へ上げる（§4 WP7 の注意）。

### 2.5 変えてはならないと分かっている「負荷を担う癖」

実行者が「最適化」しがちだが、変えると挙動が変わるもの。WP の中で触らない。

* SC `.connected` 分岐は**毎秒** `store.established(...)` を呼ぶ（SC:813）。これが `assignedAddress` が後から判明したときに「不明」→実値へ更新する唯一の経路。エッジだけにしてはならない。
* TC `pollOnce` は `.disconnected` へ遷移する**前**に `fetchLastDisconnectError` を await し終える（TC:154-157）。順序を変えると 691 の専用文言が間欠的に出なくなる。
* SC の `startStatusSync` と TC の `startPolling` は独立した 2 本の 1 秒ループ。統合すると位相が変わる。統合は §5 S10 の承認後。
* `NetworkPathWatcher.start()` は `startSession` で呼ぶ（init ではない）。init に移すと起動時・単体テストで常駐する（§5 S11 と関係）。
* `MainActor.assumeIsolated` + `monitor.start(queue: .main)` の組（`NetworkPathWatcher.swift:31,37`）。片方だけ変えない。
* PTP の `settle` / `settleAndCancel` が出すログ行と NSError の domain/code（`ProviderFailureNSError.swift`）。重複ログの整理は §5 S12。

---

## 3. WP 一覧と順序

### 3.1 一覧

| WP | 内容 | 触るファイル | 推奨モデル | 目安 |
|---|---|---|---|---|
| 0 | 基準点とゴールデン（§2.1–2.2） | なし（スクラッチのみ） | Sonnet | 15 分 |
| 1 | 古いコメント・散文の同期 | PTP, `CredentialInbox.swift`, `ReconnectPolicy.swift`, SC, TC, `KeychainSelfTest.swift`, `KeychainCredentialStore.swift`, `docs/gui.md` | Sonnet | 1 時間 |
| 2 | アプリ側の未使用コード削除 | SC, TC | Sonnet | 1 時間 |
| 3 | 拡張側の未使用 API・フィールド削除、lifecycle テストの移設 | PTP, `CredentialInbox.swift`, `CredentialInboxTests.swift`, `CredentialPathPinTests.swift` | Sonnet | 2 時間 |
| 4 | 経路モード文字列を `RoutePlan.Mode` に一本化 | TC, PTP, `UIConnectProbe.swift`, `MainWindowView.swift` | Sonnet | 1 時間 |
| 5 | 「パスワードが保存されていません」を型付きエラーに | TC, SC, `CredentialLaneUIPinTests`, `CredentialPathPinTests` | Sonnet | 1 時間 |
| 6 | 691（認証拒否）を文字列一致でなく型で運ぶ | PTP, `ProviderFailureNSError.swift`, `ProviderFailureClassification.swift`, **`SSTPCore/Transport/SessionLadder.swift`（フィールド追加のみ）, `SSTPSessionDriver.swift:519-523`（1 catch のみ）**, 既存テスト | Opus | 3 時間 |
| 7 | 拡張 bundle id・パッケージング定数の単一化と pin | TC, `SystemExtensionInstaller.swift`, probe 2 本, `build-app.sh`, `AppPackagingTests` | Sonnet | 2 時間 |
| 8 | `ProviderLifecycleState` を純粋な状態機械 + 表テストに | PTP, 新規 `ProviderLifecycleStateTests.swift`, `ProviderFailureNSErrorTests` | Opus | 3 時間 |
| 9 | 拡張の秘密の寿命とゼロ消去の慣用句を揃える | PTP, `RootFileCredentials.swift`, `CredentialInbox.swift`, `KeychainCredentialStore.swift`, `SSTPCore/Seam.swift`, `CredentialPathPinTests` | Sonnet | 2 時間 |
| 10 | SC に注入の継ぎ目（NE・ネットワーク・時計） | SC, TC, `NetworkPathWatcher.swift` | Opus | 3 時間 |
| 11 | SC の挙動テスト（実機 5 場面 + 691 + 初回接続） | 新規 `SessionCoordinatorBehaviorTests.swift` | Opus | 4 時間 |
| 12 | SC の状態を 2 つの型に集約し、重複分岐を 1 つに。字面 pin を引退 | SC, pin 4 ファイル | Opus | 4 時間 |
| 13 | （任意）`ReconnectPolicy.Decision` を drop 用・attempt 用に分割 | `ReconnectPolicy.swift`, SC, `ReconnectPolicyTests` | Sonnet | 1 時間 |
| 14 | 「持つ資格情報」「移行済み」の述語を 1 箇所に | `ConnectionProfile.swift`, 再実装 12 箇所（7 + 5）, `CredentialStrategy.swift`, `KeychainCredentialStore.swift` | Sonnet | 2 時間 |
| 15 | `ProfileStoreObject.save` の結果を返す／合計の手計算を消す | `ProfileStoreObject.swift`, `ProfileStoreInspect.swift` | Sonnet | 1 時間 |
| 16 | キーチェーン問い合わせの純粋化と本番キーの pin、長い関数の分割 | `KeychainCredentialStore.swift`, `KeychainSelfTest.swift`, `SecureProfileEditorSession.swift` | Sonnet | 3 時間 |
| 17 | ジャーナル状態遷移の表（記述とテスト。強制はしない） | `CredentialJournal.swift`, `CredentialJournalTests` | Sonnet | 1 時間 |
| 18 | 資格情報 lane の解決を編集セッションで 1 回に | `ProfileEditorSheet.swift`, `SecureProfileEditorSession.swift`, `SettingsView.swift` | Sonnet | 1 時間 |
| 19 | 画面の判断ロジックを純粋な表示型へ | `ProfileEditorSheet.swift`, `SettingsView.swift`, `MainWindowView.swift`, SC, `CredentialIntegrityModel.swift`, `CredentialLaneUIPinTests` | Opus | 4 時間 |
| 20 | `build-app.sh` の entitlement 検査を完全一致に | `build-app.sh`, `test-build-app-shell.sh` | Sonnet | 2 時間 |
| 21 | 「無い」判定のパイプ、一時ファイル、絶対に通らない分岐 | `build-app.sh`, `KeychainSelfTestPinTests` | Sonnet | 2 時間 |
| 22 | （任意）シェルテストの到達範囲を広げる | `build-app.sh`, `test-build-app-shell.sh` | Sonnet | 3 時間 |

### 3.2 順序と直列化

* 依存: 0 → 1 → 2 → 3 → … の番号順が既定。**WP10 → 11 → 12** は厳密にこの順（継ぎ目 → 挙動テスト → 構造変更）。WP13（任意）をやるなら 12 の後。WP6 は 8 の前（PTP の `ProviderStartError` を先に確定）。WP13 と WP22 は飛ばしてよい（飛ばしたら完了報告に書く）。
* ホットファイル直列: SC を触る WP = 1, 2, 5, 10, 11, 12, 13, 14, 19。TC を触る WP = 1, 2, 4, 5, 7, 10。PTP を触る WP = 1, 3, 4, 6, 8, 9。同じファイルを触る WP は**同時に 1 つ**。並列化するなら、触るファイルが重ならない組（例: WP8 と WP14、WP16 と WP20）だけ。
* 各 WP の終わりに: `bash scripts/test.sh` 緑 → §2.2 の diff 空 → `/self-audit` → `/audit-loop <id>` → 完了報告（変えた pin の一覧・テスト件数の差・飛ばした手順を含む）→ **利用者がコミット**。次の WP は、そのコミットの上で始める。

---

## 4. WP 詳細

書式: **目的** / **根拠**（file:line は 2026-10-04 時点。着手前に必ず再確認） / **着手前の照合** / **手順** / **変えないこと** / **pin への影響** / **完了条件**。

### WP0 — 基準点とゴールデン

* 利用者が §2.1 のコミットを済ませたことを `git status --porcelain | wc -l` が 0 で確認。0 でなければ着手しない。
* §2.2 のゴールデンを `/tmp/sstp-golden` に出す。`TEST_SCRATCH_PATH=/tmp/sstp-test bash scripts/test.sh` を 1 回回し、末尾の `TESTS_EXECUTED=880 TESTS_FAILED=0` と、その上の `Executed … tests, with 3 tests skipped` の行を記録する（この文書で「テスト 880/0/3」と書くのはこの 3 値）。以後「`bash scripts/test.sh`」と書いてある箇所はすべてこの環境変数付きのコマンドを指す。

### WP1 — 古いコメント・散文の同期（挙動ゼロ変更）

* **目的**: コードが変わった後に逆向きに腐った散文を直す。読み手（次の WP の実行者）が偽前提で進むのを防ぐ。
* **根拠**（すべて現コードと矛盾）:
  * PTP:4-7「経路は張らない。`includedRoutes` は空のまま」— PTP:568-581 で経路を入れている。
  * PTP:15-18 と 382「production lane は rootFile だけ」— PTP:277, 411-444 は keychainReference も受ける。
  * PTP:312-313「runSession が 3 経路試す」— フォールバックは無い（PTP:446-449）。
  * PTP:528-532「理由は unified log にだけ残る」— `settle` は安定 NSError を渡す（PTP:770-773, `ProviderFailureNSError.swift`）。`docs/gui.md:255` も同じ理由で古い。
  * PTP:630-633「アプリが `handleAppMessage` で読む」— `handleAppMessage`（PTP:825-845）は ping にしか答えない。
  * `CredentialInbox.swift:1-4, 45-47` XPC 経由の inbox の説明 — 実行時に到達しない（WP3 で削除する対象）。
  * `ReconnectPolicy.swift:26-34` と SC:142-143「切断理由は使えない／分類できない」— `forceGiveUpForAuthenticationRejection`（RP:144）と SC:842 が 691 を分類している。
  * SC:819-825 同じ ★ 段落が 2 回。
  * TC:108「観測が止まっていないことを UI から見える」— `lastPolledAt` を読む UI は無い。TC:342-344 のコメントが説明する構造（複数の throw 点）は無い。
  * SC:952-954, TC:83-85, TC:161-163「アプリ再起動後も落ちたトンネルを profile に紐づけられる」— `startStatusSync()` は `startSession` からしか呼ばれない（SC:721）ので、再起動後は「接続」を押すまで同期が走らない。**事実だけ書く**（配線を変えるのは §5 S11）。
  * `KeychainSelfTest.swift:405-407`「`KeychainCredentialStore` は access group を確認しない」— 確認している（`KeychainCredentialStore.swift:274`）。
  * `KeychainCredentialStore.swift:218-225`「username 不一致は秘密を取る前に検出」— v2 項目では取った後（:336-338）。テスト名 `testResolveRejectsUsernameMismatchWithoutReturningTheSecret` も同じ主張をしている → テストの**名前と説明**だけ事実に合わせる（assert は変えない）。
  * `KeychainCredentialStore.swift:334-335`「`Data` はゼロ消去できない」— bridged NSData に限る。
  * 「login キーチェーン」という語が Data Protection 方式の規則（`SettingsView.swift:185-187`, `CredentialStrategy.swift:70-72`）と矛盾する箇所: TC:17, 37 / `AppPackaging.swift:7, 10` / SC:51, 678 / PTP:412 / `CredentialStrategy.swift:30-31, 52-53, 79`。
* **着手前の照合**: 各行を `sed -n` で読み、矛盾がまだあることを確認する。既に直っていれば飛ばす。
* **手順**: コメントだけを書き換える。コードは 1 文字も変えない。
* **変えないこと**: `// MARK: - stopTunnel`（PTP:813）は `ProviderFailureNSErrorTests.swift:158-159` が本文の切り出しに使う。**動かさない・改名しない。**
  pin テストの多くはコメントを剥がしてから走査する（`stripComments`）ので、コメントの変更で赤になることは原則無いが、`bash scripts/test.sh` で確認する。
* **pin への影響**: なし（赤になったら、その pin がコメントに依存していたということ。pin 側を修正する前に利用者に報告）。
* **完了条件**: テスト 880/0/3、§2.2 diff 空、`grep -rn 'includedRoutes.*空\|理由.*使えない\|login キーチェーン' Sources` が 0 件（最後は「規則として login を禁じる」文脈の 2 箇所を除く）。

### WP2 — アプリ側の未使用コード削除

* **根拠**（`grep -rn` で production 参照 0 件を確認済み）:
  * SC: `consumer`（:130）、`applyLadder`（:1129-1151）、`advanceIfConnecting`（:1157-1160）、`livenessSample`（:1172-1179）。この 3 関数は互いにしか参照されない。それにより `echoCount`（:132, 686）と `establishedAt`（:131, 685, 809）は書き込みだけで読まれない。
  * TC: `snapshotPhase`（:372-382）、`stopPolling`（:131-134）。TC:346-347 の `error is CancellationError` / `error as? Failure` は `do` 内で throw できるのが `startVPNTunnel()` だけなので真にならない。
* **着手前の照合**: 上の各シンボルを `grep -rn '<名前>' Sources Tests` し、production 参照が定義以外に無いことを再確認。**`lastErrorText` / `lastPolledAt` は消さない**（書き込みは生きている。読み手を足すのは §5 S16）。
* **手順**: 削除 → ビルド → テスト。`establishedAt` を消すと SC:809 の `if establishedAt == nil { establishedAt = .now }` も消える（副作用なし）。
  TC:337-349 は 2 つの dead な `if` だけ消す。**`startedSession?.stopVPNTunnel()` は残す**（NE 呼び出しの有無が変わるため。§5 S17）。
* **pin への影響**: `Tests/SSTPUITests/HonestyInvariantTests.swift` / `ReducerPurityTests.swift` が SC の liveness 関連を読んでいないか `grep -n 'livenessSample\|applyLadder' Tests` で確認。参照があれば、その assert は「SC が liveness を推測値で埋めない」の意図なので、同じ意図を「SC に `LivenessSample(` が現れない」という否定 pin に書き換える。
* **許す差分**（§2.2）: `sc-store.txt` から `store.updateLiveness(` が消える。唯一の呼び出し元が削除対象の `applyLadder`（一度も呼ばれない）だったため、実行時の呼び出し列は変わらない。`TunnelStore.updateLiveness` 自体は凍結面に残す。
* **完了条件**: テスト緑（件数は不変）、§2.2 diff は上の 1 行だけ。

### WP3 — 拡張側の未使用 API・フィールド削除と lifecycle テストの移設

* **根拠**:
  * `ProviderLifecycleState` の `withCurrentContext`（PTP:121）、`withSettledCurrent`（:138）、`claimSettle`（:186）、`begin()`（:77）は production 参照 0（`grep -rnE 'withCurrentContext|withSettledCurrent|claimSettle\b|lifecycle\.begin\(\)' Sources` で定義と docstring 以外に無し）。テストだけが使う（`CredentialInboxTests.swift:61-72, 163-194, 218-237`）。
  * `ProviderLifecycleContext` の `credentialReceiver`（:33。非 nil が代入される箇所が無い。:56 の `= nil` も一緒に消す）、`expectedUsername`（:34, :268 で書き :393 は局所変数を使う）、`inbox`（:32, 配達も await も無し）、`appliedAddress` / `appliedMode`（:38-39, :634-635 で書くだけ）。
  * 唯一の並行テスト `testLifecycleGateSerializesSettlementAgainstRestart` が dead API の `withSettledCurrent` を対象にしているので、production が使う `claimSettlement` / `withTeardownCurrent` の `begin` に対する直列化は**未テスト**。
  * `CredentialPathPinTests.swift:180` が `inbox.clear()` を 3 回以上要求し、dead な inbox の削除を禁じている。
* **着手前の照合**: 各シンボルについて `grep -rn` を実行し、結果を完了報告に貼る。`CredentialInbox.swift` の型のうち `InMemoryCredential` は使われている（残す）。`CredentialInbox` 本体・`EphemeralCredentialReceiver`・`StartMarkerOptions` 系は production 参照を数えてから決める。
* **手順**:
  1. 新規 `Tests/SSTPTunnelTests/ProviderLifecycleStateTests.swift` に、既存の lifecycle テスト（`CredentialInboxTests.swift:61-194`）を**production API だけ**で書き直して移す。`testLifecycleGateSerializesSettlementAgainstRestart` は `claimSettlement` と `withTeardownCurrent` を対象に書き直す（同時に `begin` が走っても古い世代が settle できないこと）。
     これらは**現コードの振る舞いを写すテスト**なので、現コードで**緑**になるのが正しい（赤になったら実装の不具合として報告し、直さない）。この WP で「赤→緑」になるのは pin だけ: 「`ProviderLifecycleContext` に `inbox` / `credentialReceiver` / `expectedUsername` / `appliedAddress` / `appliedMode` が無い」という否定 pin を先に書く（削除前は赤）。
  2. 移設テストの緑を確認してから dead API・dead フィールドを削除（否定 pin が緑になる）。`context.inbox.clear()`（PTP:247, 348）と `cancel()` 内（:58）も消える。
  3. production 参照 0 の型を `CredentialInbox.swift` から削除し、その型だけを対象にしていたテストを削除する（削除したテスト名を完了報告に列挙）。
* **pin への影響**: `CredentialPathPinTests.swift:180`（`inbox.clear()` ≥3）は固定対象が消えるので削除し、その意図（「前の lifecycle の資格情報が新しい lifecycle を満たさない」）を 1 の表テストの行で引き受ける。`ProviderFailureNSErrorTests.swift:165`（`withSettledCurrent` を含まない）は対象が消えるので、「`settleAndCancel` 本文が `withTeardownCurrent` を使う」（:163）だけ残す。
* **完了条件**: テスト緑（件数は移設分で増減しうる。差を報告）、§2.2 diff 空（ログ文言は変えない）。

### WP4 — 経路モード文字列を `RoutePlan.Mode` に一本化

* **根拠**: `RoutePlan.Mode`（`Sources/SSTPCore/RoutePlan.swift:19-26`, `CaseIterable`）があるのに、TC:77 `"vpn-subnet"`、TC:250 `["all", "vpn-subnet", "none"]`、TC:384 `== "all"`、PTP:269 `?? "vpn-subnet"`、`UIConnectProbe.swift:61` `?? "vpn-subnet"` が綴り直している（`MainWindowView.swift:286, 293` は既に `RoutePlan.Mode` を使っている。触らない）。
* **手順**: 先に pin を書く — `Tests/SSTPCoreTests/Profiles/RoutePlanTests.swift` に「`Sources` 配下（コメントを除く）で `"vpn-subnet"` と `"all"` のリテラルが `RoutePlan.swift` 以外に現れない」を追加（赤）。**`"none"` は pin しない**: PTP:629 の `?? "none"`（経路の表示用フォールバック）と `SessionLadder.swift:110` の `return "none"`（認証方式名）は `RoutePlan.Mode` と無関係で、置き換えてはならない。次に上の 5 箇所を `RoutePlan.Mode.vpnSubnet.rawValue`、`RoutePlan.Mode(rawValue:) != nil`、`RoutePlan.Mode.all.rawValue` に置き換える（緑）。
* **変えないこと**: TC:250 の検証集合は同じ 3 値。`RoutePlan.Mode.resolve` は未知値を `vpnSubnet` に倒す（fail-closed）が、TC:250 は未知値を**拒否**する。この 2 つの意味は違うので、TC:250 を `resolve` にしてはならない。
* **許す差分**（§2.2）: `app-strings.txt` で `"vpn-subnet"`（3 → 0）、`"all"`（3 → 1。残る 1 つはコメント）、`"none"`（1 → 0）が減る。これらは経路モードの**内部トークン**で画面には出ない（画面は `pickerLabel`）。リテラルは `RoutePlan.swift`（SSTPCore）へ一本化されたので SSTPApp の集合から消えるのが正しい。
* **完了条件**: テスト緑（+1）、§2.2 diff は上の 3 行だけ。

### WP5 — 「パスワードが保存されていません」を型付きエラーに

* **根拠**: SC:757 `detail.contains(CredentialLaneMessages.notStored)` が `String(describing: error)` の部分一致で分岐。TC:284, 294 が `Failure.start(CredentialLaneMessages.notStored)` を投げる。文言 1 つの変更で「接続は失敗するのにシートが開かない」黙った壊れ方になる（TC:28-33 の設計コメントが恐れている形）。
* **手順**: `TunnelController.Failure` に `case credentialNotStored` を追加する。`description` は、今投げている `Failure.start(CredentialLaneMessages.notStored)` の description と**完全に同じ**文字列 = `"トンネルの開始に失敗: " + CredentialLaneMessages.notStored`（TC:71 の書式）を返す。`notStored` 単体を返してはならない — SC:743-744 は `String(describing: error)` を `FAILED …` としてラダーに出すので、接頭辞が落ちると画面の文言が変わる。TC:284, 294 でそれを投げる。SC の catch は**1 つのまま**にし、変えるのは SC:757 の条件だけ: `detail.contains(CredentialLaneMessages.notStored)` → `case TunnelController.Failure.credentialNotStored = error`（`if case` で書く）。その後ろの `Self.shouldOpenCredentialSheet(isRetry:isEditing:)` のゲート、前の時刻記録・`FAILED` 行・`!isRetry` のときだけの `store.failed` は 1 文字も変えない（`isRetry` のときシートが開かないことは `SessionCoordinatorRemovalTests` の既存テストが見ている）。
  先に挙動テストを書く: `String(describing: TunnelController.Failure.credentialNotStored) == String(describing: TunnelController.Failure.start(CredentialLaneMessages.notStored))`（赤→緑）。
* **pin への影響**: `CredentialLaneUIPinTests.swift:414`（SC に `CredentialLaneMessages.notStored` が現れる）→「SC に `case TunnelController.Failure.credentialNotStored = error` が現れる」へ。:528-530（リテラルの単一宣言）は残す。`CredentialPathPinTests.swift:230` も同様に更新。
* **完了条件**: テスト緑、§2.2 diff 空。

### WP6 — 691 を型で運ぶ

* **根拠**: `ProviderFailureClassification.swift:51-53` が、`SSTPLadder.sanitize` で **160 字に切られた**文字列（`SessionLadder.swift:96-97`）に `"badCredentials(msChapError: Optional(691))"` が含まれるかで 691 を判定する。前置きが長くなる・enum の payload が変わると、691 が汎用の `.session` になり、自動再接続が誤ったパスワードで再試行する（アカウントロックの危険 — `ReconnectPolicy` が存在する理由）。`ProviderFailureNSErrorTests.swift:63` は手書きのリテラルで、production と同じ組み立て（`SSTPLadder.failureLine`）を通していない。
* **着手前の照合**: `grep -rn 'isAuthenticationRejected\|MSCHAPv2FailureReason' Sources` — 呼び出しは `ProviderFailureNSError.swift:36` の 1 箇所（2026-10-04 時点）。増えていたら、その呼び出しも型ベースに置き換える対象に入れる。
* **手順**:
  1. 赤テスト: production と同じ経路で文字列を作る（`failureLine(.auth(.badCredentials(msChapError: 691)))` 等。実際の型は `Sources/SSTPCore/Transport/SessionLadder.swift` と `SSTPSessionFailure` を読んで確定）。さらに「前置きを 160 字超にしても 691 と判定される」テスト（現状は赤）。
  2. `SSTPSessionFailure`（`Sources/SSTPCore/Transport/SessionLadder.swift:42-49`）は `{stage, reason: String}` で、691 は driver が `reason: short(error)` と文字列化した時点（`SSTPSessionDriver.swift:519-523`）で型を失う。そこで **§0.1 の例外として** `SSTPSessionFailure` に `public let msChapError: Int?` を足す（init の引数は既定 `nil`。既存の 33 箇所の呼び出しは無変更で通る）。driver の catch のうち **691 が実際に届く 1 箇所だけ**（`deliver` の `.chap` 分岐で `session.receive(payload)` を包む catch。`MSCHAPv2Authenticator.classifyFailure` → `receive` の経路。初稿の :519-523 は init の catch で誤り — 実装時に判明）で、`error` が `AuthFailure.badCredentials(msChapError:)` なら番号を渡す。
  3. `runSession` の catch（PTP:510）で `(error as? SSTPSessionFailure)?.msChapError` を取り出し、`ProviderStartError.session(text, msChapError: Int?)` として運ぶ。`asNSError()` は `msChapError == 691` なら従来と同じ code 691、それ以外は従来の汎用 code。**domain / code / localizedDescription は変えない**（§2.2 の `ns-codes.txt` で確認）。
  4. 文字列一致の判定（`ProviderFailureClassification.swift:51-53`）は削除。`SSTPSessionFailure` は `Equatable` なので、新フィールドは等値判定に入る — `Tests/SSTPCoreTests` で `SSTPSessionFailure(...) ==` を使うテストが赤になったら、期待値側に `msChapError: nil` を足す（意味は同じ）。
* **pin への影響**: `ProviderFailureNSErrorTests.swift:60-84` は型ベースに書き直す（assert の期待値は同じ code）。`ProviderFailureClassificationTests` のうち削除する文字列一致関数だけを対象にしていた 5 本（`testRecognizesTheMSCHAPv2Rejection691` ほか）は、型ベースの同値テストが緑になった後に削除する（実装時の記録: 8 → 3 本、Tunnel 側 +3 本、差し引き −2）。
* **完了条件**: テスト緑、`ns-codes.txt` 差分空、§2.2 diff 空。

### WP7 — 拡張 bundle id・パッケージング定数の単一化と pin

* **根拠**:
  * `?? "com.ratrun.sstpclient.tunnel"` が 4 箇所（TC:115, `SystemExtensionInstaller.swift:27`, `VPNTunnelProbe.swift:73`, `SystemExtensionActivationProbe.swift:88`）。`Resources/SSTPApp/Info.plist:33-34` の `SSTPTunnelBundleIdentifier` と `build-app.sh:65` の `TUNNEL_ID` は比較されていない。
  * `build-app.sh:951, 943` の `plutil -replace SSTPPackaging` / `SSTPTestLabel` は `AppPackaging.infoPlistKey`（`AppPackaging.swift:40`）/ `AppBuildIdentity.swift:18` の綴り直し。`build-app.sh:91` の `sysex|appex` は `AppPackaging.allCases` の綴り直し。
  * `build-app.sh:1159-1162` の版上げ手順は plist を 2 つしか挙げないが、`ProviderClassNamePinTests.testTheBundleVersionIsTheSameAcrossAppSysexAndAppex` は 3 つ（`Resources/SSTPTunnelAppex/Info.plist` を含む）を要求する。手順どおりにやると `swift test` が赤になる。
* **手順**:
  1. 既定値を 1 箇所に置く: 新規 `Sources/SSTPCore/TunnelBundle.swift` に `public enum TunnelBundle { public static let identifier = "com.ratrun.sstpclient.tunnel" }`（SSTPApp は既に SSTPCore を import している）。4 箇所から参照。pin: `Sources` 配下で `"com.ratrun.sstpclient.tunnel"` リテラルが `TunnelBundle.swift` の 1 箇所だけ（`scripts/build-app.sh:65` の `TUNNEL_ID` はシェルなので対象外。シェル側は 2 の preflight が plist と照合する）。
  2. `build-app.sh` の preflight に「`Resources/SSTPApp/Info.plist` の `SSTPTunnelBundleIdentifier == $TUNNEL_ID`」の `die` 検査を追加。`test-build-app-shell.sh` に、plist を改変した fixture で `expect_die` するケースを追加（fixture に `Resources/` が要る。無ければ最小の plist を置く）。
  3. `AppPackagingTests` に「`build-app.sh` が `plutil -replace \(AppPackaging.infoPlistKey) ` を含む」「`case` の腕が `allCases.map(\.rawValue)` と一致」の pin を追加。
  4. `build-app.sh:1159-1162` の文言を 3 plist に直す。`CFBundleShortVersionString` の 3 plist 一致 pin を `ProviderClassNamePinTests` に追加。
* **変えないこと**: plist の値そのもの。ビルドの成果物。
* **実装時の記録（2026-10-04）**: `Sources` のリテラルは 4 ではなく 6 あった。残り 2 つ（`ProviderFailureClassification.swift` の `ProviderFailureDomain.name` = NSError の domain、PTP の `Logger(subsystem:)`）は役割が別で、この WP のファイル外。pin は「`TunnelBundle.swift` に 1 つ、他はこの 2 ファイルに 1 つずつ、それ以外ゼロ」とした。
* **許す差分**（§2.2）: `app-strings.txt` から `"com.ratrun.sstpclient.tunnel"`（4）が消える（リテラルは SSTPCore へ移動。利用者に見える文字列ではない）。
* **完了条件**: テスト緑、`bash scripts/test-build-app-shell.sh` 緑（新ケース含む）。

### WP8 — `ProviderLifecycleState` を純粋な状態機械 + 表テストに

* **根拠**: 「一度だけ」の印が `settledGeneration` / `teardownGeneration` / `readLoopGeneration`（PTP:70-72）と、context 側の `heartbeat == nil`（:726）の 4 つに分かれ、2 種類の「現在」判定（`token == generation` :108, 188, 195 と `currentContext?.generation == token` :130, 140, 157, 171）が併存する。`settle` だけ `settled === context`（:759）を追加検査する。表現できるが到達しない組合せ（teardown 済みで未 settle）がある。並行テストは dead API を対象にしていた（WP3）。
* **手順**（**現状の振る舞いをそのまま写す**。§5 S5 の穴も「現状どおり」の行として表に入れ、コメントで S5 を指す）:
  1. 新規ファイル `Sources/SSTPTunnel/ProviderLifecycleMachine.swift` に `struct LifecycleMachine`: `enum Phase { case starting, completed, tornDown }`、`var phase: Phase`、`var readLoopStarted: Bool`、`var generation: UInt64`、`var hasContext: Bool`。`mutating func apply(_ op: Op, token: UInt64) -> Outcome` で `enum Op { begin, invalidate, settleOK, settleErr, teardown, claimReadLoop, isCurrent }`、`struct Outcome: Equatable { let allowed: Bool; let completionPending: Bool }`。`ProviderLifecycleState` はロックを取って `machine.apply` に委譲し、`allowed` のときだけ context の `cancel()` や body を呼ぶ。
  2. 表テスト `ProviderLifecycleStateTests`: 全 (phase × op × token の新旧) の行に `(allowed, completionPending, nextPhase)` を書く。期待値は**現コードの実行結果**（先に現コードで表を埋め、緑を確認してから置き換える）。
  3. 「現在」判定を 1 本に（`currentContext?.generation == token`）。`settle` の `settled === context` は世代が一意なので冗長 — 消してよいが、消す前に表テストで同値であることを確認。
  4. docstring: `settle` の「ちょうど 1 回」（:753）を「多くとも 1 回。世代が差し替えられた場合は 0 回」に直し、表に 0 回の行を置く。
* **変えないこと**: production の呼び出し順（`claimSettlement(cleanup:)` → `completionHandler`、`withTeardownCurrent` の中で `context.cancel()` → `cancelTunnelWithError` → 外で completion）。ロックの保持範囲。ログ行。
* **pin への影響**: `ProviderFailureNSErrorTests.swift:154-168` は `withTeardownCurrent(generation,` の字面を固定している。関数名を保つなら影響なし。変えるなら同テストを「`settleAndCancel` の本文が teardown 相当の op を呼ぶ」に書き換える。
* **実装時の記録（2026-10-04）**: 表は 108 行（6 つの開始状態 × 8 op × 新旧 token + read loop 変種 12）。§5 S5 を現状として固定した行は 9（tornDown の 3 経路 × `claimReadLoop` / `isCurrent` / `withCurrent`）。S5 を直すときは、この 9 行の期待値を反転し、ロック付き状態のテストの `probe`（tornDown と stopped を区別する探り）も作り直すこと。`settle` の `context:` 引数は未使用になった（WP9 で削除）。
* **完了条件**: テスト緑、§2.2 diff 空、表の全行が緑（行数を報告）。

### WP9 — 拡張の秘密の寿命とゼロ消去の慣用句を揃える

* **根拠**:
  * PTP:383 の局所 `credentials` は driver に渡した後も `try await driver.run()`（:490）の間ずっと生きる。driver 側は認証後に自分の参照を捨てる（`SSTPSessionDriver.swift:519, 523`、`CredentialPathPinTests` が `self.credentials = nil` を固定）が、provider 側の参照が残るので `InMemoryCredential.deinit` のゼロ消去は `runSession` が戻るまで走らない。
  * `RootFileCredentials.swift:135-137` は `var secret = decodedSecret; defer { ゼロ消去 }; InMemoryCredential(username:bytes:)` — COW のため defer は複製を消すだけ。PTP:425-428 が「この形は誤り」と説明して `consuming:` 初期化子へ直した当の慣用句が、既定 lane（rootFile）に残っている。
  * ゼロ消去が `for i in x.indices { x[i] = 0 }` のループ（`CredentialInbox.swift:37`、`RootFileCredentials.swift:109, 129, 136`、`KeychainCredentialStore.swift:115`、PTP:834 ほか）。解放直前の dead store は最適化で消されうる。`SecretBytes.deinit`（`Seam.swift:149`）は `memset_s` を使っている。
* **手順**:
  1. 赤 pin: 「`Sources` 配下で `InMemoryCredential(username:` が `bytes:` 付きで呼ばれない」（現状 `RootFileCredentials.swift:137` で赤）。
  2. `RootFileCredentials` を `InMemoryCredential(username: user, consuming: &secret)` に。defer を消す。
  3. PTP: driver の初期化（:459-487）の直後に `credentials = nil`。pin: 「`SSTPSessionDriver(` の後 20 行以内に `credentials = nil`」。
  4. `Sources/SSTPCore/Seam.swift` の `SecretBytes` の隣に `public func zeroize(_ bytes: inout [UInt8])`（`withUnsafeMutableBytes` + `memset_s`）を**追加**する（Seam.swift への変更はこの追加だけ）。置き換えるループは SSTPTunnel / SSTPKeychain / SSTPApp のものだけ（`CredentialInbox.swift:37`、`RootFileCredentials.swift:109, 129`、PTP:834、`KeychainCredentialStore.swift:79, 115`、`SecureProfileEditorSession.swift:131`、`KeychainSelfTest.swift:328`、`AppKeychainCredentials.swift:133`）。`sstpctl` / `sstpcred` / SSTPCore 内部の既存ループ（`Seam.swift:167, 193`、`MPPEKeys.swift`、`MSCHAPv2.swift`、`RootCredentialFileStore.swift`）は**置き換えない**（別の監査の範囲）。
* **pin への影響**: `CredentialPathPinTests.swift:110`（リテラル `for i in buffer.indices { buffer[i] = 0 }`）→「`zeroize(&buffer)` を呼ぶ」に。**実装時に判明**: `CredentialLaneUIPinTests.testTheEnteredSecretIsHandedOverAsAByteBufferAndWipedAfterwards` も `SecureProfileEditorSession.swift` の同じリテラルを固定していた → 同様に `zeroize(&bytes)` へ。
* **実装時の記録（2026-10-04）**: 計画が列挙しなかった同型ループが 4 つ残った（`SecureProfileEditorSession.swift:26, 52`、`KeychainSelfTest.swift:172, 175`）→ WP16 で置き換える。`InMemoryCredential.init(username:bytes:)` は呼び出し元ゼロ（dead）→ WP16 で削除。WP3〜6 の self-audit の指摘 2 件もこの WP で処理した: (i) WP6 の抽出行（driver の `.chap` catch の `if case .badCredentials(let number) = error` と `msChapError: msChapError)`）を `ProviderFailureNSErrorTests` の source pin で固定、(ii) `CredentialPathPinTests` の `context.inbox.wait` 不在 pin と説明コメント（WP3 で inbox 自体が消え、構造的に成立）を削除。
* **完了条件**: テスト緑、§2.2 diff 空。

### WP10 — SC に注入の継ぎ目

* **目的**: SC が直接テストできない唯一の理由は `let tunnel = TunnelController()`（SC:123）と `let network = NetworkPathWatcher()`（:124）と直読みの時計（:736, 742, 809, 829, 965, 1055）。`SessionCoordinator(store:profiles:credentialRemover:journal:)` は既にテストから構築されている（`SessionCoordinatorRemovalTests.swift:232` ほか）。
* **手順**:
  1. `protocol TunnelDriving: AnyObject`（MainActor）: SC が触るメンバだけ — `status`, `statusText`, `configuredRoutes`, `assignedAddress`, `routeScope`, `providerFailureCode`, `providerFailureReason`, `configuredProfileID`, `startPolling()`, `clearProviderStatus()`, `connect(_:credentialStrategy:)`, `disconnect()`。`TunnelController` を準拠させる。
  2. `protocol NetworkReachability`: `isSatisfied: Bool?`, `onChange`, `start()`。`NetworkPathWatcher` を準拠させる。
  3. `init` に `tunnel: any TunnelDriving = TunnelController()`, `network: any NetworkReachability = NetworkPathWatcher()`, `now: @escaping () -> ContinuousClock.Instant = { .now }` を追加。既存の呼び出し側は無変更。
  4. `syncFromTunnel()` を `internal` に（テストから 1 tick ずつ呼ぶため）。`SSTPClientApp.swift:87-88` の `coordinator.tunnel.startPolling()` / `pollOnce()` は `TunnelDriving` 経由で呼べるようにする（`pollOnce` も protocol に入れる）。
  5. 赤→緑: `FakeTunnel` を注入した SC を構築し、`fake.status = .disconnected` → `syncFromTunnel()` で `store.state` が変わる最小テスト 1 本。
* **変えないこと**: 既定引数で production の型が入るので、アプリの配線は同じ。`network.start()` の呼び出し位置（`startSession`）。
* **pin への影響**: `ProviderFailureWiringPinTests.swift:71`（`func syncFromTunnel` が存在）は `private` を外しても一致する。**実装時に判明**: `ReconnectAttemptVanishedTests.swift:87` が `self.sessionStartReturnedAt = .now` の字面を固定している → `= self.now()` に更新する（意味は同じ「開始要求が戻った後に刻む」。WP12 で引退する pin）。時計の直読みは WP2 で 1 つ消えたので 5 箇所。**WP11 着手時に判明**: `startSession` は `CredentialStrategyStore.current` を読み、これは**利用者の実 App Group コンテナ**のファイルを開く（legacy 値なら書き戻しもする）。テストからこれを通すと TCC の許可ダイアログで `xctest` が止まり、本番のファイルに触れる。4 つ目の継ぎ目 `credentialStrategy: @escaping () -> CredentialStrategy = { CredentialStrategyStore.current }` を init に足し、`startSession` の 1 読みを `credentialStrategy()` にした（同じ位置で 1 回、挙動不変）。**テストは App Group コンテナ・キーチェーンに一切触れないこと**を規律に加える。
* **完了条件**: テスト緑（+1）、§2.2 diff 空。

### WP11 — SC の挙動テスト（pin の意味を引き受ける）

* **目的**: 実機で確認した 5 場面と 691、初回接続のエッジを、注入した偽 NE で**順序どおり**に再生し、`store.state` とラダー末尾を assert する。これが WP12 のオラクル。
* **手順**（新規 `Tests/SSTPUITests/SessionCoordinatorBehaviorTests.swift`。各テストは tick（`syncFromTunnel()`）と `now` を手で進める）:
  1. 短い断: connected → disconnected（`reachedConnected`）→「2 秒待って再接続します（1/5）」→ 待機中に `network.isSatisfied = false` → 発火時に「ネットワークが無いため、復帰を待って…」→ `true` に戻す → `startSession(isRetry)` → connecting → connected →「再接続できました。」。
  2. 長い断: 1 と同じで、待機中に 2 分経っても `reconnect.attempt` が増えないこと（`waitingForNetwork` で保留）。
  3. 待機中に中止: `primaryAction()`（`.reconnecting`、偽 NE は `.disconnected`）→「自動再接続を中止しました。」→ `store.state == .off` → その後 `network` が `true` になっても `startSession` が呼ばれない（偽 `connect` の呼び出し回数 0）。
  4. Wi-Fi なしで手動接続: `network.isSatisfied = false`、`connect` は戻るが状態が `.disconnected` のまま → 5 秒経過 → `store.state == .failed(.offline)`。
  5. 利用者の切断: connected → `disconnect()` → disconnected → 自動再接続が起きない。
  6. 691: 再接続の試行中に `providerFailureCode = .authenticationRejected` で `.disconnected` → `store.failed(.reconnectGaveUp)`、`editingProfile` が対象 profile。
  7. 初回接続の `.invalid → .disconnected` エッジ: **現状の振る舞い**（オンラインなら「connected に到達せず…」の失敗、オフラインなら SSTP-101）を**そのまま**固定し、コメントで §5 S4 を指す。
  8. 開始要求の途中で中止: 偽 `connect` を continuation で止め、`primaryAction()` で中止、再開 → `disconnect` が 1 回呼ばれる（SC:730-734）。
  9. 既存 pin が固定していた細部: `.connecting` の `userRequestedStop` ガード（SC:796）、再試行中の `store.beginReconnecting` 維持（:690-691, 799-800）、`cancelReconnect` が `waitingForNetwork` を消す（:1125）。
  各テストは**現コードで緑**になるのが正しい（特徴づけ。この WP に「赤→緑」は無い）。赤になったら、実装の不具合か、テストの前提違い（偽 NE の順序が実機と違う）かを切り分けて報告し、実装は直さない。不具合なら §5 に追記する。
* **完了条件**: 9 本以上が緑。pin はまだ消さない（WP12 で）。

### WP12 — SC の状態集約と重複分岐の統合、字面 pin の引退

* **根拠**:
  * 開始の帳簿が 6 フィールド（`sessionStartSerial` :920, `sessionStartToken` :924, `sessionStartReturnedAt` :914, `sessionStartSawActivity` :916, `abortedStartSerial` :922, `userRequestedStop` :155）。token は :716 と :946 でしか増えず、serial は :718 でしか増えないので、「token 一致」=「serial 一致かつ判定が閉じていない」。判定を閉じる書き方が 3 通り（:944-947 / :831 の inline / :714-716）。
  * 再接続の帳簿が 4 フィールド + 回数の二重保持（`reconnectTask` :148, `reconnectingProfileID` :153, `reconnectAttemptInFlight` :911, `waitingForNetwork` :918、回数は `ReconnectPolicy.attempt` と `waitingForNetwork.attempt` にも）。表現できるが不可能な組合せ: `waitingForNetwork != nil && reconnectAttemptInFlight != nil` など。`startSession(isRetry:)` は回数を側面のフィールドから拾う（:690）。
  * `primaryAction` の `.connecting` と `.reconnecting` の「既に落ちている」分岐（:485-494 と :516-525）はログ文言以外同じで、後者は再レビューで後から足された（:518-520）。NE が落ちている判定も 2 回書かれている。
* **手順**（WP11 のテストを緑に保ったまま 1 段ずつ）:
  1. `struct StartAttempt { let serial: Int; let retryAttempt: Int?; var returnedAt; var sawActivity; var aborted; var judgementOpen; func vanished(now:) -> Bool }` と `private var currentStart: StartAttempt?`。`startVanished`（:628-633）の中身をメソッドに移し、既存の純粋関数テスト（`ReconnectAttemptVanishedTests` の pure 部分）はメソッド経由で残す。
  2. `enum ReconnectEpisode { idle; scheduled(profile, attempt, epoch, task); deferredForNetwork(profile, attempt, epoch); attempting(profile, attempt, epoch) }`。`reconnectEpoch` は単調カウンタとして残す（:996 の sleep 後の判定に要る）。`startSession(_, isRetry:)` → `startSession(_, retryAttempt: Int?)`。
     **注意**: `.connected` での成功判定（:808 → :1047）は `episode != .idle` のままにする（sleep 中の成功も今は扱っている）。`case .attempting` に絞ると挙動が変わる。
  3. `private func abandonStartAlreadyDown(log: String)` と `nonisolated static func isTunnelDown(_ status: NEVPNStatus) -> Bool` を導入し、:485-494 / :516-525 を置き換える（文言は引数で渡す。文字列は同じ）。
  4. 字面 pin を引退する（下表）。**WP11 の対応テストが緑であることを 1 本ずつ確認してから削除。**

  | 引退する pin | 引き受ける挙動テスト（WP11） |
  |---|---|
  | `ReconnectNetworkWaitTests` のうち SC 本文を読む assert（:47-58, 75-77, 85, 151-157） | 1, 2, 3, 4, 9 |
  | `ReconnectAttemptVanishedTests` のうち SC 本文を読む assert（:69-104） | 4, 9（純粋関数のテストは残す） |
  | `ReconnectAbortOnAuthenticationRejectionTests` のうち SC 本文を読む assert（:57-166） | 6（`ReconnectPolicy` を読む :46 は残す） |
  | `ProviderFailureWiringPinTests` のうち SC を読む assert（:60-83） | 6（TC を読む :19-51 は残す） |

* **変えないこと**: すべてのラダー文言、`store.*` の呼び出し列、1 秒 tick の意味、`network.start()` の位置、`Task { await tunnel.disconnect() }` の発行箇所と回数。
  SC を読む残り 2 ファイル（`CredentialPathPinTests`、`CredentialLaneUIPinTests`）は秘密の露出や lane の規則を固定している。WP12 で赤になったら、それは構造の規則に触れたということなので、**pin を直さず実装を戻して**報告する。
* **許す差分**（§2.2）: `app-strings.txt` は不変（中止の 2 文言は `append("…")` から `abandonStartAlreadyDown(log: "…")` の引数へ移るが、SSTPApp 全体の多重集合は同じ）。`sc-store.txt` は種類の集合なので不変。
* **実装時の記録（2026-10-04）**: 帳簿は 13 フィールド → `lastSyncedStatus` / `reachedConnected` / `currentStart: StartAttempt?` / `reconnectEpisode` / `reconnectEpoch` の 5 つ（`userRequestedStop` と `reconnectingProfileID` は計算プロパティ）。表に無かった pin 4 本（NetworkWait の「落ちている開始の中止」「中止後に戻った開始の停止」「中止でも停止を送る」「再試行中の中止」）も字面が変わって赤になったため、挙動テスト（8・3・新規 2 本）に意味を移して引退。計画の対応表の誤り 2 件（Wiring の SC pin は**手動**691 の経路、AbortOnAuth の「再接続していた profile を開く」は 2 profile 必要）は新規挙動テスト 2 本で埋めた。合計 889（pin −18、挙動 +6）。`.scheduled` に `networkWaitAnnounced` を持たせ、旧コードの「再 arm 後は 2 回目の『ネットワークが無いため…』を出さない」癖をそのまま保存（→ §5 S24 候補）。`deinit { statusSync?.cancel() }` を追加（本番では SC はアプリと同寿命なので不変。テストのループ漏れを止める）。
* **完了条件**: WP11 全緑、§2.2 diff 空、引退した pin の一覧と件数差を報告。

### WP13 — `ReconnectPolicy.Decision` の分割（任意）

* **根拠**: `registerDropAndDecide` は `.giveUp` を返さず（SC:972-975 が「来ない」と認めている）、`registerAttemptFailureAndDecide` は `.loopGuardTripped` を返さない（SC:1072-1075 は :977 のログ文言を繰り返す）。
* **手順**: `DropDecision { doNotReconnect, wait, loopGuardTripped }` / `AttemptDecision { doNotReconnect, wait, giveUp }` に分け、到達しない 2 分岐を SC から消す。`ReconnectPolicyTests` の期待値を新型に（意味は同じ）。
* **完了条件**: テスト緑。**許す差分**（§2.2）: `app-strings.txt` で `短時間に切断が繰り返されたため、自動再接続を止めました。` の件数が 2 → 1（SC:1073 の到達しない複製が消える。:977 は残る）。`sc-store.txt` は種類の集合なので不変（`store.failed(.reconnectGaveUp)` は SC:1071, 1114 に、`store.autoConnectPaused()` は :978 に残る）。到達しない分岐なので画面は変わらない。

### WP14 — 「持つ資格情報」「移行済み」の述語を 1 箇所に

* **根拠**: 項目のキーは `credentialID ?? id` が 7 箇所（SC:321, 381 / `SecureProfileEditorSession.swift:117, 235` / TC:289 / `CredentialGenerationTransaction.swift:181` / `CredentialJournal.swift:476`）。「移行済みか」は `needsCredentialMigration`（`ConnectionProfile.swift:175-181`、「ここだけに置く」と書いてある）の再実装が `ProfileEditorSheet.swift:308, 339` / `CredentialGenerationTransaction.swift:148` / `SecureProfileEditorSession.swift:153` / `ProfileStoreInspect.swift:121`。`CredentialStrategy.resolve`（`:122`）は `availableCases`（:62）を綴り直している。`KeychainCredentialStore.hasCredential`（:185-187）は production 参照 0 で `CredentialLaneUIPinTests.swift:245` が production での使用を禁じている — ただし `KeychainCredentialStoreTests.swift:233, 248, 260, 264, 345, 346` が**他の挙動テストのオラクル**として使っているので、**消さない**（消すと pin ではないテストを消すことになる）。
* **手順**: `ConnectionProfile.credentialAccount: UUID { credentialID ?? id }` を追加し、上の 7 箇所を置き換える。`resolve` を `availableCases.contains(parsed)` に。
  「移行済み」の再実装は**機械的な置換ではない**ので、次の対応表どおりに書く:
  * `CredentialGenerationTransaction.swift:148`、`ProfileStoreInspect.swift:121`、`SecureProfileEditorSession.swift:153` の `credentialID != nil` → `!profile.needsCredentialMigration`（否定が要る）。
  * `ProfileEditorSheet.swift:308, 339` の `profile?.credentialID == nil` は **optional chain で、`profile == nil` のとき true** になる。`profile?.needsCredentialMigration == true` に書き換えると nil のとき false になり分岐が反転する。ここは WP19 で `KeychainFieldPresentation(hasCredentialID: profile.map { !$0.needsCredentialMigration } ?? false)` として吸収するので、**WP14 では触らない**。WP19 の真理値表に「profile が nil」の行を必ず入れる。
* **変えないこと**: **`CredentialJournal.swift:242, 294, 318` の `credentialID == …` は触らない。** ここを `credentialAccount` にすると振る舞いが変わる（§5 S1 — それが不具合の修正）。
* **pin への影響**: `ProfileStoreMigrationTests.swift:273` は `MainWindowView` だけを見る。追加の字面 pin は置かない（S1 の挙動テストが危険な方を押さえる）。**実装時に判明**: `CredentialPathPinTests` の 2 assert（`parsed == .rootFile || …` の字面、`let deletionKey = p.credentialID ?? p.id` の字面）が赤になる → 新しい字面（`availableCases.contains(parsed)` / `p.credentialAccount`）へ同強度で更新。TC の site は `Endpoint` 型なので `ConnectionProfile.credentialAccount(credentialID:id:)` の static 版を経由。
* **実装時の記録（2026-10-04）**: `ProfileStoreInspect.swift:121` の `hasCredentialID=\(profile.credentialID != nil)` は文字列補間の中なので `app-strings.txt` の字面が変わる。出力は同じ Bool なので許す差分とし、WP15（同ファイルを触る）で `!profile.needsCredentialMigration` に置き換える。
* **完了条件**: テスト緑、§2.2 diff 空。

### WP15 — `ProfileStoreObject.save` の結果を返す

* **根拠**: `remove` / `select` は検証済み Bool を返す（`ProfileStoreObject.swift:349-372`）が `save`（:326-333）は Void で、呼び出し側は `lastError` を後から読む（SC:282）。`persist()` は成功で `lastError` を消す（:287）ので、連続操作で前の失敗が消える（`ProfilePersistenceProbe.swift:59, 77, 101` は probe なので実害は検証用のみ）。`JournalStateCounts.total`（`ProfileStoreInspect.swift:89-92`）は手で合計している。
* **手順**: `@discardableResult func save(_:) throws -> Bool`。既存呼び出しは無変更で緑。probe 側だけ戻り値で判定するよう直す（probe は `#if SSTP_PROBES`）。`total` を entries の件数に。テスト: 1 回目が不一致・2 回目が成功のストレージで、probe 風の連続操作が失敗を報告する。
* **完了条件**: テスト緑、§2.2 diff 空。

### WP16 — キーチェーン問い合わせの純粋化、長い関数の分割

* **根拠**: `KeychainCredentialStore.resolve` の本番分岐（:248-252, 270-277, 319-322）は一時キーチェーン分岐と異なり、テストは後者しか通らない。問い合わせの構築が 2 箇所（:236-252, 312-322）。`matchQuery`（:91-97）は access group と search list を設定した後 `queryAttributes` で再設定する。`KeychainSelfTest.performStages`（:226-435、約 210 行）は `catch .status` の分類を 9 回、合成秘密のリテラルを 4 回（:38, 178, 284, 307）繰り返す。`SecureProfileEditorSession.commit`（:126-223）は前段のガード（:132-163）とキーチェーン I/O が混ざる。同じ操作に 3 つの protocol（`CredentialItemRemoving` SC:53 / `CredentialItemProbing` `CredentialIntegrityModel.swift:23` / `EditorCredentialAccess` `SecureProfileEditorSession.swift:6`）。
* **手順**: `static func resolveQueries(reference:scope:) -> (attributes: [String: Any], data: [String: Any])` を純粋関数で切り出し、`.production` の**辞書キーを完全一致で pin** するテスト（現状の `testProductionQueriesSelectDataProtectionAndDisableSynchronization` は `queryAttributes` しか見ていない）。`performStages` から `classify(error, stage:)` と合成秘密の定数 1 つを抽出。`commit` の前段ガードを純粋関数 `preflight(...) -> Rejection?` に。3 protocol は**統合しない**。引数ラベルだけ `generation:` に揃える（`CredentialItemRemoving.delete(profileID:)` → `delete(generation:)`。呼び出し側は SC:389 と、テストの fake（`RecordingCredentialItemRemover` ほか。`grep -rn 'CredentialItemRemoving' Tests` で列挙））。
* **実装時の記録（2026-10-04）**: `CredentialItemRemoving.delete(profileID:)` → `delete(generation:)`（呼び出しは SC 1 + `CredentialIntegrityModel` 2、テストの fake 3）。`CredentialItemProbing` は `exists(profileID:)` のままで触らない（計画の記述が誤り）。`KeychainSelfTestPinTests` の 1 pin（3 stage の近くに `.skipped(` がある）は分類が `classify(` へ移ったため `.skipped(` / `classify(` / `unsignedSkip` のいずれかを受ける形に緩め、代わりに `classify` を**実行して**出力文字列と status を固定する挙動テストを置いた。`matchQuery` は search list の重複だけ解消（access group は temporary keychain で省くため別条件のまま。辞書が同一であることを pin）。`preflight` の `availability` は閉包で受け、`refresh` の副作用の回数（0 or 1）を表テストで固定。WP9 の残り 5 ループと dead init を処理。
* **許す差分**（§2.2）: `app-strings.txt` の `KeychainSelfTest.swift` 由来の行だけ（合成秘密のリテラル 4 → 1、`"unsigned or no profile"` 9 → 1、`stage(op)` 書式の折り畳み）。実行時の文字列は `classify` の挙動テストが同一であることを固定。
* **完了条件**: テスト緑、§2.2 diff は上記のみ、`resolve` の本番分岐の辞書が pin されている。

### WP17 — ジャーナル状態遷移の表（記述とテスト）

* **根拠**: 遷移が `CredentialJournal.swift:492, 506, 514, 523-546, 267, 277, 301` / `CredentialIntegrityModel.swift:123` / SC:330 に散り、`record()` は任意→任意を受ける。reconcile にとって `preparing/prepared/published/publicationUncertain` は同じ入力で、`retireFailed` と `orphanSuspected` だけが判断を変える。reconciler の昇格は `updatedAt` を更新しない（:266-268, 276-277, 298-301）が `record()` は更新する（:401）。
* **手順**: 上に挙げた 9 箇所を読んで (from, to) の辺を列挙し（この文書は列挙しない — 実行時のコードが正）、`CredentialJournalState.transitionsInUse: [(from: CredentialJournalState, to: CredentialJournalState)]` を**記述**として置く。`allCases × allCases` の表テストで、使われている辺が `transitionsInUse` と一致することを assert する（辺の追加・削除で赤になる）。**`record` に強制は入れない**（辺を塞ぐと振る舞いが変わる。§5 S7 の判断材料にする）。`updatedAt` の非対称は表の注記にする。
* **完了条件**: テスト緑、辺の一覧を完了報告に。

### WP18 — 資格情報 lane の解決を編集セッションで 1 回に

* **根拠**: `ProfileEditorSheet.swift:237, 372, 384` が `CredentialStrategyStore.current` を SwiftUI の `body` 評価のたびに呼ぶ。これはファイル読み（`CredentialStrategyStore.swift:48`）で、legacy 値なら書き戻しもする（:64-65）。`$password` の 1 打鍵ごとに 3 回読む。`SettingsView.swift:20` も view の初期化ごとに読む。`selectableStrategies` は packaging ごとに 1 値（`AppPackaging.swift:60-65`）なので、`current` は常に `AppPackaging.defaultStrategy(for: .current)` に等しい → 1 回解決しても画面は同じ。
* **手順**: `beginEditor`（または `SecureProfileEditorSession` の init）で 1 回解決して保持し、`terminalInstructions` の表示と pasteboard の両方に同じ値を渡す。テスト: セッションの `strategy == resolveCurrent(...)`。pin: `ProfileEditorSheet` の `body` 配下に `CredentialStrategyStore.current` が現れない。
* **許す差分**: legacy 値の書き戻しが「起動後の最初の参照」1 回になる（ファイルの内容は同じ）。画面・文言は不変。
* **完了条件**: テスト緑、§2.2 diff 空。

### WP19 — 画面の判断ロジックを純粋な表示型へ

* **根拠**: 判断が view の中にある — `ProfileEditorSheet.swift:307-356`（placeholder の入れ子三項、状態ラベル、削除ボタンの可視、ヒント。`availability × credentialID == nil` で分岐）、`SettingsView.swift:177-218`（lane の文言・記号・色）、`SettingsView.swift:264-299`（整合性エントリの文言・再入力ボタン・削除ボタン）、`MainWindowView.swift:167`（`coordinator.profileError ?? profiles.lastError` の優先順位。SC:172/195/207 は既に `profileError` へ写しているので、`profileError` を消すと store 側の文言が復活する）、:186/208 の `isBusy || isReadOnly` の繰り返し、:286 の色判定（文言は :293 の `resolve`）、`SettingsView.swift:125-144` と `ExtensionStatusChip` :337-356 の `installer.phase` の二重 switch、`CredentialIntegrityModel.swift:236-247` の `summary` の多段 `+=`（派生値を保持している）。固定しているのは字面の順序 pin（`CredentialLaneUIPinTests:481-507` は `if profile?.credentialID == nil {` のリテラルに依存）。
* **手順**（1 段 = 1 画面。段ごとにテスト緑と §2.2 の diff 空を確認し、段ごとに利用者にコミットを依頼する。新しい表示型は `Sources/SSTPApp/Presentation/` に 1 型 1 ファイルで置く — `app-strings.txt` は SSTPApp 全体で取るので、文字列が view からそこへ移っても差分は出ない）:
  1. `struct KeychainFieldPresentation(availability:hasCredentialID:) { placeholder, status, showsDelete, hint }` と 3×2 の真理値表テスト（期待値は現 view のリテラルを写す）。view はフィールドを 1 対 1 で描く。
  2. `struct LaneDescription(strategy:) { text, symbol, tint }` と `CredentialStrategy.allCases` の表テスト。
  3. `struct IntegrityEntryPresentation(entry:isUnverifiable:needsReentry:isEditing:) { message, showsReentry, showsDelete }` と表テスト。
  4. SC に `var profileBanner: String?`（現 :167 の式をそのまま移す）と `var profileListLocked: Bool`。
  5. `RouteExplanation(mode:) -> (text, warns)` を 1 つにし、`MainWindowView.swift:286, 293` から使う。`installer.phase` の表示型を 1 つに。
  6. `CredentialIntegrityModel.summary` を computed に（`entries/unverifiable/reentryNeeded` から導出。:88-91 の error 経路も同じ導出に乗る）。
* **pin への影響**: `CredentialLaneUIPinTests` の順序 pin（:481-507 など）は「view が `KeychainFieldPresentation` を描く」1 本に縮める。`SecureField(` の個数 pin（:38, 51, 56, 79, 83）と `Toggle(` 不在（:99-101）は**残す**（構造規則）。
* **実装時の記録（2026-10-04）**: §2.2 の glob `Sources/SSTPApp/*.swift` は**再帰しない**ので、`Presentation/` サブディレクトリに置くと移った文字列がゴールデンから落ちる。新しい 6 型（`KeychainFieldPresentation` / `LaneDescription` / `IntegrityEntryPresentation` / `RouteExplanation` / `ExtensionPhasePresentation` / `PresentationTint`）は `Sources/SSTPApp/` 直下に置いた。`IntegrityEntryPresentation` は `editingHint` を追加（`isEditing` 入力を実際に使うため）。`CredentialIntegrityModel.summary` は計算プロパティになったが、初期値・読み取り失敗 2 種の 3 文言は件数から導けないので private な `@Published summaryBasis`（enum）を基にする。約 10 個のリテラルが `Text(LocalizedStringKey)` から `Text(String)` に変わった — `.strings` / `.xcstrings` が無く Markdown 記号も含まないので描画は同じはずだが、**実機ゲートで目視する**（編集 2 ページ目の 3 状態 × 旧/新、設定の lane 節、整合性の行（シート表示中も）、拡張チップ、経路説明 3 種）。+25 テスト。
* **完了条件**: テスト緑、`app-strings.txt` 差分空（文言は 1 文字も変えない）。

### WP20 — `build-app.sh` の entitlement 検査を完全一致に（ゲートの正しさ。アプリの挙動ではない）

* **根拠**: `verify_ent`（`build-app.sh:1309-1332`）は期待値を `grep -qF "$KEY"` の**部分一致**で見る。`EXPECT_NE="packet-tunnel-provider"`（:1359）は `packet-tunnel-provider-systemextension` の部分文字列なので、`development` / `appstore` 変種が sysex 用の値で署名されていても `PASS … packet-tunnel-provider あり` と出る。`$FIRST_GROUP`（`2U5G544JTD.com.ratrun.sstpclient`）と `…sstpclient.tunnel` も同様。スクリプト冒頭（:36-37）が「この取り違えが Profile doesn't support Network Extensions を生む」と書き、:1306 がこの段を「決定的な検証」と呼んでいる。
* **手順**（赤→緑）:
  1. `test-build-app-shell.sh` に、`verify_ent` / `verify_ent_absent` を `sed -n '/^verify_ent() {/,/^}/p'` で切り出し（既存の label 検証の切り出しと同じ方式）、PATH 先頭に `-systemextension` 値だけを含む fixture plist を `cat` する偽 `codesign` を置いて、`verify_ent … "packet-tunnel-provider"` が `FAILED=1` を返すことを期待するケースを追加。現状は `FAILED=0`（赤）。
  2. 今の `verify_ent` は `for KEY in "$@"` でキー名（`com.apple.developer.networking.networkextension` など）と値（`$EXPECT_NE` など）を区別せず受けている（:1328-1331）。引数に接頭辞を付けて区別する: `key:<名前>` は `<key>名前</key>` の完全一致、`value:<値>` は `<string>値</string>` の完全一致。接頭辞の無い引数は `die`（曖昧なまま通さない）。呼び出し側（:1387/1396/1406 ほか）を全部書き換え、`grep -n 'verify_ent ' scripts/build-app.sh` で接頭辞の無い呼び出しが残っていないことを確認する。`development` / `appstore` では `verify_ent_absent … packet-tunnel-provider-systemextension` も走らせる。
* **変えないこと**: 正しく署名された成果物に対する判定（PASS のまま）。
* **実装時の記録（2026-10-04）**: `verify_ent_absent` も同じ `key:`/`value:` 接頭辞を取る（adhoc の剥がしキー配列 `ADHOC_STRIPPED_KEYS_PLAIN` は `key:` 付きに）。新しい不在検査（development/appstore で `value:packet-tunnel-provider-systemextension`）は `ProviderClassNamePinTests.testAdhocStrippedKeysAreASingleArrayReadByTheAbsenceCheck`（`verify_ent_absent "$APP"` の行数を 2 に固定）を壊さないようループ形で書いた。文言の上書き用に `ENT_ABSENT_OK_NOTE` / `ENT_ABSENT_BAD_NOTE`（既定は従来の adhoc 文言）。シェルテスト +14（68 → 82）。
* **完了条件**: `bash scripts/test-build-app-shell.sh` 緑（新ケース含む）、`bash -n` と `shellcheck -S warning` クリーン。この WP の中では実ビルドしない（§7 でまとめて 1 回、利用者の承認を得て行う）。

### WP21 — 「無い」判定のパイプ、一時ファイル、絶対に通らない分岐

* **根拠**:
  * `build-app.sh:627, 638`（`security cms -D … | grep -q`）と `:1409, 1414`（`codesign -d … | grep -q`）は、producer の非 0 や SIGPIPE で非 0 になり、:638/1409/1414 ではそれが `ok "…が無い（正しい）"` に倒れる（不在の主張が fail-open）。:1298 の `codesign -dvvv | grep -c` も同型。スクリプト自身のヘッダ（:42-44）が禁じている形。
  * `:1434` は `appex && MODE != adhoc` でゲートし、`:236` が `appex+devid` を既に `die` するので、`:1444-1447` の `adhoc|devid)` 腕は絶対に通らない。`KeychainSelfTestPinTests.swift:120, 132` はその腕を固定している。:100 のコメント（0 と 3 のどちらも受ける）は :128 の assert と矛盾。sysex / appex+adhoc では段見出し（:1433）だけ出て理由が出ない（:553 の自らの規則違反）。
  * 失敗経路で残る一時ファイル: `.dev-identities`（:591）、`.pp.tmp`（:620/622）、`.nm-SSTPApp*` / `.probe-type-names`（:875-877, 883）、`verify_ent` の早期 return で `.ent-*.plist`（:1319-1322。`verify_ent_absent` :1345 は `rm` している）。`M1_TRACKED_DIFF_FILE`（:144）は予測可能な `/tmp/…$$`。
* **手順**: profile は 1 回だけファイルへデコード（`.pp-app` / `.pp-ext`）し、grep の rc を 0=あり / 1=無し / それ以外=`die` で分ける。`:1409/1414` は `verify_ent` の `$dump` を再利用。`:1298` は codesign の rc を別に読む。dead な腕を削除し `else echo "  対象外（…）"` を足す。一時ファイルを `cleanup_m1_record` に登録、`M1_TRACKED_DIFF_FILE` は `mktemp`。
  テスト: stdout に書いて exit 1 する偽 `security` で :638 が `die` する（現状は PASS → 赤）。
* **pin への影響**: `KeychainSelfTestPinTests.swift:120, 132` →「`adhoc|devid)` の腕が存在しない」「対象外の echo がある」に。:100 のコメントを :128 に合わせる。
* **実装時の記録（2026-10-04）**: `presence_rc`（grep rc 0/1/それ以外=die）と `signature_timestamp_count`（codesign の rc を先に読む）を `# BEGIN/END PRESENCE HELPERS` に置き、profile は `.pp-app` / `.pp-ext` に 1 回だけデコード。`codesign … | grep -q system-extension.install` の 2 箇所は `bundle_has_ent_key`（`<key>…</key>` 完全一致）に。`cleanup_m1_record` に `.dev-identities` / `.pp-*` / `.probe-*` / `.symbol-catalog-count` / `.ts-*.txt` / `.ent-*.plist` / `.nm-*` を登録、`M1_TRACKED_DIFF_FILE` は `mktemp`。WP20 が `test-shell-locale.sh` を赤にしていた（`$var）` の直後の多バイト文字）→ `${var}` に直して解消。シェルテスト 82 → 115。`KeychainSelfTestPinTests` の対象テスト名（`…AcceptsRoundTripWithOrWithoutAccessGroupForSignedModes`）は挙動と合わなくなった → 改名は利用者判断。
* **完了条件**: シェルテスト緑、`shellcheck` クリーン、§2.2 diff 空（Swift は pin 1 本のみ）。

### WP22 — シェルテストの到達範囲（任意）— **実施せず**

> 2026-10-04: WP20 / WP21 が同じ目的のアンカーとケース（entitlement verify 17、profile preflight 8、bundle_has_ent_key 5、signature_timestamp_count 5、die 経路の残骸検査）を既に入れ、シェルテストは 68 → 115 になった。残る未到達は adhoc の剥がしループと sysex 版ゲートだけで、別の機会に回す。

* **根拠**: `test-build-app-shell.sh` はゲート（die 条件）を 12 ケース網羅するが、adhoc の剥がしループ（:1269-1291）、`verify_ent*`（:1309-1418）、profile preflight（:614-641）、self-test（:1434-1449）、sysex 版ゲート（:1125-1172）は一度も実行されない。fixture に `Resources/` が無いので非 die ケースは plist preflight で止まる（:199 のコメント「ビルドまで進む」は古い）。
* **手順**: `# BEGIN/END` アンカー（`TEST LABEL VALIDATION` と同じ方式）を剥がしループと検証関数に付け、偽 `codesign` / `security` と実 entitlements のコピーで走らせる。
* **完了条件**: シェルテスト緑、追加ケース数を報告。

---

## 5. 振る舞いが変わる修正（利用者の承認が要る。WP には含めない）

各項目は「何が起きるか／どう変わるか／推奨」。承認されたものは、§4 と同じ規律（赤→緑、pin 更新、§2.2 の許す差分を明記）で**別の作業**として行う。

| # | 内容 | 根拠 | 変わる振る舞い | 推奨 |
|---|---|---|---|---|
| **S1** | **孤児判定の述語が保存キーと食い違う（P1）** | `CredentialJournal.swift:242, 294, 318` は `credentialID == 世代`。項目の実キーは `credentialID ?? id`（WP14 の 7 箇所）。旧形式（`credentialID == nil`）の profile は 5 件中 4 件（`ProfileStoreMigrationTests.swift:8`）。`removeSelectedProfile` が先に `orphanSuspected` を記録（SC:328-331）→ `remove` が失敗して profile が残る → reconcile は「参照されていない」と判定 → 設定画面の削除ボタン → **生きている資格情報が消える**。テストが緑なのは、実 reconciler を使うテストが全て `credentialID: UUID()` で、旧形式のテストは fake journal を使うため | 削除が拒否され、エントリは整合として落ちる。それ以外の到達可能な状態は不変（新旧世代の照合を手で辿った） | **承認を強く推奨**。赤テスト: `CredentialIntegrityModelTests.makeHarness` に旧形式 1 件 + `{X, X, nil, orphanSuspected}` + `probe.present=[X]` → `reconcile()` → `deleteOrphan` → `remover.deleted == []` |
| **S2** | 再接続エンジンを止めた後に画面が「再接続中 n/5」で残る | `applyIdleState()`（SC:182-189）は `.reconnecting` を `default: break` で素通し。`cancelReconnect(false); applyIdleState()` の 4 箇所（:1007-1009, 1013-1015, 1060-1061, 1077-1078）は `store.state` が `.reconnecting` のまま。到達経路: 設定 →「パスワードを再入力」（`SettingsView.swift:280`、`isBusy` で止めていない）→ 待機中に autoReconnect OFF で保存 → 発火時「OFF に変更されたため、やめます」→ 画面は「再接続中」のまま | 4 箇所で `store.finished(); applyIdleState()` が走り「未接続」へ。認証拒否の経路（:1103-1109 が no-op を前提にしている）は触らない | 承認推奨。WP10 の継ぎ目が要る |
| **S3** | 中止後に戻った開始要求の失敗が現在の画面を上書きする | SC:738-761 の catch は token を `sessionStartReturnedAt` にしか使わない。`store.failed`（:748-750）と `beginEditingSelectedProfile`（:757-760）はガード無し。初回接続の許可ダイアログ中に中止 → Don't Allow → 「失敗」に変わる。2 本目の開始があれば上書き | catch 先頭に `guard serial == sessionStartSerial, abortedStartSerial != serial` | 承認推奨 |
| **S4** | 初回接続の `.invalid → .disconnected` エッジを「失敗」と読む | SC:834 は `lastSyncedStatus == .invalid` をエッジに数える。TC の `connect` は `loadFromPreferences()`（TC:329）で待つので、起動時に始まった TC のポーリング（`SSTPClientApp.swift:87`）が `.disconnected` を公開しうる → オンラインでも「connected に到達せず…」が 1 tick 出て、次 tick の `.connecting` が上書き。同じエッジがオフライン判定（:864-865）の経路でもある。根因: TC の `.invalid` が「未観測」「構成なし」「poll 失敗で古い」の 3 義 | `observedStatus: NEVPNStatus?` を導入し、開始が開いている間はこのエッジを数えない | WP11 の 7 で現状を固定した**後**に設計。オフライン判定（SSTP-101）を壊さないことを 4 の挙動テストで担保 |
| **S5** | 畳んだ世代が「現在」のまま残り、読み取りループと heartbeat が復活する | `withTeardownCurrent`（PTP:155-164）/ `claimSettlement(cleanup:true)` は印を立てるが `currentContext` を残す。`withCurrent` / `claimReadLoop` は teardown を見ない。`cancel()` が `heartbeat = nil` にするので :726 のガードが開く。IPCP 直後に session が落ち、その後 NE の settings completion が来ると、cancel 済みの context に read loop と新しい timer が付き、`writePackets` が cancel 後も走る | `Phase.tornDown` で `withCurrent` / `claimReadLoop` / `startHeartbeat` を拒否。非競合経路の NE 呼び出しは同一 | 承認推奨。WP8 の表に S5 行を追加して期待値を反転 |
| **S6** | 接続後の `setTunnelNetworkSettings` 再適用の失敗が握り潰される | driver は IPCP の `.opened` ごとに `.ipcpOpened` を出す（`SSTPSessionDriver.swift:597`）。2 回目が失敗すると PTP:655 → `settle(err)` → 既に settled なので何もしない。OS は Connected のまま | 完了後の失敗を teardown ゲートへ送る（`cancelTunnelWithError` が増える） | 判断を仰ぐ |
| **S7** | `previousGeneration` が retire されずに忘れられる | `CredentialJournal.swift:257-262`（未参照・不在で drop）、:276-277（`retireFailed` を `published` で上書き。:299-301 の規則と矛盾）、`CredentialIntegrityModel.swift:178-179`（`deleteOrphan` が prev ごと忘れる）、`CredentialJournal.swift:400-402`（`record` が prev を残して状態だけ変える） | drop/forget 時に prev が非 nil なら retire を発行するか `orphanSuspected` で再キー。:277 は `retireFailed` を保つ（画面の状態ラベルが変わる） | 判断を仰ぐ。WP17 の表が材料 |
| **S8** | ジャーナルが書けない時に、作っていない項目の削除が走り、文言が間違う | `JournaledSecureCommit` は `record(.preparing)` 失敗で `blocked` を立てて throw（`CredentialJournal.swift:491-497`）→ `CredentialGenerationTransaction.run`（:17-21）は常に `discardNew` → 存在しない項目へ `SecItemDelete` → それが throw すると `cleanupFailed: true` → `SecureProfileEditorSession.swift:203-204` は `cleanupFailed` を先に見るので「未使用項目の削除を確認できませんでした」が出る（正しくは「記録を保存できなかった」） | `blocked` なら discard を飛ばす／型付きの `.journalBlocked` 結果 | 承認推奨（read-only は sticky なので毎回出る） |
| **S9** | 同じ試行を 2 回失敗に数える窓 | `.disconnected` の 8 出口のうち :844/847/849/850 は判定を閉じない。`.invalid → .disconnected` は `isStartActivity(.invalid) == false` なのに :834 がエッジに数える → `finishReconnectAttempt(false)` の後、5 秒後に `startVanished` でもう一度 | :834 のガードを通った時点で判定を閉じる（冪等） | 承認推奨（通常経路は不変。S4 と同時に） |
| **S10** | `pollOnce` の再入 | `connect()`（TC:352）/ `disconnect()`（:362）からも呼ばれるので 2 本同時になりうる。`observeProviderFailure`（:155）で待っている古い呼び出しが、新しい呼び出しの `.connecting` の後に古い `.disconnected` を公開する | `pollGeneration` を先頭で進め、書き込み前（:157-169）に照合 | 承認推奨 |
| **S11** | アプリ再起動後の切断を自動再接続できない（コメントの主張と逆） | `startStatusSync()` は `startSession` からしか呼ばれない（SC:721） | 起動時に同期を始める（起動時の常駐・単体テストへの影響） | 判断を仰ぐ。WP1 ではコメントだけ事実に直す |
| **S12** | 同じ失敗を 3〜4 行ログに出す。利用者停止でも error レベル | PTP:524/533 と :806-807（または :802-803）、TLS: :371/763/765。設定失敗後に `CancellationError` の「失敗理由」が最後の行になる | 「失敗理由」を claimed 分岐の中だけに。`!isCurrent` の catch は notice に | 判断を仰ぐ（`docs/gui.md:259` と SC:898 が利用者にこのログを読ませる） |
| **S13** | `CredentialStrategyStore` は 2 つ目の保存実装 | `CredentialStrategyStore.swift:31-35` 独自 URL、:48 `try?` で「読めない」=「無い」、getter が書く（:64-65、読み戻し無し）、`save` の読み戻し（:129）は決して失敗しない（`selectableStrategies` が 1 値） | `GroupContainerFileStorage` で統一、移行の書き込みを起動時の明示ステップへ（書く時刻が変わる） | 判断を仰ぐ。WP18 が先 |
| **S14** | `lastError` の文言にファイルパス・coding path が入る | `"\(error)"` が `CredentialJournal.swift:356, 364` / `ProfileStoreObject.swift:221, 235, 290` / `CredentialIntegrityModel.swift:86, 107, 159`。`ProfileStoreInspect.swift:150-155` は同じ理由で拒否している。秘密は漏れない | case 名に写す（画面の文言が変わる） | 判断を仰ぐ |
| **S15** | `.connected` が毎秒 `store.established` を呼び、`establishedAtWall` と liveness の起点を毎秒リセット | `TunnelStore.swift:73-80`。`establishedAtWall` は表示されない（`UIState.swift:269`） | `updateEstablished(address:scope:)` を store に足す（凍結面 `TunnelStoreSurface` の変更） | 判断を仰ぐ（§2.5 の癖そのもの） |
| **S16** | `lastErrorText` / 3 箇所の fire-and-forget `disconnect` の失敗は誰にも見えない | TC:86, 174, 360 / SC:494, 525, 575 | ラダーに出す（文言が増える） | 判断を仰ぐ |
| **S17** | TC の細部 | :140-143 は構成なしで `configuredProfileID` を消さない（古い値が残る）。:345 `startedSession?.stopVPNTunnel()` は始めていない session を止める | 消す／直す（NE 呼び出しが変わる） | 判断を仰ぐ |
| **S18** | 変種と profile の整合検査 | `build-app.sh:616-624` はコメントの約束（整合確認）をせず `networkextension` の有無しか見ない。`sysex × distribution × dev` などが通る。拡張バイナリはビルド中に実行されない | profile の NE 値と `EXPECT_NE` を完全一致で要求（いま許している組合せを拒否。`gate_case devid_development` が正当としている） | 判断を仰ぐ |
| **S19** | `WindowGroup` の `openWindow(id:)` が 2 枚目の主ウインドウを開きうる | `SSTPClientApp.swift:56/97`、呼び出し `SettingsView.swift:279` / `MenuBarContentView.swift:36`。2 枚で同じ `editingProfile` の sheet が 2 つ出る可能性 | 単一インスタンスの `Window` に | **未検証（推論）**。利用者が手で 1 回確認してから判断 |
| **S20** | keychainReference lane は構成の username と保存 username を比較しない。旧項目で `kSecAttrGeneric` が無いと username `""` で MS-CHAPv2 へ進む | PTP:423 `expectedUsername: nil`、`KeychainCredentialStore.swift:346` | 比較して拒否（接続が失敗に変わる場合がある） | 判断を仰ぐ |
| **S21** | 既知の限界 2 件（前回報告） | 中止直後の `disconnect` await 中の新規接続との競合（開始処理を取り消し可能にする改修）、起動直後の最初の自動再接続でネットワーク状態が未取得 | — | 判断を仰ぐ |
| **S22** | `.disconnecting` 分岐に `userRequestedStop` / 再試行のガードが無く、失敗中の再試行で「再接続中 n/5」を上書き | SC:816-817（`.connecting` の :796-800 は知っている） | 一瞬の表示が変わる | 判断を仰ぐ |
| **S24** | 再接続の待機中にエッジが来て再 arm されたあと、2 回目の「ネットワークが無いため、復帰を待って再接続します」を出さない（ただし backoff 中にネットワークが一瞬戻って（true→false）また消えた場合は 2 回目を出す） | 旧コードで `waitingForNetwork` が再 arm 後も残り、`networkDidChange(true)` の stale-epoch 分岐がそれを消していたため。WP12 は `.scheduled(networkWaitAnnounced:)` で同じ挙動を保存し、WP12b の挙動テスト 2 本で両方の経路を固定 | 2 回目も出す（ラダー行が 1 本増える） | 判断を仰ぐ |
| **S23** | `requestConnect` の名前不正経路はラダー行を出さない。`primaryAction` は `requestConnect` が早期 return しうる前にループガード履歴を消す | SC:557-559, 531-533 | ラダー行の追加、順序の入れ替え | 判断を仰ぐ |

---

## 6. 却下した指摘（再検討しなくてよいもの）

* `reconnectEpoch` + `Task.cancel` の二重ガード — 正しい（sleep は遅れて再開しうる）。
* `MainActor.assumeIsolated` + `monitor.start(queue: .main)` — 正しい。`ReconnectNetworkWaitTests:163-164` が組を固定。
* `pollOnce` の末尾と `sessionStartReturnedAt` の順序 — どちらでも vanish タイマーに収束。
* 2 本の 1 秒ループの統合・エッジ駆動化 — タイミングが変わるので範囲外（S10 の安全なガードだけ）。
* `considerAutoReconnect` の `profiles.selected` フォールバック — `UIConnectProbe` 由来の構成だけ `profileID` を欠く。
* `ReconnectDrillProbe.swift:154-156` が `abortStart` を飛ばす — 意図的（予期しない切断の模擬）。
* `ReconnectPolicy` 本体 — 純粋・時計注入・境界テスト済み。古いヘッダ（WP1）と `Decision` 分割（WP13）以外なし。
* `ProviderFailurePresentation` — 純粋。userInfo を読まない。
* `stopTunnel` → `invalidate()` は `previous?.cancel()` で heartbeat / sessionTask / transport を止める。
* `NSRecursiveLock` の入れ子（PTP:609/622/643/644/679/682）— 健全。completion の二重配達・`cancelTunnelWithError` の二重呼び出し — 不可能（`settledGeneration` / `teardownGeneration` を共有）。
* ロック順序の逆転（`IPv4PacketQueue.lock`、`NWTLSTransport.lock` はいずれも葉）— なし。
* heartbeat の `n` — ゲート下・単一の serial queue。`UInt64` 世代の wrap — 到達しない。
* `Entry.swift:25` / `SSTPTunnelSysex/main.swift:21` のリンク錨 — 問題なし（`build-app.sh` の `nm` が確認）。
* 停止が PTP:361-369 の間に入ると TLS connect が始まる — :375 で cancel。数命令の窓。
* `CredentialPayload.decode` が `DecodingError` を握る — 意図的（入力を echo しない）。
* `MSCHAPv2Authenticator` が資格情報を保持する — しない（`:49-54`）。
* JSON ファイルの read→判断→write 競合 — 単一 `@MainActor` プロセス。拡張は触らない。probe は `SSTP_PROBES` 限定。
* `GroupContainerFileStorage.write` の `try?` — 読み戻しが必ず拾う。
* `storeReusingPassword` の TOCTOU — 世代は新 UUID、重複 add は fail-closed。
* strict / tolerant decode の分離 — 意図的（`ProfileStoreObject.swift:382-385`）。
* `ProfileStoreObject` の god object 化 — 本体は小さい（ファイルの大半はストレージ型）。
* `VPNCredentialStore` / `VPNCredentialCommand` の残骸 — `docs/plan-a-appex-keychain.md` の履歴文のみ。
* reconcile が最初の保存失敗でも削除する — 毎回ディスクから再計算。欠落項目の削除は冪等。
* テストの既定ストアが本物のコンテナに触る — `swift test` ではコンテナ URL が nil で read-only に倒れる。
* `${SWIFT_PROBE_ARGS[@]+…}` ほか bash 3.2 `set -u` の配列展開 — 正しい。`KEYCHAIN_LANE_COUNT` / dev-identity のパイプ — 件数判定で fail-closed。`release-security-gate | tee` — `PIPESTATUS` を両方見ている。
* `shellcheck` SC2015 / SC2329 — 偽陽性。
* `DevSwitches` / `ProbeFlags` — `has()` の単一 `#if SSTP_PROBES` で構造的にゲート。出荷形は exit 64。
* `TunnelController` の 1 秒 republish — 購読者がいないので主ウインドウの再描画は起きない。
* `AppBuildIdentity` — 純粋・テスト済み。`Package.swift` の product 名 `SSTPTunnel` — `--product` のため維持。appex の `-e _NSExtensionMain` は `LC_MAIN` で検査済み。

---

## 7. 実行後のチェックリスト

1. `bash scripts/test.sh` — 失敗 0。件数の増減を WP ごとに説明できる。
2. §2.2 の diff — 空（各 WP の「許す差分」以外）。
3. `grep -rn` で旧シンボル（削除した関数名・フィールド名・`isRetry:`）が docs / コメント / テスト名に残っていない。
4. 実行者が 3 plist の `CFBundleVersion` を 38 に上げ（同時に。`ProviderClassNamePinTests` が一致を見る）、利用者の承認を得て開発署名ビルドを作る（コマンドと UUID 確認の手順は `docs/appstore-credential-implementation.md` の 2026-10-01〜04 節）。
5. 利用者ゲート §2.4（実機 5 場面）。結果は `tmp/FABLE-APPSTORE-PRIVATE-V8.8-DEVICE-RESULT.md` のように**新しい番号**で書く。
6. `/audit-retrospective` でセッションを閉じる。§5 の承認結果（直す／直さない）を `docs/known-issues.md` に 1 行ずつ残す。
