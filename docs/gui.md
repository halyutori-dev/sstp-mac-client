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

**実測: 既定の接続先は PAP しか提供しない。** PAP はパスワードを暗号化せずに PPP に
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
