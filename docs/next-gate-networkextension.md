# 次の関門: NetworkExtension の資格 (I3) — 実測結果

GUI が「セッションを張る」から「この Mac の通信をトンネルに通す」へ進むには
NetworkExtension プロバイダ (`NEPacketTunnelProvider`) が必要で、それには
Apple から**資格 (entitlement) の認可**が要る。ここは実測した。

## 実測 (2026-08-29)

| 項目 | 結果 |
|---|---|
| macOS | 26.5.1 (25F80) |
| Xcode / macOS SDK | 26.6 (17F113) / SDK 26.5 |
| `NetworkExtension.framework` | SDK に**あり**（ビルドは可能） |
| 署名 ID | `Developer ID Application: RYOSUKE KATO (2U5G544JTD)`、`Apple Distribution` 同 Team、`Apple Development` 2 件 — **実在** |
| ローカルの provisioning profile | **2 件、どちらも iOS 用**（`iOS Team Provisioning Profile: *` / `com.dcm.mit.endeavour.agentHarness.demo`）。macOS 用は 0 件 |
| その profile の entitlements | `application-identifier` / `team-identifier` / `get-task-allow` / `keychain-access-groups` / (一方に) `beta-reports-active` のみ |
| `com.apple.developer.networking.networkextension` | **どちらにも含まれない** |

## つまり

- **I2（署名 ID の実在）は充足**。Developer ID 経路でのアプリ署名と notarize は資格の点では
  塞がっていない。
- **I3（NE の資格認可）は未解決で、私では解けない**。必要なのは Apple Developer
  アカウント上の操作:
  1. macOS 用の App ID を作り、**Network Extensions** capability を有効化する
  2. `packet-tunnel-provider-systemextension`（Developer ID/sysex 経路）を含む
     macOS provisioning profile を発行してダウンロードする
  これはアカウント資格情報を伴う対外操作なので、所有者本人が行う必要がある。

## 何が確実で、何が確実でないか

- 確実: ローカルに macOS 用 NE profile は存在しない（上表）。
- **不確実**: 当該 Team の App ID で Network Extensions capability が既に有効かどうかは
  ローカルからは判定できない（ポータルに問い合わせる必要がある）。有効なら手順は
  profile のダウンロードだけで済む。
- `codesign` は任意の entitlement で署名自体は通してしまうので、**ローカルの codesign 成功を
  認可の証拠にしてはいけない**。決着するのはシステムが実際にプロバイダをロードしたときだけ
  （＝ W0-2 の spike）。

## 注意 (N9)

macOS 26 では NE プロバイダが SIGKILL される事例が報告されている。W0-2 の spike は
「ビルドが通る」ではなく「**プロバイダが生き続け、`OSLogStore` から観測できる**」を
完了条件にすること。

## 一次資料で確認: Apple への申請は不要（セルフサービス）

Apple Developer Forums の DTS 回答で確認（2026-08-29 調査）。

- `com.apple.developer.networking.networkextension` は **restricted entitlement** で、
  「provisioning profile によって認可されなければならない」。つまり必要なのは **profile の発行**であって、
  Apple への申請・審査待ちではない。
- ポータル上で **App ID に "Network Extensions" capability を自分で有効化する**（セルフサービス）。
  スレッドの投稿者も「App ID で Network Extensions を選び、Developer ID provisioning profile を作る」
  という手順をそのまま実行している。
- DTS の Matt Eaton (CoreOS):「Mac App Store の外で Developer ID の Network Extension アプリを
  配布することは**絶対に可能**」。問題は毎回、profile と entitlements の不一致であって認可ではない。

**⇒ 見積りが変わる**: この関門は「Apple の承認を数週間待つ」ではなく
**オーナーがポータルで 10 分程度で解ける作業**。W0-2 は思っていたより近い。

## ★ W0-2 で確実に踏む罠（先に知っておくと 1 デバッグサイクル節約できる）

**Developer ID の provisioning profile は NE の値に `-systemextension` を自動で付ける。**
アプリ側の entitlements が `packet-tunnel-provider`（サフィックス無し）だと、
profile 側は `packet-tunnel-provider-systemextension` になっていて**不一致で失敗する**。
症状は「Profile doesn't support Network Extensions」「Unsatisfied entitlements」系。

対策: **entitlements ファイルを 2 本持つ**。
- 開発（Apple Development 署名 / appex 相当）: `packet-tunnel-provider`
- Developer ID リリース（sysex）: `packet-tunnel-provider-systemextension`

そして「型が合った」で止めないこと（PLAN の完了条件）—
**プロバイダが実際にロードされ生き続け、`OSLogStore` から観測できる**までを W0-2 の DoD とする。

出典:
- https://developer.apple.com/forums/thread/664126 (DTS: Developer ID + Network Extension は配布可能、不一致が原因)
- https://developer.apple.com/forums/thread/690345 (Profile doesn't support Network Extensions の実例)


## ★ タイムスタンプ局の到達性の確認方法（私が間違えた点）

`codesign --timestamp` が使うのは **RFC 3161 の Time-Stamp Authority** で、
**NTP ではない**。エンドポイントは `http://timestamp.apple.com/ts01` — **ポート 80 の HTTP**。

私は長時間 `timestamp.apple.com:443` を見て「不達」と判断し、notarize を数時間
ブロック扱いにしていた。**443 は実際に閉じており、80 は開いていた。**

正しい確認:

```
nc -z -G 10 timestamp.apple.com 80 && echo REACHABLE || echo BLOCKED
curl -s -o /dev/null -w '%{http_code}\n' --max-time 15 http://timestamp.apple.com/ts01
```

`302` が返れば経路は生きている。443 の結果は無関係。

**なぜ Apple の TSA でなければならないか**: notarize は署名に secure timestamp が
入っていることを要求し、その timestamp を Apple が検証する。`codesign --timestamp=<URL>`
で別の TSA を指定することは構文上できるが、notary service が受け付けない。
NTP サーバ（ntp.nict.jp など）は**別のプロトコル**（時刻同期、UDP/123）で、
署名に入れる timestamp token を発行しない。

## App Store 経路（appex）に必要なもの

上の I3 は Developer ID / sysex 配布の資格だった。計画 A（appex / App Store 配布。
`docs/plan-a-appex-keychain.md`）はこれとは別に、次の 3 つが要る
（同計画 §5 の手順 1〜3。この Mac からは実行できない利用者ゲート）:

1. Apple Developer ポータルで、App ID `com.ratrun.sstpclient` と
   `com.ratrun.sstpclient.tunnel` の両方に **Network Extensions** capability
   （appex 用の `packet-tunnel-provider`。サフィックス無し — sysex 用の
   `packet-tunnel-provider-systemextension` とは別の値。上の「★ W0-2 で確実に踏む罠」
   と同じ不一致に注意）を有効化する。
2. Xcode → Settings → Accounts で、当該チーム（`2U5G544JTD`）の **Apple Development**
   証明書と **Apple Distribution** 証明書を作成する。この Mac には現時点でどちらも無い
   （計画 A §1 F6）。`security find-identity -v -p codesigning | grep 2U5G544JTD` に
   両方が出ることを確認する。
3. 開発用 provisioning profile 2 本（app / appex）を作成し、
   `tmp/SSTPClient_Dev.provisionprofile` と `tmp/SSTPClient_Tunnel_Dev.provisionprofile`
   へ置く。`security cms -D -i <profile> | plutil -p - | grep -A3 networkextension` に
   `packet-tunnel-provider`（サフィックス無し）が出ることを確認する。App Store 提出
   （`SSTP_SIGN=appstore`）にはさらに App Store 用 profile 2 本が要る（同計画 §5 手順 8）。

3 つとも Apple Developer アカウント上の操作で、この関門と同じ理由（restricted
entitlement はセルフサービスで有効化できる。承認待ちではない）でオーナー本人が
数十分で終えられる作業。手順とビルド・接続の実機ゲートは
`docs/appex-device-gate.md` にまとめてある。
