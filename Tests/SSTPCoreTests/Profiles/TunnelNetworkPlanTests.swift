// TunnelNetworkPlanTests.swift — utun に載せる経路と DNS の**唯一の導出**（SDK 計画 §9.3 / §9.4）。
//
// ★ 以前は provider（`PacketTunnelProvider.handle`）の中に手書きの switch があり、
//   単体テストできなかった。導出を SSTPCore の純関数へ移し、provider は NE の型へ
//   写すだけにする。既存 3 モード（all / vpn-subnet / none）の振る舞いはここで固定し、
//   移設で変わっていないことを示す（実測で決まった DNS の規則を含む）。

import XCTest
@testable import SSTPCore

final class TunnelNetworkPlanTests: XCTestCase {

    private let address = "10.255.0.16"
    private let offered = ["10.255.170.254"]

    private func plan(_ conf: [String: Any], offered: [String]? = nil) throws -> TunnelNetworkPlan {
        try TunnelNetworkPlan.make(source: try TunnelNetworkPlan.source(for: conf),
                                   assignedAddress: address, offeredDNS: offered ?? self.offered)
    }

    // MARK: - 既存 3 モード（移設前と同じ振る舞い）

    /// routes=all: 既定経路をトンネルへ。LAN のリゾルバに届かなくなるので
    /// トンネルの DNS を全ドメイン（matchDomains = [""]）で使う（実測で決まった規則）。
    func testAllRoutesEverythingAndTakesDNSForAllDomains() throws {
        let p = try plan(["routes": "all"])
        XCTAssertEqual(p.included, [.defaultRoute])
        XCTAssertTrue(p.included[0].isDefault)
        XCTAssertEqual(p.excluded, [])
        XCTAssertEqual(p.dns, TunnelNetworkPlan.DNS(servers: offered, matchDomains: [""]))
        XCTAssertEqual(p.label, "all")
    }

    func testAllWithoutOfferedDNSDoesNotInventAResolver() throws {
        XCTAssertNil(try plan(["routes": "all"], offered: []).dns)
    }

    /// routes=vpn-subnet（既定）: 払い出しアドレスの /16 だけ。DNS は奪わない。
    func testVPNSubnetRoutesTheAssignedSlash16AndLeavesDNSAlone() throws {
        for conf: [String: Any] in [["routes": "vpn-subnet"], [:], ["routes": "unknown-mode"]] {
            let p = try plan(conf)
            XCTAssertEqual(p.included.map(\.cidr), ["10.255.0.0/16"], "\(conf)")
            XCTAssertNil(p.dns, "vpn-subnet で DNS を奪っている")
            XCTAssertEqual(p.label, "vpn-subnet")
        }
    }

    func testVPNSubnetWithAMalformedAddressRoutesNothingRatherThanGuessing() throws {
        let p = try TunnelNetworkPlan.make(source: .mode(.vpnSubnet), assignedAddress: "bogus",
                                           offeredDNS: offered)
        XCTAssertEqual(p.included, [])
    }

    func testNoneRoutesNothingAndLeavesDNSAlone() throws {
        let p = try plan(["routes": "none"])
        XCTAssertEqual(p.included, [])
        XCTAssertNil(p.dns)
    }

    // MARK: - custom（SDK の Split Tunnel / Split DNS）

    func testCustomUsesTheConfiguredRoutesAndSplitDNS() throws {
        let p = try plan(["routes": "custom",
                          "includedRoutes": ["10.255.0.0/16", "172.16.1.10"],
                          "excludedRoutes": ["10.255.9.0/24"],
                          "dnsMatchDomains": ["ovc.example"]])
        XCTAssertEqual(p.included.map(\.cidr), ["10.255.0.0/16", "172.16.1.10/32"])
        XCTAssertEqual(p.included.map(\.mask), ["255.255.0.0", "255.255.255.255"])
        XCTAssertEqual(p.excluded.map(\.cidr), ["10.255.9.0/24"])
        XCTAssertEqual(p.dns, TunnelNetworkPlan.DNS(servers: offered, matchDomains: ["ovc.example"]))
        XCTAssertFalse(p.dns?.matchDomains.contains("") ?? true, "custom で全ドメインを奪っている")
        XCTAssertEqual(p.label, "custom")
    }

    func testCustomWithoutDomainsLeavesDNSAlone() throws {
        XCTAssertNil(try plan(["routes": "custom", "includedRoutes": ["10.255.0.0/16"]]).dns)
    }

    /// 構成の誤りは IPCP より前（`source(for:)`）で検出する。サーバへ接続してから
    /// 壊れた構成に気づくと、認証まで済ませた後で落ちることになる。
    func testCustomConfigurationErrorsSurfaceBeforeConnecting() {
        XCTAssertThrowsError(try TunnelNetworkPlan.source(for: ["routes": "custom"])) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .emptyIncludedRoutes)
        }
    }

    /// IPCP で受け取った DNS が custom の経路外なら、設定を適用しない（throw）。
    func testCustomRefusesAnOfferedResolverOutsideTheTunnel() throws {
        let source = try TunnelNetworkPlan.source(for: ["routes": "custom",
                                                        "includedRoutes": ["10.1.0.0/16"],
                                                        "dnsMatchDomains": ["ovc.example"]])
        XCTAssertThrowsError(try TunnelNetworkPlan.make(source: source, assignedAddress: address,
                                                        offeredDNS: offered)) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServerNotRouted("10.255.170.254"))
        }
    }

    func testDefaultRouteValues() {
        XCTAssertEqual(TunnelNetworkPlan.Route.defaultRoute.network, "0.0.0.0")
        XCTAssertEqual(TunnelNetworkPlan.Route.defaultRoute.mask, "0.0.0.0")
        XCTAssertEqual(TunnelNetworkPlan.Route.defaultRoute.cidr, "0.0.0.0/0")
    }

    /// custom 用のキーがあるのに `routes` が "custom" でない（綴り違い・大文字など）構成は、
    /// 黙って vpn-subnet で動かさず拒否する。
    func testCustomKeysWithoutTheCustomModeAreRefused() {
        for routes in ["custom ", "Custom", "vpn-subnet", "all"] {
            XCTAssertThrowsError(try TunnelNetworkPlan.source(for: ["routes": routes,
                                                                    "includedRoutes": ["10.0.0.0/8"]]),
                                 routes) {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure, .customKeysWithoutCustomMode)
            }
        }
        XCTAssertThrowsError(try TunnelNetworkPlan.source(for: ["dnsMatchDomains": ["ovc.example"]]))
        XCTAssertEqual(try TunnelNetworkPlan.source(for: ["routes": "vpn-subnet", "host": "x"]), .mode(.vpnSubnet))
    }
}
