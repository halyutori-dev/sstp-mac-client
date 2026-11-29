// SSTPManagerSelectionTests.swift — NE の構成一覧から、この SDK の構成を profileID ごとに選ぶ純関数。
//
// ★ 同じ profileID の構成が 2 つ以上ある（保存の競合などで生じうる）場合も全部を返し、
//   呼び出し側が余分を消せるようにする（1 つだけ拾うと孤児が設定アプリに残る。監査 round 2）。

import XCTest
@testable import SSTPKit

final class SSTPManagerSelectionTests: XCTestCase {

    private let bundle = "com.example.app.tunnel"
    private let idA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private let idB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    func testGroupsByProfileIDAndIgnoresOtherProvidersAndMalformedEntries() {
        let entries: [SSTPManagerSelection.Entry] = [
            .init(providerBundleIdentifier: bundle, providerConfiguration: ["profileID": idA.uuidString]),
            .init(providerBundleIdentifier: "other.vpn", providerConfiguration: ["profileID": idA.uuidString]),
            .init(providerBundleIdentifier: bundle, providerConfiguration: ["profileID": "not-a-uuid"]),
            .init(providerBundleIdentifier: bundle, providerConfiguration: nil),
            .init(providerBundleIdentifier: nil, providerConfiguration: ["profileID": idB.uuidString]),
            .init(providerBundleIdentifier: bundle, providerConfiguration: ["profileID": idB.uuidString]),
            .init(providerBundleIdentifier: bundle, providerConfiguration: ["profileID": idA.uuidString]),
        ]
        let groups = SSTPManagerSelection.group(entries, providerBundleIdentifier: bundle)
        XCTAssertEqual(groups[idA], [0, 6], "同じ profileID の重複を全部返していない")
        XCTAssertEqual(groups[idB], [5])
        XCTAssertEqual(groups.count, 2)
    }

    /// 重複から残す 1 つ: 動いているもの（connecting / connected / reasserting）を優先し、無ければ先頭。
    func testTheKeeperIsTheActiveDuplicateOtherwiseTheFirst() {
        XCTAssertEqual(SSTPManagerSelection.keeper([.disconnected, .connected, .disconnected]), 1)
        XCTAssertEqual(SSTPManagerSelection.keeper([.disconnected, .invalid]), 0)
        XCTAssertEqual(SSTPManagerSelection.keeper([.reasserting]), 0)
        XCTAssertNil(SSTPManagerSelection.keeper([]))
    }
}
