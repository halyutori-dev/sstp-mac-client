# 既知の制限（仕様として残しているもの）

「まだ直していないバグ」は `known-issues.md`。こちらは**当面直さないと決めたもの**。

## System キーチェーン資格情報は OS ユーザー単位の分離ではない（歴史的測定）

資格情報の項目のキーは `(service, account)` で、`service` は**固定文字列**
（`com.ratrun.sstpclient.vpn`）、`account` は `--user` の値である。
**OS ユーザーの uid も所有者も、接続先ホストも含まない。**
保存先も `/Library/Keychains/System.keychain` なので、この設計は 1 台の Mac 上の
複数 OS ユーザーに対して同じ接続資格情報を共有する。さらに service が固定なので、
**同じ `--user` を使う別の接続先も同じ 1 件を共有する**（接続先ごとに分かれない）。
単一ユーザー・単一接続先の環境では運用上の制限にならないが、Developer ID で配布する
成果物の cross-user 境界としては扱えない。

★ ここは以前 `(host, username)` と書かれていた（計画の記述を引き継いだもの）。
実装に host は入っておらず、分離を過大に見せる誤りだったので実装を読み直して訂正した。

非 root から秘密が読めるという M1 の測定結果は歴史的事実として `READABLE` のまま記録する。
現行 v22 は System キーチェーンを使用しないため、`build-app.sh` は独立の rootFile
解決証拠と出荷ゲートの判定を使う。
（対象の決め方は下の「出荷ゲートは『notarize 可能な成果物』を対象にする」を参照）。
出荷を通すのは `DENIED`、または `READABLE` と解決済みマークの組み合わせだけ
（正確な行形式は `docs/security-measurements.md`）。

旧 System キーチェーン項目は v22 の provider が読まず、接続経路にも使用しない。
現行の資格情報導入は `sstpcred --install-file` による rootFile 保存で、root:wheel・0600・
ACLなしを要求する。旧項目の READABLE 記録は、現行経路が安全になったことを示すものではなく、
歴史的な保管方式の測定結果である。

OS ユーザーごとの資格情報分離（uid を鍵導出へ加えることを含む）は、root のシステム
拡張が対象ユーザーを知る方法を確認してから別途設計するため、本変更では実施しない。

## 現行 rootFile の制限

`credential.bin` は **1 組の (username, secret) しか持たない**。username の違う
プロファイルを案 A で使うには、切り替えのたびに
`sudo sstpcred --install-file --user <名前>` を実行し直す必要がある。
一致しない資格情報は**名前付きエラーで拒否する**（黙って別の資格情報で認証を
試すと、サーバ側でアカウントロックを招きうる）。appSupplied は実機で成立しなかったため
現行 UI/runtime から除外され、接続時の代替経路にはならない。

また案 A は**保存時の暗号化を持たない**（0600 の平文）。非 root からは POSIX DAC が
カーネルで守るが、FileVault の外へ出たコピー（バックアップ等）は露出面になる。

この rootFile の制限（複数プロファイル非対応・保存時無暗号）は **sysex（Developer ID
配布）に限った**制限である。appex（App Store 配布。計画 A）では
`keychainReference` lane が代替になる: パスワードはプロファイルごとに
（`credentialID` をキーに）**Data Protection Keychain**（ファイル型の login キーチェーン
ではない）へ暗号化保存され、GUI から保存・削除できる。詳細は
`docs/appstore-credential-implementation.md` と `docs/gui.md`
「keychainReference（appex / App Store 経路）」。

## 旧 appSupplied の実機結果（履歴）

v21 notarized 実機では public marker は start options に到達したが、provider-message は
一度も `handleAppMessage` に届かなかった。従って appSupplied は機能 lane として未成立で、
秘密を start options に載せる現行仕様は存在しない。暗号化 transport の型は将来検証用に
残るが、v22 production runtime からは到達できない。

## 出荷ゲートは「notarize 可能な成果物」を対象にする

`build-app.sh` の M1 出荷ゲートは、entitlements の変種ではなく
**その成果物が notarize 可能かどうか**で対象を決める:
`SSTP_SIGN=devid` かつ `SSTP_PROBES=0` かつ secure timestamp あり。

以前は `SSTP_ENTITLEMENTS=distribution` を条件にしていたため、
`SSTP_ENTITLEMENTS=development SSTP_SIGN=devid` がゲートを素通りして
notarize 可能な成果物を作れる抜け道があった（監査で実測）。配布可能性は変種では
決まらないので、判定条件をそちらへ移した。対象範囲は
`scripts/test-build-app-shell.sh` が build-app.sh を実際に走らせて 5 通り固定している。

ゲートを外れるのは、成果物が構造的に配布不能な場合だけ:

* `SSTP_PROBES=1` — 別バンドル名になり、secure timestamp が強制的に外れる。
* `SSTP_TIMESTAMP=off` — notarize できない。ローカル検証専用の逃げ道。
  署名後の検査が「本当に timestamp が無いこと」を確認するので、意図と成果物が一致する。
* `adhoc` 署名 — Developer ID 署名ではない。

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
