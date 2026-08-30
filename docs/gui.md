# GUI（SSTP Client.app）

macOS の SwiftUI アプリ。**ウインドウとメニューバー項目の両方**を持つ普通のアプリで、
`LSUIElement` は立てていない（Dock にも出る）。

## ビルドと起動

```sh
./scripts/build-app.sh
open "build/SSTP Client.app"
```

`build-app.sh` がやること（各ステップの exit を読み、成果物の実在を直接確認する）:

1. `swift build -c release --product SSTPApp`（scratch は `build/swiftpm`。`.build` とは
   別のロックなので、並行して走る `swift test` と取り合わない）
2. `Contents/MacOS/SSTPApp` / `Contents/Info.plist` / `Contents/Resources` を組む
3. バイナリが在る・空でない・`file` が此のアーキの Mach-O と言うことを assert
4. `plutil -lint` と Info.plist の必須キーを assert（`LSUIElement` は false であること）
5. `Contents/MacOS` のファイルがちょうど 1 つ = 開発用 CLI (`sstpctl`) が混ざっていないこと
6. ad-hoc 署名 → `codesign --verify` が exit 0 であること
7. **`SSTPApp --verify-symbols`** で 12 個の表示アイコン名が SF Symbols カタログに
   実在することを確認（存在しない名前は無言で空白になり、メニューバーでは
   「アイコンが出ない」に化けるため）

1 つでも落ちたら非 0 で終わる。空のバンドルで成功を印字しない。

Info.plist の実物は `Resources/SSTPApp/Info.plist`。

## 今できること

* 接続先（ホスト / ポート / SNI / ユーザー / 認証方式）を画面で編集できる
* **実エンドポイントに対して SSTP セッションを張れる**。ラダーの 5 段
  (`ACK` → `LCP opened` → `AUTH ok` → `IPCP opened` → `CALL_CONNECTED sent`) と
  `ECHO ok n=` がウインドウのログにそのまま出る
* HUB から払い出されたアドレスと DNS を表示する
* 死活表示（LCP Echo の往復が観測できたら「応答あり」、まだなら「死活を確認できません」）
* 切断・中止。接続中の中止は必ず「未接続」に落ちる（`connecting` のまま固まらない）
* ウインドウを閉じてもアプリは終了せず、メニューバーに常駐する。
  メニューからは状態の確認・接続 / 切断・ウインドウの再表示・終了ができる

### パスワードの扱い

秘密の入り口は **2 つだけ**:

1. login Keychain の generic-password 項目（`service=sstp-live` / `account=<ユーザー名>`）を
   `SecItemCopyMatching` で読む
2. 画面の `SecureField` に打つ（保存しない。接続に使った直後に画面からも消す）

argv・ファイル・`UserDefaults`・環境変数・ソースリテラルからは読まない。
ログにもエラーメッセージにも値は出さない（出るのは長さだけ）。

Keychain 項目の作り方:

```sh
security add-generic-password -a test -s sstp-live -w
```

初回の読み取りでは macOS の一回限りの承認ダイアログが出る（ad-hoc 署名なので
バイナリを作り直すたびに出る）。GUI ではユーザーが目の前にいるので、これは想定内。

### PAP（平文）の同意

~~既定の接続先は PAP しか提供しない~~ **← 誤り。訂正は下記。**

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

 PAP はパスワードを暗号化せずに PPP に
載せ、TLS はリレーが終端しているので、**リレーの運営者は平文のパスワードを読める。**

そのため接続の前に開示シートを出す:

* 何が起きるかを日本語で明記する（ぼかさない）
* 同意のチェックボックスは**必ず off から始まる**
* 「PAP で接続」ボタンはチェックが入るまで押せない
* 同意は保存しない。プロセス内にも残さないので、接続操作ごとに取り直す

CLI (`sstpctl --pap-consent-phrase`) の英文フレーズ完全一致ガードは GUI では
使っていない（日本語話者に英文を写経させても「読まずにコピペ」を誘発するだけで
同意の質は上がらない）。置き換えの理由と戻し方は
`Sources/SSTPApp/PlaintextDisclosure.swift` のヘッダに書いてある。

**このパスワードは第三者に渡ったものとして扱い、ローテーションを前提にすること。**

## 今できないこと ← ここが一番重要

**この Mac の通信をトンネルに通せない。**

セッションは確立する。アドレスも DNS も HUB から払い出される。しかし
**このビルドには NetworkExtension のプロバイダも utun デバイスも無い**ので、
OS のルーティングテーブルは一切変わらない。ブラウザや他のアプリの通信は
今まで通り通常の経路で出ていく。VPN として機能していない。

だから UI は決して「接続済み」と書かない。セッションが確立すると

* タイトルは **「セッション確立（未ルーティング）」**
* アイコンは施錠ではなく警告付きの錠
* 詳細に「SSTP セッションは確立していますが、この Mac の通信はまだトンネルを
  通っていません（経路を張るには NetworkExtension が必要です）。」

と出る。これは型で強制されている（`TunnelUIState.sessionEstablished` は `routed: Bool` を
必ず持ち、`routed == false` ではタイトルとアイコンが変わる）。アプリ側は `routed` に
**常に `false` を渡す**。切り替えるトグルは意図的に作っていない。

### 何が変われば `routed: true` になるか

1. NetworkExtension の **packet tunnel provider**（appex または system extension）を作る
2. それが `NEPacketTunnelProvider` として utun インタフェースを上げる
3. `NEPacketTunnelNetworkSettings` で IPv4 アドレス・DNS・`includedRoutes` を設定し、
   OS に既定経路を差し替えさせる
4. トンネル内の IPv4 パケットを PPP フレームに包んで SSTP セッションへ流す
   （`SSTPSessionDriver` は今この経路のパケットを受け取ると
   `ipv4 packet in tunnel (n octets)` と注記して捨てている）
5. 署名（Developer ID + NetworkExtension entitlement）と、`NEVPNManager` による
   VPN 構成の追加をユーザーが承認すること

これは Provisioning と署名を伴うので、ad-hoc 署名のままでは到達できない。
それまでこのアプリは「SSTP のセッションが張れることを実物で示す道具」であって、
VPN クライアントではない。

## 構成

| ファイル | 役割 |
|---|---|
| `main.swift` | 入口。`--verify-symbols` のゲートを挟んで `SSTPClientApp.main()` を呼ぶ |
| `SSTPClientApp.swift` | `App` 本体。`WindowGroup` と `MenuBarExtra`、ウインドウを閉じても終了しない delegate |
| `MainWindowView.swift` | ウインドウ側の描画 |
| `MenuBarContentView.swift` | メニューバー側の描画 |
| `PlaintextDisclosureSheet.swift` | 平文送信の開示シート |
| `PlaintextDisclosure.swift` | 同意 capability の**唯一の発行経路**（`PAPConsent.grant` の呼び出しは 1 箇所） |
| `SessionCoordinator.swift` | 設定・主アクションの解釈・ラダーのログ。store への写し込み |
| `LiveSessionRunner.swift` | `SSTPSessionDriver` を actor の内側で所有して回す |
| `AppKeychainCredentials.swift` | `CredentialProvider`（Keychain / 手入力） |
| `SessionErrorMapping.swift` | `SSTPSessionFailure` → `TunnelUIError` |
| `SymbolCatalogCheck.swift` | SF Symbols 名の実在検査 |
| `TunnelStoreSurface.swift` | `SSTPUI.TunnelStore` に依存している面の pin |

状態と表示語彙は `Sources/SSTPUI`（凍結面）が持つ。**GUI 側でタイトル・詳細・
アイコン・ボタン文言・警告色を導出しない。** ウインドウとメニューバーは同一の
`TunnelStore` インスタンスの `presentation` を読むので、2 つの表示が食い違えない。

---

## 資格情報の置き場所（実測で 2 経路が潰れた結果）

システム拡張は **root (euid=0) で動く**。これが資格情報の設計をほぼ決めてしまう。

### 潰れた経路 1: `NEVPNProtocol.passwordReference`

アプリが自分の Keychain アクセスグループに項目を作り、その**永続参照**を VPN 構成に
載せる、という Apple 公認の形。参照は**正しく届く**（実測 `ref.len=135`）が、
root には解決できない:

```
keychain read status=-25300 ref.len=135 euid=0 uid=0
```

`-25300` = `errSecItemNotFound`。root と利用者ではキーチェーン領域が違う。
appex（App Store 経路）なら拡張は利用者として動くのでこちらが通る。

### 潰れた経路 2: `sendProviderMessage` でアプリから渡す

拡張が起動したあとアプリが XPC で渡す形。**このシステム拡張には届かない。**

* `connecting` の段（実測: 500ms 間隔で 20 回試行、すべて nil 応答、拡張には未達）
* `connected` の段（実測 2026-08-29: 接続 90 秒後に問い合わせても completion は nil、
  拡張側の `handleAppMessage` のログ行は**一度も出ない**）

> ★ 訂正: ここには以前「接続後の更新には使えるが、初回の受け渡しには使えない」と
> 書いていた。**後半だけが実測で、前半は測っていない推測だった。** 実測したら
> 接続後も届かなかった。測っていない部分を断定形で書いたのが誤り。

### 潰れた経路 3: 共有 App Group の `UserDefaults`

拡張が書き、アプリが読む形。**動かない。** 拡張は root で動くので、`UserDefaults`
の実体が `/var/root/Library/Group Containers/<group>/…` になる。アプリは利用者として
動くので、そこは読めない。

実測（2026-08-29、接続成功直後）:

```
$ ls /var/root/Library/Group Containers/2U5G544JTD.com.ratrun.sstpclient/…
ls: Permission denied            # root 側には存在する
$ ls ~/Library/Group Containers/2U5G544JTD.com.ratrun.sstpclient/Library/Preferences/
（空）                            # 利用者側には何も無い
```

両端のコードは正しいのに中継が存在しない、という形の失敗。

### 潰れた経路 4: root が利用者の group container へファイルを書く

アプリがパスを渡し（`providerConfiguration["statusPath"]`）、root がそこへ atomic に
書く形。**EPERM で落ちる。** root でも「拡張自身の sandbox」が自分のコンテナ外への
書き込みを止める。

実測（2026-08-29）:

```
状態の書き出しに失敗: Error Domain=NSCocoaErrorDomain Code=513
"フォルダ…にファイル….tmp を保存するためのアクセス権がありません。"
NSUnderlyingError=… NSPOSIXErrorDomain Code=1 "Operation not permitted"
```

`EACCES` ではなく `EPERM`。ディレクトリの所有者は利用者で、root は POSIX 上は書ける
はずなので、止めているのは sandbox。

### 結論: 拡張 → アプリの報告経路は**存在しない**

4 通り試して全滅した。だから設計を変えた: **報告を待たず、アプリがシステムに直接聞く。**

払い出されたアドレスは utun に**実際に載っている**。アプリは
`getifaddrs` でそれを読む（`TunnelInterfaceWitness`）。自己申告より強い証拠でもある
— 「インターフェースに載っている」ことまで確かめているので。

どの utun が自分のものかは**推測しない**。`startVPNTunnel()` の直前に一覧を取り、
接続後に差分を取る。増えた候補が 1 つならそれ。複数なら自分が設定した MTU (1400) で
絞り、それでも 1 つに決まらなければ**「範囲不明」と言う**（他の VPN のアドレスを
自分のものとして画面に出さない）。

**失敗理由については経路が無いままである。** 画面は理由を捏造せず、拡張のログを読む
コマンドを出す:

```
log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' --style compact
```

### 採用: System キーチェーン

root が読める暗号化された格納庫。plist に平文で置くより明確に良く、しかも
**アプリが動いていなくても読める**ので on-demand と再接続でも成立する
（`startTunnel(options:)` が nil であることは実測済みなので、これは要件）。

導入は**利用者の 1 回の管理者操作**が必要（アプリはサンドボックス下の非 root なので
System キーチェーンに書けない）:

```
sudo security add-generic-password -a test -s com.ratrun.sstpclient.vpn -w -U -A /Library/Keychains/System.keychain
```

* `-w` に値を書かない → 対話で聞かれる。**argv に出さない**（`ps` と履歴に残るため）
* `-U` 既存なら更新
* `-A` ACL を絞らない。**トレードオフ**: 本来は `-T <拡張の実行ファイル>` で絞りたいが、
  拡張の実体パスは `/Library/SystemExtensions/<UUID>/…` で**バージョン更新ごとに変わる**
  ので、`-T` だと更新のたびに壊れる。
  ★ 訂正（2026-08-30）: ここには「項目は root 専用の System キーチェーンにあるので
  実質的な露出は root に限られる」と書いていたが、**実測で偽と判明した**。
  非 root プロセスがこの形の項目を読めた（`docs/security-measurements.md`）。
  出荷ゲートは notarize 可能な成果物の生成を止めている。

削除:
```
sudo security delete-generic-password -s com.ratrun.sstpclient.vpn /Library/Keychains/System.keychain
```

### 拡張が試す順序

1. **System キーチェーン**（service + account）— 本筋
2. `passwordReference`（アプリのアクセスグループ）— appex ならここが通る
3. アプリからの XPC 受領 — 接続後の更新用

どれも取れなければ**認証へ進まずに失敗する**。「資格情報が無い」を「認証不要」に
読み替えない（fail-closed）。

### 実測で判明: `security add-generic-password` では argv を避けられない

`-w` は **必ず次のトークンを値として食う**。実測:

```
security add-generic-password -a probe -s SVC -w -U -A <keychain>
→ 保存された長さ: 2      （"-U" が値になった）
```

対話プロンプトにするには `-w` を最後に置く必要があるが、System キーチェーンの指定は
位置引数で最後なので**両立しない**（後ろに置くと Usage エラー）。
`-w "$PW"` と書けば動くが、パスワードが argv に出る（`ps` と履歴）。

⇒ 専用の管理ツール `sstpcred` を用意した。端末からエコーなしで読み、
Security API で System キーチェーンへ直接書く。argv にもファイルにも履歴にも出さない。

```
swift build -c release --product sstpcred
sudo .build/release/sstpcred --install --user test    # パスワードは対話で聞かれる
sudo .build/release/sstpcred --verify  --user test    # 存在と長さだけ表示
sudo .build/release/sstpcred --remove  --user test
.build/release/sstpcred --selftest                   # API 経路の自己検査（root 不要）
```

`--install` は 4 バイト未満を**拒否する**（"-U" のような取り違えを黙って保存しないため）。
保存後に読み戻して長さの一致まで確認する（「保存できた」と「読み戻せる」は別）。

### ACL の罠（実測）

`SecKeychainAddGenericPassword` が作る項目は **作成元アプリだけを信頼する ACL** を持つ。
拡張は別バイナリなので読めず、キーチェーンは利用者に許可を求めようとするが拡張には
UI が無いため `errSecInteractionNotAllowed (-25308)` になる。

`security -A` はこれを「どのアプリでも可」に設定する。`sstpcred` は
`SecAccessCreate` + `SecACLSetContents(acl, nil, …)` で同等の ACL を作り、
**作成前に「アプリ制限なし」であることを構造的に確認**してから保存する
（`aclIsUnrestricted`）。制限付きのままなら保存しない。

既存項目の ACL が新しいバイナリを信頼していないと**削除もできない**。その場合は:

```
sudo security delete-generic-password -s com.ratrun.sstpclient.vpn /Library/Keychains/System.keychain
```
