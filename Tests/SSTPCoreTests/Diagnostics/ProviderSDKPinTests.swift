// ProviderSDKPinTests.swift — SDK 化した provider の契約（SDK 計画 §6.2）。
//
// provider は NetworkExtension の実行環境が無いと動かないので、ソース走査で配線を固定する
// （このリポジトリの既存 pin と同じ手法）。
//   1. provider は `public final`。継承させない: Swift の async 版（`startTunnel(options:) async`
//      など）を override すると ObjC の実装が差し替わり、SDK の lifecycle と資格情報の検査を
//      迂回できる（監査 round 2 で実測）。ホストの appex は provider をそのまま使う。
//   2. keychain の scope は appex の**署名済み Info.plist** から読む（`KeychainScope.forProvider`）。
//      資格情報の解決は必ずその値を使う。
//   3. 経路と DNS の導出は `TunnelNetworkPlan`（SSTPCore の純関数）に委譲し、
//      provider は NE の型へ写すだけ。写し方（除外経路・検索ドメイン）も固定する。

import Foundation
import XCTest

final class ProviderSDKPinTests: XCTestCase {

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func providerCode() throws -> String {
        let text = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        XCTAssertFalse(text.isEmpty, "provider のソースが読めない — 0 件走査を緑にしない")
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let r = line.range(of: "//") else { return String(line) }
            return String(line[line.startIndex..<r.lowerBound])
        }.joined(separator: "\n")
    }

    func testTheProviderIsNotSubclassable() throws {
        let code = try providerCode()
        XCTAssertTrue(code.contains("public final class PacketTunnelProvider: NEPacketTunnelProvider"))
        XCTAssertFalse(code.contains("open class"), "provider が継承可能（lifecycle を迂回できる）")
        XCTAssertFalse(code.contains("open var"), "継承前提のフックが残っている")
    }

    func testTheKeychainScopeComesFromTheSignedInfoPlist() throws {
        let code = try providerCode()
        XCTAssertTrue(code.contains("KeychainScope.forProvider(infoDictionary: Bundle.main.infoDictionary"),
                      "scope を appex の Info.plist から読んでいない")
        // scope が無ければ**接続する前に**止める（TLS の後で気づかない）。
        let guardRange = try XCTUnwrap(code.range(of: "guard keychainScope != nil else"),
                                       "scope の欠如を検出していない")
        // セッションを起動する呼び出し（Task の中）より前にあること。
        let launch = try XCTUnwrap(code.range(of: "await self.runSession("))
        XCTAssertLessThan(guardRange.lowerBound, launch.lowerBound,
                          "scope の検査がセッション（TLS 接続）の起動より後にある")
        XCTAssertTrue(code.contains("scope: keychainScope"), "資格情報の解決が Info.plist の scope を使っていない")
        // macOS の既存配布物（キーが無い）だけが従来の既定へ倒れる。iOS では倒さない。
        // `#if os(macOS)` → `= .production` → `#else` → `= nil` の順（分岐の取り違えも検出する）。
        let order = ["#if os(macOS)\n        let legacy: KeychainScope? = .production",
                     "#else\n        let legacy: KeychainScope? = nil"]
        let first = try XCTUnwrap(code.range(of: order[0]), "macOS の既定が #if os(macOS) の下に無い")
        let second = try XCTUnwrap(code.range(of: order[1]), "macOS 以外で既定へ倒れる")
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
    }

    func testRoutesAndDNSAreDerivedByTunnelNetworkPlanOnly() throws {
        let code = try providerCode()
        XCTAssertTrue(code.contains("TunnelNetworkPlan.source(for: conf)"), "構成の検証を接続前に行っていない")
        XCTAssertTrue(code.contains("TunnelNetworkPlan.make("), "経路の導出を委譲していない")
        // 既定経路を NE の型へ写すこと自体（`neRoute`）は許す。禁止するのは導出の手書き。
        for handwritten in ["RoutePlan.subnet(forAssignedAddress", "includedRoutes = [NEIPv4Route.default()]",
                            "matchDomains = [\"\"]", "RoutePlan.Mode.resolve("] {
            XCTAssertFalse(code.contains(handwritten), "provider に手書きの導出が残っている: \(handwritten)")
        }
    }

    /// 導出結果を NE へ写す行そのもの（除外経路を落とさない・Split DNS は検索ドメインに足さない）。
    func testThePlanIsMappedToNetworkExtensionCompletely() throws {
        let code = try providerCode()
        for line in ["ipv4.includedRoutes = plan.included.map(Self.neRoute)",
                     "ipv4.excludedRoutes = plan.excluded.map(Self.neRoute)",
                     "resolver.matchDomains = planned.matchDomains",
                     "if planned.matchDomains != [\"\"] { resolver.matchDomainsNoSearch = true }"] {
            XCTAssertTrue(code.contains(line), "NE への写しが欠けている: \(line)")
        }
    }
}
