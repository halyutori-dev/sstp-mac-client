// TunnelControllerTests.swift — 計画 C C11 / §5 S10。
//
// `TunnelController` 本体は NetworkExtension を叩くので挙動テストは書けない。
// `pollOnce` が await の後に「自分がまだ最新の呼び出しか」を判定する純粋部分だけを固定する。

import XCTest
@testable import SSTPApp

final class TunnelControllerTests: XCTestCase {

    func testIsLatestPollIsTrueWhenGenerationsMatch() {
        XCTAssertTrue(TunnelController.isLatestPoll(mine: 3, current: 3))
    }

    func testIsLatestPollIsFalseWhenANewerPollHasStarted() {
        XCTAssertFalse(TunnelController.isLatestPoll(mine: 2, current: 3))
    }
}
