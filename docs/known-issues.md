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
