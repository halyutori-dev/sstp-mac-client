# 未解決の問題

仕様として残している制限は `limitations.md`（IPv6 など）。こちらは**直すべきもの**。


## `emptyCertificateChain` — 間欠、W2-1/live で観測（2026-08-29）

`PeerCertificateSource` が TLS のピア証明書チェーンを取得できず、`FAILED at=tls
reason=emptyCertificateChain` でセッションが張れないことが**間欠的に**起きる。
ローカルオラクル相手の `local-e2e.sh` で 1 回発生し、同条件の再実行では 23/23 met。

重大度（Fable の指摘で上方修正）: 「当面実害なし」は cert hash の**中身**についての話で、
**現在の実害は接続そのものが間欠的に失敗すること**である。しかもこれは主要経路。
フェイルクローズは保てている（黙ってゼロ埋めしていない）のでセキュリティ問題ではないが、
**W2-3 の再接続層を作る前に潰すこと** — 作った後では再試行統計の中に隠れて見えなくなる。

必要な対応（未実施）:
1. 発生条件の切り分け。TLS セッション再開でサーバがチェーンを再送しないケースが
   疑われるので、`sec_protocol_options_set_tls_resumption_enabled(false)` で
   再現するかを確認する。
2. チェーンが空だったときに**黙ってゼロ埋めしない**こと（負のテストが必要）。
   現在は正しく失敗しているので、フェイルクローズは保てている。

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
