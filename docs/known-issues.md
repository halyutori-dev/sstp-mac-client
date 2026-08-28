
## `emptyCertificateChain` — 間欠、W2-1/live で観測（2026-08-29）

`PeerCertificateSource` が TLS のピア証明書チェーンを取得できず、`FAILED at=tls
reason=emptyCertificateChain` でセッションが張れないことが**間欠的に**起きる。
ローカルオラクル相手の `local-e2e.sh` で 1 回発生し、同条件の再実行では 23/23 met。

なぜ効くか: leaf の DER は Crypto Binding の cert hash に入る。SoftEther は
Crypto Binding を検証しない（C4）ので当面は実害が出ないが、RRAS 相互運用では致命的。

必要な対応（未実施）:
1. 発生条件の切り分け。TLS セッション再開でサーバがチェーンを再送しないケースが
   疑われるので、`sec_protocol_options_set_tls_resumption_enabled(false)` で
   再現するかを確認する。
2. チェーンが空だったときに**黙ってゼロ埋めしない**こと（負のテストが必要）。
   現在は正しく失敗しているので、フェイルクローズは保てている。
