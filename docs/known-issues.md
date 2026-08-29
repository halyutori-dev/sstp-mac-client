# 未解決の問題

仕様として残している制限は `limitations.md`（IPv6 など）。こちらは**直すべきもの**。


## ~~`emptyCertificateChain`~~ → 原因確定・対処済み（2026-08-30）

`FAILED at=tls reason=emptyCertificateChain` が間欠的に起きていた問題。

### ★ 当初の仮説は誤りだった

このセクションには以前「TLS セッション再開でサーバがチェーンを再送しないケースが
疑われる」と書き、`sec_protocol_options_set_tls_resumption_enabled(false)` で
再現を確認せよと書いていた。**両方とも誤りだった。**

実測（fresh process で 370 回の握手、Apple の SPI
`sec_protocol_metadata_get_session_resumed` / `_get_ticket_offered` で読み出し）:

* **このクライアントはこの OS で一度も TLS セッションを再開しない。**
  `NWParameters` を作り直しても、明示的に resumption を有効にしても、
  SPI でセッション状態を注入しても、`ticketOffered` は常に false だった。
* 失敗した握手は**すべて完全な握手**（`resumed=false`）だった。
* そもそも `sstpctl` は 1 接続 1 プロセスなので、セッションキャッシュは空。
  再開は構造的に起こり得なかった。

つまり「再開が原因」は**測る前に書いた推測**であり、実測で否定された。

### 本当の機構（再現済み）

boringssl shim が `peer_certificate_chain` を接続の metadata へ
**`.ready` より後に非同期で置くことがある。**

* fresh process の握手の **2〜3%** で発生（370 回中 9 件）。
* 発生時、**検証経路は同じ接続で証明書を既に見ている**（`verifyBlockChainCount=1`）。
  つまりサーバは証明書を送っており、OS の信頼評価も通っている。
* **50ms 後に metadata を読み直すと 11/11 で取得できた。**
* 2 つの形が出る: スロットが NULL（→ `certificateChainUnavailable`）と
  空配列（→ `emptyCertificateChain`、現場で見た形）。
* プロセス内で連続 120 回握手した場合は 0 件 — 窓は**プロセス最初の TLS**に偏る。
  だから 1 接続 1 プロセスの `sstpctl` で踏み、長命な拡張では踏みにくかった
  （拡張経由で 15 回以上接続しても再現しなかったのはこれが理由）。

Apple のヘッダは handler を "invoke one or more times" と書いているので、
**0 回はドキュメント上の契約違反** = OS 側の異常であり、アプリの誤用ではない
（`SecProtocolMetadata.h`。実装は apple-oss-distributions/Security の
`protocol/SecProtocol.c`: チェーンのスロットが NULL なら false、
非 NULL で空配列なら true + 0 回呼び出し）。

### 対処

`NWTLSTransport.handshakeSucceeded` で**有界の読み直し**を行う:
最大 4 回 × 50ms（= 最悪 +200ms、握手予算 10 秒の内側）。

**fail-closed は保っている**: 読み直しても取れなければ**元のエラーでそのまま失敗する**。
空やゼロ埋めを成功に化けさせない（D2 の不変条件）。
チェーン以外のエラー（metadata そのものが無い等）は読み直さず即失敗する。

TLS 無しで分岐を測るため leaf DER の取り方を注入可能にした
（`CertificateChainRereadTests`）。「1 回失敗して 2 回目に出る」「上限ぎりぎり」
「何度読んでも出ない → 元のエラー」「チェーン以外は再試行しない」を固定し、
decoy で検出力を実測している。

> ★ テストには**締切**を入れてある。上限を外した decoy を最初に走らせたとき、
> テストは赤にならず**ハングした**（`withThrowingTaskGroup` はスコープを抜けるとき
> 全 child を待つので、決着しない child が 1 つあると待ち続ける。`cancelAll()` は
> `withCheckedThrowingContinuation` を解決しない）。無応答は失敗として読めないので、
> 構造化しない `Task` + polling に変えた。いまは 5.4 秒で赤くなる。

### 同時に直した 2 件（同じファイル）

1. **ゾンビ接続**: 握手タイムアウトや `.waiting` が失敗で決着したあとに `.ready` が
   届くと、受信ループが始まり、誰も読まないバッファへ積み続けていた。
   CLI は直後に終わるので無害だったが、長命なプロセス（GUI・拡張）では漏れる。
2. **`connect()` の 2 回目が永久に待つ**: `connectSettled` は戻らないので、
   2 回目は continuation を保存したあと解決されない。明示的に throw するようにした。

### 対処後の実測（2026-08-30）— 何が言えて、何が言えないか

| 測ったもの | 結果 |
|---|---|
| `sstpctl --ack-only` をオラクル相手に fresh process で **450 回** | 失敗 0 件、**読み直しも 0 件** |
| 診断ハーネス（Fable 作、`.ready` 直後に metadata を読む形）で **100 回** | **異常 3 件（3%）、うち回復 3/3** |

読み直しの回数を数える計器を入れてある（`chainRereadCount`、`sstpctl` が出力する）。
**「失敗が 0 件」だけでは対処が効いたのか、そもそも起きなかったのか区別できない**ので、
発生そのものを観測できるようにした。

⇒ 正直な結論:

* 機構は**このマシンで今も生きている**（診断ハーネスで 3%、読み直しで 3/3 回復）。
  つまり「対処の内容」は現実に起きる事象に対する正しい回復手順である。
* しかし**本番の形（`sstpctl`）では 450 回で 1 度も起きなかった**。
  したがって「自分のコード経路で対処が実際に働いて回復した」ところは**観測していない**。
  対処のロジック自体は単体テストと decoy で固定してある（fail-closed と有界性を含む）が、
  現場での発火は未観測である。
* 現場で最初に踏んだのは `local-e2e.sh`（= `sstpctl`）で 1 回。この形の発生率は
  ハーネスの 3% よりかなり低いと見られ、0/450 と矛盾しない。

### 残っている不確かさ

* macOS 14 / 15 では測っていない（この Mac は 26.5）。それらの OS で
  セッション再開が起きるかは**未確認**。起きる場合、再開時にチェーンが無いのは
  他のスタックでも知られた挙動なので、同じ読み直しで救えるとは限らない。
* **対処が現場の経路で発火するところは未観測**（上の表のとおり）。
  発火を観測するには、`.ready` 直後に metadata を読む形（診断ハーネスの形）へ
  `sstpctl` を近づける必要があるが、それは本番の形を変えることになるので行わない。

## 一度だけ観測された 2 件のテスト失敗（未特定・未解決）

2026-08-29、`scripts/test.sh` が `TESTS_EXECUTED=377 TESTS_FAILED=2` を一度報告した。
直後の `swift test` 単独実行と、その後の `test.sh` 5 回連続はすべて 377/0 で緑。
**どのテストが落ちたかは特定できていない**（当時の出力から失敗テスト名を保存しなかった）。

疑わしい候補は同時に追加した並行テスト
（`IPv4PacketQueueTests.testConcurrentEnqueueKeepsCountsConsistent` /
`testConcurrentDrainNeitherLosesNorDuplicates`）だが、根拠は「同時に入った」ことだけで、
実際に落ちたという証拠は無い。

**赤をノイズとして流さないため記録する。** 再発したら
`grep -E "' failed \("` で失敗テスト名を必ず残すこと（`test.sh` は全出力を印字するので、
ログをファイルに落としておけば特定できる）。

## `scripts/test.sh` のクラッシュ検出が誤爆した（修正済み）

素朴に `Crash` を grep していたため、**テスト名**にその語が含まれるだけで発火した
（`testDrainOfEmptyQueueReturnsEmptyAndDoesNotCrash`）。`Test Case '...'` 行を除いてから
`Fatal error:` / `Crashed:` / `received signal` / `signal SIG` / `Index out of range` /
`Thread N: EXC_` を探す形に変更。併せて **検出力（合成入力に一致すること）と
誤爆しないこと（テスト名だけでは発火しないこと）の両方を毎回自己確認**するようにした。

## 切断のシミュレーション方法（自動再接続の検証に必要）— 2026-08-30 実測

自動再接続を検証するには「予期しない切断」を起こす必要がある。**実測でわかったこと:**

### `NEVPNStatus` は切断の検出器として使えない

拡張プロセスを殺そうとしても、`NEVPNStatus` は 40 秒以上 `connected` (raw=3) の
ままだった。ただしこの観測は**無効だった** — 下の理由で、そもそも殺せていなかった。
「観測器が変わらない」ことを「対象が生きている」と読むのも、その逆も危険なので、
必ず独立の witness（`ping` がトンネル内アドレスへ通るか）で対象の生死を確かめる。

### 非 root からは拡張を殺せない

拡張は **root** で動く。非 root のシェルからの `kill -9` は EPERM で失敗する
（しかもシェルは rc=0 を返しうるので、失敗に気づかない）:

```
$ ps -o user= -p <pid>
root
$ kill -9 <pid>
kill <pid> failed: operation not permitted
```

このとき `ping 10.255.170.254` は 0% loss だった = **トンネルは生きていた**。
つまり「殺した」つもりの検証は、何もしていなかった。

### 使える手段

| 手段 | root 必要 | 何を模せるか |
|---|---|---|
| `--ui-disconnect` | 不要 | **利用者による切断**。自動再接続は発火してはならない（負のテスト） |
| `sudo pkill -f com.ratrun.sstpclient.tunnel` | **必要** | 拡張のクラッシュ |
| `sudo ifconfig <utun> down` | **必要** | 経路の消失 |
| サーバ側のセッション切断 | 到達不能 | 実際の切断（このサーバには管理経路が無い） |

⇒ **予期しない切断の検証には利用者の 1 回の管理者操作が必要。** 検証不能な面を
偽装せず、そこは明示的に hand-off する。root 不要で確かめられる範囲
（利用者切断で発火しない・フラグ OFF で発火しない・状態機械そのもの・アプリ再起動）
は自動で確かめる。
