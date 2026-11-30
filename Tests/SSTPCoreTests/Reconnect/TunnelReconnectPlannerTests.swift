// TunnelReconnectPlannerTests.swift — provider 内の自動再接続の判断（SDK 計画 §9.5）。
//
// ★ iOS ではアプリがバックグラウンドで止まるので、確立後に切れたセッションは provider が
//   張り直す。判断（張り直すか・何秒待つか・諦めるか）は既存の純粋な `ReconnectPolicy` に
//   任せ、ここは「失敗の種類」との組み合わせだけを持つ。
// ★ 張り直さない失敗: 認証拒否（691。繰り返すとアカウントがロックされうる）、資格情報が
//   読めない、構成の誤り。どれも待っても直らない。
// ★ 無効（構成で autoReconnect が無い・false）なら一度も張り直さない（macOS アプリは
//   アプリ側で再接続するので二重にしない）。

import XCTest
@testable import SSTPCore

final class TunnelReconnectPlannerTests: XCTestCase {

    private let t0 = ContinuousClock.now

    func testATransientDropAfterConnectingReconnectsWithTheExistingBackoff() {
        var p = TunnelReconnectPlanner(enabled: true)
        XCTAssertEqual(p.sessionDropped(.transient, now: t0), .reconnect(after: .seconds(2), attempt: 1, of: 5))
        XCTAssertEqual(p.attemptFailed(.transient, now: t0), .reconnect(after: .seconds(4), attempt: 2, of: 5))
        XCTAssertEqual(p.attemptFailed(.transient, now: t0), .reconnect(after: .seconds(8), attempt: 3, of: 5))
        XCTAssertEqual(p.attemptFailed(.transient, now: t0), .reconnect(after: .seconds(16), attempt: 4, of: 5))
        XCTAssertEqual(p.attemptFailed(.transient, now: t0), .reconnect(after: .seconds(32), attempt: 5, of: 5))
        XCTAssertEqual(p.attemptFailed(.transient, now: t0), .stop, "上限を超えても張り直し続けた")
    }

    func testReconnectingSuccessfullyResetsTheAttemptCount() {
        var p = TunnelReconnectPlanner(enabled: true)
        _ = p.sessionDropped(.transient, now: t0)
        _ = p.attemptFailed(.transient, now: t0)
        p.connected()
        XCTAssertEqual(p.sessionDropped(.transient, now: t0 + .seconds(5)),
                       .reconnect(after: .seconds(2), attempt: 1, of: 5))
    }

    func testDisabledNeverReconnects() {
        var p = TunnelReconnectPlanner(enabled: false)
        XCTAssertEqual(p.sessionDropped(.transient, now: t0), .stop)
        XCTAssertEqual(p.attemptFailed(.transient, now: t0), .stop)
    }

    func testFailuresThatWaitingCannotFixStopImmediately() {
        for kind in [TunnelReconnectPlanner.FailureKind.authenticationRejected, .credentialUnavailable, .configuration] {
            var drop = TunnelReconnectPlanner(enabled: true)
            XCTAssertEqual(drop.sessionDropped(kind, now: t0), .stop, "\(kind) で張り直した")
            var during = TunnelReconnectPlanner(enabled: true)
            _ = during.sessionDropped(.transient, now: t0)
            XCTAssertEqual(during.attemptFailed(kind, now: t0), .stop, "\(kind) の後も張り直し続けた")
        }
    }

    /// 認証拒否の後は、次に切れても張り直さない（同じ資格情報で繰り返さない）。
    func testAnAuthenticationRejectionMakesThePlannerDormant() {
        var p = TunnelReconnectPlanner(enabled: true)
        _ = p.sessionDropped(.transient, now: t0)
        XCTAssertEqual(p.attemptFailed(.authenticationRejected, now: t0), .stop)
        p.connected()
        XCTAssertEqual(p.sessionDropped(.transient, now: t0 + .seconds(5)), .stop)
    }

    /// 10 分に 3 回を超えて切れる回線では諦める（既存のループガード）。
    func testTheLoopGuardStopsAFlappingLink() {
        var p = TunnelReconnectPlanner(enabled: true)
        for i in 0..<3 {
            XCTAssertNotEqual(p.sessionDropped(.transient, now: t0 + .seconds(i * 60)), .stop)
            p.connected()
        }
        XCTAssertEqual(p.sessionDropped(.transient, now: t0 + .seconds(200)), .stop)
    }

    /// 構成のキー。無い・型違いは無効（macOS アプリはこのキーを書かないので、アプリ側の再接続と二重にならない）。
    func testTheConfigurationKeyEnablesOnlyAnExplicitTrue() {
        XCTAssertEqual(TunnelReconnectPlanner.configurationKey, "autoReconnect")
        XCTAssertTrue(TunnelReconnectPlanner.isEnabled(in: ["autoReconnect": true]))
        XCTAssertTrue(TunnelReconnectPlanner.isEnabled(in: ["autoReconnect": NSNumber(value: true)]))
        XCTAssertFalse(TunnelReconnectPlanner.isEnabled(in: [:]))
        XCTAssertFalse(TunnelReconnectPlanner.isEnabled(in: ["autoReconnect": false]))
        XCTAssertFalse(TunnelReconnectPlanner.isEnabled(in: ["autoReconnect": "true"]))
    }

    // MARK: - 1 回の試行の後に provider が何をするか（ループの判断を純関数にしたもの）

    func testNextStepTable() {
        typealias K = TunnelReconnectPlanner.FailureKind
        // 一度も確立していない: 張り直さず、セッション前の失敗は settle、セッション中は settleAndCancel。
        var p = TunnelReconnectPlanner(enabled: true)
        XCTAssertEqual(p.nextStep(failedBeforeSession: true, connectedBefore: 0, connectedAfter: 0,
                                  kind: .transient, now: t0), .settle)
        XCTAssertEqual(p.nextStep(failedBeforeSession: false, connectedBefore: 0, connectedAfter: 0,
                                  kind: .transient, now: t0), .settleAndCancel)
        // 初回の試行で確立してから切れた: 張り直す（attempt 1）。
        XCTAssertEqual(p.nextStep(failedBeforeSession: false, connectedBefore: 0, connectedAfter: 1,
                                  kind: .transient, now: t0), .reconnect(after: .seconds(2), attempt: 1, of: 5))
        // 張り直しの試行が確立前に失敗した: 次の試行（attempt 2）。
        XCTAssertEqual(p.nextStep(failedBeforeSession: true, connectedBefore: 1, connectedAfter: 1,
                                  kind: .transient, now: t0), .reconnect(after: .seconds(4), attempt: 2, of: 5))
        // 張り直しが確立してから再び切れた: 回数を数え直す。
        XCTAssertEqual(p.nextStep(failedBeforeSession: false, connectedBefore: 1, connectedAfter: 2,
                                  kind: .transient, now: t0 + .seconds(30)), .reconnect(after: .seconds(2), attempt: 1, of: 5))
        // 張り直し中の認証拒否: 諦めてトンネルを畳む。
        XCTAssertEqual(p.nextStep(failedBeforeSession: false, connectedBefore: 2, connectedAfter: 2,
                                  kind: .authenticationRejected, now: t0), .settleAndCancel)
        // 無効: 確立後の切断でも張り直さない。
        var off = TunnelReconnectPlanner(enabled: false)
        XCTAssertEqual(off.nextStep(failedBeforeSession: false, connectedBefore: 0, connectedAfter: 1,
                                    kind: .transient, now: t0), .settleAndCancel)
    }
}
