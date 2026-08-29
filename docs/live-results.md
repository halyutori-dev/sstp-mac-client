# 実エンドポイントに対する到達点（2026-08-29）

対象: `vpn624027891.vpnazure.net` / ユーザー `test`

## 到達したマイルストーン（PLAN §11.4 の定義に沿って正確に）

| | 内容 | 状態 |
|---|---|---|
| **M1** | 自前の Swift 実装が実サーバから `CALL_CONNECT_ACK` を受け取る | **達成**（独立 2 証人: sstpctl の nonce 表示 + probe exit 0） |
| **M2 (プロトコル)** | PPP/IPCP が完了しアドレスが払い出される | **達成**（`addr=10.255.0.16 dns=[10.255.170.254]`、3/3 再現、120 秒保持） |
| **M2 (utun)** | utun にアドレスと経路が入る | **未達** — root + NetworkExtension が必要 |
| **M3** | HUB 背後のホストへパケットが往復する | **未達** — 同上 |

## 証拠の水準（正直に）

- **クライアント側のみの証明**である。ユーザーのサーバのログはこの機体から見えない。
  このリポジトリ自身の証拠基準（`local-e2e.sh` が強制している「クライアント側の出力だけでは
  証拠にならない。両端を示すこと」）は、**ローカルオラクルに対しては満たしているが、
  ライブに対しては片側**しか満たしていない。
- ただしクライアント側の証拠は弱くない: OS の厳格な信頼評価を通した実リレー証明書
  （leaf 1286B）、SNI 明示、対話的な認証、**実 HUB からのアドレス払い出し**、echo 往復。
  自作の偽物ではこのホスト名に対してこれらを作れない。
- **閉じ方**: ユーザーが SoftEther のサーバログでセッションを確認すれば両端が揃う。

## 実測で確定したサーバ側の性質

1. ~~このサーバは PAP しか提供しない~~ — **この記述は誤りだった（2026-08-29 訂正）。**
**訂正（実測で確定）: このサーバは MS-CHAPv2 に対応している。**
以前「PAP しか提供しない」と記録していたが誤りだった。PPP では認証方式は
**サーバが提案**し、クライアントは Configure-Nak で**対案を出せる**（RFC 1661 §5.3）。
こちらが提案された PAP を無条件に Ack していたので PAP になっていただけ。

実測の LCP 交換:

    lcp rx configureRequest id=0 [auth=PAP]              サーバが PAP を提案
    lcp tx configureNak  id=0 [auth=CHAP/MS-CHAPv2]      Nak して対案
    lcp rx configureRequest id=1 [auth=CHAP/MS-CHAPv2]   サーバが MS-CHAPv2 を提案
    lcp tx configureAck  id=1 [auth=CHAP/MS-CHAPv2]
    LCP opened mru=1400 auth=mschapv2
    AUTH ok method=mschapv2
    IPCP opened addr=10.255.0.16 dns=[10.255.170.254]

⇒ **既定は MS-CHAPv2。** PAP は明示的に選び、かつ同意した場合だけ使う。

   PLAN §5 が古い現場報告を根拠に PAP フォールバックを残させた判断が実測で正当化された。
2. **リレーは TLS を終端する**（証明書は `*.vpnazure.net` の Let's Encrypt）。
   したがって PAP の平文パスワードは**リレー運営者に渡る**。
3. 死活監視は実サーバで成立する: 120 秒アイドル保持で LCP Echo 24 往復、
   SSTP echo 34 応答、`liveness=alive`。A6（SoftEther の PPP が LCP Echo に応答する）は
   ソース読解に加えて**実測でも確認**された。
4. `inboundLCPEchoAnswered=0` — 実サーバは 120 秒の間、自分から LCP Echo-Request を
   送ってこなかった。C10 の「SSTP 層のサーバ echo は solicited」に加えて、
   **LCP 層でも自発 echo は当てにできない**ことを示す。死活の主オラクルは
   「こちらが送った Echo に応答が返ること」であって、ピアの自発性ではない。

## 再現手順

```bash
./scripts/live-session.sh          # 7/7 PASS。資格情報は Keychain(sstp-live) から stdin 経由
```
