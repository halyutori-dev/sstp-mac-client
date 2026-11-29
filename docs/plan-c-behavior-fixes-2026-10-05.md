# 計画 C: 振る舞いが変わる修正（計画 B §5 の 24 件）— Opus / Sonnet で直せるものを全て直す

作成 2026-10-05。対象は計画 B（`docs/plan-b-refactor-2026-10-04.md`）§5 の S1〜S24。
**この文書は Opus / Sonnet 級のモデルが単独で実行できるように書いてある。** 読み手は本リポジトリを初めて開く前提。
判断が要る箇所はこの文書が決めている。ここに無い判断が必要になったら、推測で進めず作業を止めて利用者に聞くこと。

> **2026-10-06 実行結果**: 群 A・B の C1〜C16 を Opus / Sonnet のサブエージェントで実行し、lead（Opus）が WP ごとに独立再検証した（4 バンドル合計のテスト件数・字面ゴールデン・スナップショット差分・self-auditor）。C7 は S9 のみ（S4 は §4.4 問 5 待ち）。**C17 は設計前提の誤りで停止**（§6）。群 C は未着手。テスト 932 → 971（skipped 3・failures 0）。字面ゴールデンの累積差分は各 WP の「許す差分」の合計と一致。基準点は利用者の指示（答えなしで解ける項目を進める）を受けて §0.1 (b) 相当とし、`build/backups/sstp-mac-client-worktree-baseline-plan-c-20261005-215203.zip`（sha256 先頭 `0f631636ffc36cc7`）。計画 B の実機ゲート（§0.1-2）は未実施。コミット・署名ビルド・実機ゲートは未実施。

> 計画 B は「振る舞いを変えない」計画だった。計画 C は逆で、**1 件ごとに振る舞いが変わる**。
> だから検査の形も変わる（§2）: 「差分ゼロ」ではなく「宣言した差分だけが出る」を確認する。

---

## 0. 読む前に

### 0.1 前提（利用者ゲート。どちらも着手前に 1 回）

1. **基準点**: 計画 B の成果（作業ツリー 116 件・未コミット）の上に積む。利用者が (a) 計画 B をコミットするか、(b) `build/backups/sstp-mac-client-worktree-final-plan-b-20261004-144120.zip` を基準点として認めるか、どちらかを**利用者が**決める。どちらも済んでいなければ実行者は**着手せず、利用者に聞く**。決まったら、実行者はその状態で §2.2 のゴールデンを取り直してから C1 に入る（(a) なら `git rev-parse HEAD`、(b) なら zip のファイル名と `shasum -a 256` の先頭 16 桁を完了報告に残す）。
2. **計画 B の実機ゲート（推奨）**: 計画 C の S2 / S4 / S9 / S21 / S24 は、計画 B が作り直した再接続の経路そのものを変える。計画 B を実機で確かめないまま計画 C を重ねると、実機で失敗したときにどちらの変更が原因か切り分けられない。**先に計画 B の §2.4（5 場面）と WP19 の目視を 1 回やる**ことを勧める（ビルド 1 回・利用者の操作 20 分程度）。省くなら、その判断を完了報告に書く。

### 0.2 分類（この計画の結論）

| 群 | 意味 | 項目 |
|---|---|---|
| **A: 単体テストで閉じられる** | Opus/Sonnet が赤→緑で直し、実機は確認だけ | S1, S2, S3, S5, S6, S7, S8, S9, S10, S16, S17, S21b, S22, S23, S24 |
| **B: 設計を伴うが実行できる** | Opus が設計を決めて実装。本文に設計を書いた | S4, S12, S13, S14, S20, S21a |
| **C: 利用者にしか出せない判断・確認が要る** | WP 本文は書いた。**承認が出た項目だけ**着手 | S11（製品判断）, S15（別レーンの凍結面）, S18（いま許している署名の組合せを拒否する）, S19（手動確認が先） |

S は 24 件、WP は 21 本（C1〜C21）。対応: 1 対 1 が 18 本、C6 が S22+S23+S24、C7 が S9+S4、C11 が S10+S17、S21 は a（C8）と b（C9）に分けた。

推奨: A と B は全部やる。C は §4.4 の問いに利用者が答えてから。答えが無い項目は**飛ばして完了報告に書く**（既定の動作は「やらない」）。

### 0.3 用語・規律

計画 B §0.2（用語）と §0.3（規律）をそのまま使う。追加:
* **flip**: 計画 B で「現状の振る舞い」として固定した特徴づけテスト（`// §5 Sn: 現状の振る舞い` のコメント付き）の期待値を、新しい振る舞いへ書き換えること。**消さない。** 手順は常に「先に flip して赤を確認 → 実装 → 緑」。flip は件数を変えない。
* **旧形式プロファイル**: `ConnectionProfile.credentialID == nil` のプロファイル。キーチェーン項目のキーは `id`（`credentialAccount` が `credentialID ?? id` を返す）。保存 JSON の 5 件中 4 件がこれ。
* **file:line は 2026-10-05 時点の目安**。各 WP の冒頭で grep（シンボル名・文言）で再確認してから編集する。ずれていても止まらない。シンボル自体が無いときだけ止めて報告。
* **テストの道具の在処**: `FakeTunnel` / `FakeNetwork` / `ManualClock` / `Harness`（`waitUntil`、`connectAndEstablish`、`drop`）は `Tests/SSTPUITests/SessionCoordinatorBehaviorTests.swift` の末尾にある。`StubCredentialItemProbe` / `makeHarness` は `Tests/SSTPUITests/CredentialIntegrityModelTests.swift`。`ProviderLifecycleStateTests` の表と `probe` は `Tests/SSTPTunnelTests/ProviderLifecycleStateTests.swift`。
* **テスト件数**: `scripts/test.sh` は 4 つの test bundle（`SSTPCoreTests` / `SSTPUITests` / `SSTPKeychainTests` / `SSTPTunnelTests`）を順に回し、最後の `TESTS_EXECUTED=` は最後のバンドルだけを示す。合計は計画 B の brief と同じ awk で `Test Suite 'All tests' passed` 直後の 4 行を足す。基準は 932 / 3 / 0。
* **SC の開始の帳簿**（計画 B WP12 で導入）: `currentStart: StartAttempt?`（`serial` / `retryAttempt` / `returnedAt` / `sawActivity` / `aborted` / `judgementOpen`、`vanished(now:)`）、`reconnectEpisode: ReconnectEpisode`（`.idle` / `.scheduled(profile, attempt, epoch, task, networkWaitAnnounced)` / `.deferredForNetwork(profile, attempt, epoch)` / `.attempting(profile, attempt, epoch)`）、`reconnectEpoch`。`userRequestedStop` と `reconnectingProfileID` は計算プロパティ。（`networkWaitAnnounced` は C6/S24 で消える。C12 の後は PTP の `isCurrent == false` が「停止後」だけでなく「畳んだ後」も含む — 該当コメントは C12 で直す。）
* 新しい挙動テストを足すのは、flip できる既存テストが無いときだけ。
* テストは App Group コンテナ・キーチェーンに触れない（計画 B で確立した規律。`SessionCoordinatorBehaviorTests` の `Harness` を使う）。
* 完了報告には「何がどう変わるか」を利用者の言葉で 1 行書く（ラダーの文言・画面の状態・NE 呼び出し）。

---

## 1. 実行の形

### 1.1 一覧と順序

| WP | S | 内容 | 群 | 触るファイル | モデル | 目安 |
|---|---|---|---|---|---|---|
| C0 | — | 基準点・ゴールデン取り直し | — | スクラッチ | Sonnet | 15 分 |
| C1 | S1 | 孤児判定の述語を `credentialAccount` に | A | `CredentialJournal.swift`, `CredentialIntegrityModelTests`, `SessionCoordinatorRemovalTests`, `CredentialJournalTests`（遷移表） | Sonnet | 2 時間 |
| C2 | S7 | `previousGeneration` を忘れない／`retireFailed` を保つ | A | `CredentialJournal.swift`, `CredentialIntegrityModel.swift`, `CredentialJournalTests`, `CredentialIntegrityModelTests` | Opus | 3 時間 |
| C3 | S8 | ジャーナルが書けないときは作っていない項目を消しに行かない | A | `CredentialJournal.swift`, `CredentialGenerationTransaction.swift`, `SecureProfileEditorSession.swift`, `CredentialJournalTests` | Sonnet | 1.5 時間 |
| C4 | S2 | 再接続を止めたら画面を「未接続」へ | A | `SessionCoordinator.swift`, `SessionCoordinatorBehaviorTests` | Sonnet | 1.5 時間 |
| C5 | S3 | 中止済み・古い開始の失敗で画面を上書きしない | A | SC, 挙動テスト | Sonnet | 1 時間 |
| C6 | S22, S23, S24 | 小物 3 件（`.disconnecting` の再試行ガード／名前不正のラダー行と順序／2 回目の待機通知） | A | SC, 挙動テスト | Sonnet | 1.5 時間 |
| C7 | S9 + S4 | 開始が開いている間のエッジを正しく読む（二重計上・初回接続の偽失敗） | A+B | SC, 挙動テスト | Opus | 3 時間 |
| C8 | S21a | 開始処理を取り消し可能に（中止直後の新規接続との競合） | B | SC, TC, 挙動テスト | Opus | 3 時間 |
| C9 | S21b | 接続済みを観測したら経路監視を起動（起動直後の自動再接続） | A | SC, 挙動テスト | Sonnet | 0.5 時間 |
| C10 | S16 | `lastErrorText` と fire-and-forget な切断の失敗をラダーへ | A | SC, TC, 挙動テスト | Sonnet | 1 時間 |
| C11 | S10, S17 | `pollOnce` の再入ガード／構成なしで `configuredProfileID` を消す／dead な `stopVPNTunnel` | A | TC, 新規 `TunnelControllerTests`（純粋部分） | Sonnet | 1.5 時間 |
| C12 | S5 | 畳んだ世代を「現在」と見なさない | A | `ProviderLifecycleMachine.swift`, PTP, `ProviderLifecycleStateTests` | Opus | 3 時間 |
| C13 | S6 | 接続後の設定再適用の失敗もトンネルを畳む | A | PTP, `ProviderLifecycleStateTests` | Opus | 1.5 時間 |
| C14 | S12 | 失敗ログの重複を整理し、利用者向けの読み方を同期 | B | PTP, `docs/gui.md`, SC のラダー 1 行 | Sonnet | 1.5 時間 |
| C15 | S14 | `lastError` の文言からパス・coding path を消す | B | `CredentialJournal.swift`, `ProfileStoreObject.swift`, `CredentialIntegrityModel.swift`, `ProfileStoreInspect.swift`, 既存テスト | Sonnet | 2 時間 |
| C16 | S13 | `CredentialStrategyStore` を `ProfileStorage` に載せ、移行書き込みを起動時の明示ステップに | B | `CredentialStrategyStore.swift`, `SSTPClientApp.swift`, `SettingsView.swift`, TC, テスト | Opus | 3 時間 |
| C17 | S20 | keychainReference lane で username を照合する（構成契約の変更を含む） | B | TC, PTP, `KeychainCredentialStore.swift`, `CredentialPathPinTests`, テスト | Opus | 3 時間 |
| C18 | S11 | 起動時に状態同期を始める（再起動後の切断も自動再接続） | **C** | `SSTPClientApp.swift`, SC | Sonnet | 0.5 時間 |
| C19 | S15 | `updateEstablished` を store に足す（凍結面の変更） | **C** | `SSTPUI/TunnelStore.swift`, `TunnelStoreSurface.swift`, SC | Sonnet | 1.5 時間 |
| C20 | S18 | profile の NE 値と `EXPECT_NE` の完全一致を preflight で要求 | **C** | `build-app.sh`, `test-build-app-shell.sh` | Sonnet | 2 時間 |
| C21 | S19 | 主ウインドウ・設定を単一インスタンス `Window` に | **C** | `SSTPClientApp.swift` | Sonnet | 1 時間（手動確認の後） |

### 1.2 直列化

* ジャーナル: C1 → C2 → C3（同じ `CredentialJournal.swift`）。
* SC: C4 → C5 → C6 → C7 → C8 → C9 → C10（挙動テストのファイルも同じ順）。C11 は TC だけなので C10 と並べてよい。
* 拡張: C12 → C13 → C14。
* C15 / C16 / C17 は上の 3 列と触るファイルが重ならない範囲で並べてよい（C16 は TC と SC の既定引数に触るので C10 の後）。
* 群 C（C18〜C21）は承認が出た順。C18 は C9 の後（監視の起動と状態同期の起動が揃うため）。
* 各 WP の終わりに: `TEST_SCRATCH_PATH=/tmp/sstp-test bash scripts/test.sh` 緑 → §2.2 の diff が「許す差分」と一致 → `/self-audit` → `/audit-loop <id>` → 完了報告（**変わった振る舞いを 1 行**で） → 利用者がコミット。

---

## 2. オラクル（計画 B との違い）

### 2.1 各 WP が宣言するもの

1. **利用者に見える差分**: どの場面で、どのラダー行が増減し、`store.state` がどう変わり、NE 呼び出しが増減するか。
2. **flip するテスト**: 名前で列挙する。計画 B の特徴づけテストは「現状」を固定しているので、変わる振る舞いの分だけ期待値を書き換える。**削除しない。**
3. **許す差分**（§2.2 の字面ゴールデン）: 増減する文字列リテラルを行で書く。

### 2.2 字面ゴールデン

計画 B §2.2 と同じコマンド（`/usr/bin/grep` + `LC_ALL=C`、`Sources/SSTPApp/*.swift` は非再帰）。C0 で基準点から取り直す。WP の後に diff を取り、**この文書の「許す差分」と行単位で一致**することを確認する。一致しない行が 1 つでもあれば、その WP を戻して報告。
「許す差分」は各 WP に**着手前に**書いてある（「なし」も含む）。実装の都合で増やす必要が出たら、増やす前に止めて報告する（lead が文書を直してから再開）。

### 2.3 実機ゲート（利用者ゲート・最後に 1 回）

計画 B §2.4 の 5 場面に、計画 C で変わる場面を足す:

| WP | 追加の確認 |
|---|---|
| C4 (S2) | 再接続の待機中（「再接続中 1/5」表示、2 秒の待ち）に、設定 → 資格情報の整合性 →「パスワードを再入力」から autoReconnect を OFF にして保存 → 待ちが明けて再試行が走る瞬間に画面が「未接続」へ戻る |
| C5 (S3) | 初回接続で OS の VPN 許可ダイアログが出ている間に「中止」→ ダイアログで「許可しない」→ 画面が「失敗」にならず「未接続」のまま |
| C7 (S4/S9) | オンラインで初回接続 → 一瞬の「失敗」表示が出ない。オフラインで初回接続 → 約 5 秒後に SSTP-101（従来は即時） |
| C8 (S21a) | 接続 → 1 秒以内に中止 → すぐ接続 → 2 回目が正常に張られ、1 回目の残骸で切断されない |
| C12 (S5) | 接続後に Wi-Fi 断 → `/usr/bin/log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' --style compact` で、「接続後にセッションを失った → トンネルを停止」より後に「utun settings applied」が出ない |
| C14 (S12) | 失敗時に `log show` の指示どおりに読んで、理由が 1 回だけ出る |
| C1 (S1) | 旧形式プロファイルを削除 → 整合性画面に「削除」ボタンが出ない（または押しても拒否される） |

---

## 3. WP 詳細（群 A・B）

書式は計画 B と同じ。file:line は 2026-10-05 時点（計画 B 実行後）。

### C0 — 基準点とゴールデン

* 利用者が §0.1 を済ませたことを確認（コミットした SHA、または zip のファイル名を完了報告に）。
* ゴールデンを取り直す（計画 B §2.2 のコマンド）。全件テストを 1 回回し、4 バンドル合計 **932 / skipped 3 / failures 0** を記録する。

### C1 — S1: 孤児判定の述語を保存キーに合わせる（P1）

* **変わる振る舞い**: 旧形式プロファイル（`credentialID == nil`、保存キーは `id`）が残っているのに、その項目を `orphanSuspected` として整合性画面から**消せていた**。修正後は「参照されている」と判定し、エントリは整合として落ち、削除は拒否される。それ以外の到達可能な状態は不変（計画 B §5 S1 の手辿り）。
* **根拠**: `Sources/SSTPApp/CredentialJournal.swift:315`（`$0.credentialID == entry.generation`）、`:367`（`credentialID == old`）、`:391`（`confirmOrphanDeletion`）。保存キーは `ConnectionProfile.credentialAccount`（計画 B WP14）。
* **手順**:
  1. 赤: `Tests/SSTPUITests/CredentialIntegrityModelTests.swift` の `makeHarness` で `persisted: [profile(id: X, credentialID: nil)]`、`entries: [entry(profile: X, generation: X, previous: nil, state: .orphanSuspected)]`、`probe: StubCredentialItemProbe(present: [X])` → `reconcile()` → `deleteOrphan(entry)` → `remover.deleted == []` かつエントリが `orphanSuspected` でない。今は X が消える（赤）。同じ形を `SessionCoordinatorRemovalTests` に、実 `CredentialIntegrityModel` + `DroppedWriteStorage` で 1 本（旧形式 1 件、削除が途中で失敗 → 整合性画面の候補にならない）。
  2. 3 箇所を `$0.credentialAccount == …` に。`id == entry.profileID &&` の条件は保つ。
  3. `CredentialJournalTests.testTransitionsInUseAreExactlyTheEdgesTheCodePathsTake` が変わるなら（旧形式の `orphanSuspected` が `published` へ昇格する辺が増える／消える）、`transitionsInUse` を**記述として**更新し、増減した辺を報告に書く。
* **許す差分**: なし（文言は変えない）。
* **完了条件**: 新テスト 2 本が緑、全件緑、遷移表の差分を報告。

### C2 — S7: `previousGeneration` を忘れない

* **変わる振る舞い**: (a) 参照されず項目も無いエントリを落とすとき（`CredentialJournal.swift:331, 345` の `guard present else`）、`previousGeneration` が非 nil なら**その旧世代の retire アクションを出す**（参照されていなければ）か、`{profile, prev, orphanSuspected}` としてキーを付け替えて残す。(b) `:350` の `broken.state = .published` は `retireFailed` を上書きしない（`:374` と同じ規則）。(c) `CredentialIntegrityModel.deleteOrphan` が prev ごと忘れる経路は、prev が非 nil なら prev を `orphanSuspected` で残す。(d) `record` の上書き（`:400` 付近）が prev を残したまま状態だけ変える経路は、SC の `removeSelectedProfile` から来る `orphanSuspected` の記録で prev を**保つ**（現状どおり）。画面では、以前 `published` と出ていた行が `retireFailed` と出続ける場合がある。
* **根拠**: 計画 B §5 S7、WP17 の遷移表（`retireFailed → published` が :350 由来、`retireFailed → orphanSuspected` が record 上書き由来）。
* **手順**:
  1. 赤: `CredentialReconciler.reconcile` を直接呼ぶテスト（既存の pure テストの形）: エントリ `{P, B, prev A, retireFailed}`、persisted は C を指す、`exists` が A だけ true → A が追跡されている（`actions` に retire か、`journal.entries` に A のエントリ）。今は `actions == []` かつ entries 空（赤）。(b) 用: 参照されている・項目不在・`retireFailed` → `retireFailed` のまま。(c) 用: `deleteOrphan` で prev 非 nil のエントリ → prev が残る。
  2. 実装は `CredentialReconciler` の中で、決定を `Action` として返す形を保つ（I/O は `CredentialIntegrityModel` 側）。
  3. 遷移表 `transitionsInUse` を更新（`retireFailed → published` が消え、新しい辺が増える）。
* **許す差分**: なし（新しい文言を足さない。既存の状態ラベルを使う）。
* **完了条件**: 赤→緑 3 本、遷移表の更新を報告、全件緑。

### C3 — S8: ジャーナルが書けないときの誤った後始末

* **変わる振る舞い**: `record(.preparing)` が失敗したとき、今は `discardNew` が走って**作っていない項目**へ `SecItemDelete` を投げ、それが throw すると `cleanupFailed: true` → 画面は「資格情報の保存と未使用項目の削除を確認できませんでした。」（ロック文言）。修正後は discard を飛ばし、画面は「資格情報の記録を保存できなかったため…」（既存の `journalBlocked` 文言）。read-only は sticky なので毎回出る文言が変わる。
* **根拠**: `CredentialJournal.swift:568`（`blocked = true` → throw）、`CredentialGenerationTransaction.swift:17-21`（常に `discardNew`）、`SecureProfileEditorSession.swift`（`cleanupFailed` を先に見る分岐。`CredentialJournal.swift:608-611` の `.preparationFailed(let cleanupFailed)` も参照）。
* **手順**:
  1. 赤: `CredentialJournalTests.testAJournalThatCannotBeWrittenStopsTheCommitBeforeCreatingAGeneration` に `discardFails: true` を足し、discard が**呼ばれない**ことと outcome が `cleanupFailed: false` であることを assert（今は呼ばれる＝赤）。
  2. `JournaledSecureCommit` の discard 閉包を `if blocked { return }; try discard(...)` に。可能なら `Outcome` に `.journalBlocked` を足して捕捉変数 `blocked` を経由しない形にする（`SecureProfileEditorSession` の分岐は `journalBlocked` を `cleanupFailed` より先に見る）。
* **許す差分**: なし（既存文言の選択が変わるだけ）。
* **完了条件**: 赤→緑、全件緑。

### C4 — S2: 再接続エンジンを止めたら「未接続」へ

* **変わる振る舞い**: 待機中に接続先が消えた／autoReconnect が OFF にされた／`finishReconnectAttempt` で profile が消えた／`.doNotReconnect` の 4 経路で、画面が「再接続中 n/5」のまま残っていたのが「未接続」へ戻る。
* **根拠**: `SessionCoordinator.swift:290-297`（`applyIdleState` は `.reconnecting` を素通し）。**変える 4 箇所**（いずれも `cancelReconnect(userInitiated: false)` の直後に `applyIdleState()` が続く）: `:1136`（`fireReconnect`「接続先が無くなったため、自動再接続をやめます。」）、`:1142`（`fireReconnect`「自動再接続が OFF に変更されたため、やめます。」）、`:1196`（`finishReconnectAttempt` の `.wait` で profile が見つからない）、`:1209`（`finishReconnectAttempt` の `.doNotReconnect`）。`cancelReconnect(userInitiated: false)` は 9 箇所あるが、残り 5 箇所はこの WP で変えない: `:811`（直後に `store.failed`）、`:819`（直後に `beginConnecting`）、`:1185`（成功。`.connected` が established を描く）、`:1206`（直後に `store.failed(.reconnectGaveUp)`）、`:1229`（691。`applyIdleState` が no-op であることに依存している。コメント参照）。
* **手順**:
  1. 赤: `SessionCoordinatorBehaviorTests` に「待機中（`.reconnecting(1,5)`）に profile の `autoReconnect` を false にして保存 → 発火 → ラダー「自動再接続が OFF に変更されたため、やめます。」→ `store.state == .off`」。今は `.reconnecting` のまま（赤）。同様に「接続先が消えた」経路。
  2. `private func endReconnectEpisode()` = `cancelReconnect(userInitiated: false); store.finished(); applyIdleState()` を導入し、4 箇所をそれに置き換える（`applyIdleState` の中身は変えない — 691 経路が依存）。
* **許す差分**: なし。
* **完了条件**: 赤→緑 2 本、既存 19 本緑、全件緑。

### C5 — S3: 中止済み・古い開始要求の失敗で画面を上書きしない

* **変わる振る舞い**: 開始要求（`tunnel.connect`）が throw したとき、その開始が中止済み、または既に新しい開始が始まっているなら、`store.failed` もシートも出さず、ラダーに `FAILED …` だけ残す。例: 初回接続の許可ダイアログ中に中止 → 許可しない → 画面は「未接続」のまま（今は「失敗」に変わる）。
* **根拠**: `SessionCoordinator.swift:877-900`（catch。`markStartReturned` だけが serial を見る）。
* **手順**:
  1. 赤: 挙動テスト「`FakeTunnel.suspendConnect` → `primaryAction()` で中止 → `resumeConnect(throwing:)` → `store.state == .off`、`editingProfile == nil`」。今は `.failed`（赤）。もう 1 本: 「開始 A を suspend → 開始 B（新しい接続）→ A を throw で再開 → B の `.connecting` が保たれる」。
  2. catch の先頭に `guard let start = self.currentStart, start.serial == serial, !start.aborted else { if !(error is CancellationError) { self.append("FAILED \(detail)") }; return }`（`detail` の計算は前に出す）。`CancellationError` は C8 で「中止が間に合った開始」が投げるものなので、ラダーに `FAILED CancellationError()` を出さない（利用者が中止したときの表示は従来の「接続を中止しました。」だけ）。`isRetry` の `markStartReturned` はガードの後。
* **許す差分**: なし。
* **完了条件**: 赤→緑 2 本、全件緑。

### C6 — S22 / S23 / S24: 小物 3 件

* **S22 変わる振る舞い**: 再試行が失敗していく途中で NE が `.disconnecting` を出すと「再接続中 n/5」が「切断中」で一瞬上書きされていた → 再試行中は「再接続中」を保つ。
  * 根拠 `SessionCoordinator.swift:955-956`。`.connecting` 分岐（`:933` 付近）と同じく `if let attempt = reconnectEpisode.attemptInFlight { store.beginReconnecting(...) } else { store.beginDisconnecting() }` と、`userRequestedStop` のガード。
  * 赤: 挙動テスト「再試行中に `.disconnecting` tick → `store.state` が `.reconnecting(n,5)` のまま」。
* **S23 変わる振る舞い**: (a) 接続先の名前が不正で接続できないとき、ラダーに「接続できませんでした: 接続先の名前が不正です」が出る（今は画面だけ）。(b) 「自動接続を再開」で、`requestConnect` が早期 return する場合にガード履歴を消さない（順序を入れ替える: `requestConnect` が接続を始めた場合だけ `clearGuardHistoryAndResume`。実装は `requestConnect` を `@discardableResult -> Bool` にする）。
  * 根拠 `:627`（`clearGuardHistoryAndResume`）、`:674`（`cannotReachServer`）。
  * 赤: 挙動テスト 2 本 — (a) host が不正な profile で `requestConnect()` → ラダー末尾が「接続できませんでした: 接続先の名前が不正です」で `store.state == .failed(.cannotReachServer(…))`（今はラダー行なし＝赤）。(b) `.autoConnectDisabledByLoopGuard` の状態で、接続先が無い（`profiles.selected == nil`）まま `primaryAction()` → `reconnect` のガード履歴が残っている（次の drop 判定が `loopGuardTripped` のまま。今は履歴が消える＝赤）。
  * 許す差分: なし。ラダー行は既存の `append("接続できませんでした: \(…)")` と同じリテラルを使い、引数に `TunnelUIError.cannotReachServer(detail:).message` 相当を渡す（新しいリテラルを足さない）。
* **S24 変わる振る舞い**: 待機中にエッジが来て再 arm されたあと、2 回目の「ネットワークが無いため、復帰を待って再接続します（n/5、回数は消費しません）。」を**出す**（n は更新された回数）。
  * 根拠: 計画 B WP12 の `ReconnectEpisode.scheduled(…, networkWaitAnnounced:)`。この `networkWaitAnnounced` フラグ（と `networkDidChange` の `.scheduled(…, true)` 分岐）を削除し、`fireReconnect` が `.deferredForNetwork` へ入るたびに通知行を 1 行出す。
  * flip: `testAnEdgeDuringTheNetworkWaitRearmsWithoutRepeatingTheWaitingNotice`（count 1 → 2、名前も `…RepeatsTheWaitingNotice` に）。`testANetworkBlipDuringTheBackoffAfterAnEdgeAnnouncesTheWaitAgain` は期待値（count 2）が新しい振る舞いでも同じなので緑のまま — フラグが消えても「再 arm 後の deferral は通知する」結果は変わらないため。
  * 許す差分: なし（文言は既存）。
* **完了条件**: 赤→緑 4 本 + flip 1 本、全件緑。

### C7 — S9 + S4: 開始が開いている間のエッジを正しく読む

* **変わる振る舞い**:
  * S9: 再試行中に `.invalid → .disconnected` のエッジで `finishReconnectAttempt(false)` が走ったあと、5 秒後の `startVanished` で**同じ試行をもう一度**失敗に数えていた → 1 回だけ。
  * S4: 初回接続（NE 構成がまだ無い）で、`TunnelController.connect` が `loadFromPreferences` で待っている間に TC の起動時ポーリングが `.disconnected` を公開すると、オンラインでも「connected に到達せず…」（SSTP-999）が 1 tick 出て次の tick で `.connecting` に上書きされていた → 出ない。**オフラインの初回接続**は今まで同じエッジで即 SSTP-101 だったが、修正後は `startVanished`（開始要求が戻ってから 5 秒）で SSTP-101 になる（**約 5 秒遅くなる**。これは UX の差分として利用者に伝える）。
* **根拠**: `SessionCoordinator.swift:967`（エッジ判定 `lastSyncedStatus != nil && lastSyncedStatus != .disconnected`）、`:964`（vanish 時の inline `returnedAt = nil`）、`:1066-1069`（`closeStartJudgement`）、TC `:145-149`（構成なし → `.invalid`）、TC `:83`（初期値 `.invalid`）。根因は TC の `.invalid` が「未観測」「構成なし」「poll 失敗で古い」の 3 義で、SC がそれをエッジの起点に数えること。
* **設計（決定）**:
  1. TC は変えない（`status` の `.invalid` 初期値も、画面の `statusText`「構成なし」の契約も保つ）。計画 B §5 S4 が挙げた `observedStatus` は、2 の定義だけで目的が達成でき読み手が居ないので**導入しない**。
  2. SC `.disconnected` 分岐: 「エッジ」の定義を `lastSyncedStatus` が **`.invalid` 以外**の非 disconnected からの遷移に限る（`.invalid → .disconnected` はエッジではない）。`nonisolated static func isDisconnectEdge(previous: NEVPNStatus?) -> Bool { previous != nil && previous != .disconnected && previous != .invalid }` として純粋関数に出し、既存の pure テストの形で 4 値を固定する。開始が開いている（`currentStart?.judgementOpen == true`）間にエッジ外の `.disconnected` が来ても、`startVanished`（開始要求が戻ってから 5 秒）が決着を担う。
  3. S9: `guard startVanished || isEdge` を通った時点で `closeStartJudgement()` を呼ぶ（冪等）。`.disconnected` 分岐の出口は 8 つ: ① ガード不成立の `break`、② 691 の `abortReconnectForAuthenticationRejection(); break`、③ `finishReconnectAttempt(succeeded: false); break`、④ `considerAutoReconnect()` が true の `break`、⑤ `reachedConnected` で `finished()`、⑥ `userRequestedStop`、⑦ offline、⑧ else（SSTP-999）。今は ⑥⑦⑧ だけが `closeStartJudgement()` を呼ぶ。②③④⑤ が閉じないのが S9 の原因。ガード直後で一括して閉じれば 8 つとも閉じる（⑥⑦⑧ の既存呼び出しは残してよい。冪等）。
  4. オフライン初回: `vanishedStartError(networkSatisfied: false)` の経路は `startVanished` 経由で到達するので文言は同じ SSTP-101。
* **flip**: `testFirstConnectInvalidToDisconnectedEdgeOnlineIsReadAsAFailure` → 「失敗が出ず、次の `.connecting` で `.connecting(.finalizing)`」に（名前も `…IsNotReadAsAFailure`）。`testFirstConnectInvalidToDisconnectedEdgeOfflineIsReportedAsOffline` → 「エッジでは出ず、時計を 6 秒進めた tick で `.failed(.offline)`、1 回だけ」。**新規 1 本**（flip できる既存テストが無いので追加。件数 +1）: 「再試行中に `.invalid → .disconnected` → 6 秒後も `reconnect` の回数が 1 回しか進まない」（S9。今は 2 回＝赤）。
* **S4 を見送る場合**（§4.4 問 5 が「受け入れない」）: 上の設計 1・2 と flip 2 本をやめ、3 の S9 だけを実装する。新規 1 本はそのまま。
* **許す差分**: なし。
* **実機追加**: §2.3 の C7 行。
* **完了条件**: flip 2 本 + 新規 1 本が緑、既存 19 本（flip 後）緑、全件緑。

### C8 — S21a: 開始処理を取り消し可能にする

* **変わる振る舞い**: 「接続 → 中止 → すぐ接続」で、1 回目の開始要求が戻ったときに `tunnel.disconnect()` を送って**2 回目のトンネルを切ってしまう**窓が閉じる。中止時に 1 回目の開始 `Task` を cancel し、`TunnelController.connect` は `saveToPreferences` / `loadFromPreferences` の後・`startVPNTunnel` の前で `Task.checkCancellation()` する。中止済みの開始は `CancellationError` で戻り、SC は（C5 のガードで）無視する。ラダーの「中止のあとに開始要求が戻ったため、トンネルを止めます。」は、cancel が間に合わなかった場合（`startVPNTunnel` 済み）にだけ出る。
* **根拠**: 計画 B §5 S21、`SessionCoordinator.swift:860-900`（開始 Task）、TC `connect`。
* **手順**:
  1. 赤: 挙動テスト「開始 A を suspend（`FakeTunnel` の continuation を `saveToPreferences` 相当の位置に）→ 中止 → 開始 B → A を再開 → `disconnectCalls` が**中止の 1 回だけ**（今は 2 回＝赤）。`FakeTunnel.connect` は `Task.isCancelled` を見て `CancellationError` を投げる形に拡張。
  2. SC: `currentStart` に `task: Task<Void, Never>?` を持たせ、`abortStart()` で cancel。
  3. TC: `connect` に `try Task.checkCancellation()` を 2 箇所（save の前、start の前）。
* **許す差分**: なし。
* **完了条件**: 赤→緑、全件緑、実機 §2.3 C8 行。

### C9 — S21b: 接続済みを観測したら経路監視を起動

* **変わる振る舞い**: アプリ起動後、手動接続する前に（再起動前から張られていた）トンネルが落ちて自動再接続が走るとき、最初の 1 回だけネットワーク状態が未取得（nil）で「分からないから試行する」になっていた → `.connected` を観測した時点で `network.start()` を呼ぶので、落ちる前に監視が生きている。`NetworkPathWatcher.start()` は `started` フラグで冪等（2 回目以降は何もしない）。init では起動しない（テスト・起動時の常駐を避ける規律は保つ）。C9 単独でも害は無いが、`.connected` を観測するのは `syncFromTunnel` のループが回っているときだけなので、再起動直後の経路で効くのは C18（起動時に同期を始める）が入った後。C9 は C18 の有無に関係なく実施してよい。
* **根拠**: `SessionCoordinator.swift:840`（`network.start()` は `startSession` だけ）。
* **手順**: 赤: 挙動テスト「`startSession` を経ずに `.connected` tick → `FakeNetwork.startCalls == 1`」。実装: `.connected` 分岐に `network.start()`（冪等）。
* **許す差分**: なし。

### C10 — S16: 見えない失敗をラダーへ

* **変わる振る舞い**: TC の `lastErrorText`（状態の読み出し失敗・切断要求の失敗）が変わったとき、ラダーに「WARN <lastErrorText>」が 1 行出る（同じ文言の連続は 1 回）。SC の 3 箇所の fire-and-forget `tunnel.disconnect()` は `disconnect()` の後に `tunnel.lastErrorText` を見て同様に出す。
* **根拠**: TC `:179`, `:367`（書き込み）、計画 B §5 S16。
* **手順**: `TunnelDriving` に `lastErrorText: String? { get }` を足し、`syncFromTunnel` の先頭で前回値（新しい private var `lastWarnedErrorText`）と比較し、変わっていれば `append("WARN \(text)")`（同じ文言の連続は 1 回。別の文言が来たら出す）。SC の fire-and-forget な `tunnel.disconnect()` は 3 箇所（`disconnect()` の `Task`、`abandonStartAlreadyDown` の `Task`、`startSession` の中止後の `await self.tunnel.disconnect()`）— いずれも次の tick の比較で拾えるので個別の処理は不要（その旨をコメントに書く）。赤: 挙動テスト「`FakeTunnel.lastErrorText = "…"` → tick → ラダー末尾が WARN 行、同じ値でもう 1 tick → 増えない」。
* **許す差分**: なし。SC には既に `append("WARN \(error)")`（init の `profiles.lastError`）があるので、同じ `"WARN \(…)"` の形を使えばリテラルの集合は変わらない。

### C11 — S10 + S17: TC の小物

* **S10 変わる振る舞い**: `pollOnce` が `connect()`/`disconnect()` の末尾と 1 秒ループから同時に走ったとき、`observeProviderFailure` で待っていた古い呼び出しが新しい `.connecting` の後に古い `.disconnected` を公開する窓が閉じる（`pollGeneration` を先頭で進め、書き込み前に照合）。
* **S17 変わる振る舞い**: (a) 構成が無いとき `configuredProfileID` を nil に（古い値が残らない）。(b) `connect` の catch の `startedSession?.stopVPNTunnel()` を削除（`startVPNTunnel` が throw した場合、始まっていない session を止める NE 呼び出しは不要）。
* **根拠**: TC `:141-162`（`pollOnce`）、`:145-149`、`:354`。
* **手順**: TC に `private var pollGeneration = 0`。`pollOnce` の先頭で `pollGeneration += 1; let mine = pollGeneration`、`observeProviderFailure` の await の後・`status = newStatus` の前で `guard mine == pollGeneration else { return }`。判定を `nonisolated static func isLatestPoll(mine: Int, current: Int) -> Bool { mine == current }` に出し、`Tests/SSTPUITests/TunnelControllerTests.swift`（新規）で 2 ケース（一致 → true、古い → false）。TC 本体は NE を触るので挙動テストは書かない。S17(a): `guard let m = managers.first else { … }` の中に `configuredProfileID = nil` を足す（「構成が無い」= `loadAllFromPreferences` が空）。S17(b): catch の `startedSession?.stopVPNTunnel()` と `var startedSession` を消す。
* **許す差分**: なし。

### C12 — S5: 畳んだ世代を「現在」と見なさない

* **変わる振る舞い**: IPCP 直後にセッションが落ち、その後に NE の `setTunnelNetworkSettings` の完了が届いた場合、今は cancel 済みの context に読み取りループと新しい heartbeat が付き、`writePackets` が cancel 後も走る → 届かない。非競合の経路では NE 呼び出しは同一。
* **根拠**: `Sources/SSTPTunnel/ProviderLifecycleMachine.swift:63`（`.isCurrent`）、`:81`（`.claimReadLoop`）、`:74-79`（`.teardown`）。PTP `:660-663`（`startHeartbeat` のガード）。`isCurrent`/`withCurrent` の呼び出しは PTP `:260, 289, 300, 315, 399, 421, 435, 492, 555, 568, 617, 620, 663, 670` — すべて「この世代の作業を続けてよいか」の問いで、teardown 後に true を要する経路は無い（`currentStartedAt` は `handleAppMessage` の表示用。teardown 後も `startedAt` を返してよい）。
* **設計（決定）**: `tornDown` は **not current** に統一する（`isCurrent` / `withCurrent` / `claimReadLoop` すべて false/nil）。`startHeartbeat` は `withCurrent` 経由なので自動的に拒否される。`currentStartedAt`（`handleAppMessage` が「生存秒数」を答えるためだけに使う）は `currentContext?.startedAt` を直接返し続ける — 畳んだ後も「いつ始まったか」は事実として変わらないため。
* **手順**:
  1. flip: `ProviderLifecycleStateTests` の表の 9 行（`// §5 S5` コメント付き: tornDown × {claimReadLoop, isCurrent, withCurrent} × 新 token）を `allowed: false` に。ロック付き状態の `probe`（tornDown と stopped を区別する探り）は `isCurrent` に頼れなくなるので、**`ProviderLifecycleState` に internal の読み取り専用アクセサ `var phaseForTesting: LifecycleMachine.Phase`（ロックを取って `machine.phase` を返す）を足し、`probe` はそれを読む**形に作り直す（決定。pure machine 側の表はそのまま `phase` を読める）。
  2. `LifecycleMachine.apply(.isCurrent/.claimReadLoop)` に `phase != .tornDown` を足す。
  3. PTP の `settleAndCancel` 後に `handle(_:)` が来る経路（`guard lifecycle.isCurrent`）は自然に止まる。ログ「utun settings applied」は出なくなる（競合時のみ）。
* **許す差分**: なし（ログ文言は不変。「utun settings applied」が出る回数が、競合時にだけ減る。非競合では従来どおり出る）。
* **完了条件**: flip 9 行 + 表全体が緑、全件緑。

### C13 — S6: 接続後の設定再適用の失敗もトンネルを畳む

* **変わる振る舞い**: driver は IPCP の `.opened` ごとに `.ipcpOpened` を出す。2 回目以降の `setTunnelNetworkSettings` が失敗したとき、今は `settle(err)` が「settle 済み」で何もしない → 修正後は teardown ゲート（`settleAndCancel` 相当）へ送り、`cancelTunnelWithError(reportable)` が走る。OS は Connected のまま残らず、アプリの自動再接続が起きる。
* **根拠**: PTP `:585-596`（`SettingsOutcome.failed` → `settle`）、`LifecycleMachine` の `completed` 状態。
* **手順**:
  1. 赤: 状態機械の表は既に「`completed` で `.teardown` → allowed・completion 無し」を緑で固定している（`ProviderLifecycleStateTests` の `row(.completed, .teardown, …)`）。変えるのは PTP の配線だけなので、赤は **source pin**: `ProviderFailureNSErrorTests` に「`handle(_:…)` の設定完了クロージャで `case .failed(let error)` の直後に呼ばれるのは `settleAndCancel(` であり `settle(` ではない」（今は `settle(` ＝赤）。
  2. PTP: `case .failed(let error)` を、常に `settleAndCancel(…, error:)` へ送る（`settle` ではなく）。`settleAndCancel` は `withTeardownCurrent` を通るので、未完了なら従来どおり completion + cancel、完了済み（`completed`）なら cancel だけ（`completionPending == false`）になる — phase を PTP 側で見る必要はない。`reportableError`（`ProviderStartError` → 安定 NSError への写像。PTP の `static func reportableError`）は同じ値。
* **NE 呼び出しの差分（宣言）**: **初回**（`starting` 中）の設定失敗でも、今は `completion(error)` + `context.cancel()` だけだったところに `cancelTunnelWithError(reportable)` が 1 回加わる（既存の session 失敗の経路と同じ順序: cancel → completion）。完了後の失敗では `cancelTunnelWithError` だけ（completion は配らない）。completion に渡す値は従来どおり設定失敗の NSError そのもの（`reportableError` は `ProviderStartError` 以外を素通し）。
* **許す差分**: `ptp-log.txt` に「接続後にセッションを失った → トンネルを停止」が新しい経路で出る可能性があるが文言は既存（増えない）。設定失敗のログ `setTunnelNetworkSettings 失敗:` は既存。
* **完了条件**: 赤→緑、表（C12 後）緑、全件緑。

### C14 — S12: 失敗ログの整理

* **変わる振る舞い**: 1 つの失敗に対して「失敗理由:」が 2〜4 回出ていたのが 1 回に。利用者の停止（`CancellationError`）は error ではなく notice に。設定失敗後の `CancellationError` の「失敗理由」が最後の行に出る誤誘導が消える。**`docs/gui.md` と SC のラダー行（`log show --last 5m …`）が読み方を案内している**ので、同じ WP で文言を同期する。
* **根拠**: PTP `:311, 468, 478, 702, 704, 742, 745, 746`。
* **設計（決定）**: 実行時に「失敗理由:」は**1 つの失敗につき 1 回**。残す場所は `settle` の claimed 分岐（PTP `:702-704`）と `settleAndCancel` の 2 分岐（`:742` の「接続後に喪失」側、`:745-746` の completion 未配達側）— リテラルは 3 箇所、どの経路も 1 回だけ通る。消すのは runSession の catch の `失敗理由`（`:478`）と TLS 失敗の `TLS 失敗:`（`:311`。`settle` が `startTunnel 失敗` + `失敗理由` を出すので重複）。catch の `session 失敗:`（`:468`）は error → **notice** に下げ、`lifecycle.isCurrent(generation)` が false（利用者の停止後）なら出さない。
* **手順**: 赤: `ProviderFailureNSErrorTests` に source pin「PTP の `失敗理由:` リテラルはちょうど 3 箇所で、`runSession` の catch 本文には無い」「`TLS 失敗:` は無い」（今は 4 箇所・あり＝赤）。
* **許す差分**（`ptp-log.txt`）: `"TLS 失敗: …"` の行が −1、`"失敗理由: \(text…"` の行が −1（`:478` のもの）。`session 失敗:` はレベルだけ変わるので本文の集合は不変。合計 −2 行。
* **docs**: `docs/gui.md` の「理由は拡張のログにあります」節と SC のラダー行（`log show --last 5m …`）は読み方自体は変わらないので文言は保ち、「失敗理由は 1 回だけ出る」旨を gui.md に 1 行追記。

### C15 — S14: `lastError` の文言からパスを消す

* **変わる振る舞い**: 「資格情報ジャーナルを読めませんでした（理由: <CocoaError の全文（ホームのパス入り）>）」のような文言が、「（理由: fileReadNoSuchFile）」のように**case 名だけ**になる。`ProfileStoreInspect.journalErrorCaseName`（`ProfileStoreInspect.swift:169-185`。`CredentialJournalError` 専用の private 関数なので、`Error` 全般を受ける共通版を新設して両方から使う）の写像を共通化して使う。
* **根拠**: `CredentialJournal.swift:254, 429, 437, 457, 510`、`ProfileStoreObject.swift:221, 235`、`CredentialIntegrityModel.swift:213, 223`。
* **手順**: 赤: 既存テストのうち `lastError` に `"\(error)"` の全文を期待しているものを探して（`grep -rn 'lastError' Tests/SSTPUITests | grep -i 'contains\|XCTAssertEqual'`）、case 名期待に flip。共通の `static func errorCaseName(_ error: Error) -> String` を SSTPApp に 1 つ置く。アルゴリズム: `CocoaError` なら `"CocoaError.\(code.rawValue)"`（例 `CocoaError.260`）、`DecodingError` なら case 名（`keyNotFound` / `typeMismatch` / `valueNotFound` / `dataCorrupted`。coding path は入れない）、`CredentialJournalError` / `ProfileStoreError` など自前の enum は `String(describing:)` の `(` より前（case 名）、それ以外は `"\(type(of: error))"`。値（パス・キー名）は一切含めない。
* **許す差分**: `app-strings.txt` で、理由を埋め込む書式のリテラルは不変（`detail:` に渡す値が変わるだけ）。新しい case 名の表を書くなら、そのリテラルが増える（列挙して報告）。
* **docs**: `docs/gui.md` 等で全文を引用している箇所があれば直す。

### C16 — S13: `CredentialStrategyStore` の保存実装を 1 つに

* **変わる振る舞い**: legacy 値（`systemKeychain` / `appSupplied`）の書き戻しが「初回参照のたび」から「起動時の明示ステップ 1 回」へ。読めない（`try?` が nil）を「無い」と読んでいたのが、`ProfileStorage.read()` の 3 値で「読めない」を区別し、`save` の読み戻しがバイト比較で**失敗しうる**（今は構造上失敗しない）。
* **根拠**: `CredentialStrategyStore.swift:46-67, 120-133`。読み手は `SettingsView.swift:20`、`TunnelController.swift:104`、SC と `SecureProfileEditorSession` の既定引数。
* **設計（決定）**: `SSTPClientApp.init` で 1 回 `CredentialStrategyStore.migrateLegacyIfNeeded()` を呼び、その後の `current` は読むだけ（書き戻しをしない）。読み書きは `GroupContainerFileStorage(fileName: "credential-strategy.v1.txt")`（`ProfileStorage` 準拠。`read()` は「読めた / 無い / 読めない」の 3 値）経由にし、独自の URL 解決と `try?` を消す。`save` は書いた後に `read()` でバイト比較し、違えば失敗を返す。読み手（`SettingsView.swift:20`、`TunnelController.swift:104`、SC と `SecureProfileEditorSession` の既定引数）は呼び方を変えない。「読めない」ときは従来どおり packaging の既定へ倒すが、理由を `Logger` に 1 行残す（新しいログ文言 1 つ。許す差分に書く）。
* **手順**: 赤: 「読み戻しが別の値を返すストレージで `save` が失敗を報告する」（今は成功＝赤）、「読めないストレージで `current` が『読めない』を返し、既定へ倒す理由をログに残す」。
* **許す差分**: `app-strings.txt` に、`save` の失敗文言 1 つと「読めないので既定へ倒した」ログ文言 1 つが +2（文言は実装時に決め、完了報告に書く。利用者に見えるのは前者だけ — 設定画面の経路選択の下に出る）。

### C17 — S20: keychainReference lane で username を照合する（構成契約の変更）

* **前提の確認（実装前）**: keychainReference lane では TC が `proto.username = nil`（TC `:279`）、`providerConfiguration` に `username` キーは無い（TC `:311-319` の辞書）。拡張の `username` は `proto.username ?? conf["username"]`（PTP `:201`）なので **空文字**。つまり「保存された username と比較する」には比較相手が無い。
* **設計（決定）**: `providerConfiguration` に `"username"` を載せる（lane を問わず）。拡張は keychainReference でも `expectedUsername: username` で `resolve` を呼び、不一致なら `credentialUnavailable(lane:, detail: "usernameMismatch")` で止める。旧項目で `kSecAttrGeneric` が無く username `""` を返す経路（`KeychainCredentialStore.swift:363`）は `notFound` 相当で拒否する。**接続が失敗に変わる場合がある**（保存済み項目の username とプロファイルの username が食い違っているとき）。利用者への導線は既存のもの: `credentialUnavailable` は NSError code 3 → 画面は「資格情報を取得できませんでした」系の文言になり、`detail` が `usernameMismatch` のときは SC の失敗分岐で `beginEditingSelectedProfile(startingAt: .credential)` を呼ぶ（691 と同じ扱いに加える。これも振る舞いの変更として書く）。
* **旧項目の経路**: `KeychainCredentialStore.resolve` の legacy 分岐（`:363` 付近、`String(decoding: foundGeneric, …)`）は `kSecAttrGeneric` が無いと空の `Data` から `""` を作る。ここを「generic が無ければ `notFound` を throw」に変える（テストは `TemporaryKeychain` に generic 無しの項目を作って再現）。
* **根拠**: 計画 B §5 S20、`CredentialPathPinTests.testPasswordReferenceIsSetOnlyForTheKeychainReferenceLane`（構成の形を pin。`username` キーの追加で更新が要る）。
* **手順**: 赤: `KeychainCredentialStoreTests` に「username 不一致で `resolve(expectedUsername:)` が throw」（既存の形）と「legacy 項目で generic 無し → throw」。PTP 側は `ProviderFailureNSErrorTests` の source pin（`expectedUsername: nil` が PTP に無い）。TC 側は構成辞書のキー集合 pin を更新。
* **許す差分**: `app-strings.txt` に `"username"` が +1（TC の構成キー）。

---

## 4. 群 C（利用者の判断が先）

WP 本文は書いた。**§4.4 の問いに答えが出た項目だけ**着手する。

### C18 — S11: 起動時に状態同期を始める

* **変わる振る舞い**: アプリ再起動後、手動接続より前に（再起動前から張られていた）トンネルが落ちたら、自動再接続が走る（今は「接続」を押すまで何も起きない）。起動時に SC の 1 秒ループが常駐する（TC のポーリングは既に起動時から常駐しているので、負荷の増分は小さい）。
* **手順**: `SSTPClientApp.swift:87-88` の `.task` で `coordinator.tunnel.startPolling()` の隣に `coordinator.startStatusSync()`（internal に）を呼ぶ。SC の init は変えない（単体テストに影響させない）。赤: `SSTPClientApp` の配線は view なので source pin（`LaunchSwitchTests` の形）。SC 側は「`startStatusSync()` → `.connected` → drop → 再接続が始まる」を挙動テストで（既存の Harness で `startSession` を経ない形）。
* **許す差分**: なし。

### C19 — S15: `.connected` の毎秒 `store.established` を「変化時だけ」に

* **変わる振る舞い**: 毎秒 `objectWillChange` が飛び、`establishedAtWall` と liveness の起点が毎秒リセットされていたのが、変化時だけに。表示は同じ（`establishedAtWall` は表示されない）。
* **前提**: `Sources/SSTPUI/TunnelStore.swift` は `Sources/SSTPApp/TunnelStoreSurface.swift` の冒頭コメントが「別レーン（U1 = UI 契約を所有する作業系統）の所有物で、GUI 側からは凍結」と宣言し、GUI が依存してよいメンバを protocol に列挙している。`updateEstablished(address:scope:)` を足すのは**その面の変更**なので、所有者（= この repo では利用者自身）の了解が要る。
* **手順**: `TunnelStore` に `updateEstablished(address:scope:)`（`establishedAtWall` を保つ）を足し、`TunnelStoreSurface` に追加、SC の `.connected` は「`.sessionEstablished` でなければ `established`、そうなら値が変わったときだけ `updateEstablished`」。赤: `TunnelStoreTests` に「`updateEstablished` は `establishedAtWall` を変えない」、挙動テストに「`.connected` tick を 3 回しても `objectWillChange` は 1 回」。
* **許す差分**: なし。

### C20 — S18: profile の NE 値と `EXPECT_NE` の完全一致を preflight で要求

* **変わる振る舞い**: `sysex × distribution × dev`（Apple Development profile に `-systemextension` 値）や `sysex × development × devid` のような、今は通る組合せが preflight で `die` する。**利用者が実際に使っている組合せを先に聞く**（`gate_case devid_development` は現状それを正当としている）。
* **手順**: `decode_profile_checked`（`build-app.sh:674-682`）の後で、`plutil -extract 'Entitlements.com\.apple\.developer\.networking\.networkextension' json -o - "$PP_APP"`（と `$PP_EXT`）を読み、JSON 配列の要素に `EXPECT_NE` と**完全一致**する文字列があることを要求（`EXPECT_NE` の定義 `:1481-1482` を preflight の前へ移す）。**既定は `bad`（警告。`FAILED` を 1 増やすが止めない）**。利用者が §4.4 問 3 で「その組合せは使わない」と答えた場合だけ `die` にする。赤: `test-build-app-shell.sh` に、`-systemextension` を含まない fixture profile で `SSTP_SIGN=dev SSTP_ENTITLEMENTS=distribution` → `expect_die`。
* **許す差分**: シェルのみ。

### C21 — S19: 主ウインドウ・設定を単一インスタンスに

* **前提**: 推論のみで未観測。**利用者が 1 回手で確かめる**: 設定画面の「パスワードを再入力」とメニューバーの「開く」を、主ウインドウが既に開いている状態で押して、2 枚目が開くか。開くなら着手。確認結果が無い間は**着手しない**（完了報告に「未確認のため見送り」と書く）。
* **変わる振る舞い**: `WindowGroup` → `Window`（単一）。`openWindow(id:)` は既存のウインドウを前面に出す。⌘N で新しいウインドウは開けなくなる。
* **手順**: `SSTPClientApp.swift:56, 97`。SwiftUI の `Window` は macOS 13+。`LaunchSwitchTests` 等の source pin を確認。

### 4.4 利用者への問い（答えが出た項目から着手）

1. **S11**: 再起動後に落ちたトンネルを自動再接続してよいか（起動時に 1 秒ループが常駐する）。推奨: はい。
2. **S15**: `SSTPUI.TunnelStore`（U1 の凍結面）に `updateEstablished` を足してよいか。推奨: はい（表示は変わらない）。
3. **S18**: 実際に使っている署名の組合せはどれか（`sysex×distribution×dev` を使っているなら、この検査は `die` でなく `bad` にする）。
4. **S19**: 2 枚目のウインドウが開くか、手で 1 回確認して結果を教えてほしい。
5. **S4 の UX**: オフラインの初回接続で SSTP-101 が約 5 秒遅れることを受け入れるか（受け入れないなら C7 は S9 だけに縮める）。推奨: 受け入れる（オンラインの偽失敗が消える方が重要）。

---

## 5. 実行後のチェックリスト

1. `TEST_SCRATCH_PATH=/tmp/sstp-test bash scripts/test.sh` — 失敗 0。件数の増減を WP ごとに説明できる（flip は件数を変えない）。
2. §2.2 の diff — 各 WP の「許す差分」の合計と一致。
3. 計画 B の WP11/12b の特徴づけテストのうち flip したものを一覧にし、`// §5 Sn: 現状の振る舞い` のコメントを「Sn で修正済み」に書き換える。`ProviderLifecycleStateTests` の 9 行、`CredentialJournalTests` の遷移表も同様。
4. `docs/known-issues.md` の「計画 B の承認待ち項目」を、実施した S と見送った S（理由）で更新。`docs/appstore-credential-implementation.md` に日付付きの節。
5. 3 plist の `CFBundleVersion` を上げ（同時に）、利用者の承認を得て開発署名ビルド。実機ゲート: 計画 B §2.4 + §2.3 の追加行 + WP19 の目視。
6. `/audit-retrospective`。

---

## 6. 実行の記録（2026-10-06）

WP ごとの計画との差異。テスト件数は 4 バンドル合計。各 WP 後の zip は `build/backups/sstp-mac-client-worktree-plan-c-after-<wp>-*.zip`。

| WP | 件数 | 計画との差異 |
|---|---|---|
| C0 | 932 | 基準点は上記 zip。ゴールデンを取り直した。 |
| C1 | 934 | 遷移表は変化なし。監査を受け、SC 側テストに到達の陽性 assert を追加。旧形式で項目が無い場合は新形式と同じく「再入力」行が出るようになる（意図どおり）。 |
| C2 | 937→942 | (a) は retire アクションではなく旧世代を `orphanSuspected` として付け替える方式（参照確定の無い項目を自動削除しない規則に合わせた）。新しい辺は無く `retireFailed → published` が消えた。監査を受け「旧世代が参照中なら付け替えない」の判別テストと `old != entry.generation` ガードを追加。 |
| C3 | 942 | `Outcome.journalBlocked` は足さず、捕捉変数 `blocked` を使った（`Outcome` が別ファイルのため）。flip 1。 |
| C4 | +2 | 差異なし。 |
| C5 | +2 | `FakeTunnel` に `resumeConnect(throwing:)` と `allowsOverlappingConnect` を追加。 |
| C6 | +3, flip 1 | 本文の「赤→緑 4 本」は列挙が 3 本（S22・S23a・S23b）+ S24 の flip だった。`failConnect` に文言を集約（引数名 `offline` はリテラルを変えないため）。§0.3 の `networkWaitAnnounced` は消えた。 |
| C7 | +1 | **S9 のみ**。設計 1・2（`isDisconnectEdge`）と flip 2 本は未実施。S4 の特徴づけ 4 本は「現状の振る舞い」のまま。 |
| C8 | +2 | 本文の赤の前提（`disconnectCalls` が 2）は誤り — 計画 B WP12 の serial ガードで既に 1。実際の症状は中止済み開始が完走して開始要求の行が重複すること。そちらで赤を確認。`FakeTunnel` の取り消し確認は opt-in（既存の「間に合わなかった」系テストを保つため）。TC の `checkCancellation` 2 箇所に source pin。中止を伴わない開始の差し替え（supersede）は cancel しない（範囲外・要判断）。 |
| C9 | +1 | 差異なし。 |
| C10 | +1 | `appendWarning` に集約（インライン追加だと `"WARN \(error)"` の件数が 2→3 になるため）。nil を挟んだら同じ文言でも再度出す（lead 判断）。 |
| C11 | +2 | 世代照合を最初の await の後にも置いた（古い poll は `lastPolledAt` も書かない）。§3 C11 の `startedSession` は消えた。 |
| C12 | 0（flip 9） | `phaseForTesting` に加え `readLoopStartedForTesting` を追加（tornDown で `claimReadLoop` が常に false になり、表の readLoop 列を観測する手段が他に無いため）。§0.3 にある「停止後」の該当コメントはコードに無く、機械と PTP の定義コメントを直した。 |
| C13 | +1 | 差異なし。宣言どおり初回の設定失敗でも `cancelTunnelWithError` が 1 回加わる。 |
| C14 | +1 | 差異なし。ゴールデン ptp-log −2 行。C12 の後なので `session 失敗:` は畳んだ後にも出ない（理由は settle 側で既出）。 |
| C15 | +7, +5 | `CredentialJournalError` / `ProfileStorageError` は日本語の `description` を持つため、`String(describing:)` では case 名にならない → `CaseNamedError` を追加。監査（REVISE）を受け、同じ漏れの兄弟 5 箇所（整合性モデルの reconcile / deleteOrphan、SC の削除経路 2 箇所、経路設定の保存失敗）も case 名にし、Mirror 分岐・decode 失敗の経路のテストを追加。 |
| C16 | +4, +1 | ゴールデンは +2 ではなく +1（読み戻し不一致の文言は既存）。`path` は診断用に独自解決を残した（委譲すると `"(コンテナが取れない)"` の件数が変わる）。ストアは `@MainActor`。監査を受け保存成功の正のテストを追加。 |
| C17 | — | **停止（未実装）**。下記。 |

### C17（S20）を止めた理由と選択肢

* 新形式の接続先（`credentialID != nil`）は `username` を保存しない（`ConnectionProfile` の decode/encode）。編集シート以外で値を埋め戻す経路が無いので、再起動後の `Endpoint.username` は空。本文どおり構成に `username` を載せて照合すると、**新形式は全件 `usernameMismatch` で接続に失敗する**。新形式は username とパスワードを同じ暗号化ペイロードに持つので、食い違いは原理的に起きない。照合が意味を持つのは旧形式だけ。
* SC は拡張の `userInfo["detail"]` を受け取らない（TC はコードと固定文言しか保持しない）。`usernameMismatch` のときだけ編集シートを開くには、TC に allowlist 付きの `providerFailureDetail` を足す仕組みが要り、`fetchLastDisconnectError` で独自 userInfo が残るかは実機で確かめる必要がある。
* legacy 分岐（generic 無し → `notFound`）は、アプリ側で `expectedUsername: nil` を渡す呼び出し（編集シートの `username(generation:)`、KeychainSelfTest）にも効く。本文に宣言が無い。
* 選択肢（実行者の推奨は A）:
  * **A**: 構成の `username` は空でないときだけ載せ、PTP は `conf["username"]` を `expectedUsername` に渡す。照合は旧形式だけになる。
  * **B**: 照合をやめ、「generic 無し → `notFound`」だけを実施（編集シートの副作用を宣言する）。
  * **C**: 読み込み時にキーチェーンから username を埋める（照合が保存値同士になり意味が無いので非推奨）。

### 監査で見つかり、範囲外として残したもの

* C8: 中止を伴わない開始の差し替えでは古い開始 Task を cancel しない（古い開始要求の行が残り `startVPNTunnel` がもう 1 回呼ばれうる）。cancel が間に合わなかった後の `disconnect` が、その間に始まった新しい開始に当たる窓は残る。
* C2: 付け替えた旧世代の項目が既に無い場合、その行は次の照合まで残る（`deleteOrphan` は照合を呼ばない）。
* C15: 利用者に見える文言で全文の `\(error)` を補間する箇所が残る（`ProfileStoreObject` の保存失敗、SC の保存失敗、`ProfileEditorSheet`、`CredentialGenerationTransaction` の reason など。いずれも保存・検証系で、読み取りのパスを運ぶ経路ではないと見ているが未証明）。
* C16: 経路の設定が読めない環境では、`SettingsView` の `@State` 初期化のたびにフォールバックのログが 1 行出る（正常な環境では出ない）。
* root-file lane で新形式の接続先を使うと（appex で作った接続先を sysex 版で使う場合に限る）、再起動後に username が空になり PTP が診断用の ACK-only に入る。計画 B 以前からの挙動で、C17 の調査で見つかった。
* 横断監査（C1〜C16 の継ぎ目）: APPROVED。P3 として、C8 の「中止後に戻った開始を止める」処理が cancel 済み Task 内で動く前提と、TC の poll 失敗時の `lastErrorText` が世代照合を通らないことを、コメントで明示した。
* **C18 へ申し送り**: 起動時に状態同期を始めると、`startSession` を経ずに `.connected` へ達したトンネル（`currentStart == nil`）を利用者が切断したとき、`userRequestedStop` が false のままで自動再接続が走りうる（`ReconnectPolicy.cancel()` は休眠にしない）。C18 を実装するときは、切断要求を `currentStart` と独立に記録すること。
* C10 の `lastWarnedErrorText` は `startSession` のラダー消去で戻さず、実 TC は `lastErrorText` を nil に戻さないので、本番では「異なる文言ごとに 1 回」になる（テストの nil を挟む分岐は fake でだけ到達する）。

