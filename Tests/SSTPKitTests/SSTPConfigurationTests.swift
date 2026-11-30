// SSTPConfigurationTests.swift — SSTPKit の公開構成と、provider が読む providerConfiguration の契約。
//
// ★ アプリ側（SSTPKit）が書くキーと、provider（SSTPTunnelKit）が読むキーがずれると、
//   接続は「構成が不正」か、もっと悪いと既定値（vpn-subnet 等）で黙って動く。
//   だから書いた辞書を **provider と同じ SSTPCore の関数**で読み戻して確かめる（parity）。
// ★ providerConfiguration は平文の plist。秘密が入らないことをキー集合の完全一致で固定する。

import Foundation
import XCTest
import SSTPCore
import SSTPKeychain
@testable import SSTPKit

final class SSTPConfigurationTests: XCTestCase {

    private func config(routing: SSTPConfiguration.Routing = .assignedSubnet,
                        dns: SSTPConfiguration.SplitDNS? = nil) -> SSTPConfiguration {
        SSTPConfiguration(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!,
                          displayName: "Test", host: "vpn.example.test", port: 443,
                          serverName: nil, username: "synthetic-user",
                          routing: routing, dns: dns)
    }

    // MARK: - providerConfiguration の契約

    func testProviderConfigurationKeysArePinnedExactlyAndCarryNoSecret() throws {
        let conf = try config().providerConfiguration()
        XCTAssertEqual(Set(conf.keys), ["host", "port", "sni", "auth", "routes", "profileID",
                                        CredentialStrategy.configurationKey,
                                        TunnelReconnectPlanner.configurationKey])
        XCTAssertEqual(conf[TunnelReconnectPlanner.configurationKey] as? Bool, true,
                       "SDK の既定は provider 内の自動再接続あり")
        var off = config()
        off.autoReconnect = false
        XCTAssertFalse(TunnelReconnectPlanner.isEnabled(in: try off.providerConfiguration()))
        XCTAssertEqual(conf["host"] as? String, "vpn.example.test")
        XCTAssertEqual((conf["port"] as? NSNumber)?.intValue, 443)
        XCTAssertEqual(conf["sni"] as? String, "vpn.example.test", "SNI の既定は host")
        XCTAssertEqual(conf["auth"] as? String, "mschapv2")
        XCTAssertEqual(conf["profileID"] as? String, "00000000-0000-0000-0000-0000000000AA")
        // username も providerConfiguration には載せない（keychain の参照先が持つ）。
        XCTAssertFalse(conf.values.contains { ($0 as? String) == "synthetic-user" })
    }

    /// provider は keychain-reference lane を**明示**されたときだけ受け付ける。
    func testTheCredentialLaneResolvesExplicitlyToKeychainReference() throws {
        let resolution = CredentialStrategy.resolve(configuration: try config().providerConfiguration())
        XCTAssertEqual(resolution.strategy, .keychainReference)
        XCTAssertTrue(resolution.wasExplicit)
    }

    func testExplicitServerNameIsUsedForSNI() throws {
        var c = config()
        c.serverName = "relay.example.test"
        XCTAssertEqual(try c.providerConfiguration()["sni"] as? String, "relay.example.test")
    }

    func testRoutingModesRoundTripThroughTheProviderParser() throws {
        XCTAssertEqual(try TunnelNetworkPlan.source(for: config(routing: .assignedSubnet).providerConfiguration()),
                       .mode(.vpnSubnet))
        XCTAssertEqual(try TunnelNetworkPlan.source(for: config(routing: .full).providerConfiguration()),
                       .mode(.all))
        let custom = try config(routing: .custom(included: ["10.255.0.0/16", "172.16.1.10"],
                                                 excluded: ["10.255.9.0/24"]),
                                dns: .init(matchDomains: ["ovc.example"], servers: ["10.255.170.254"]))
            .providerConfiguration()
        guard case .custom(let plan) = try TunnelNetworkPlan.source(for: custom) else {
            return XCTFail("custom として読まれない")
        }
        XCTAssertEqual(plan.included.map(\.cidr), ["10.255.0.0/16", "172.16.1.10/32"])
        XCTAssertEqual(plan.excluded.map(\.cidr), ["10.255.9.0/24"])
        XCTAssertEqual(plan.matchDomains, ["ovc.example"])
        XCTAssertEqual(plan.dnsServers, ["10.255.170.254"])
    }

    // MARK: - 検証（保存前に拒否する）

    func testInvalidConfigurationsAreRefusedBeforeSaving() {
        var c = config()
        c.host = "  "
        XCTAssertThrowsError(try c.validate()) { XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .emptyHost) }
        c = config(); c.port = 0
        XCTAssertThrowsError(try c.validate()) { XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .portOutOfRange(0)) }
        c = config(); c.port = 65536
        XCTAssertThrowsError(try c.validate()) { XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .portOutOfRange(65536)) }
        c = config(); c.username = ""
        XCTAssertThrowsError(try c.validate()) { XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .emptyUsername) }
    }

    /// custom の経路の誤りは provider と同じ規則（CustomRoutePlan）で拒否する。
    func testCustomRoutingErrorsUseTheProviderRules() {
        XCTAssertThrowsError(try config(routing: .custom(included: [], excluded: [])).validate()) {
            XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .routing(.emptyIncludedRoutes))
        }
        XCTAssertThrowsError(try config(routing: .custom(included: ["0.0.0.0/0"], excluded: [])).validate()) {
            XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .routing(.defaultRouteNotAllowed))
        }
        XCTAssertThrowsError(try config(routing: .custom(included: ["10.1.0.0/16"], excluded: []),
                                        dns: .init(matchDomains: ["ovc.example"], servers: ["8.8.8.8"])).validate()) {
            XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .routing(.dnsServerNotRouted("8.8.8.8")))
        }
    }

    /// Split DNS は custom の経路でしか意味を持たない（他のモードの DNS 規則は固定）。
    func testSplitDNSWithoutCustomRoutingIsRefused() {
        XCTAssertThrowsError(try config(routing: .assignedSubnet,
                                        dns: .init(matchDomains: ["ovc.example"], servers: [])).validate()) {
            XCTAssertEqual($0 as? SSTPConfiguration.ValidationError, .splitDNSRequiresCustomRouting)
        }
    }

    func testProviderConfigurationRefusesAnInvalidConfiguration() {
        var c = config()
        c.host = ""
        XCTAssertThrowsError(try c.providerConfiguration())
    }

    func testConfigurationIsCodable() throws {
        let original = config(routing: .custom(included: ["10.0.0.0/8"], excluded: []),
                              dns: .init(matchDomains: ["ovc.example"], servers: []))
        let decoded = try JSONDecoder().decode(SSTPConfiguration.self,
                                               from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }

    // MARK: - 環境（ホストアプリの識別子）

    func testEnvironmentRefusesEmptyIdentifiers() {
        XCTAssertThrowsError(try SSTPEnvironment(providerBundleIdentifier: "", keychainAccessGroup: "T.g",
                                                 keychainService: "s"))
        XCTAssertThrowsError(try SSTPEnvironment(providerBundleIdentifier: "a.b.tunnel", keychainAccessGroup: " ",
                                                 keychainService: "s"))
        XCTAssertThrowsError(try SSTPEnvironment(providerBundleIdentifier: "a.b.tunnel", keychainAccessGroup: "T.g",
                                                 keychainService: ""))
        XCTAssertNoThrow(try SSTPEnvironment(providerBundleIdentifier: "a.b.tunnel", keychainAccessGroup: "T.g",
                                             keychainService: "s"))
    }

    func testEnvironmentKeychainScopeUsesTheInjectedIdentifiers() throws {
        let env = try SSTPEnvironment(providerBundleIdentifier: "a.b.tunnel", keychainAccessGroup: "TEST.g",
                                      keychainService: "test.svc")
        XCTAssertEqual(env.keychainScope.accessGroup, "TEST.g")
        XCTAssertEqual(env.keychainScope.service, "test.svc")
    }

    func testEnvironmentFromInfoDictionaryUsesTheSharedKeysAndRefusesUnexpandedValues() throws {
        let env = try SSTPEnvironment(infoDictionary: [
            "SSTPTunnelBundleIdentifier": "a.b.tunnel",
            KeychainScope.infoAccessGroupKey: "TEST.g",
            KeychainScope.infoServiceKey: "test.svc",
        ])
        XCTAssertEqual(env.providerBundleIdentifier, "a.b.tunnel")
        XCTAssertEqual(env.keychainScope.accessGroup, "TEST.g")
        XCTAssertThrowsError(try SSTPEnvironment(infoDictionary: [
            "SSTPTunnelBundleIdentifier": "a.b.tunnel",
            KeychainScope.infoAccessGroupKey: "$(AppIdentifierPrefix)x",
            KeychainScope.infoServiceKey: "test.svc",
        ]))
        XCTAssertThrowsError(try SSTPEnvironment(infoDictionary: nil))
    }

    /// autoReconnect を足す前に書かれた JSON も読める（既定は true）。
    func testJSONWithoutAutoReconnectStillDecodes() throws {
        let legacy = Data("""
        {"id":"00000000-0000-0000-0000-0000000000AA","displayName":"T","host":"vpn.example.test",
         "port":443,"username":"u","routing":{"assignedSubnet":{}}}
        """.utf8)
        let decoded = try JSONDecoder().decode(SSTPConfiguration.self, from: legacy)
        XCTAssertTrue(decoded.autoReconnect)
        XCTAssertEqual(decoded.host, "vpn.example.test")
    }
}
