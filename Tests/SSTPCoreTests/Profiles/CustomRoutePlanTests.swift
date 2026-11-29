// CustomRoutePlanTests.swift — 宛先 CIDR 指定の Split Tunnel と Split DNS（SDK 計画 §9.3 / §9.4）。
//
// ★ 既存の `RoutePlan.Mode`（all / vpn-subnet / none）は macOS の画面が列挙している
//   （`RoutePlan.Mode.allCases.count == 3` を UI の pin が固定）。CIDR 指定はそこへ
//   case を足さず、`routes = "custom"` のときだけ有効になる別の導出として置く。
//   旧 provider は "custom" を知らないので `Mode.resolve` で vpn-subnet に倒れる
//   （fail-closed。全経路へは倒れない）。
// ★ 構成は providerConfiguration（ただの plist）から来るので、型違い・空・巨大な
//   入力を**すべて名指しで拒否**する。黙って一部だけ使うと「画面の範囲」と
//   「実際の経路」がずれる。

import XCTest
@testable import SSTPCore

final class CustomRoutePlanTests: XCTestCase {

    private func conf(_ included: Any?, excluded: Any? = nil,
                      dnsServers: Any? = nil, domains: Any? = nil) -> [String: Any] {
        var c: [String: Any] = ["routes": CustomRoutePlan.modeValue]
        if let included { c[CustomRoutePlan.includedRoutesKey] = included }
        if let excluded { c[CustomRoutePlan.excludedRoutesKey] = excluded }
        if let dnsServers { c[CustomRoutePlan.dnsServersKey] = dnsServers }
        if let domains { c[CustomRoutePlan.dnsMatchDomainsKey] = domains }
        return c
    }

    // MARK: - 要求の判定

    func testOnlyTheCustomModeValueRequestsThisPlan() {
        XCTAssertTrue(CustomRoutePlan.isRequested(conf(["10.0.0.0/8"])))
        XCTAssertFalse(CustomRoutePlan.isRequested(["routes": "vpn-subnet"]))
        XCTAssertFalse(CustomRoutePlan.isRequested(["routes": "all"]))
        XCTAssertFalse(CustomRoutePlan.isRequested([:]))
        // 旧 provider との互換: "custom" は既存の 3 モードのどれでもなく、
        // 旧 provider の `Mode.resolve` は vpn-subnet に倒れる（全経路にはならない）。
        XCTAssertNil(RoutePlan.Mode(rawValue: CustomRoutePlan.modeValue))
        XCTAssertEqual(RoutePlan.Mode.resolve(CustomRoutePlan.modeValue), .vpnSubnet)
    }

    // MARK: - CIDR の解析

    func testCIDRParsingCanonicalizesHostBitsAndAcceptsBareAddressesAsHostRoutes() throws {
        XCTAssertEqual(IPv4CIDR("10.255.0.16/16")?.cidr, "10.255.0.0/16")
        XCTAssertEqual(IPv4CIDR("192.168.1.7")?.cidr, "192.168.1.7/32")
        XCTAssertEqual(IPv4CIDR(" 172.16.5.4/12 ")?.cidr, "172.16.0.0/12")
        let c = try XCTUnwrap(IPv4CIDR("10.255.0.0/16"))
        XCTAssertEqual(c.networkString, "10.255.0.0")
        XCTAssertEqual(c.maskString, "255.255.0.0")
        XCTAssertEqual(IPv4CIDR("1.2.3.4/1")?.maskString, "128.0.0.0")
    }

    func testMalformedCIDRsAreRefused() {
        for bad in ["", "10.0.0.0/", "10.0.0.0/33", "10.0.0.0/-1", "10.0.0/8", "10.0.0.256/8",
                    "a.b.c.d/8", "10.0.0.0/8/8", "::1/128", "10.0.0.0 /8", "010.0.0.0/8x",
                    "10.0.0.0/0x8", "1e1.0.0.0/8", "１０.0.0.0/8", "10.0.0.0/8\n", "10.0.0.0/+8",
                    "+10.0.0.0/8", "10.0.0.0/\u{00A0}8"] {
            XCTAssertNil(IPv4CIDR(bad), "不正な CIDR '\(bad)' を受け入れた")
        }
    }

    func testContainsUsesTheMask() throws {
        let c = try XCTUnwrap(IPv4CIDR("10.255.0.0/16"))
        XCTAssertTrue(c.contains("10.255.170.254"))
        XCTAssertFalse(c.contains("10.254.0.1"))
        XCTAssertFalse(c.contains("not-an-ip"))
    }

    // MARK: - 構成の解析（成功）

    func testParsesSortsAndDeduplicatesRoutes() throws {
        let plan = try CustomRoutePlan.parse(conf(["10.255.0.0/16", "10.0.0.5", "10.255.3.3/16"],
                                                  excluded: ["10.255.9.0/24"]))
        XCTAssertEqual(plan.included.map(\.cidr), ["10.0.0.5/32", "10.255.0.0/16"])
        XCTAssertEqual(plan.excluded.map(\.cidr), ["10.255.9.0/24"])
        XCTAssertNil(try plan.dnsPlan(offered: ["10.255.170.254"]),
                     "matchDomains が無いのに DNS を奪っている")
    }

    func testSplitDNSUsesOfferedServersWhenNoneAreConfigured() throws {
        let plan = try CustomRoutePlan.parse(conf(["10.255.0.0/16"],
                                                  domains: ["OVC.Example.", "corp.example"]))
        XCTAssertEqual(plan.matchDomains, ["ovc.example", "corp.example"])
        let dns = try XCTUnwrap(try plan.dnsPlan(offered: ["10.255.170.254"]))
        XCTAssertEqual(dns.servers, ["10.255.170.254"])
        XCTAssertEqual(dns.matchDomains, ["ovc.example", "corp.example"])
    }

    func testConfiguredDNSServersWinOverOfferedOnes() throws {
        let plan = try CustomRoutePlan.parse(conf(["10.1.0.0/16"], dnsServers: ["10.1.0.53"],
                                                  domains: ["ovc.example"]))
        XCTAssertEqual(try plan.dnsPlan(offered: ["10.255.170.254"])?.servers, ["10.1.0.53"])
    }

    // MARK: - 構成の解析（拒否: fail-closed）

    func testMissingOrEmptyIncludedRoutesAreRefused() {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(nil))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .emptyIncludedRoutes)
        }
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf([String]()))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .emptyIncludedRoutes)
        }
    }

    func testWrongTypesAreRefusedRatherThanIgnored() {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf("10.0.0.0/8"))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .wrongType(key: CustomRoutePlan.includedRoutesKey))
        }
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf([10, 20]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .wrongType(key: CustomRoutePlan.includedRoutesKey))
        }
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: "ovc.example"))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .wrongType(key: CustomRoutePlan.dnsMatchDomainsKey))
        }
    }

    func testAnInvalidEntryRefusesTheWholePlan() {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8", "bogus"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure,
                           .invalidCIDR(key: CustomRoutePlan.includedRoutesKey, index: 1))
        }
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], excluded: ["x"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure,
                           .invalidCIDR(key: CustomRoutePlan.excludedRoutesKey, index: 0))
        }
    }

    /// 既定経路を「部分経路」として通すと、全通信がトンネルに吸われる。
    /// それは `routes = all` で明示する事柄なので、custom では拒否する。
    func testDefaultRouteIsRefusedInCustomMode() {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["0.0.0.0/0"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .defaultRouteNotAllowed)
        }
    }

    func testOversizedListsAreRefusedBeforeParsingEntries() {
        let many = Array(repeating: "10.0.0.1", count: CustomRoutePlan.maxEntries + 1)
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(many))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure,
                           .tooMany(key: CustomRoutePlan.includedRoutesKey, limit: CustomRoutePlan.maxEntries))
        }
    }

    func testInvalidDomainsAndServersAreRefused() {
        for bad in ["", ".", "a..b", "-a.example", "a_b.example", "exa mple", String(repeating: "a", count: 64) + ".x"] {
            XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: [bad])),
                                 "不正なドメイン '\(bad)' を受け入れた") {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure,
                               .invalidDomain(index: 0))
            }
        }
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], dnsServers: ["10.0.0"],
                                                            domains: ["ovc.example"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .invalidDNSServer(index: 0))
        }
    }

    /// DNS サーバがトンネルの経路の外にあると、問い合わせはトンネルを通らない
    /// （社内名が引けない／社内名の問い合わせが外へ漏れる）。黙って適用しない。
    func testDNSServersOutsideTheIncludedRoutesAreRefused() throws {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.1.0.0/16"], dnsServers: ["8.8.8.8"],
                                                            domains: ["ovc.example"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServerNotRouted("8.8.8.8"))
        }
        let plan = try CustomRoutePlan.parse(conf(["10.1.0.0/16"], domains: ["ovc.example"]))
        XCTAssertThrowsError(try plan.dnsPlan(offered: ["10.255.170.254"])) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServerNotRouted("10.255.170.254"))
        }
        XCTAssertThrowsError(try plan.dnsPlan(offered: [])) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .noDNSServer)
        }
    }

    /// 除外経路に含まれた DNS サーバも、トンネルを通らない。
    func testDNSServerInsideAnExcludedRouteIsRefused() {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.1.0.0/16"], excluded: ["10.1.0.0/24"],
                                                            dnsServers: ["10.1.0.53"],
                                                            domains: ["ovc.example"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServerNotRouted("10.1.0.53"))
        }
    }

    // MARK: - 監査 round 1 の指摘（a65b3c13）

    /// 先頭ゼロは 8 進として読む実装（inet_aton）があり、同じ文字列が別の網を指しうる。
    /// 解釈が割れる入力は受け付けない（CVE-2021-29921 と同類）。
    func testLeadingZerosAreRefusedInOctetsAndPrefix() {
        for bad in ["010.0.0.0/8", "10.0.0.0/08", "10.001.0.0/16", "0010.0.0.0/8", "10.0.0.00/32"] {
            XCTAssertNil(IPv4CIDR(bad), "解釈が割れる '\(bad)' を受け入れた")
        }
        XCTAssertNil(IPv4CIDR.parseAddress("010.1.0.53"))
        XCTAssertEqual(IPv4CIDR("0.0.0.0/0")?.cidr, "0.0.0.0/0", "単独の 0 は先頭ゼロではない")
        XCTAssertEqual(IPv4CIDR("10.0.0.0/0")?.prefixLength, 0)
    }

    /// 0.0.0.0/1 + 128.0.0.0/1 は既定経路と同じく全通信を吸う。custom では拒否する
    /// （全経路は routes=all で明示し、その場合の DNS 規則を通す）。
    func testIncludedSetsThatCoverAllOfIPv4AreRefused() {
        for routes in [["0.0.0.0/1", "128.0.0.0/1"],
                       ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/1"],
                       ["1.2.3.4/0"], ["0.0.0.0/1", "128.0.0.0/2", "192.0.0.0/2", "10.0.0.0/8"]] {
            XCTAssertThrowsError(try CustomRoutePlan.parse(conf(routes)), "\(routes)") {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure, .defaultRouteNotAllowed)
            }
        }
        XCTAssertNoThrow(try CustomRoutePlan.parse(conf(["0.0.0.0/1"])), "半分は全経路ではない")
        XCTAssertNoThrow(try CustomRoutePlan.parse(conf(["0.0.0.0/1", "128.0.0.0/2", "192.0.0.0/3"])))
    }

    /// 除外が含めた範囲を丸ごと覆うと「渡した範囲」と「実際の経路」がずれる。
    func testExcludedRoutesThatCoverAnIncludedRouteAreRefused() {
        for excluded in [["10.1.0.0/16"], ["10.0.0.0/8"], ["0.0.0.0/0"]] {
            XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.1.0.0/16"], excluded: excluded)),
                                 "\(excluded)") {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure, .excludedCoversIncluded("10.1.0.0/16"))
            }
        }
        XCTAssertNoThrow(try CustomRoutePlan.parse(conf(["10.1.0.0/16"], excluded: ["10.1.9.0/24"])))
    }

    func testDNSServersWithoutMatchDomainsAreRefusedRatherThanIgnored() {
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.1.0.0/16"], dnsServers: ["10.1.0.53"]))) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServersWithoutMatchDomains)
        }
    }

    func testDNSServersAreCanonicalizedAndDeduplicated() throws {
        let plan = try CustomRoutePlan.parse(conf(["10.1.0.0/16"], dnsServers: [" 10.1.0.53 ", "10.1.0.53"],
                                                  domains: ["ovc.example"]))
        XCTAssertEqual(plan.dnsServers, ["10.1.0.53"])
    }

    func testDNSPlanRefusesAMixOfRoutedAndUnroutedOfferedServers() throws {
        let plan = try CustomRoutePlan.parse(conf(["10.255.0.0/16"], excluded: ["10.255.9.0/24"],
                                                  domains: ["ovc.example"]))
        XCTAssertThrowsError(try plan.dnsPlan(offered: ["10.255.170.254", "192.168.8.1"])) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServerNotRouted("192.168.8.1"))
        }
        XCTAssertThrowsError(try plan.dnsPlan(offered: ["10.255.9.1"])) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .dnsServerNotRouted("10.255.9.1"))
        }
        XCTAssertThrowsError(try plan.dnsPlan(offered: ["010.255.0.1"])) {
            XCTAssertEqual($0 as? CustomRoutePlan.Failure, .invalidDNSServer(index: 0))
        }
    }

    /// 上限は要素の解析より**前**に効く: 不正な要素が 65 個あっても tooMany になる。
    func testTheCapAppliesBeforeElementParsingForEveryKey() {
        let junk = Array(repeating: "bogus", count: CustomRoutePlan.maxEntries + 1)
        for key in [CustomRoutePlan.includedRoutesKey, CustomRoutePlan.excludedRoutesKey,
                    CustomRoutePlan.dnsServersKey, CustomRoutePlan.dnsMatchDomainsKey] {
            var c = conf(["10.0.0.0/8"])
            c[key] = junk
            XCTAssertThrowsError(try CustomRoutePlan.parse(c), key) {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure,
                               .tooMany(key: key, limit: CustomRoutePlan.maxEntries))
            }
        }
        let exactly = (0..<CustomRoutePlan.maxEntries).map { "10.0.\($0).0/24" }
        XCTAssertEqual(try CustomRoutePlan.parse(conf(exactly)).included.count, CustomRoutePlan.maxEntries)
    }

    func testWrongTypesAreRefusedForEveryKeyAndElement() {
        for key in [CustomRoutePlan.excludedRoutesKey, CustomRoutePlan.dnsServersKey,
                    CustomRoutePlan.dnsMatchDomainsKey] {
            for value: Any in [NSNumber(value: 1), ["a": "b"], ["ok", 3] as [Any]] {
                var c = conf(["10.0.0.0/8"])
                c[key] = value
                XCTAssertThrowsError(try CustomRoutePlan.parse(c), "\(key)=\(value)") {
                    XCTAssertEqual($0 as? CustomRoutePlan.Failure, .wrongType(key: key))
                }
            }
        }
    }

    /// 非 ASCII は小文字化の**前に**拒否する（U+212A KELVIN SIGN は小文字化で ASCII の k になる）。
    func testNonASCIIDomainsAreRefusedBeforeNormalization() {
        for bad in ["caf\u{E9}.example", "\u{212A}orp.example", "ｏｖｃ.example", "ovc.example\n",
                    "\u{00A0}ovc.example"] {
            XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: [bad])),
                                 "'\(bad)' を受け入れた") {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure, .invalidDomain(index: 0))
            }
        }
    }

    func testDomainBoundaries() throws {
        let label63 = String(repeating: "a", count: 63)
        XCTAssertEqual(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: [label63 + ".x"])).matchDomains,
                       [label63 + ".x"])
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: ["a-.example"])))
        // 253 文字までは受け、254 文字は拒否する（末尾ドットは数えない）。
        let l = String(repeating: "a", count: 61)
        let d253 = [l, l, l, l].joined(separator: ".") + ".a"   // 61*4 + 3 + 2 = 249
        let ok = d253 + ".abc"                                   // 253
        XCTAssertEqual(ok.count, 253)
        XCTAssertNoThrow(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: [ok + "."])))
        XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.0.0.0/8"], domains: [ok + "d"])))
        XCTAssertEqual(try CustomRoutePlan.parse(conf(["10.0.0.0/8"],
                                                      domains: ["ovc.example", "OVC.example."])).matchDomains,
                       ["ovc.example"], "正規化後の重複を除いていない")
    }

    func testMasksAtTheBoundaries() {
        XCTAssertEqual(IPv4CIDR("1.2.3.4/32")?.maskString, "255.255.255.255")
        XCTAssertEqual(IPv4CIDR("1.2.3.4/0")?.maskString, "0.0.0.0")
        XCTAssertEqual(IPv4CIDR("1.2.3.4/0")?.networkString, "0.0.0.0")
        XCTAssertEqual(IPv4CIDR("255.255.255.255/31")?.cidr, "255.255.255.254/31")
    }

    // MARK: - 監査 round 2（a65b3c13）

    /// 除外の**和集合**が含めた範囲を覆う場合も拒否する（1 本ずつの比較では漏れる）。
    func testExcludedUnionsThatCoverAnIncludedRouteAreRefused() {
        for excluded in [["10.1.0.0/17", "10.1.128.0/17"],
                         ["10.1.0.0/17", "10.1.128.0/18", "10.1.192.0/18"],
                         ["10.1.0.0/17", "10.0.0.0/8"]] {
            XCTAssertThrowsError(try CustomRoutePlan.parse(conf(["10.1.0.0/16", "172.16.0.0/12"],
                                                                excluded: excluded)), "\(excluded)") {
                XCTAssertEqual($0 as? CustomRoutePlan.Failure, .excludedCoversIncluded("10.1.0.0/16"))
            }
        }
        // 一部だけの除外は受ける（3/4 を除外しても残りはトンネルを通る）。
        XCTAssertNoThrow(try CustomRoutePlan.parse(conf(["10.1.0.0/16"],
                                                        excluded: ["10.1.0.0/17", "10.1.128.0/18"])))
    }
}
