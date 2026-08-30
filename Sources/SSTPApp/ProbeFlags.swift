// ProbeFlags.swift — probe ビルドだけが解釈する起動フラグの一覧。
//
// ★ なぜ通常版にもこの一覧が必要か（実測した失敗の形、2026-08-30）:
//
//   probe の入口を `#if SSTP_PROBES` の内側へ移したので、通常版に probe フラグを
//   渡すと `main.swift` は素通りして `SSTPClientApp.main()` に落ちる。
//   つまり **GUI イベントループに入って終了しない。** CLI から呼ぶ検証スクリプトは
//   FAIL も出さずに**無言でハングする**（実測: 7 フラグすべて 6 秒 alarm で
//   rc=142・出力なし。`scripts/reconnect-drop-drill.sh` が実際にそうなった）。
//
//   ⇒ 通常版は probe フラグを**名指しで拒否**し、非 0 で終わる。
//
// ★ 未知の `--` すべてを拒否してはならない。macOS は GUI 起動時に
//   `-psn_0_12345` を、Xcode は `-NSDocumentRevisionsDebugMode YES` などを注入する。
//   拒否対象は「この一覧に載っている文字列と完全一致する引数」だけに限る。
//
// ★ `--verify-symbols` はここに載せない。出荷版に残る唯一の診断入口である。
//
// この一覧と `main.swift` / `DevSwitches` が実際に見ているフラグが食い違うと、
// 「拒否したつもり」が生まれる。`LaunchSwitchTests` が両者の一致を decoy 付きで
// 固定しているので、フラグを増減させたらこの 1 箇所を直せば両側が追従する。
enum ProbeFlags {

    /// probe ビルド専用のフラグ。通常版はこれらを拒否する。
    static let all: [String] = [
        // 診断プローブ（main.swift が dispatch する）
        "--activate-extension",
        "--ui-walk",
        "--ui-walk-selected",
        "--ui-connect",
        "--ui-disconnect",
        "--ui-status",
        "--profile-add",
        "--profile-list",
        "--profile-select",
        "--profile-remove",
        "--profile-set-auto",
        "--reconnect-drill",
        "--set-credential",
        "--start-tunnel",
        // 開発用 UI スイッチ（DevSwitches が見る）
        "--ui-settings",
        "--ui-sheet",
        "--ui-sheet-credential",
    ]
}
