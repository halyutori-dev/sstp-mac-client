// TimingBudgetTests.swift — D5 のタイミング予算が互いに矛盾しないことの pin。
//
// これらは「定数が特定の値であること」ではなく**定数どうしの関係**を固定する。
// 値そのものを pin すると、実測に基づいて値を動かすたびにテストを書き換える羽目になり、
// テストが実装に追随するだけの飾りになる。関係を pin すれば、値を動かしたときに
// 「その動かし方が予算を破っていないか」だけが問われる。
//
// この pin を書いた直接の動機: 2026-08-29 のライブ実測（VPN Azure リレー経由では TLS の
// 確立だけで約 8 秒）で `connectAttemptDeadline` を 12 秒 → 20 秒に引き上げた。
// 1 試行を伸ばすと総予算を食うので、引き上げが `connectTotalBudget` を破っていないことを
// 機械的に確かめる必要がある。Seam のコメントはこのファイルの存在を前提に書かれている。

import XCTest
@testable import SSTPCore

final class TimingBudgetTests: XCTestCase {

    /// 1 試行 × 最大試行回数が総予算に収まること。
    /// 破ると「2 回目の試行を始めた直後に総予算切れ」という、外から見ると
    /// 「1 回しか試していないのに諦めた」挙動になる。
    func testEveryAttemptFitsInsideTheTotalBudget() {
        let attempts = SSTPTiming.connectMaxAttempts
        XCTAssertGreaterThanOrEqual(attempts, 1, "試行回数が 0 なら接続は決して始まらない")

        let worstCase = SSTPTiming.connectAttemptDeadline * attempts
        XCTAssertLessThanOrEqual(
            worstCase, SSTPTiming.connectTotalBudget,
            "1 試行 \(SSTPTiming.connectAttemptDeadline) × \(attempts) 回 = \(worstCase) が "
            + "総予算 \(SSTPTiming.connectTotalBudget) を超えている。"
            + "connectAttemptDeadline を上げるなら connectTotalBudget も上げること")
    }

    /// 総予算が `startTunnel` の 60 秒上限（C3/A1）に収まること。
    /// ここを破ると OS 側に殺されるので、こちらの予算管理は無意味になる。
    func testTheTotalBudgetFitsInsideTheOSStartTunnelLimit() {
        let osLimit = Duration.seconds(60)
        XCTAssertLessThan(
            SSTPTiming.connectTotalBudget, osLimit,
            "総予算 \(SSTPTiming.connectTotalBudget) が startTunnel の 60 秒上限に収まっていない")
    }

    /// LCP の再送予算が 1 試行のデッドラインに収まること（Seam のコメントが主張している関係）。
    /// RFC 1661 §4.6 の既定 3 秒 × 10 = 30 秒はここを超えるので採用していない。
    func testTheLCPRetransmitBudgetFitsInsideOneAttempt() {
        let seamBudget = SSTPTiming.lcpRestartInterval * SSTPTiming.lcpMaxConfigure
        XCTAssertLessThan(
            seamBudget, SSTPTiming.connectAttemptDeadline,
            "LCP の再送予算 \(seamBudget) が 1 試行 \(SSTPTiming.connectAttemptDeadline) に収まらない")

        // RFC の既定を採用していないことの根拠も一緒に固定する。
        let rfcBudget = Duration.seconds(3) * 10
        XCTAssertGreaterThan(
            rfcBudget, SSTPTiming.connectAttemptDeadline,
            "RFC 既定が予算に収まるようになったなら、Seam のコメントの理由付けが古い")
    }

    /// LCP Echo による死活検出が、自分側のタイムアウトより先に効くこと。
    /// 逆になると「死んでいるのに生きていると表示し続ける」時間が生まれる。
    func testLivenessDetectionLandsBeforeOurOwnTimeout() {
        let detection = SSTPTiming.lcpEchoInterval * (SSTPTiming.lcpEchoMissThreshold + 1)
        XCTAssertLessThanOrEqual(
            detection, SSTPTiming.ownTimeout,
            "LCP Echo の検出時間 \(detection) が ownTimeout \(SSTPTiming.ownTimeout) を超えている")
    }

    /// ★ decoy: この関係検査に検出力があることを、合成値で実測する。
    /// 「関係を assert している」だけでは、比較の向きを間違えていても全緑になりうる。
    func testTheBudgetRelationChecksActuallyDetectAnOverrun() {
        // 予算を破る組み合わせを手で作り、上と同じ式が実際に偽になることを確認する。
        let badDeadline = Duration.seconds(30)
        let attempts = 2
        let total = Duration.seconds(45)
        XCTAssertFalse(badDeadline * attempts <= total,
                       "30 秒 × 2 = 60 秒 は 45 秒に収まらないはずで、"
                       + "ここが真になるなら比較式そのものが壊れている")

        // 逆向きの取り違えも捕まえる: 現行値では真であること。
        XCTAssertTrue(
            SSTPTiming.connectAttemptDeadline * SSTPTiming.connectMaxAttempts
                <= SSTPTiming.connectTotalBudget)
    }
}

/// `holdDuration == nil` が「無期限」を意味することの pin。
/// 以前は非 optional で、GUI 側が 365 日という到達しない値を渡す回避を強いられていた。
/// 回避を消したので、**nil が満了しない**ことを型の外から確かめておく。
final class HoldDurationSemanticsTests: XCTestCase {

    func testNilHoldDurationNeverExpires() {
        var options = SSTPSessionOptions(host: "example.invalid", requestedAuth: .msChapV2)
        options.holdDuration = nil

        // driver 内の判定と同じ形。nil のときは条件式そのものが成立しない。
        let established = ContinuousClock.now
        let spans: [Duration] = [.seconds(1), .seconds(3600), .seconds(86_400 * 365 * 10)]
        for elapsed in spans {
            let now = established.advanced(by: elapsed)
            let expired: Bool = {
                guard let hold = options.holdDuration else { return false }
                return established.duration(to: now) >= hold
            }()
            XCTAssertFalse(expired, "nil の holdDuration が \(elapsed) で満了した")
        }
    }

    func testAFiniteHoldDurationStillExpires() {
        var options = SSTPSessionOptions(host: "example.invalid", requestedAuth: .msChapV2)
        options.holdDuration = .seconds(30)

        let established = ContinuousClock.now
        // 満了しない側と満了する側の**両方**を踏む（片側だけでは向きの取り違えを見逃す）。
        let before = established.advanced(by: .seconds(29))
        let after = established.advanced(by: .seconds(31))

        func expired(at now: ContinuousClock.Instant) -> Bool {
            guard let hold = options.holdDuration else { return false }
            return established.duration(to: now) >= hold
        }
        XCTAssertFalse(expired(at: before), "29 秒で満了してはいけない")
        XCTAssertTrue(expired(at: after), "31 秒で満了しなければ保持が終わらない")
    }
}
