# appex 実機ゲート — App Store 配布経路（計画 A §5）

現在の検証状況は `docs/appstore-credential-implementation.md` のprivate-v5節を優先する。
2026-09-12時点では開発署名版の作成と接続試験は実施済み。以下の証明書作成などは
初期セットアップ手順であり、「証明書が無い」という当初の観測は現状ではない。
このMac用の最終テスト手順は元ディレクトリの `tmp/APPSTORE-ACCEPTANCE-20260912.md`。

見た目確認（署名不要・すぐ試せる）: `SSTP_PROBES=1 ./scripts/build-app.sh` で作った
`"build/SSTP Client (probes).app/Contents/MacOS/SSTPApp" --ui-sheet-credential` で
編集シートをパスワード欄に焦点を置いた状態で起動できる（2026-11-30 から編集シートは 1 ページ）。

---

初期作業時の前提（履歴）: Apple Development / Apple Distribution証明書が無かった。
現在は両方存在する。App Store用プロファイル2本とInstaller署名用証明書は別途必要。

## 1. Network Extensions capability を有効化する

Apple Developer ポータルで、App ID `com.ratrun.sstpclient` と
`com.ratrun.sstpclient.tunnel` の両方に **Network Extensions** capability
（appex 用 `packet-tunnel-provider`）を有効化する。

## 2. 署名証明書を作る

Xcode → Settings → Accounts で `2U5G544JTD` の **Apple Development** 証明書と
**Apple Distribution** 証明書を作成する。

```
security find-identity -v -p codesigning | grep 2U5G544JTD
```

に両方が出ること。

## 3. 開発 profile を 2 本作る

開発用 provisioning profile 2 本（app / appex）を作成し、それぞれ

```
tmp/SSTPClient_Dev.provisionprofile
tmp/SSTPClient_Tunnel_Dev.provisionprofile
```

へ置く。

```
security cms -D -i <profile> | plutil -p - | grep -A3 networkextension
```

に `packet-tunnel-provider`（サフィックス無し）が出ること。

## 4. ビルドしてセルフテストを確認する

```
SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=dev ./scripts/build-app.sh
```

**`--keychain-selftest` は PASS（exit 0）必須。SKIPPED は不合格。**
（現行 `scripts/build-app.sh` の判定と一致。dev/appstore 署名では exit 3 = SKIPPED を
合格としない。）Data Protection方式への移行中のため、以後の接続・出荷手順は
`docs/appstore-credential-implementation.md` の実機ゲートと残作業を優先する。

## 5. インストールして起動する

```
cp -R "build/SSTP Client.app" /Applications/
```

起動後、次で appex が pluginkit に見えることを確認する:

```
pluginkit -m -i com.ratrun.sstpclient.tunnel
```

## 6. 接続先を追加し、appex から資格情報を解決できるか確認する（U2）

接続先を追加し、パスワードを入力・保存してから接続する。

```
log show --last 5m --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"' --style compact \
  | grep -E 'credential lane|AUTH ok|startTunnel completed'
```

に `lane=keychain-reference` と `AUTH ok` が出ること。`ifconfig` の utun に
アドレスが載ることも確認する。

出なければ U2 は偽である。`status=<OSStatus>` を `docs/security-measurements.md`
の M3 節に記録して停止する（計画 B への切替を検討する）。

続けて、署名済みアプリ内で次も確認する（値は出さない診断入口）:

```
"build/SSTP Client.app/Contents/MacOS/SSTPApp" --profile-store-inspect
```

`credential-journal:` 行と各プロファイルの `hasCredentialID` で移行状態を確認する。
未移行（`hasCredentialID=false`）が N 件残っていれば、主画面の「未移行 N 件 / 次の 1 件を
移行」導線で 1 件ずつ移行する（パスワード再入力が必要。一括移行はしない）。

移行後、意図的に障害を起こして（例: 移行中にアプリを強制終了する）から再起動し、
設定画面（⌘,）の「資格情報の整合性」節を開いて `publicationUncertain` /
`retireFailed` / `orphanSuspected` の残存が無いこと、または表示が実態と一致して
いることを確認する。

## 7. cross-user 測定を行う

**別 OS ユーザー・未許可署名アプリからの拒否測定は必ず正の対照を先に置く**:
まず許可された読み手（署名済みの本アプリ自身、または appex）でその
Data Protection Keychain 項目が存在し読めることを確認してから、別ユーザー /
未許可アプリでの拒否を測る。対象が最初から存在しない・読めない状態で拒否を
「確認」しても、アクセス制御が効いた証拠にはならない（存在しないものは誰にも
読めないので当然拒否になる）。

接続を維持した状態で、**別の OS ユーザー**（例 `macports`）に切り替えて次を実行する。

```
security find-generic-password -s com.ratrun.sstpclient.vpn
scutil --nc status "SSTP Client" | grep -ci password
```

前者が非 0（別ユーザーの login キーチェーン（旧方式）には項目が無い）、後者が 0 で
あることを確認する。秘密本文は表示・保存しない。

**旧手順は出荷判定に使用不可**: 上記は対象項目へのアクセス拒否を証明しない
（現行は Data Protection Keychain であり、上記コマンドは旧方式のファイル型
login キーチェーンしか見ない）。新方式の実機ゲートが完了するまで、次の記録を
追記してはならない。以下は従来方式の記録形式としてのみ残す。
`docs/security-measurements.md` の M3 節に、行頭から次の 1 行だけを
追記する（`scripts/build-app.sh` の「keychain lane の実測記録」節が完全一致で要求する
記録行。前後に他の文字を付けない）:

```
KEYCHAIN_LANE: MEASURED-DENIED
```

## 8. App Store へ提出する

App Store Connect にレコードを作成し、App Store 用 provisioning profile 2 本を
`tmp/` へ配置してから:

```
SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=appstore ./scripts/build-app.sh
```

アップロードは `xcrun altool --upload-app`（非推奨）ではなく、Transporter.app を使う。

---

参照: `docs/plan-a-appex-keychain.md` §5（本手順の原本）、§1（F6 など実測済みの事実）、
`docs/security-measurements.md` M3 節（測定結果を記録する場所）、
`docs/next-gate-networkextension.md`（App Store 経路に必要なものの要約）。
