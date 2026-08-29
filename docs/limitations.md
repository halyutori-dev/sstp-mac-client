# 既知の制限（仕様として残しているもの）

「まだ直していないバグ」は `known-issues.md`。こちらは**当面直さないと決めたもの**。

## IPv6 はトンネルを通らない（この実装は IPv4 のみ）

2026-08-30、利用者の判断で「いったん不要。制限として残す」と決定。

### 何が起きるか

* PPP の **IPV6CP を拒否**している（`LCP.refusedProtocols` に `.ipv6cp` / `.ipv6`）。
  サーバが IPV6CP を提案しても Protocol-Reject を返すので、トンネル内に IPv6 の
  アドレスは払い出されない。
* `NEPacketTunnelNetworkSettings` に **`ipv6Settings` を設定していない**ので、
  IPv6 の経路は utun に入らない。
* 結果: **経路を「すべて」にしても、IPv6 の宛先への通信は物理インターフェースから
  出ていく。** トンネルを通らない。

### なぜ画面に書いてあるか

「すべて」は経路の設定としては正しい語（IPv4 の既定経路をトンネルへ差している）。
しかし利用者が読んで期待するのは「この Mac の通信が全部守られる」なので、
**IPv6 が対象外である事実を書かないと過大主張になる**。

だから `TunnelCopy.ipv6Caveat` を `all` の説明に必ず付ける:

```
この Mac の IPv4 通信はすべてトンネルを通ります（DNS も含む）。
IPv6 はトンネルを通りません（この実装は IPv4 のみ）。
```

この文言と実装が食い違わないよう、**両方を同じテストで縛っている**
（`RouteScopePresentationTests`）:

* 説明文に `IPv6` と `IPv4` が出ていること
* 実装が本当に `.ipv6cp` / `.ipv6` を拒否していること

片方だけ変えると落ちる。文言だけ直して実装が変わる／実装だけ変わって文言が残る、の
両方を止めるのが目的。

### この環境での実測（2026-08-30）

この Mac には IPv6 の到達性が無い（`en0` に fe80 以外の inet6 が無く、
`curl -6 https://api64.ipify.org` は空）。**だから今この場では漏れない。**
ただしそれはネットワーク側の事情であって、実装が守っているわけではない。
IPv6 のある環境では上記のとおり漏れる。

### 解除するとき何が必要か

1. `LCP.refusedProtocols` から `.ipv6cp` / `.ipv6` を外し、`deliverableProtocols` へ移す
   （分割が全プロトコルを覆うことを pin しているテストが両方の更新を強制する）
2. IPV6CP（RFC 5072）の実装 — Interface-Identifier のネゴシエーション
3. `NEPacketTunnelNetworkSettings.ipv6Settings` の設定と、`includedRoutes` の IPv6 版
4. 上記の文言と pin の更新
