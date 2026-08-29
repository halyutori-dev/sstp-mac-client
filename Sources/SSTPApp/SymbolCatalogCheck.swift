// SymbolCatalogCheck.swift — `presentation.symbol` の名前が **実在するか** を
// 実物の SF Symbols カタログに問い合わせる。
//
// ── なぜ要るのか ────────────────────────────────────────────────────────────
// 存在しない SF Symbols 名は例外にならず **無言で空白として描かれる**。
// メニューバーのアイコンが空白になると、ユーザーには「アプリが居ない」と同じに見える。
// つまり typo 1 文字が、テスト全緑のまま「常駐アイコンが消える」に化ける。
//
// SSTPUI は AppKit を import しないので（W4-1 の pin）、あちらのテストからは
// 「名前が互いに異なる・空でない」までしか固定できない。**実在性はここでしか測れない。**
//
// ── どう走るか ─────────────────────────────────────────────────────────────
// `SSTPApp --verify-symbols` で GUI を起動せずに表を印字して終了する
// （`main.swift` のゲート）。`scripts/build-app.sh` が **組み上がった .app の
// バイナリに対して**これを実行し、exit 0 を要求する。
// 「観測ゼロを緑にしない」ため、まず件数が 13 であることを確認してから表を回す。

import AppKit
import SSTPUI

enum SymbolCatalogCheck {

    /// 13 = `TunnelUIState` の 11 ケース + `.sessionEstablished` の経路 3 範囲。
    /// `routed` はタイトルもアイコンも変えるので、両方を別の表示として数える。
    static let expectedCount = 13

    /// 検査対象。ラベルは失敗時に人が読む用。
    static let cases: [(label: String, state: TunnelUIState)] = [
        ("loading",                        .loading),
        ("notConfigured",                  .notConfigured),
        ("configBlocked",                  .configBlocked(reason: "検査用")),
        ("off",                            .off),
        ("armed",                          .armed),
        ("connecting",                     .connecting(stage: .auth)),
        ("sessionEstablished scope=all", .sessionEstablished(address: "10.0.0.1",
                                                            dns: ["10.0.0.2"],
                                                            liveness: .alive,
                                                            scope: .all)),
        ("sessionEstablished scope=subnet", .sessionEstablished(address: "10.0.0.1",
                                                               dns: ["10.0.0.2"],
                                                               liveness: .alive,
                                                               scope: .subnet(cidr: "10.0.0.0/16"))),
        ("sessionEstablished scope=none", .sessionEstablished(address: "10.0.0.1",
                                                             dns: ["10.0.0.2"],
                                                             liveness: .alive,
                                                             scope: .noRoutes)),
        ("reconnecting",                   .reconnecting(attempt: 1, of: 2)),
        ("disconnecting",                  .disconnecting),
        ("autoConnectDisabledByLoopGuard", .autoConnectDisabledByLoopGuard),
        ("failed",                         .failed(.credentialsRejected)),
    ]

    /// 網羅性のコンパイル時ガード。契約に case が増えたら**この switch が落ちる**ので、
    /// 上の配列を更新し忘れたまま緑になることがない（件数 assert だけでは
    /// 「1 つ足して 1 つ消す」を検出できない）。
    private static func exhaustivenessGuard(_ state: TunnelUIState) {
        switch state {
        case .loading, .notConfigured, .configBlocked, .off, .armed, .connecting,
             .sessionEstablished, .reconnecting, .disconnecting,
             .autoConnectDisabledByLoopGuard, .failed:
            break
        }
    }

    /// 表を印字して、全部解決したかを返す。
    static func run() -> Bool {
        print("==> SF Symbols catalog check (\(cases.count) presentations)")

        // 観測ゼロ / 件数ズレを緑にしない。
        guard cases.count == expectedCount else {
            print("  FAIL 検査対象が \(cases.count) 件（期待 \(expectedCount) 件）")
            return false
        }
        for entry in cases { exhaustivenessGuard(entry.state) }

        var missing: [String] = []
        var symbols: [String] = []
        for entry in cases {
            let presentation = TunnelCopy.present(entry.state)
            let symbol = presentation.symbol
            symbols.append(symbol)
            let resolved = NSImage(systemSymbolName: symbol,
                                   accessibilityDescription: nil) != nil
            let mark = resolved ? "OK  " : "MISS"
            print("  \(mark) \(pad(entry.label, 34)) symbol=\(symbol)")
            if !resolved { missing.append("\(entry.label): \(symbol)") }
        }

        // decoy: 存在しない名前が本当に nil になることを確かめる。これが無いと
        // 「NSImage が常に非 nil を返す環境」で検査が全緑のまま無力化する。
        let decoy = "this.symbol.does.not.exist.sstp.decoy"
        let decoyResolved = NSImage(systemSymbolName: decoy,
                                   accessibilityDescription: nil) != nil
        if decoyResolved {
            print("  FAIL decoy '\(decoy)' が解決した — この検査は無力化されている")
            return false
        }
        print("  OK   decoy が nil になった（検査は実際に効いている）")

        guard missing.isEmpty else {
            print("  FAIL 解決できない symbol \(missing.count) 件:")
            for m in missing { print("       - \(m)") }
            print("  → UIState.swift は凍結面なのでこちらでは直さない。リードへ報告する。")
            return false
        }
        print("  OK   \(symbols.count) 件すべて解決した")
        return true
    }

    private static func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
    }
}
