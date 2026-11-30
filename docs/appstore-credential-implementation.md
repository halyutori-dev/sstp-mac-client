# App Store資格情報移行 — 実装状況（2026-09-09）

この文書は plan-a-appex-keychain.md の従来型Keychain採用・SKIPPED許容の決定を置き換える。
完成・配布承認ではない。Claudeの作業ツリーで変更し、mainへは未統合。

## 第1段階: 署名検証の土台

- 本番の追加・更新・検索・参照解決・削除にData Protection Keychainを指定。
- 同期は無効。新規項目はAfterFirstUnlockThisDeviceOnly。
- 従来型の一時Keychainは単体テスト限定。本番での暗黙fallbackはない。
- 開発/App Store署名のセルフテストはPASS必須。SKIPPEDは不合格。
- 単体テストは一時Keychainの動作とクエリ構造しか検証しない。

## 次の実機ゲート

### 2026-10-06: 計画 C（振る舞いが変わる修正、群 A・B）の実行（未出荷）

- **範囲**: `docs/plan-c-behavior-fixes-2026-10-05.md` の C1〜C16（C7 は S9 のみ）を Opus / Sonnet のサブエージェントが実行し、lead（Opus）が WP ごとに全件テスト・字面ゴールデン・スナップショット差分で独立に再検証した。C17（S20）は設計前提の誤りで停止、群 C（C18〜C21）と S4 は利用者の判断待ち。
- **資格情報まわりで変わったこと**: 旧形式の接続先の項目を孤児と誤判定しない（S1）／参照されない新世代を落とすとき旧世代を追跡し続け、`retireFailed` を `published` で上書きしない（S7）／ジャーナルが書けないとき作っていない項目を消しに行かない（S8）／`lastError` と画面の理由からパス・coding path を除き case 名だけにする（S14、`ErrorDiagnostics.errorCaseName`）／`CredentialStrategyStore` を `ProfileStorage` に載せ、legacy 値の書き戻しを起動時 1 回に、保存は読み戻しのバイト比較で確認（S13）。
- **テスト**: 932 → 971（skipped 3・failures 0）。テストは App Group コンテナとキーチェーンに触れない。
- **未実施**: 署名ビルド・実機ゲート・CFBundleVersion の更新・コミット。

### 2026-10-04: 計画 B（振る舞い保存リファクタ）の実行（未出荷）

- **範囲**: `docs/plan-b-refactor-2026-10-04.md` の 22 WP のうち 21 を Opus / Sonnet のサブエージェントが実行した。WP22（シェルテストの到達範囲）は WP20 / WP21 が同じ目的のケースを入れたため実施せず。利用者に見える振る舞い・文言・NE 呼び出し・ログ行は変えない方針（変わる修正は計画の §5 に分離）。
- **テスト**: 880 件 → 932 件（失敗 0、既知スキップ 3）。増減は WP ごとに計画の「実装時の記録」に書いてある（pin の引退と挙動テストの追加、シェルテスト 68 → 115 は別枠）。
- **振る舞いのオラクル**: (1) 画面・ラダー・拡張ログの文字列リテラルを多重集合として WP ごとに抽出して diff する（差分は各 WP の「許す差分」だけ）。(2) 文字列 pin の意味を引き受ける挙動テスト 19 本（偽の NE 状態を与えて `store.state` とラダーを assert）。字面のオラクルは順序を見ないので、両方で「変えていない」と言う。
- **SessionCoordinator に足した継ぎ目（4 つ）**: `tunnel`（`TunnelDriving`）、`network`（`NetworkReachability`）、`now`（時計）、`credentialStrategy`（lane の読み口）。既定引数で本番の型が入るのでアプリの配線は同じ。
- **やっていないこと**: 計画の §5（S1〜S24）は利用者の承認待ちで、1 件も実装していない。最優先は **S1（P1）**: 旧形式の接続先（`credentialID == nil`）で、削除に失敗した後の整合性チェックが生きている資格情報を「孤児」と読み、設定画面の削除ボタンで消しうる。承認結果は `docs/known-issues.md` に 1 行ずつ残す。
- **実機ゲートは未実施（利用者の操作）**: 計画の §2.4（build37 と同じ 5 場面）に加え、WP19 で約 10 個のリテラルが `Text(LocalizedStringKey)` から `Text(String)` に変わったため、編集シートのパスワード欄の 3 状態（2026-11-30 から 1 ページ構成）・設定の lane 節・整合性の行・拡張チップ・経路説明 3 種の目視確認が要る。出荷用の版（3 つの Info.plist の `CFBundleVersion` を同時に上げる）も未作成。
- **工程上の発見（1 件）**: テストは利用者の App Group コンテナに触れてはならない。`startSession` は `CredentialStrategyStore.current` 経由で実コンテナのファイルを開き、TCC の許可ダイアログで `xctest` が止まる（しかも本番のファイルに触れる）。そのため `credentialStrategy` を 4 つ目の継ぎ目にして、テストは必ず差し替える。
- **コミットは未実施**: 作業ツリーのままで、WP ごとの zip スナップショットを `build/backups/` に置いた。コミットは利用者が行う。

### 2026-10-01〜04: 接続後のセッション喪失でトンネルを畳む・自動再接続の停止とネットワーク待機を修正（private-v8.7 / build37・未出荷）

- **不具合（実測）**: build30 を `scutil --nc start` で接続中に Wi-Fi のリンクが落ちると、SSTP セッションは `transport_closed`（ECONNABORTED 53）で失敗した。それでも拡張は止まらず、OS 上は Connected のまま残った。10.255/16 宛ての通信は捨てられ続け、アプリの自動再接続も起動しない。
- **原因**: `settleAndCancel` が、`startTunnel` の完了を未配達の世代だけを対象にするゲート（`withSettledCurrent`。計画 B の WP3 で未使用の API として削除済み。現行の後始末は `withTeardownCurrent`）の中でトンネルを止めていた。IPCP で完了を配った後の失敗では、`cancelTunnelWithError` が一度も呼ばれない。サーバー側からの切断（`sessionEnded`）も同じ経路をたどる。
- **修正**: `ProviderLifecycleState.withTeardownCurrent` を追加し、「完了の配達」と「後始末」を別の権利にした。後始末は 1 世代につき 1 回だけ実行し、完了報告は未配達のときだけ送る（二重には配らない）。エラーで完了した世代（utun 設定の適用失敗など）は、その時点で後始末済みとして扱い、切断理由を上書きしない。利用者による停止（`stopTunnel` → `invalidate`）の後に遅れて届く失敗も無視する。
- **アプリ側**: 変更なし。接続済みのセッションが利用者の操作以外で切れた場合は、既存の `considerAutoReconnect()` に入る。
- **テスト**: 新規 6 件（世代ゲート 4 件、ソース固定 1 件、下記の正規化 1 件）。この時点で全件 856 件、失敗 0、既知スキップ 3 件。`SSTPApp` と `SSTPTunnelAppex` の release ビルドは成功。
- **同時に直したこと**: 2026-10-01 に Xcode が 27.0（Swift 6.4）へ更新された。Swift 6.4 は module interface を `Swift::Sendable` のようなモジュールセレクタ表記で出力するため、`SecretHygieneTests` の golden 比較と境界検出が失敗していた。比較の前に従来の `.` 表記へ正規化する。golden は変更していない。
- **追加の不具合（build31 の実機確認で判明）**: Wi-Fi が切れている間に自動再接続が発火すると、NE は開始要求から 2 ms で connecting → disconnected（No network available）にする。アプリは状態を 1 秒ごとに読むため変化を見られず、試行が失敗として数えられないまま、再接続の仕組みが「1/5 試行中」で止まった（Wi-Fi が戻っても再試行しない）。Wi-Fi なしの手動接続でも同じ形になり、画面が「接続中」のまま止まる。
- **修正**: `SessionCoordinator.startVanished` を追加した。開始要求（`tunnel.connect`）が戻ってから 5 秒、進捗（connecting など。`.invalid` は含まない）を見ないまま disconnected なら、エッジがなくても既存の分岐で扱う（自動再接続なら試行の失敗、手動なら失敗表示）。判定は開始ごとに 1 回だけで、利用者が止めた開始は対象外。エッジで先に失敗を出した開始は、その時点で判定を閉じる。テストは 8 件（判定の境界、`.invalid`、配線の固定）。
- **版**: private-v8.3 / build33（開発署名、`build/appstore-private-v8-build33/SSTP Client.app`）。途中の build31（拡張の修正のみ）と build32（初版のアプリ修正）は、build30 とともにゴミ箱へ移した。拡張の実行ファイルは build31〜33 で同一（Mach-O UUID 38A43089-C815-3222-8E74-56D72F962510）。全件 864 件、失敗 0、既知スキップ 3 件。Keychain セルフテストと strict 署名検証は PASS。
- **実機確認（2026-10-02〜03、build32/33 のアプリ）**:
  - 回線断（Wi-Fi OFF → ON）: Disconnected へ遷移したあと、ネットワークがない間の再試行（一瞬で失敗）を数えて待ち時間を延ばし、復帰後に Connected へ戻った（22:23:38 断 → 22:24:24 復帰）。
  - 長い断（約 90 秒以上）: 5 回すべて No network で失敗し、上限で停止した（22:24:52 断 → 22:26:19 に 5 回目）。
  - 利用者の切断: 自動再接続は起きない（stopTunnel reason=1）。
  - Wi-Fi なしの手動接続: 「接続中」で止まらず、「connected に到達せず切断されました。理由は拡張のログにあります」（SSTP-999）を表示した。
- **検証で分かった環境の罠**: `pluginkit -mA` には 1 件しか出なくても、`-D`（重複を表示）を付けると旧ビルドの拡張が残っていることがある。LaunchServices も、ビルドフォルダの旧版を再登録しうる。統合ログの `processImagePath` は UUID からパスを引くため、同じ中身の別ビルドのパスを表示することがある。どのビルドが動いたかは UUID とディスク上の実体で判定する。
- **build33 で残っていた論点を修正（build37）**:
  - ネットワークが無いと分かっている間（`NetworkPathWatcher`、`NWPathMonitor` をメインキューで受ける）は、再試行を出さず、回数も消費しない。復帰したら、同じエピソードの同じ回数目から再開する。分からないときは従来どおり試行する。
  - Wi-Fi なしの手動接続は SSTP-101（インターネットに接続されていません）。起動後最初の接続も含む。
  - 再試行の開始中は表示を「再接続中 n/5」に保つ（「接続中」に上書きして、中止で「切断中」に固まるのを防ぐ）。
  - 開始要求の途中で中止・切断した場合は、`abortStart()` で中止した開始を番号で名指しし、要求が戻った時点でトンネルを止める（新しい開始は止めない）。
  - 利用者が止めた開始は「失敗」と表示しない。
  - テストは 16 件追加。全件 880 件、失敗 0、既知スキップ 3 件。独立レビューは REVISE 1 回のあと、再レビュー 3 回で指摘なし。
- **実機確認（2026-10-04、build37、アプリ UUID 608D9927-4DFE-3D35-B31B-D483A1A321D2）**:
  - 短い断: 断の間の開始要求は 0 回。復帰後に Connected。
  - 約 2 分の断: 諦めずに待機し、復帰後に Connected。
  - 待機中に「中止」: 未接続になり、勝手には再接続しない。
  - Wi-Fi なしの手動接続: SSTP-101 を表示。
- **残る既知の限界**:
  - 中止した開始要求が戻った直後の停止処理の間に、利用者が新しい接続を押した場合の競合（人の操作では実質到達しない）。
  - アプリ起動後、手動接続の前に自動再接続が走る経路では、最初の 1 回だけネットワーク状態が未取得（従来どおり試行し、回数で有界）。
  - サーバー側からの切断（`sessionEnded`）は、このサーバーに管理経路がなく、実機では確認していない（単体テストと拡張の同一経路で担保）。

### 2026-09-13: private-v8（build 30 / 実機テスト用・未出荷）

- Astra が Fable の v8 を独立確認し、AV8-01/02 の 2 件を追加修正した。
- AV8-01: 新パスワード入力の「未保存」フラグを事前検証より前に立てる。空ユーザーIDや一時的な存在確認失敗でも、空欄での再試行を旧パスワード再利用として成功させない。実際の秘密は保持せず、再入力後は同じ画面で保存できる。
- AV8-02: 接続先の削除より先に復旧用ジャーナルを保存・読み戻し検証する。記録を確認できなければ接続先・資格情報を変更せず止める。削除結果が不明、または資格情報の削除が失敗しても、復旧記録を再起動後まで保持する。確認済みの現状で照合し、無用な記録は整理する。
- 自動テストは 850 件、失敗 0、既知スキップ 3 件。新規 6 件で空欄再試行、再入力成功、ジャーナル書込み欠落・読み戻し失敗、復旧後の再試行・再起動、接続先削除失敗、資格情報削除の成功・失敗を確認。媒体・資格情報操作は fake を使用。
- 開発署名ビルド、本体・appex の strict 署名検証、実 Data Protection Keychain を使う合成セルフテスト（IDのみ更新、参照検証、後片付けを含む）が成功。実資格情報は変更していない。
- 本体の識別表示は「SSTP Client — v8・0.15.0（ビルド30）」。本体・拡張の Info.plist は両方 build 30。元ディレクトリの `build/appstore-private-v8-build30/SSTP Client.app` に作成し、v7/build29 のバイナリは保存時のハッシュと一致する。
- 利用者が v7 を終了後、旧 v7 の拡張登録だけを解除し v8 を登録。確認時の登録は v8/build30 の 1 件。アプリは未起動・VPN は切断状態で引き渡す。v8 の実接続・GUI 操作は未確認で、旧版の成功から繰り上げない。
- 最新手順: 元ディレクトリ `tmp/APPSTORE-V8-BUILD30-USER-TESTS.md`。S1〜S4、T6/T7、提出条件や main 統合は今回の完了範囲外。App Store 提出可能とする判定ではない。

### 2026-09-13: private-v8 準備（ソースのみ / ビルド・版番号は未更新）

Fable の v7 再検証（元ディレクトリ `tmp/FABLE-APPSTORE-PRIVATE-V7-RETEST-RESULT.md`）で残った
P3 5 件と V6-04 の残りを、Fable 側（Opus/Sonnet に委任、Fable が赤確認・self-audit）で修正した。
署名ビルド・セルフテスト・版番号の更新は行っていない（利用者承認と GPT の再確認の後）。

- F7-01: `SecureProfileEditorSession.commit` は plan 前に空のユーザーIDを名指しして止める（ロックしない）。
  何も変更・公開していない失敗（新世代の作成/読み戻し失敗で破棄成功、ジャーナル記録不能で着手前停止）
  はロックせず通常エラーに戻し、同じ画面で入力し直せる。破棄を確認できない失敗（`cleanupFailed`）・
  公開不明・旧世代削除失敗は従来どおりロック。非ロック化の代償として「入力したパスワードが保存され
  なかった直後の空欄押し直し」を `enteredPasswordUnsaved` で拒否する（空欄＝再利用と読み替えて旧パスワード
  のまま成功に見せない）。fake の Keychain アクセスは本番同等に空 username/空 secret を拒否する。
- F7-02: `SessionCoordinator.removeSelectedProfile` は `remove` が false のとき保存媒体を strict に読み直し、
  対象がディスクから消えていれば（書き込みは届いたが読み戻しが失敗）その旨を案内し、資格情報を
  `orphanSuspected` としてジャーナルへ記録して整合性画面の削除導線に載せる（Keychain はここでは消さない）。
  読み直せなければ fail-closed、まだ残っていれば従来の失敗文言。`SSTPClientApp` は `CredentialIntegrityModel`
  を先に作って `SessionCoordinator(journal:)` へ渡す。
- F7-03: 読み戻し不一致の保存失敗は「保存を確認できませんでした。保存は反映されている可能性があります。
  編集を開き直して…」と案内し、断定しない。`save` 自体が throw した（何も書いていない）経路は従来どおり
  「保存できませんでした」。
- F7-04: 旧形式（`credentialID` なし）の保存には「空欄なら再利用」を出さず、移行のためパスワード再入力が
  必要と案内する。
- F7-05: シート提示中の対象差し替えでも要求ページ（`initialPage`）を保つ。設定画面「パスワードを再入力」
  は編集シートが出ている間は無効化し理由を表示。
- V6-04 残り: `editingID` 不一致・同一 id 再 `begin` のロック維持・破棄失敗ロックの実行テスト、補間禁止
  pin の語を拡張（`\(originalUsername)` `\(profile.username)` など）、`ProfileStoreObject` の復旧
  （`recoverMemoryAfterFailedWrite` / `hasUnverifiedWrite`）を fake 媒体で直接固定する単体テスト 8 件。
- 自動テスト: 844 件、失敗 0、既知スキップ 3 件（v7 の 821 件から +23）。Fable が新規 scratch で再実行。上記は準備時点の履歴で、最新状態は build 30 の節を参照。
- 未実施: 署名ビルド、`--keychain-selftest`、実 GUI 確認、U0〜U3、S1〜S4、提出条件。出荷ゲートは更新しない。

### 2026-09-13: private-v7（build 29 / タイトル識別表示・未出荷）

- 主画面と設定ウインドウに実際のバージョン・ビルド番号を表示。`AppBuildIdentity`は署名済み本体のInfo.plistを読み、番号をハードコードしない。
- 今回の開発ビルドは`SSTP_TEST_LABEL=v7`により「SSTP Client — v7・0.15.0（ビルド29）」と表示する。テストラベルはdev/adhoc限定で、通常のソースplistには保存せず、配布署名時の指定は拒否する。
- 821件、失敗0、既知スキップ3件。タイトルの6テストとラベルの署名モード／文字種のシェル検査を追加。開発署名・合成Data Protection Keychainセルフテスト成功。
- 資格情報・接続処理はbuild28から変更なし。タイトルが示すのは本体の版であり、macOSが実際に起動した拡張の版を保証しない。旧拡張の選択問題とU0〜U3は別途確認する。
- 出力は元ディレクトリの`build/appstore-private-v7-build29/SSTP Client.app`。旧アプリは上書き・削除しない。画面操作基盤が利用不能のため、署名済み実GUIでのタイトル実表示は利用者確認待ち。

### 2026-09-13: private-v7（build 28 / v6監査対応・未出荷）

- V6-01〜04を修正。`SecureProfileEditorSession`へGUIの保存・初期化・削除・失敗状態を分離し、本番の処理を使った連続シナリオをテスト。保存失敗後は同じシートの再保存・削除を拒否し、開き直しを案内する。変更なし保存も参照先を再確認する。
- 保存確認失敗時は`ProfileStoreObject`が媒体をstrictに再読込し、実状態をメモリへ反映。無条件の旧値への巻戻しはしない。確認不能なら読取専用とし、未確定の選択を公開せず、新規編集・接続開始も止める。
- Keychainの確認不能と不在を3状態で区別。V6-05の別プロファイル初期化、V6-06のセルフテスト分類、V6-09の事実を断定しすぎる失敗文言も対応。V6-07（接続先変更時の説明）・08（多重起動ガード）は未対応。
- 最終815件、0失敗、既知スキップ3件、シェルテスト成功。署名済み実Data Protection KeychainでGUI共通アダプターの入力保存・IDのみ再利用と合成項目削除がPASS。本体・appexのstrict署名検証成功。
- 実GUIで保存済みIDの復元と資格情報ページの表示を確認し、保存せずキャンセル。本体v7が1プロセス、登録されたappexもv7のみ、未接続。新世代の実GUI保存・実VPN接続は利用者のU1〜U3待ち。
- 読み取り専用確認：保存5件は全て新形式、未移行0件、ジャーナル0件。旧login Keychain項目1件は残存し未削除。旧ファイル・ログ等の全残存検証を完了した意味ではない。
- 詳細は元ディレクトリの`tmp/GPT-APPSTORE-PRIVATE-V7-AUDIT-RESPONSE.md`、利用者手順は`tmp/APPSTORE-V7-USER-TESTS.md`。S1〜S4や提出条件は別に残り、出荷ゲートは更新しない。

### 2026-09-13: private-v6（build 27 / ユーザーIDだけの変更）

- 利用者からprivate-v5のT1〜T5合格の報告あり。v6の追加操作テストとは区別する。
- 「変更するときだけ入力」と表示するパスワード欄は、空欄なら保存済みパスワードを再利用する。既存の暗号化資格情報がある場合、ユーザーIDだけ変更しても新しい組み合わせを保存できるように変更。新規・未移行・項目なしの場合は従来どおり再入力が必要。
- `SecureCommitPlan` が再利用を明示し、`SecureProfileCommit` → `JournaledSecureCommit` → GUIのstoreクロージャへ旧世代UUIDを渡す。`storeReusingPassword` は旧UUIDの永続参照と編集開始時のユーザーIDを照合し、保存済みパスワードを新IDとともに新世代の暗号化ペイロードへ保存する。ユーザー名による検索、他項目からのfallback、平文設定へのID保存は行わない。
- 新世代の保存・検証 → プロファイルの参照切替 → 旧世代削除という順序は維持。旧項目を読めない場合は設定を公開しない。公開結果不明なら両世代を保持し、ジャーナル照合へ引き継ぐ。再利用した秘密をパスワード欄やログへ戻さない。
- 旧実装でIDだけの更新が拒否される回帰テストを確認後、関連95件と全799件（失敗0・既知スキップ3件）、シェルテストに成功。追加8件はIDのみ更新、明示パスワード優先、失敗時保護、ジャーナル順序、一時Keychainでの同一秘密の再利用・不正な元項目/宛先拒否を検証。
- 開発署名済み本体で、同じusername・異なるpasswordの合成decoyが並存するData Protection Keychainから正しい元項目だけを再利用し、編集後ID・同一password・旧項目保持を確認（`username-only-update: status=0`）。新旧合成項目の後片付けもPASS。本体・appexのstrict署名検証成功。
- 利用者の実資格情報は変更していない。旧版v5の編集シートが開いていたため、入力を捨てるアプリの自動終了・再起動は実施しない。v6は独立したbuild/appstore-private-v6配下に作成済み。GUI保存後の再表示と実接続は利用者の追加確認待ち。
- 受け入れ手順：元ディレクトリの `tmp/APPSTORE-USERNAME-ONLY-20260913.md`。Store提出条件・未解消の実機ゲートは前回から変更せず、出荷承認マーカーは追加しない。

### 2026-09-12: private-v5（build 26 / 開発署名・未出荷）

- 最新ソースの自動テスト791件、失敗0、スキップ3。スキップはApp Group実設定保護2件と、SoftEther参照ツリー不在1件。
- 保存先の `fileExists` が親ディレクトリの権限不足を不在と扱う問題を、実一時ファイルで再現して修正。実際の不存在エラーだけをnilへ変換する。ディスク上のジャーナル全状態再読込・参照切替前後の復旧判断も追加テスト。
- 保存済み画面の一律「登録が必要」という見出しを「資格情報の確認・登録」へ修正。
- 最終署名済み本体の3合成項目・不正参照・削除済み参照・後片付けはPASS。
- 開発専用 `scripts/test-keychain-isolation.sh` で、同一OSユーザーの共有グループを持たない署名済み読み手が属性・データとも-25300。読み手自身のData Protection Keychainと、所有者側の前後の取得・合成項目削除も成功。別OSユーザー・root侵害耐性の証明ではない。
- 23:10 JST、本体とappexの実行パスがともにprivate-v5配下と確認。資格情報取得・MS-CHAPv2認証・トンネル開始・切断成功。VPN内部宛utun、外部宛en0の経路選択を確認（内部サービスへの実通信は未検証）。
- 旧版登録との混在を検出した試行は新版の成功に数えない。v2/v3/v4の登録を解除し、ファイル・利用者資格情報は保持。

未完了：旧4プロファイルの移行と全残存検査、別OSユーザー拒否、署名済み実プロセス＋実Keychainでの保存各段の異常終了、OS再起動や最低対応OSの実測。個人Developer登録（利用者確認済み）の扱い、公開ポリシー・利用前説明、提出用アイコン・カテゴリ、配布用プロファイル・Installer署名なども別途必要。main未統合。出荷ゲートは更新しない。

このMac用の詳細な利用者手順と結果記入欄は、元ディレクトリの `tmp/APPSTORE-ACCEPTANCE-20260912.md` に保存。

### 2026-09-12: private-v3（未出荷）

private-v2（版付き `kSecValueData` ペイロード、`credentialID` 参照）の上に、
世代交代の障害後復旧と孤児回収を追加した。App Store 提出はまだ実施しない。

実装済み:
- 資格情報ジャーナル `credential-journal.v1.json`（App Group コンテナの平文 JSON。
  パスワード・username は持たない。エントリは profileID / generation
  （新世代の `credentialID`）/ previousGeneration / state / updatedAt）。
- state は `preparing` / `prepared` / `published` / `retireFailed` /
  `publicationUncertain` / `orphanSuspected` の 6 値（`CredentialJournalState`）。
- `CredentialReconciler`（純粋関数）が、**永続化済みプロファイルを strict に
  読み直した結果**を基準に照合する。参照されていない旧世代だけを retire する。
  `orphanSuspected`（どの永続化済みプロファイルからも参照されていない疑い）は
  自動削除しない。`credentialExists` の throw は「確認不能」として扱い（fail-closed）、
  削除しない。
- `CredentialIntegrityModel` が起動時（`SSTPClientApp`）と各コミット後
  （`reconcileAfterCommit`）に照合を駆動する。
- 利用者操作による削除: 設定画面の「資格情報の整合性」節。削除ボタンは
  `orphanSuspected` の行にだけ出る。押すと確認ダイアログ（`confirmationDialog`）を
  出し、削除直前に永続化済み参照をもう一度読み直して不一致を再確認してから消す
  （`deleteOrphan`）。
- （並行して実装中の V3 WP-C2 由来）認証拒否（コード 691）を受けた自動再接続は、
  試行回数を残していても即時停止する。
- （V3 WP-C2）主画面（`MainWindowView`）に整合性の未処理件数を 1 行で表示し、
  「設定を開く」導線を出す（0 件のときは描かない）。
- （V3 WP-C2）設定画面「資格情報の整合性」節が表示されるたびに 1 回、自動で
  照合を走らせる（二重実行防止ガード付き）。「再処理」ボタンも別に残る。
- （V3 WP-C2）`--profile-store-inspect` にジャーナル要約を追加した:
  `credential-journal: absent` または
  `credential-journal: ok entries=N preparing=.. prepared=.. published=..
  retireFailed=.. publicationUncertain=.. orphanSuspected=..`、
  壊れていれば `credential-journal: error <case>`。値は一切出さない。

検証済み（swift test・ビルドのみ）:
- ジャーナルの状態遷移・照合規則・削除規律は `CredentialJournalTests` /
  `CredentialIntegrityModelTests` が合成値で固定している（本物のキーチェーン・
  本物のジャーナルには触れない）。
- `--profile-store-inspect` のジャーナル要約の行形式は `ProfileStoreInspectJournalTests`
  が固定している。

未検証（実機）:
- 障害注入（世代交代の途中でプロセスを落とす等）後、実機の再起動をまたいで
  ジャーナルが実際に収束するか。
- `orphanSuspected` の削除ボタンを署名済みアプリ/appex で実際に押した動作。
- 主画面・設定画面の整合性表示を複数プロファイルの実機環境で確認すること。
- 認証拒否（691）での自動再接続即時停止が、appex 経由の `fetchLastDisconnectError`
  到達を含めて実機で再現するか（appex での到達自体が未検証。上の「未完了」参照）。

### 2026-09-12 14:01: private-v2のGUI保存後に接続成功

利用者が新版への切り替え後、接続成功を報告。稼働中のアプリとappexのパスが
どちらも `build/appstore-private-v2/SSTP Client.app` 配下であることを確認した。
同一のSSTPTunnelAppex[22702]で次のログを確認（ローカル時刻）。

- 14:01:04.688: credential lane=keychain-reference status=ok
- 14:01:04.974: AUTH ok method=mschapv2
- 14:01:05.629: startTunnel completed

scutilでもConnectedを確認。接続は変更していない。
保存JSONのフィールド有無だけを検査する読み取りは応答が戻らず中断した。
そのため、今回の接続が新形式へ移行済みの資格情報を使ったか、既存平文usernameが
保存ファイルから消えたかは、この実測だけでは確定していない。資格情報の値は記録していない。
再起動後の動作、移行残存、別ユーザー・未許可アプリの拒否、障害回復は引き続き未完了。

### 2026-09-12: private-v2 開発版（未出荷）

出力: `build/appstore-private-v2/SSTP Client.app`（元プロジェクトのbuild配下）。
旧 `build/appstore-dev-test` は変更していない。旧版でVPN接続中のため切替未実施。

実装済み:
- 新規保存時、username/passwordをバージョン付きのkSecValueDataにまとめる。
  genericは固定マーカー、labelは固定文字列、accountはランダムUUID。
- credentialID付きプロファイルのJSONにはusernameを出さない。旧形式は互換読み取り。
- keychain-reference laneではVPNのprotocol.usernameをnilにし、拡張内で解決。
- 新世代の作成・読み戻し→設定の参照切替→旧世代の削除。参照切替の成否が
  不明な場合は両方の資格情報を保持し、失敗を表示する。

重要な訂正: 9月10日のkSecMatchItemList方式は複数項目の対象特定を証明できて
いなかった。署名済み検証中、対象とは異なる属性が返りusernameMismatchで停止した。
本番参照クエリはkSecValuePersistentRef + Data Protection指定に戻し、クラス・
アクセスグループ・同期フィルターを併用しない。戻り値の永続参照、service/account、
access groupを照合してから秘密を取得する。旧ビルドの成功を新方式の証明として
流用しない。

検証済み:
- 署名済みアプリ内で、同じusername・異なるpasswordの合成項目2件を同時に保持し、
  指定した参照から正しいusernameとpasswordが戻ること、access group、削除を確認。
- アプリ・appexの最終署名検証成功。
- Swiftテスト651件、3スキップ、失敗0。シェルテスト成功（旧記録だけでは出荷拒否）。

未完了（完成とは判断しない）:
- private-v2のGUI保存→再起動→VPN接続の実機確認。
- 旧プロファイル・旧VPN構成・旧Keychainメタデータの移行と残存確認。
- 保存成否不明/旧項目削除失敗後の永続的な回復・不要項目再削除の仕組み。
- 別OSユーザーと、同一ユーザーの未許可署名アプリによる対象項目の拒否実測。
- 「保存しない」選択の完成版UX、旧保存コード・古い設計コメントの整理。

新方式の出荷ゲートは未認定のまま。App Store提出は実施しない。

### 2026-09-11: appexでの取得・実サーバー認証成功

利用者がGUIで資格情報を再保存し、接続成功を報告。同日の拡張ログで、同一プロセス
SSTPTunnelAppex[54881]の次の順序を確認した（ローカル時刻）。

- 10:53:23.293: credential lane=keychain-reference status=ok
- 10:53:23.748: AUTH ok method=mschapv2
- 10:53:24.164: startTunnel completed

保存した値そのものは取得・記録していない。直前の試行では691認証拒否だったが、
再保存後は認証・トンネル開始まで成功。通信の到達性、再接続、別ユーザー・未許可
アプリの拒否はこの測定では未検証。ユーザーIDの平文保存除去などの残作業も継続。
これはApp Store出荷承認や全セキュリティ要件の達成を意味しない。

### 2026-09-10: 開発署名のアプリ内検証完了

利用者が用意した本体・拡張のMac開発プロファイルと共通のApple Development証明書で
ビルド成功。出力は `/private/tmp/sstp-appstore-dev-20260910/SSTP Client.app`。
Data Protectionの合成資格情報で保存・参照再取得・解決・アクセスグループ・削除を確認し
セルフテストPASS。アプリ/appexの最終署名検証も成功。既存インストールは未変更。
ログは `/private/tmp/sstp-appstore-dev-20260910.log`。

参照検索は本番でkSecMatchItemListを使用。従来型のkSecValuePersistentRef検索は
このMacのData ProtectionストアでerrSecParamだった。一時Keychainテストだけでは
検出できず、署名済み検証で発見・修正。未許可アプリ/別ユーザー/appexからの測定は未完了。
Swiftテスト642件（3スキップ、失敗0）、シェルテスト成功。
GUIの試験は合成資格情報限定。実VPN接続や本番用の資格情報はまだ使用しない。

Apple Development証明書と、アプリ・appexそれぞれの開発プロファイルが必要。
既存Developer IDプロファイルは代用不可。現在の実機にはApple Development証明書が
複数あるため、開発プロファイルに含まれる証明書とTeam IDの照合も実装すること。

1. 合成資格情報だけを使う署名済みアプリでData Protection往復とaccess groupを検証。
2. 同じグループの署名済みappexで取得する。アプリ内セルフテストでは代用しない。
3. 同一ユーザーのグループ未許可プロセスと別OSユーザーから、実際の対象参照で拒否を確認。
4. まず許可された読み手で対象の存在を確認。拒否は特定のOSStatusで分類し、一般的な
   コマンド失敗や「別ユーザーの既定Keychainに項目がない」を合格としない。

## 未実装: 実機ゲート後に進める作業

- ユーザーIDとパスワードを版付きの単一秘密ペイロードへ移す。
- profile JSON、VPN protocol.username、Keychainのgeneric/labelからユーザーIDを除く。
  **第1段階ではこれらにユーザーIDが残るため、利用者の最終要件はまだ未達。**
- UUIDによる新版資格情報の追加→参照切替→旧版削除。失敗時の回復・残存掃除をテスト。
  → private-v3 で実装（実機未検証）。上の「2026-09-12: private-v3（未出荷）」節の
  資格情報ジャーナル・`CredentialReconciler` を参照。
- 従来形式からの移行と平文の残存検査。旧項目の無断削除・実パスワード読み取りはしない。
- 上記の実機結果を新方式専用の出荷ゲートに接続。古いMEASURED-DENIED記録を流用しない。

App Store提出・既存アプリの置換は実施していない。この段階の成果物は配布しない。
