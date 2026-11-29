// ReconnectAttemptVanishedTests.swift — 状態の変化を 1 度も見せずに失敗した接続開始。
//
// ★ 実測（2026-10-01, build31）: Wi-Fi を切っている間に自動再接続の 1 回目が発火すると、
//   NE は開始要求から 2 ms で connecting → disconnected（No network available）にした。
//   アプリは状態を 1 秒ごとに読むので connecting を見られず、`.disconnected` の
//   エッジも来ない（ずっと disconnected に見える）。そのため試行の失敗として数えられず、
//   エンジンは「1/5 試行中」のまま止まり、Wi-Fi が戻っても二度と再試行しなかった。
//   手動の接続でも同じ形になり、画面が「接続中」のまま止まる（同型の兄弟経路）。
//
// ★ 猶予は「開始要求（構成の保存 → startVPNTunnel）が戻った時刻」から数える。
//   発火時刻から数えると、保存が遅いだけの健全な試行を失敗と数えてしまう。
//
// 判定は純粋関数に切り出して unit test する（`shouldAbortReconnect` と同じ流儀）。
// 配線（`syncFromTunnel` / `startSession` が判定をどう使うか）は、偽の NE を注入した
// `SessionCoordinatorBehaviorTests` が出力で固定する（計画 B WP12 でソース走査の pin を引退）。

import Foundation
@preconcurrency import NetworkExtension
import XCTest
@testable import SSTPApp

final class ReconnectAttemptVanishedTests: XCTestCase {

    private let returned = ContinuousClock.now
    private var graceSeconds: Int { Int(SessionCoordinator.startVanishGrace.components.seconds) }

    private func vanished(sawActivity: Bool = false,
                          startReturnedAt: ContinuousClock.Instant?? = .none,
                          after seconds: Int) -> Bool {
        SessionCoordinator.startVanished(
            sawActivity: sawActivity,
            startReturnedAt: startReturnedAt ?? returned,
            now: returned.advanced(by: .seconds(seconds)))
    }

    func testAStartThatStaysDisconnectedPastTheGraceVanished() {
        XCTAssertTrue(vanished(after: graceSeconds + 1),
                      "一瞬で失敗した開始を失敗として扱わない（再接続が止まる／接続中のまま）")
    }

    func testAStartIsNotJudgedBeforeTheGraceEnds() {
        XCTAssertFalse(vanished(after: 1), "開始要求が戻った直後を失敗と誤判定している")
        XCTAssertFalse(vanished(after: graceSeconds), "猶予ちょうどで判定している（境界は「超えたら」）")
    }

    func testAStartThatShowedActivityIsLeftToTheNormalEdge() {
        XCTAssertFalse(vanished(sawActivity: true, after: 60),
                       "connecting 等を観測した開始は通常の disconnected エッジで扱う（二重計上）")
    }

    func testNothingIsJudgedUntilTheStartRequestReturns() {
        XCTAssertFalse(vanished(startReturnedAt: .some(nil), after: 60),
                       "開始要求がまだ戻っていない（保存待ちなど）のに失敗と数えた")
    }

    func testOnlyRealProgressCountsAsActivity() {
        for status in [NEVPNStatus.connecting, .connected, .reasserting, .disconnecting] {
            XCTAssertTrue(SessionCoordinator.isStartActivity(status), "\(status.rawValue) を進捗と見ていない")
        }
        for status in [NEVPNStatus.disconnected, .invalid] {
            XCTAssertFalse(SessionCoordinator.isStartActivity(status),
                           "\(status.rawValue) を進捗と見て、消えた開始の検出を止めてしまう")
        }
    }
}
