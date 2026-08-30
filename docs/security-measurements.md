# セキュリティ測定記録

このファイルの機械判定行は、Developer ID / distribution の出荷ゲートが読む。
`VERDICT` と `RESOLUTION` はそれぞれ 1 行だけ残し、測定をやり直したときは古い行を
追記せず置き換えること。

## M1 — System キーチェーン秘密の非 root 可読性

合成おとりを本番と同じ service/account 形式で System キーチェーンに置き、秘密値を
標準出力へ出さず、非 root の `security find-generic-password -w` の終了コードだけを
記録する。root 読み出し成功と不在項目の失敗を対照にして、測定器の故障と区別する。

現在は秘密そのものの読み出しが許可されておらず、結果は未確定である。未確定のまま
Developer ID / distribution を作ることも許可しない。

VERDICT: INCONCLUSIVE
RESOLUTION: UNRESOLVED

### 判定値

* `READABLE` — 非 root に秘密が供される。OS ユーザー間の境界を満たさないため、ACL
  を再設計し、実測で解決を確認するまで Developer ID / distribution の出荷を止める。
* `DENIED` — この測定条件では非 root に秘密が供されなかった。
* `INCONCLUSIVE` — 測定器または許可が不足し、結論を出せなかった。
  未確定のため出荷ゲートは停止する。
* `RESOLUTION: RESOLVED` — `READABLE` の原因を解消した証拠をこの記録の近くに残した
  場合だけ設定する。説明文を書き換えただけでは出荷ゲートを通してはならない。

install 時の `sstpcred --install` は、READABLE でも警告して続行する。これは復旧経路を
塞がないためであり、配布物の出荷ゲートとは別である。
