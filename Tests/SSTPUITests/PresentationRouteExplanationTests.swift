// PresentationRouteExplanationTests.swift — 計画 B WP19 段 5（経路の説明）。
//
// 主画面「経路」の説明文と警告色を 1 つの表示型で固定する。**特性化テスト**: 期待値は
// WP19 前の `MainWindowView` の 2 つの判断を写したもの。
//   * 文言: `switch RoutePlan.Mode.resolve(coordinator.routesMode)`
//   * 色:   `coordinator.routesMode == RoutePlan.Mode.all.rawValue ? .orange : .secondary`
// 2 つは別々の式（片方は resolve 後、片方は生の文字列）だったので、壊れた値・未知の値でも
// 同じ答えになることを生の文字列の行で確かめる（`resolve` は未知を `vpnSubnet` に落とす）。

import XCTest
@testable import SSTPApp
@testable import SSTPCore

final class PresentationRouteExplanationTests: XCTestCase {

    static let allText = "⚠️ この Mac の通信すべてがトンネルを通り、DNS もトンネル側になります。"
    static let noneText = "経路を張りません。トンネルは上がりますが通信は通りません（配線の確認用）。"
    static let subnetText = "VPN 内部レンジ（払い出しアドレスの /16）だけがトンネルを通ります。"

    /// `switch` は網羅なので、経路の範囲が増えるとコンパイルエラーになる。
    static func expected(_ mode: RoutePlan.Mode) -> RouteExplanation {
        switch mode {
        case .all:       return RouteExplanation(text: allText, warns: true)
        case .none:      return RouteExplanation(text: noneText, warns: false)
        case .vpnSubnet: return RouteExplanation(text: subnetText, warns: false)
        }
    }

    func testEveryModeMatchesTheFormerMainWindow() {
        XCTAssertEqual(RoutePlan.Mode.allCases.count, 3, "経路の範囲が増減した（表を見直すこと）")
        for mode in RoutePlan.Mode.allCases {
            XCTAssertEqual(RouteExplanation(mode: mode), Self.expected(mode), "mode=\(mode.rawValue)")
        }
    }

    /// 生の文字列から view が作る経路（`resolve` → 表示型）が、旧 view の 2 つの式と
    /// 文言・色の両方で一致すること。未知・空・大文字違いを含む。
    func testTheResolvedExplanationAgreesWithTheFormerRawColourDecision() {
        let raws = ["all", "none", "vpn-subnet", "", "ALL", "all ", "garbage"]
        for raw in raws {
            let p = RouteExplanation(mode: RoutePlan.Mode.resolve(raw))
            XCTAssertEqual(p.warns, raw == RoutePlan.Mode.all.rawValue,
                           "色の判断が旧 view と違う: \"\(raw)\"")
            XCTAssertEqual(p, Self.expected(RoutePlan.Mode.resolve(raw)), "raw=\"\(raw)\"")
        }
        XCTAssertEqual(raws.filter { RouteExplanation(mode: RoutePlan.Mode.resolve($0)).warns }, ["all"],
                       "警告するのは全通信をトンネルへ通す 1 値だけ")
    }
}
