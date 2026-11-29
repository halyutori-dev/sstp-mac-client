// main.swift — 実行の入口。
//
// SwiftPM の executable target では `main.swift` に `@main` を置けないので、
// トップレベルコードから `SSTPClientApp.main()` を呼ぶ形にしている
// （リードがこのマシンで動作確認済みの形）。
//
// この入口を別に持つ理由はもう 1 つある: **GUI を立ち上げる前に検査だけして終われる。**
// `--verify-symbols` は 12 個の presentation の SF Symbols 名が実在するかを
// 実物の AppKit カタログに問い合わせ、表を印字して終了する。
// SSTPUI は AppKit を import しない（W4-1 の pin）ので、実在性の検査はここでしかできない。
// 存在しない symbol 名は例外にならず**無言で空白として描かれる** — メニューバーでは
// 「アイコンが出ない」= アプリが居ないのと区別できない、という壊れ方になる。

import Foundation

// ★ `CommandLine.arguments` を読むのはこのファイルだけ（ProbeSymbolPinTests が固定）。
//   この global は main.swift のトップレベル変数なので**遅延初期化されない** ⇒
//   実行ファイルの main を通らない文脈（テストホスト）ではゼロ初期化のまま読まれ、
//   中身に触ると SIGSEGV になる（実測）。だから**他のファイルから参照させない。**
//   view / coordinator は `DevSwitches`（遅延初期化される static）越しに見る。
let commandLineArguments = CommandLine.arguments

// 開発用 UI スイッチへ起動引数を渡す。ここが唯一の受け渡し点。
DevSwitches.configure(launchArguments: commandLineArguments)

// This is the one diagnostic entry point that remains in a shipped binary.
// Keep it argc==2 and value-free: it only queries the app's own symbol catalog.
if commandLineArguments.count == 2 && commandLineArguments[1] == "--verify-symbols" {
    exit(SymbolCatalogCheck.run() ? 0 : 1)
}

// `--keychain-selftest` も同じ理由で出荷版に残る診断入口（計画 A §3 L3 / WP5）。
// production scope（`kSecAttrAccessGroup` 付き）でキーチェーンの往復ができるかを
// 署名済みバイナリ自身に確かめさせる。`KeychainSelfTest.run()` の内部で exit する。
if commandLineArguments.count == 2 && commandLineArguments[1] == "--keychain-selftest" {
    KeychainSelfTest.run()
}

// `--profile-store-inspect` も出荷版に残る診断入口（V3 WP-B 決定 4・5）。
// 保存ファイルは App Group コンテナの中、旧資格情報項目はキーチェーンの中にあり、
// どちらも TCC / entitlement 越しなので、**署名済みのこのアプリ自身に訊く**以外に
// 観測手段が無い（外から覗くと「無い」に見える）。出すのは件数・真偽値・
// OSStatus・バイト数だけで、接続名・ホスト・ユーザーID の値は出さない。
if commandLineArguments.count == 2 && commandLineArguments[1] == "--profile-store-inspect" {
    ProfileStoreInspect.run()
}

#if SSTP_PROBES

// `--activate-extension` は GUI を立てずにシステム拡張の有効化を要求し、**どの段で
// 止まったか**を印字して終わる。人の承認ダイアログは必ず挟まるので「成功」までは
// 到達しないが、そこが本題ではない:
//   * `AWAITING_USER_APPROVAL` に到達 ⇒ entitlement と署名は OS に受理された
//   * `MISSING_ENTITLEMENT` / `FORBIDDEN_BY_SYSTEM_POLICY` ⇒ 受理されていない
// つまり **notarize が本当に必要かどうかを、人に notarize を頼む前に切り分けられる。**
if commandLineArguments.contains("--activate-extension") {
    SystemExtensionActivationProbe.run()   // 内部で exit する
}

// `--ui-walk` は **UI のボタンを押したのと同じ経路**（SessionCoordinator）を歩き、
// 画面に出る文言の遷移を印字する。失敗が「未接続」に化けていないかを実測するため。
if commandLineArguments.contains("--ui-walk-selected") {
    // 保存済みの接続先と選択をそのまま使って歩く（「選んで接続できる」の実測）。
    UIWalkProbe.run(useSavedProfiles: true)   // 内部で exit する
}
if commandLineArguments.contains("--ui-walk") {
    UIWalkProbe.run()   // 内部で exit する
}

// `--ui-connect` / `--ui-disconnect` / `--ui-status` は **UI が通るのと同じ
// `TunnelController`** を CLI から叩く。ボタンをクリックできない実装者が、
// UI の配線そのものを実測するための入口（別経路で検証すると意味が無い）。
for (flag, action) in [("--ui-connect", "connect"), ("--ui-disconnect", "disconnect"),
                      ("--ui-status", "status")] {
    if commandLineArguments.contains(flag) {
        UIConnectProbe.run(action: action, arguments: commandLineArguments)   // 内部で exit する
    }
}

// `--profile-add` / `--profile-list` は**製品と同じ ProfileStoreObject** を通して
// 保存と読み出しを行う。「保存できる」はプロセスを跨いで残ることなので、別プロセスで
// 読み直せなければ保存できていない。初回起動の種 1 件が失敗を隠すのを防ぐ。
if commandLineArguments.contains("--profile-add") {
    ProfilePersistenceProbe.run(add: true, arguments: commandLineArguments)   // 内部で exit する
}
if commandLineArguments.contains("--profile-set-auto") {
    ProfilePersistenceProbe.run(add: false, arguments: commandLineArguments)  // 内部で exit する
}
if commandLineArguments.contains("--profile-select") {
    ProfilePersistenceProbe.run(add: false, arguments: commandLineArguments)  // 内部で exit する
}
if commandLineArguments.contains("--profile-remove") {
    ProfilePersistenceProbe.run(add: false, arguments: commandLineArguments)  // 内部で exit する
}
if commandLineArguments.contains("--profile-list") {
    ProfilePersistenceProbe.run(add: false, arguments: commandLineArguments)  // 内部で exit する
}

// `--reconnect-drill <mode>` は自動再接続を実測する。
// mode: recover / cancel / off / userstop（詳細は ReconnectDrillProbe.swift）。
if commandLineArguments.contains("--reconnect-drill") {
    ReconnectDrillProbe.run(arguments: commandLineArguments)   // 内部で exit する
}

// `--start-tunnel` は VPN 構成を作ってトンネルを開始し、状態遷移と 30 秒の生存を
// 観測して終わる。N9（macOS 26 で NE プロバイダが SIGKILL される報告）の切り分け用。
if commandLineArguments.contains("--start-tunnel") {
    VPNTunnelProbe.run()   // 内部で exit する
}

#else

// ★ probe 入口はこのビルドに含まれない。黙って GUI を立てると、CLI から呼ぶ
//   検証スクリプトが **FAIL も出さずに無言でハングする**（実測: 7 フラグすべて
//   6 秒 alarm で rc=142・出力なし）。だから名指しで拒否して非 0 で終わる。
//   未知の `--` を一括で拒否してはならない理由は ProbeFlags.swift を参照。
if let used = commandLineArguments.first(where: { ProbeFlags.all.contains($0) }) {
    FileHandle.standardError.write(Data("""
        \(used) はこのビルドに含まれていません（probe 入口は SSTP_PROBES ビルド専用）。
        検証用の版を作る:
          SSTP_PROBES=1 ./scripts/build-app.sh

        """.utf8))
    exit(64)
}

#endif

SSTPClientApp.main()
