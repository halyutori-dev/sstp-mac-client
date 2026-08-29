// RouteScopePresentationTests.swift — ★「セッション確立（未ルーティング）」の置き換え。
//
// 何が問題だったか（利用者の指摘、2026-08-29）:
//   経路を「VPN 内部のみ」にした健全なセッションを、UI は
//   「セッション確立（未ルーティング）」＋ 警告色 ＋ 破損を示すアイコンで描いていた。
//   全通信をトンネルへ通さない構成は**利用者が望んで選ぶ正常な構成**なので、
//   これは「動いているものを壊れているように見せる」嘘だった。
//   （逆向きの嘘 —「通っていないのに接続済み」— を塞いだ結果の行き過ぎ。）
//
// 置き換えた不変条件:
//   1. 見出しは**必ず経路の範囲を含む**（「すべて」/「10.255.0.0/16 のみ」/「経路なし」）。
//      範囲を書かない見出しは、どこまで守られているかを隠す。
//   2. 範囲が「すべて」でないときに「すべて」と読める見出しにしてはならない（過大主張）。
//   3. 範囲が all / subnet のときは**警告色を出さない**（正常な構成だから）。
//   4. 範囲が none のときだけ警告する（トンネルはあるが何も通らない = 診断用）。
//   5. アイコンは範囲ごとに嘘をつかない。
//
// 検出器そのものを decoy で検査する（定数 [] を返す実装に退行したら落ちる）。

import XCTest
import SSTPCore
@testable import SSTPUI

final class RouteScopePresentationTests: XCTestCase {

    static let subnet = RouteScope.subnet(cidr: "10.255.0.0/16")

    static var allScopes: [RouteScope] { [.all, subnet, .noRoutes] }

    // MARK: - 検出器

    /// 経路の範囲に対する表示が守るべき条件。破っている条件を返す（空なら正直）。
    static func violations(_ p: TunnelPresentation, scope: RouteScope) -> [String] {
        var v: [String] = []
        let label = scope.label
        if !p.title.contains(label) {
            v.append("見出しに経路の範囲『\(label)』が無い")
        }
        if scope != .all, p.title.contains(RouteScope.all.label) {
            v.append("範囲が『\(label)』なのに見出しが『\(RouteScope.all.label)』と読める")
        }
        switch scope {
        case .all, .subnet:
            if p.warns { v.append("正常な構成なのに警告色が出ている") }
        case .noRoutes:
            if !p.warns { v.append("何も通らない構成なのに警告色が出ていない") }
        }
        if !p.actionEnabled { v.append("切断できない") }
        return v
    }

    // MARK: - 1. ★本体: 3 つの範囲すべて、死活 4 値すべてで成り立つ

    func testEveryRouteScopeIsPresentedWithItsOwnRangeAndWithoutFalseAlarm() {
        XCTAssertEqual(LivenessBadge.allCases.count, 4, "死活バッジの数が変わった")
        for scope in Self.allScopes {
            for badge in LivenessBadge.allCases where badge != .noResponse {
                let p = TunnelCopy.present(UIFixtures.established(scope: scope, liveness: badge))
                XCTAssertEqual(Self.violations(p, scope: scope), [],
                               "scope=\(scope) / liveness=\(badge): title=\(p.title) "
                               + "detail=\(p.detail) warns=\(p.warns)")
            }
        }
    }

    /// 応答途絶は範囲に関係なく警告する（これは元から正しい）。
    func testNoResponseWarnsRegardlessOfTheRouteScope() {
        for scope in Self.allScopes {
            let p = TunnelCopy.present(UIFixtures.established(scope: scope,
                                                              liveness: .noResponse))
            XCTAssertTrue(p.warns, "scope=\(scope) で応答途絶が警告になっていない")
        }
    }

    // MARK: - 2. 利用者が要求した具体的な文言

    /// 「セッション確立（すべて）」と「セッション確立（10.255.0.0/16 のみ）」。
    func testTheTitlesReadTheWayTheUserAskedFor() {
        XCTAssertEqual(TunnelCopy.present(UIFixtures.established(scope: .all)).title,
                       "セッション確立（すべて）")
        XCTAssertEqual(TunnelCopy.present(UIFixtures.established(scope: Self.subnet)).title,
                       "セッション確立（10.255.0.0/16 のみ）")
        XCTAssertEqual(TunnelCopy.present(UIFixtures.established(scope: .noRoutes)).title,
                       "セッション確立（経路なし）")
    }

    /// ★ 旧文言が復活していないこと。「未ルーティング」は、正常な構成を
    ///   異常に見せていた語なので、どの範囲の見出しにも現れてはならない。
    func testTheOldUnroutedMarkerIsGoneFromEveryTitle() {
        for scope in Self.allScopes {
            for badge in LivenessBadge.allCases {
                let p = TunnelCopy.present(UIFixtures.established(scope: scope, liveness: badge))
                XCTAssertFalse(p.title.contains("未ルーティング"),
                               "旧文言が復活している: \(p.title)")
            }
        }
    }

    /// subnet の見出しには**実際の範囲の文字列がそのまま**入る
    /// （「一部」のような曖昧語で置き換えたら、どこが通るのか分からない）。
    func testTheSubnetTitleCarriesTheActualCIDR() {
        for cidr in ["10.255.0.0/16", "192.168.0.0/16"] {
            let p = TunnelCopy.present(
                UIFixtures.established(scope: .subnet(cidr: cidr)))
            XCTAssertTrue(p.title.contains(cidr), "範囲 \(cidr) が見出しに無い: \(p.title)")
        }
    }

    // MARK: - 3. アイコン

    /// 正常な 2 つ（all / subnet）は**同じ健全なアイコン**でよい（どちらも正常だから）。
    /// none だけは違う（何も通らないので、同じ錠で描くと嘘になる）。
    func testTheIconMarksOnlyTheCaseWhereNothingPasses() {
        let all = TunnelCopy.present(UIFixtures.established(scope: .all)).symbol
        let subnet = TunnelCopy.present(UIFixtures.established(scope: Self.subnet)).symbol
        let none = TunnelCopy.present(UIFixtures.established(scope: .noRoutes)).symbol
        XCTAssertEqual(all, subnet, "正常な 2 構成が別のアイコンで描かれている")
        XCTAssertNotEqual(all, none, "何も通らない構成が健全なアイコンで描かれている")
        for s in [all, subnet, none] { XCTAssertFalse(s.isEmpty) }
    }

    // MARK: - 4. 詳細行

    /// 詳細は**何が通るのか**を書く。all は「すべて」、subnet は範囲、none は
    /// 「どれも通らない」。曖昧なままにすると、経路の設定を確認しに行けない。
    func testTheDetailSaysWhatActuallyPasses() {
        let all = TunnelCopy.present(UIFixtures.established(scope: .all)).detail
        XCTAssertTrue(all.contains("すべて"), all)

        let subnet = TunnelCopy.present(UIFixtures.established(scope: Self.subnet)).detail
        XCTAssertTrue(subnet.contains("10.255.0.0/16"), subnet)

        let none = TunnelCopy.present(UIFixtures.established(scope: .noRoutes)).detail
        XCTAssertTrue(none.contains("通りません") || none.contains("通っていません"), none)
    }

    /// 範囲の説明は**原因を拡張の不在に帰さない**（2026-08-29 に直した誤りの再発防止）。
    func testNoScopeExplanationBlamesAMissingNetworkExtension() {
        for scope in Self.allScopes {
            let detail = TunnelCopy.present(UIFixtures.established(scope: scope)).detail
            XCTAssertFalse(detail.contains("NetworkExtension"),
                           "scope=\(scope) の説明が原因を拡張の不在に帰している: \(detail)")
            for phrase in ["ありません", "必要です", "未インストール"] {
                XCTAssertFalse(detail.contains(phrase),
                               "scope=\(scope): 「\(phrase)」は拡張が無い時代の言い回し: \(detail)")
            }
        }
    }

    // MARK: - 5. decoy（検出器の検出力を常設で確認する）

    /// subnet 構成を「すべて」と読める見出しで描く = 過大主張。検出器が捕まえること。
    func testTheDetectorCatchesAnOverclaimingTitle() {
        let liar = TunnelPresentation(title: "セッション確立（\(RouteScope.all.label)）",
                                      detail: "アドレス \(UIFixtures.address)",
                                      symbol: "lock.fill", actionTitle: "切断",
                                      actionEnabled: true, warns: false)
        let v = Self.violations(liar, scope: Self.subnet)
        XCTAssertTrue(v.contains { $0.contains("と読める") }, "\(v)")
        XCTAssertTrue(v.contains { $0.contains("範囲") }, "\(v)")
    }

    /// 正常な subnet 構成に警告色を出す = 利用者が報告した元の欠陥。
    /// **この decoy が落ちなくなったら、欠陥が戻っている。**
    func testTheDetectorCatchesTheOriginalDefectOfWarningOnAHealthySubnetSession() {
        let overCautious = TunnelPresentation(
            title: "セッション確立（\(Self.subnet.label)）",
            detail: "アドレス \(UIFixtures.address)",
            symbol: "lock.trianglebadge.exclamationmark", actionTitle: "切断",
            actionEnabled: true, warns: true)
        let v = Self.violations(overCautious, scope: Self.subnet)
        XCTAssertEqual(v, ["正常な構成なのに警告色が出ている"], "\(v)")
    }

    /// none 構成を無警告で描く = 「何も通らないのに守られているように見える」。
    func testTheDetectorCatchesASilentNoRouteSession() {
        let quiet = TunnelPresentation(title: "セッション確立（\(RouteScope.noRoutes.label)）",
                                       detail: "アドレス \(UIFixtures.address)",
                                       symbol: "lock.fill", actionTitle: "切断",
                                       actionEnabled: true, warns: false)
        let v = Self.violations(quiet, scope: .noRoutes)
        XCTAssertEqual(v, ["何も通らない構成なのに警告色が出ていない"], "\(v)")
    }

    // MARK: - 6. ラベルの健全性

    func testTheScopeLabelsAreNonEmptyAndPairwiseDistinct() {
        let labels = Self.allScopes.map(\.label)
        for l in labels { XCTAssertFalse(l.isEmpty) }
        XCTAssertEqual(Set(labels).count, labels.count, "範囲のラベルが重複している: \(labels)")
    }

    /// `carriesAllTraffic` は「全通信がトンネルを通る」の唯一の判定。
    /// ここが subnet で true になると、他の判断がすべて狂う。
    func testCarriesAllTrafficIsTrueOnlyForTheAllScope() {
        XCTAssertTrue(RouteScope.all.carriesAllTraffic)
        XCTAssertFalse(Self.subnet.carriesAllTraffic)
        XCTAssertFalse(RouteScope.noRoutes.carriesAllTraffic)
    }

    /// モード文字列 + 払い出しアドレスから範囲を組む経路。
    /// アドレスが取れていないのに subnet を名乗らないこと（範囲を捏造しない）。
    func testScopeIsBuiltFromTheModeAndTheAssignedAddressWithoutInventingARange() {
        XCTAssertEqual(RouteScope(mode: "all", assignedAddress: "10.255.0.16"), .all)
        XCTAssertEqual(RouteScope(mode: "all", assignedAddress: nil), .all)
        XCTAssertEqual(RouteScope(mode: "none", assignedAddress: "10.255.0.16"), .noRoutes)
        XCTAssertEqual(RouteScope(mode: "vpn-subnet", assignedAddress: "10.255.0.16"),
                       .subnet(cidr: "10.255.0.0/16"))
        // アドレスが未知なら「範囲不明」を名乗る — 適当な CIDR を出さない。
        XCTAssertEqual(RouteScope(mode: "vpn-subnet", assignedAddress: nil),
                       .subnet(cidr: RouteScope.unknownRange))
        XCTAssertEqual(RouteScope(mode: "vpn-subnet", assignedAddress: "garbage"),
                       .subnet(cidr: RouteScope.unknownRange))
        // 未知のモードは fail-closed で subnet 側（全通信を吸わない）。
        XCTAssertEqual(RouteScope(mode: "banana", assignedAddress: "10.255.0.16"),
                       .subnet(cidr: "10.255.0.0/16"))
    }
}

// MARK: - 7. IPv6 が対象外である事実（2026-08-30、利用者が「制限として残す」と決めた）

extension RouteScopePresentationTests {

    /// ★ `all` を選んでも IPv6 は通らない。**書かないと過大主張になる。**
    ///
    /// 「すべて」は経路の設定としては正しい語（IPv4 の既定経路をトンネルへ差している）。
    /// しかし利用者が読んで期待するのは「この Mac の通信が全部守られる」であり、
    /// IPv6 の宛先がある環境ではその通信は物理インターフェースから出ていく。
    /// この 1 文が、見出しの「すべて」を正直な範囲に絞っている。
    func testTheAllScopeExplanationStatesThatIPv6IsNotCarried() {
        let text = TunnelCopy.scopeExplanation(.all)
        XCTAssertTrue(text.contains("IPv6"), "IPv6 が対象外である事実が無い: \(text)")
        XCTAssertTrue(text.contains("通りません") || text.contains("通らない"),
                      "IPv6 が通らないことが書かれていない: \(text)")
        XCTAssertFalse(TunnelCopy.ipv6Caveat.isEmpty)
    }

    /// 「すべて」と書くなら IPv4 に限定した語であることが読めること。
    /// 裸の「すべての通信」は嘘になる。
    func testTheAllScopeExplanationScopesItsClaimToIPv4() {
        let text = TunnelCopy.scopeExplanation(.all)
        XCTAssertTrue(text.contains("IPv4"),
                      "何が「すべて」なのかが IPv4 に限定されていない: \(text)")
    }

    /// 実装が本当に IPv6 を拒否していること（文言と実装が食い違わないように）。
    /// 文言だけ直して実装が変わる／実装だけ変わって文言が残る、の両方を止める。
    func testTheImplementationActuallyRefusesIPv6SoTheCaveatIsTrue() {
        XCTAssertTrue(LCP.refusedProtocols.contains(PPPProtocol.ipv6cp),
                      "IPV6CP を拒否していないのに、説明は IPv6 が通らないと言っている")
        XCTAssertTrue(LCP.refusedProtocols.contains(PPPProtocol.ipv6))
        XCTAssertFalse(LCP.deliverableProtocols.contains(PPPProtocol.ipv6),
                       "IPv6 を配送対象にしているのに、説明は通らないと言っている")
    }
}
