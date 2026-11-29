// ReconnectPolicyTests.swift — 自動再接続の「いつ・何回・いつ諦めるか」の純粋な算術。
//
// ★ なぜ純関数として切り出すか:
//   再接続は**時間に依存する**ので、実装に埋めると検証が sleep 待ちになり、
//   境界（窓のちょうど内側／外側）を踏めない。時計を注入して算術だけを固定する。
//
// ★ 何を守るか（この機能の危険な失敗）:
//   1. 無限に再試行する → サーバを叩き続け、認証失敗ならアカウントをロックしうる
//   2. 回復しては落ちる flap を「毎回成功」と数えて永久に回る
//   3. 諦めた後も裏で試行し続ける
//   4. 利用者が OFF にしているのに再接続する
//   すべて「回数を数える」だけでは塞げない（2 は各エピソードが個別に成功するため）。

import XCTest
@testable import SSTPCore

final class ReconnectPolicyTests: XCTestCase {

    private let t0 = ContinuousClock.now

    private func policy() -> ReconnectPolicy { ReconnectPolicy() }

    // MARK: - 1. 定数（表として固定する。変えたらここが落ちる）

    func testTheBackoffTableAndCapsAreFixed() {
        XCTAssertEqual(ReconnectPolicy.maxAttempts, 5)
        XCTAssertEqual(ReconnectPolicy.backoff,
                       [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32)])
        XCTAssertEqual(ReconnectPolicy.backoff.count, ReconnectPolicy.maxAttempts,
                       "待ち時間の表と最大試行回数が食い違っている（n 回目の待ちが未定義になる）")
        XCTAssertEqual(ReconnectPolicy.loopGuardWindow, .seconds(600))
        XCTAssertEqual(ReconnectPolicy.loopGuardEpisodeLimit, 3)
    }

    // MARK: - 2. 利用者が OFF にしているとき

    /// OFF なら再接続しない。**しかもエピソードとして数えない**
    /// （数えると、後から ON にした利用者が既に消費された枠で罰される）。
    func testWhenTheFlagIsOffNothingHappensAndNoEpisodeIsRecorded() {
        var p = policy()
        for i in 0 ..< 10 {
            let d = p.registerDropAndDecide(autoReconnectEnabled: false,
                                            now: t0.advanced(by: .seconds(i)))
            XCTAssertEqual(d, .doNotReconnect)
        }
        // ここで ON にすると、まだ 1 回も使っていない状態から始まる。
        let d = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
        XCTAssertEqual(d, .wait(.seconds(2), attempt: 1, of: 5))
    }

    // MARK: - 3. 通常のはしご

    func testTheLadderWalksTheBackoffTableAndThenGivesUp() {
        var p = policy()
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true, now: t0),
                       .wait(.seconds(2), attempt: 1, of: 5))
        let expected: [(Duration, Int)] = [(.seconds(4), 2), (.seconds(8), 3),
                                           (.seconds(16), 4), (.seconds(32), 5)]
        for (index, (duration, attempt)) in expected.enumerated() {
            let now = t0.advanced(by: .seconds(index + 1))
            XCTAssertEqual(p.registerAttemptFailureAndDecide(now: now),
                           .wait(duration, attempt: attempt, of: 5),
                           "\(attempt) 回目の待ちが違う")
        }
        // 5 回目が失敗したら諦める。
        XCTAssertEqual(p.registerAttemptFailureAndDecide(now: t0.advanced(by: .seconds(60))),
                       .giveUp)
    }

    /// ★ 諦めた後は**休眠**する。次の drop でも動かない
    /// （手で接続し直すまで、裏で認証を試み続けない）。
    func testAfterGivingUpThePolicyIsDormantUntilAManualConnect() {
        var p = policy()
        _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
        for i in 1 ... 5 { _ = p.registerAttemptFailureAndDecide(now: t0.advanced(by: .seconds(i))) }
        XCTAssertTrue(p.isDormant, "諦めた後に休眠していない")

        // ON のままでも動かない。
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(100))),
                       .doNotReconnect)

        // 手で接続すると解ける。
        p.resetForManualConnect()
        XCTAssertFalse(p.isDormant)
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(200))),
                       .wait(.seconds(2), attempt: 1, of: 5))
    }

    // MARK: - 4. 試行回数のリセット

    /// 接続に到達したら回数は 1 に戻る。戻らないと、翌日の切断が「4 回目」から始まる。
    func testReachingConnectedResetsTheAttemptCounter() {
        var p = policy()
        _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
        _ = p.registerAttemptFailureAndDecide(now: t0.advanced(by: .seconds(3)))
        _ = p.registerAttemptFailureAndDecide(now: t0.advanced(by: .seconds(9)))

        p.registerConnected()

        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(20))),
                       .wait(.seconds(2), attempt: 1, of: 5),
                       "接続に到達したのに次のエピソードが 1 回目から始まっていない")
    }

    /// 中止でもリセットされる。
    func testCancellingResetsTheAttemptCounter() {
        var p = policy()
        _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
        _ = p.registerAttemptFailureAndDecide(now: t0.advanced(by: .seconds(3)))
        p.cancel()
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(10))),
                       .wait(.seconds(2), attempt: 1, of: 5))
    }

    // MARK: - 5. ★ループガード（回数では塞げない flap を塞ぐ）

    /// 回復しては落ちるを繰り返す形。各エピソードは「成功」なので回数では止まらない。
    /// 窓の中で 4 回目のエピソードが始まろうとしたら止める。
    func testTheFourthEpisodeInsideTheWindowTripsTheGuard() {
        var p = policy()
        for i in 0 ..< 3 {
            let d = p.registerDropAndDecide(autoReconnectEnabled: true,
                                            now: t0.advanced(by: .seconds(i)))
            XCTAssertEqual(d, .wait(.seconds(2), attempt: 1, of: 5), "\(i + 1) 回目")
            p.registerConnected()   // 回復した
        }
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(3))),
                       .loopGuardTripped)
    }

    /// ★ 窓の境界。599 秒後は窓の中（止める）、601 秒後は窓の外（通す）。
    /// 片側だけ確かめると向きの取り違えを見逃す。
    func testTheGuardWindowBoundaryIsCheckedOnBothSides() {
        func fourthDrop(at offset: Duration) -> ReconnectPolicy.DropDecision {
            var p = policy()
            for i in 0 ..< 3 {
                _ = p.registerDropAndDecide(autoReconnectEnabled: true,
                                            now: t0.advanced(by: .seconds(i)))
                p.registerConnected()
            }
            return p.registerDropAndDecide(autoReconnectEnabled: true,
                                           now: t0.advanced(by: offset))
        }
        XCTAssertEqual(fourthDrop(at: .seconds(599)), .loopGuardTripped,
                       "窓の内側なのに通した")
        XCTAssertEqual(fourthDrop(at: .seconds(601)),
                       .wait(.seconds(2), attempt: 1, of: 5),
                       "窓の外なのに止めた（古いエピソードが刈られていない）")
    }

    /// ★ 窓の**ちょうど端**にあるエピソードは、まだ窓の中として数える。
    ///
    /// なぜ別のテストが必要か: 上の 599/601 のテストは `>` と `>=` を**区別できない**
    /// （decoy で実測した。エピソードが 0,1,2 秒に散っているため、どちらの述語でも
    /// 同じ結論になる）。3 つのエピソードを同時刻に置き、ちょうど窓の幅だけ後で
    /// 判定すると、初めて両者が分かれる。
    func testAnEpisodeExactlyAtTheWindowEdgeStillCounts() {
        func fourthDrop(at offset: Duration) -> ReconnectPolicy.DropDecision {
            var p = policy()
            for _ in 0 ..< 3 {
                // **同時刻**に 3 エピソード（境界を 1 点に集める）。
                _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
                p.registerConnected()
            }
            return p.registerDropAndDecide(autoReconnectEnabled: true,
                                           now: t0.advanced(by: offset))
        }
        // ちょうど窓の幅 → まだ窓の中 → 止める。
        XCTAssertEqual(fourthDrop(at: ReconnectPolicy.loopGuardWindow), .loopGuardTripped,
                       "窓のちょうど端を「外」として刈っている（境界の向きが逆）")
        // 1 ミリ秒でも過ぎたら窓の外 → 通す。
        XCTAssertEqual(fourthDrop(at: ReconnectPolicy.loopGuardWindow + .milliseconds(1)),
                       .wait(.seconds(2), attempt: 1, of: 5),
                       "窓を過ぎたエピソードが刈られていない")
    }

    /// ガードが立った後も休眠する（立てたまま裏で試さない）。
    func testTheGuardAlsoMakesThePolicyDormant() {
        var p = policy()
        for i in 0 ..< 3 {
            _ = p.registerDropAndDecide(autoReconnectEnabled: true,
                                        now: t0.advanced(by: .seconds(i)))
            p.registerConnected()
        }
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(3))),
                       .loopGuardTripped)
        XCTAssertTrue(p.isDormant)
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(4))),
                       .doNotReconnect)
    }

    /// 「自動接続を再開」でガードの履歴が消え、また動く。
    func testClearingTheGuardHistoryLetsItRunAgain() {
        var p = policy()
        for i in 0 ..< 3 {
            _ = p.registerDropAndDecide(autoReconnectEnabled: true,
                                        now: t0.advanced(by: .seconds(i)))
            p.registerConnected()
        }
        _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0.advanced(by: .seconds(3)))
        p.clearGuardHistoryAndResume()
        XCTAssertFalse(p.isDormant)
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(4))),
                       .wait(.seconds(2), attempt: 1, of: 5))
    }

    /// 一晩スリープしても誤爆しない（窓は絶対時刻で刈られる）。
    func testAnOvernightGapDoesNotTripTheGuard() {
        var p = policy()
        for i in 0 ..< 3 {
            _ = p.registerDropAndDecide(autoReconnectEnabled: true,
                                        now: t0.advanced(by: .seconds(i)))
            p.registerConnected()
        }
        let nextMorning = t0.advanced(by: .seconds(8 * 60 * 60))
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true, now: nextMorning),
                       .wait(.seconds(2), attempt: 1, of: 5))
    }

    // MARK: - 5b. ★認証拒否（691）は回数を残していても即座に諦める（V3 WP-C2）

    /// 5 回のうち 1 回目で失敗しただけでも、認証拒否を受けたら即座に休眠する
    /// （通常の `registerAttemptFailureAndDecide` なら 2 回目の待ちを返すはず）。
    func testForceGiveUpForAuthenticationRejectionStopsBeforeExhaustingAttempts() {
        var p = policy()
        _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
        XCTAssertFalse(p.isDormant, "1 回目の待ちの時点ではまだ休眠していないはず")

        p.forceGiveUpForAuthenticationRejection()

        XCTAssertTrue(p.isDormant, "認証拒否を受けても休眠していない")
        // 休眠中は ON のままでも動かない（`giveUp` と同じ性質）。
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(1))),
                       .doNotReconnect)
    }

    /// 手で接続すると解ける（`giveUp` の休眠と同じ解除経路）。
    func testForceGiveUpForAuthenticationRejectionIsClearedByAManualConnect() {
        var p = policy()
        _ = p.registerDropAndDecide(autoReconnectEnabled: true, now: t0)
        p.forceGiveUpForAuthenticationRejection()
        p.resetForManualConnect()
        XCTAssertFalse(p.isDormant)
        XCTAssertEqual(p.registerDropAndDecide(autoReconnectEnabled: true,
                                               now: t0.advanced(by: .seconds(1))),
                       .wait(.seconds(2), attempt: 1, of: 5))
    }

    // MARK: - 6. 決定は時計以外に依存しない（純粋性）

    /// 同じ入力列に同じ決定列。**内部で時計を読んでいたら壊れる。**
    func testTheSameInputSequenceYieldsTheSameDecisionsEveryTime() {
        struct Walk: Equatable {
            var drop: ReconnectPolicy.DropDecision
            var failures: [ReconnectPolicy.AttemptDecision] = []
        }
        func walk() -> Walk {
            var p = policy()
            var out = Walk(drop: p.registerDropAndDecide(autoReconnectEnabled: true, now: t0))
            for i in 1 ... 5 {
                out.failures.append(p.registerAttemptFailureAndDecide(now: t0.advanced(by: .seconds(i))))
            }
            return out
        }
        let first = walk()
        for _ in 0 ..< 50 {
            XCTAssertEqual(walk(), first, "同じ入力で決定が変わった（内部で時計を読んでいる）")
        }
    }

    /// ソース走査: 決定のロジックが**自分で時計を読んでいない**こと。
    func testThePolicySourceReadsNoClockOfItsOwn() throws {
        let url = SecretHygieneTests.repoRoot
            .appendingPathComponent("Sources/SSTPCore/ReconnectPolicy.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("struct ReconnectPolicy"), "対象を読めていない")
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !SourceScan.isComment(String($0)) }
            .joined(separator: "\n")
        for token in ["ContinuousClock.now", "Date(", "DispatchTime.now", "Date.now"] {
            XCTAssertFalse(code.contains(token),
                           "\(token) を自分で呼んでいる（時計を注入する契約が壊れている）")
        }
    }
}
