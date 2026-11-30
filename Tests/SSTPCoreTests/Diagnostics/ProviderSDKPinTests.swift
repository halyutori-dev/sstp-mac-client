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

    /// 確立後に切れたセッションの張り直し（iOS ではアプリが止まるので provider が行う）。
    func testTheProviderReconnectsThroughThePlanner() throws {
        let code = try providerCode()
        for needle in ["TunnelReconnectPlanner(enabled: TunnelReconnectPlanner.isEnabled(in: conf))",
                       "planner.nextStep(",
                       // 試行ごとに transport を必ず畳む（張り直しで NWConnection を溜めない）。
                       "defer { tls.cancel() }",
                       // 次の試行の直前に、回線断の間に溜まった古いパケットを捨てる。
                       "context.outboundIPv4.removeAll()",
                       "reasserting = true", "reasserting = false",
                       "await self.waitForUsableNetwork(", ".reconnectKind"] {
            XCTAssertTrue(code.contains(needle), "再接続の配線が欠けている: \(needle)")
        }
        // 一度も確立していない（初回の）失敗は張り直さず、従来どおり失敗として返す。
        // 物理回線の監視は utun（.other）を除外する（自分のトンネルを「回線あり」と読まない）。
        XCTAssertTrue(code.contains("NWPathMonitor(prohibitedInterfaceTypes: [.other])"))
    }

    /// macOS アプリはアプリ側で再接続するので、provider 側の自動再接続のキーを書かない（二重にしない）。
    func testTheMacOSAppNeverEnablesProviderSideReconnect() throws {
        for rel in ["Sources/SSTPApp/TunnelController.swift", "Sources/SSTPApp/VPNTunnelProbe.swift"] {
            let text = try String(contentsOf: Self.repositoryRoot.appendingPathComponent(rel), encoding: .utf8)
            XCTAssertTrue(text.contains("providerConfiguration"), "\(rel) を読めていない（pin が空振り）")
            XCTAssertFalse(text.contains("TunnelReconnectPlanner"), "\(rel) が provider 側の再接続を有効にしうる")
            XCTAssertFalse(text.contains("\"autoReconnect\""), "\(rel) が autoReconnect を providerConfiguration に書いている")
        }
    }

    /// 古いパケットを捨てるのは回線の回復を待った**後**（待っている間にも溜まるため）。
    /// 試行の番号は試行の前と後の両方で進める（待ちの間に届いた古い試行の設定完了を数えない）。
    func testStalePacketsAreDroppedAfterTheNetworkWaitAndTheAttemptTokenAdvancesTwice() throws {
        let code = try providerCode()
        let wait = try XCTUnwrap(code.range(of: "await self.waitForUsableNetwork("))
        let drop = try XCTUnwrap(code.range(of: "context.outboundIPv4.removeAll()"))
        XCTAssertLessThan(wait.lowerBound, drop.lowerBound, "回線待ちの前に捨てている（待ちの間に溜まった分が残る）")
        XCTAssertEqual(code.components(separatedBy: "context.attempt &+= 1").count - 1, 2,
                       "試行の番号を前後で進めていない")
    }
}
