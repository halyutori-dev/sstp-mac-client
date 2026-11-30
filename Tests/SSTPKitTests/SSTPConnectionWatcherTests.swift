// SSTPConnectionWatcherTests.swift — 状態の移り変わりから「接続の結果」を作る（アプリの表示用）。
//
// ★ 実機の指摘（T-07）: 誤ったパスワードで接続すると、画面が「接続を開始しました」のまま変わらなかった。
//   startVPNTunnel() は開始を受け付けただけで、結果は状態の変化（connecting → connected / disconnected）
//   でしか分からない。アプリごとに解釈を書かせず、SDK が結果を出す。
// ★ 規則:
//   * 接続を要求した後、connected になれば `.connected`。
//   * connecting / reasserting を見た後に disconnected になれば `.failed`（理由は lastDisconnectError）。
//   * 要求直後は状態がまだ disconnected のことがある（OS が connecting を出す前）。それだけでは失敗にしない。
//     connecting を一度も見ないまま時間切れになったら `.failed`（`timeoutElapsed(for:)`。その要求にだけ効く）。
//   * 確立後に reasserting になれば `.reconnecting`、利用者の切断でない disconnected は `.dropped`。
//   * 利用者が切断したときは何も出さない。

import XCTest
@testable import SSTPKit

final class SSTPConnectionWatcherTests: XCTestCase {

    private func run(_ statuses: [SSTPStatus], _ w: inout SSTPConnectionWatcher) -> [SSTPConnectionWatcher.Event] {
        statuses.compactMap { w.observe($0) }
    }

    func testASuccessfulConnectReportsConnectedOnce() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        XCTAssertEqual(run([.disconnected, .connecting, .connecting, .connected, .connected], &w), [.connected])
    }

    /// 誤ったパスワード（T-07）: connecting → disconnected は失敗。
    func testAFailedConnectReportsFailed() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        XCTAssertEqual(run([.connecting, .disconnected], &w), [.failed])
        XCTAssertEqual(run([.disconnected], &w), [], "失敗を二度出した")
    }

    /// 要求直後の disconnected（OS がまだ connecting を出していない）は失敗にしない。
    func testTheStaleDisconnectedRightAfterTheRequestIsNotAFailure() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        XCTAssertEqual(run([.disconnected, .invalid], &w), [])
    }

    /// connecting を一度も見ないまま時間切れ（拒否が速すぎて途中の状態を見逃した）は失敗。
    func testTimingOutWithoutEverSeeingProgressIsAFailure() {
        var w = SSTPConnectionWatcher()
        let request = w.connectRequested()
        _ = run([.disconnected], &w)
        XCTAssertEqual(w.timeoutElapsed(for: request), .failed)
        XCTAssertNil(w.timeoutElapsed(for: request), "時間切れの失敗を二度出した")
    }

    func testTimeoutAfterProgressOrSuccessDoesNothing() {
        var w = SSTPConnectionWatcher()
        let request = w.connectRequested()
        _ = run([.connecting], &w)
        XCTAssertNil(w.timeoutElapsed(for: request), "接続処理中なのに時間切れで失敗にした")
        _ = run([.connected], &w)
        XCTAssertNil(w.timeoutElapsed(for: request))
    }

    func testADropAfterConnectingAndAutomaticReconnect() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        XCTAssertEqual(run([.connecting, .connected, .reasserting, .reasserting, .connected,
                            .reasserting, .disconnected], &w),
                       [.connected, .reconnecting, .connected, .reconnecting, .dropped])
    }

    func testAUserDisconnectReportsNothing() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        _ = run([.connecting, .connected], &w)
        w.disconnectRequested()
        XCTAssertEqual(run([.disconnecting, .disconnected], &w), [])
        XCTAssertEqual(run([.connecting, .connected], &w), [], "接続を要求していないのに結果を出した")
    }

    /// 接続処理中に利用者が切断しても失敗とは言わない。
    func testCancellingAConnectInProgressIsNotAFailure() {
        var w = SSTPConnectionWatcher()
        let request = w.connectRequested()
        _ = run([.connecting], &w)
        w.disconnectRequested()
        XCTAssertEqual(run([.disconnected], &w), [])
        XCTAssertNil(w.timeoutElapsed(for: request))
    }

    // MARK: - 監査で足した場合（3ec2de4c）

    /// 前の接続要求の時間切れが、新しい要求を失敗にしない（その後の connected を捨てない）。
    func testAStaleTimeoutDoesNotFailANewerRequest() {
        var w = SSTPConnectionWatcher()
        let first = w.connectRequested()
        XCTAssertEqual(run([.connecting, .disconnecting, .disconnected], &w), [.failed])
        let second = w.connectRequested()
        XCTAssertEqual(run([.disconnected], &w), [])
        XCTAssertNil(w.timeoutElapsed(for: first), "前の要求の時間切れで新しい要求を失敗にした")
        XCTAssertEqual(run([.connecting, .connected], &w), [.connected])
        XCTAssertNil(w.timeoutElapsed(for: second))
    }

    func testRealFailureSequencesWithDisconnectingAndInvalid() {
        var a = SSTPConnectionWatcher()
        _ = a.connectRequested()
        XCTAssertEqual(run([.connecting, .disconnecting, .disconnected], &a), [.failed])
        var b = SSTPConnectionWatcher()
        _ = b.connectRequested()
        XCTAssertEqual(run([.reasserting, .invalid], &b), [.failed], "reasserting も進捗として数える")
        var c = SSTPConnectionWatcher()
        _ = c.connectRequested()
        XCTAssertEqual(run([.connecting, .connected, .disconnecting, .disconnected], &c), [.connected, .dropped])
        var d = SSTPConnectionWatcher()
        _ = d.connectRequested()
        XCTAssertEqual(run([.connecting, .connected, .invalid], &d), [.connected, .dropped])
    }

    /// 進捗を見る前の disconnecting → disconnected（前の接続の後始末）は失敗にしない。時間切れで決める。
    func testAStaleTeardownBeforeAnyProgressIsNotAFailure() {
        var w = SSTPConnectionWatcher()
        let request = w.connectRequested()
        XCTAssertEqual(run([.disconnecting, .disconnected], &w), [])
        XCTAssertEqual(w.timeoutElapsed(for: request), .failed)
    }

    /// 確立中にもう一度接続を要求しても、確立の扱いを保つ（再接続中・切断を正しく出す）。
    func testARequestWhileEstablishedKeepsTheEstablishedState() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        _ = run([.connecting, .connected], &w)
        let again = w.connectRequested()
        XCTAssertNil(w.timeoutElapsed(for: again), "確立中の再要求を時間切れで失敗にした")
        XCTAssertEqual(run([.reasserting, .disconnected], &w), [.reconnecting, .dropped])
        XCTAssertNil(w.timeoutElapsed(for: again))
    }

    func testARequestAfterAFailureStartsOver() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        _ = run([.connecting, .disconnected], &w)
        _ = w.connectRequested()
        XCTAssertEqual(run([.connecting, .connected], &w), [.connected])
    }

    /// 前のトンネルを畳んでいる最中（disconnecting）の接続要求は、新しい接続として待つ。
    func testARequestDuringTeardownWaitsForTheNewConnection() {
        var w = SSTPConnectionWatcher()
        _ = w.connectRequested()
        _ = run([.connecting, .connected, .disconnecting], &w)
        _ = w.connectRequested()
        XCTAssertEqual(run([.disconnected, .connecting, .connected], &w), [.connected],
                       "畳み終わりを切断として出し、新しい接続を報告しなかった")
    }
}
