// RoutePlanTests.swift — 「どこまでがトンネルを通るか」の唯一の導出。
//
// ★ なぜ SSTPCore に置くか:
//   同じ /16 の導出が **拡張（実際に経路を入れる側）** と **UI（それを説明する側）** の
//   2 箇所に手書きで存在すると必ずドリフトする。ドリフトの症状は最悪で、
//   「画面には 10.255.0.0/16 と書いてあるのに実際は別の範囲」になる。
//   だから導出は 1 つにして、両方がこれを呼ぶことをソース走査で固定する。

import XCTest
@testable import SSTPCore

final class RoutePlanTests: XCTestCase {

    // MARK: - 1. /16 の導出

    func testTheSubnetIsTheFirstTwoOctetsOfTheAssignedAddress() {
        XCTAssertEqual(RoutePlan.subnetCIDR(forAssignedAddress: "10.255.0.16"), "10.255.0.0/16")
        XCTAssertEqual(RoutePlan.subnetCIDR(forAssignedAddress: "192.168.30.7"),
                       "192.168.0.0/16")
    }

    /// SoftEther の SecureNAT は払い出しアドレス（例 10.255.0.16）と内部 DNS
    /// （例 10.255.170.254）を**同じ /16 に載せる**。/24 にすると DNS に届かず
    /// 「データプレーンが動かない」と誤診する（実測済み）。その事実を固定する。
    func testTheDerivedSubnetContainsTheMeasuredInternalResolver() {
        let cidr = RoutePlan.subnetCIDR(forAssignedAddress: "10.255.0.16")
        XCTAssertEqual(cidr, "10.255.0.0/16")
        XCTAssertTrue(RoutePlan.subnetCIDR(forAssignedAddress: "10.255.170.254") == cidr,
                      "実測した内部 DNS が、払い出しアドレスから導いた範囲の外にある")
    }

    func testMalformedAddressesYieldNoSubnetRatherThanAGuess() {
        for bad in ["", "10.255.0", "10.255.0.16.1", "abc", "10.255..16", "::1"] {
            XCTAssertNil(RoutePlan.subnetCIDR(forAssignedAddress: bad),
                         "不正なアドレス '\(bad)' から範囲を捏造している")
        }
    }

    /// 各オクテットが 0-255 でなければ IPv4 ではない。
    func testOctetsOutOfRangeAreRefused() {
        XCTAssertNil(RoutePlan.subnetCIDR(forAssignedAddress: "10.256.0.1"))
        XCTAssertNil(RoutePlan.subnetCIDR(forAssignedAddress: "-1.0.0.1"))
        XCTAssertNil(RoutePlan.subnetCIDR(forAssignedAddress: "10.0.0.999"))
    }

    // MARK: - 2. モードの集合

    func testTheThreeModesAreTheOnlyOnesAndEachHasALabel() {
        XCTAssertEqual(RoutePlan.Mode.allCases.map(\.rawValue),
                       ["all", "vpn-subnet", "none"])
        for mode in RoutePlan.Mode.allCases {
            XCTAssertFalse(mode.pickerLabel.isEmpty, "\(mode) にラベルが無い")
        }
        XCTAssertEqual(Set(RoutePlan.Mode.allCases.map(\.pickerLabel)).count,
                       RoutePlan.Mode.allCases.count, "ラベルが重複している")
    }

    func testAnUnknownModeStringFallsBackToTheSubnetModeNotToAll() {
        // fail-closed: 構成が壊れていたら**全通信を吸わない**側に落ちる。
        XCTAssertEqual(RoutePlan.Mode(rawValue: "banana"), nil)
        XCTAssertEqual(RoutePlan.Mode.resolve("banana"), .vpnSubnet)
        XCTAssertEqual(RoutePlan.Mode.resolve(nil), .vpnSubnet)
        XCTAssertEqual(RoutePlan.Mode.resolve("all"), .all)
    }

    // MARK: - 3. ★拡張と UI が同じ導出を使っていること（ドリフト防止）

    /// 拡張側（実際に `NEIPv4Route` を入れる側）が、自分で /16 を組み立てていない。
    /// ここが手書きに戻ると、画面の説明と実際の経路が食い違う。
    func testTheTunnelProviderDerivesItsSubnetThroughRoutePlan() throws {
        let url = SecretHygieneTests.repoRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.isEmpty, "拡張のソースが読めない — 0 件走査を緑にしない")

        // SDK 化: 導出は SSTPCore の `TunnelNetworkPlan` に移った。拡張はそれを呼び、
        // `TunnelNetworkPlan` が `RoutePlan.subnet` を呼ぶ（単一の正は変わらない）。
        XCTAssertTrue(text.contains("TunnelNetworkPlan.make("),
                      "拡張が TunnelNetworkPlan を通していない（導出の手書きが復活している）")
        let plan = try String(contentsOf: SecretHygieneTests.repoRoot
            .appendingPathComponent("Sources/SSTPCore/TunnelNetworkPlan.swift"), encoding: .utf8)
        let planCode = plan.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !SourceScan.isComment(String($0)) }.joined(separator: "\n")
        XCTAssertTrue(planCode.contains("RoutePlan.subnet(forAssignedAddress"),
                      "TunnelNetworkPlan が RoutePlan を通していない（/16 の手書きが復活している）")
        XCTAssertFalse(planCode.contains("255.255.0.0"),
                       "TunnelNetworkPlan にサブネットマスクのリテラルがある（導出が 2 箇所ある）")
        // 手書きの痕跡そのものを禁じる。
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !SourceScan.isComment(String($0)) }
            .joined(separator: "\n")
        XCTAssertFalse(code.contains("255.255.0.0"),
                       "拡張にサブネットマスクのリテラルが残っている（導出が 2 箇所ある）")
    }

    // MARK: - 4. ★経路モードの綴りは RoutePlan.Mode だけが持つ

    /// `"vpn-subnet"` / `"all"` のリテラルは `RoutePlan.swift`（enum の rawValue）にしか無い。
    /// アプリ・拡張・probe は `RoutePlan.Mode.….rawValue` / `RoutePlan.Mode(rawValue:)` を通す。
    /// 手書きが戻ると、モードを足したときに片側だけ古い集合のまま残る。
    ///
    /// ★ `"none"` は pin しない: 拡張の経路表示用フォールバックと `SessionLadder` の認証方式名は
    ///   `RoutePlan.Mode` と無関係で、置き換えてはならない。
    func testRouteModeSpellingsLiveOnlyInRoutePlan() throws {
        let scan = try SourceScan(root: SecretHygieneTests.repoRoot
            .appendingPathComponent("Sources"))
        // 0 件走査を緑にしない: enum の定義と、置き換え対象の 3 ファイルが走査に入っている。
        let paths = Set(scan.files.map(\.relativePath))
        for expected in ["SSTPCore/RoutePlan.swift", "SSTPApp/TunnelController.swift",
                         "SSTPTunnel/PacketTunnelProvider.swift", "SSTPApp/UIConnectProbe.swift"] {
            XCTAssertTrue(paths.contains(expected), "走査対象に \(expected) が無い")
        }

        var offenders: [String] = []
        for file in scan.files where file.relativePath != "SSTPCore/RoutePlan.swift" {
            for (i, line) in file.lines.enumerated() where !SourceScan.isComment(line) {
                for literal in ["\"vpn-subnet\"", "\"all\""] where line.contains(literal) {
                    offenders.append("\(file.relativePath):\(i + 1) \(literal)")
                }
            }
        }
        XCTAssertEqual(offenders, [],
                       "経路モードの文字列リテラルが RoutePlan.Mode の外にある:\n"
                       + offenders.joined(separator: "\n"))
    }
}
