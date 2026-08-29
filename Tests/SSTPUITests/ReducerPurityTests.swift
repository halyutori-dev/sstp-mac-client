// ReducerPurityTests.swift — U1 / D9。`TunnelUIReducer.state(from:now:)` が
// **f(snapshot, now) の純関数**であることを固定する。
//
// このファイルが防ぐ失敗:
//   1. 「経過時間を事前計算して snapshot に入れる」実装への退行。
//      その形にすると、新しい snapshot が届かない間（＝まさに回線が死んだとき）
//      経過時間が凍り、UI は応答が途絶えたセッションを「応答あり」と描き続ける。
//      ここは now を進めるだけで判定が動くことを要求する。
//   2. 境界値のハードコード（10 / 15 / 20 秒）。定数が動いたときにテストが黙って腐る。
//      期待値は必ず `SSTPTiming` から導出する。
//   3. D10 の意味の取り違え。`unknown` と `unverifiable` は「死」ではない。
//
// なお `Liveness.verdict` はこのリポジトリで**他に一切テストされていない**
// （grep: Sources/SSTPCore/Seam.swift 以外に呼び出しもテストも無い）。
// D9/D10 の判定はここが唯一の防波堤。

import XCTest
import SSTPCore
@testable import SSTPUI

// MARK: - decoy: 渡されていない時計を自分で読む偽 reducer

/// **これは被検体ではない。** 旧欠陥（`since: establishedAtWall ?? Date()`）と同じ形
/// 「reducer が渡された `now` ではなく自分で読んだ値を出力に混ぜる」を再現する偽物。
///
/// 実時計で再現しようとすると、連続 2 回の `Date()` が同じ tick に入って偶然一致しうる
/// （U1 実測: 一致がおよそ 9 割）。偶然に依存する decoy は decoy ではないので、
/// **呼ぶたびに必ず進む時計**を使って非決定性を確定させる。
final class SelfReadingClockDecoy {
    struct Output: Equatable {
        let inner: TunnelUIState
        /// reducer が「自分で読んだ」値。呼ぶたびに必ず変わる。
        let ownClockRead: Int
    }

    private var ticks = 0

    func state(from s: TunnelSnapshot, now: ContinuousClock.Instant) -> Output {
        ticks += 1
        return Output(inner: TunnelUIReducer.state(from: s, now: now), ownClockRead: ticks)
    }
}

final class ReducerPurityTests: XCTestCase {

    /// 台本の基準時刻。以降はすべて `t0` からの算術で、実時間は待たない。
    let t0 = ContinuousClock.now

    private func established(_ sample: LivenessSample,
                             scope: RouteScope = .noRoutes) -> TunnelSnapshot {
        TunnelSnapshot(phase: .established,
                       address: UIFixtures.address,
                       dns: UIFixtures.dns,
                       establishedAtWall: UIFixtures.establishedAtWall,
                       liveness: sample,
                       scope: scope)
    }

    // MARK: - 0. 定数どうしの関係（これが崩れると以下の歩みが空振りする）

    /// `noResponse` の窓（stale 〜 ownTimeout）が空だと、下の 3 段の歩みが 2 段になり
    /// 「歩けた」という主張が空疎になる。歩む前に窓の存在を確かめる。
    func testTheLivenessThresholdsLeaveANonEmptyNoResponseWindow() {
        XCTAssertGreaterThan(SSTPTiming.sstpFreshnessStale, .zero,
                             "stale 閾値が 0 だと alive の段が消える")
        XCTAssertLessThan(SSTPTiming.sstpFreshnessStale, SSTPTiming.ownTimeout,
                          "stale >= ownTimeout だと noResponse の窓が空になり、"
                          + "UI は「応答が途絶えています」を一度も出さずに失敗へ飛ぶ")
        XCTAssertGreaterThan(SSTPTiming.lcpEchoMissThreshold, 0,
                             "miss 閾値が 0 だと最初の echo 前に死と判定されてしまう")
    }

    // MARK: - 1. now を進めるだけで判定が歩く（D9 の本体）

    /// スナップショットは**固定**。動かすのは `now` だけ。
    /// 境界は `SSTPTiming` から導出する（リテラルを書かない）。
    func testAdvancingOnlyNowWalksTheBadgeFromAliveToNoResponseToFailed() {
        let snapshot = established(LivenessSample(lastRecvAt: t0, establishedAt: t0))

        let stale = SSTPTiming.sstpFreshnessStale
        let timeout = SSTPTiming.ownTimeout
        let epsilon = Duration.milliseconds(1)

        // 直下と直上の両側を踏む。片側だけだと「>= を > に書き換えた」変更を検出できない。
        let script: [(offset: Duration, expected: String)] = [
            (.zero,                    "established:\(LivenessBadge.alive.rawValue)"),
            (stale - epsilon,          "established:\(LivenessBadge.alive.rawValue)"),
            (stale,                    "established:\(LivenessBadge.noResponse.rawValue)"),
            (timeout - epsilon,        "established:\(LivenessBadge.noResponse.rawValue)"),
            (timeout,                  "failed:\(TunnelUIError.reconnectGaveUp.code)"),
            (timeout * 100,            "failed:\(TunnelUIError.reconnectGaveUp.code)"),
        ]

        var walked: [String] = []
        for step in script {
            let state = TunnelUIReducer.state(from: snapshot,
                                              now: t0.advanced(by: step.offset))
            XCTAssertEqual(UIFixtures.rung(state), step.expected,
                           "now = t0 + \(step.offset) での判定が違う（snapshot は不変のまま）")
            walked.append(UIFixtures.rung(state))
        }

        // 観測の床: 3 段すべてを実際に踏んだこと。1 段しか出ていないのに
        // 「歩けた」と読める緑を禁止する。
        XCTAssertEqual(Set(walked).count, 3,
                       "now を進めても判定が \(Set(walked)) しか出ていない — "
                       + "経過時間が事前計算されて凍っている疑い")
    }

    /// 死の宣告は `sessionEstablished` ではなく `.failed(.reconnectGaveUp)` になる。
    /// 「死んだが接続済みと描く」ことを型のレベルで不可能にしている箇所の pin。
    func testADeadSessionIsNotRenderedAsEstablishedAtAll() {
        let snapshot = established(LivenessSample(lastRecvAt: t0, establishedAt: t0))
        let state = TunnelUIReducer.state(from: snapshot,
                                          now: t0.advanced(by: SSTPTiming.ownTimeout))
        XCTAssertNil(UIFixtures.badge(of: state),
                     "死んだセッションが確立状態として描かれている")
        XCTAssertEqual(state, .failed(.reconnectGaveUp))
        XCTAssertTrue(TunnelCopy.present(state).warns, "死の表示が警告色でない")
    }

    // MARK: - 2. 同じ入力なら同じ出力（決定性）

    /// 同じ `now`・同じ snapshot を二度読んだら完全に一致する。
    /// 読むたびに内部状態が動く実装（ラッチ・カウンタ）への退行を禁止する。
    func testTheSameSnapshotAndNowAlwaysYieldTheIdenticalState() {
        let sample = LivenessSample(lastRecvAt: t0, establishedAt: t0)
        let snapshot = established(sample)
        let now = t0.advanced(by: SSTPTiming.sstpFreshnessStale)

        let first = TunnelUIReducer.state(from: snapshot, now: now)
        let second = TunnelUIReducer.state(from: snapshot, now: now)
        XCTAssertEqual(first, second)
        XCTAssertEqual(TunnelCopy.present(first), TunnelCopy.present(second))

        // 別に組み立てた等価な snapshot でも同じ結果（同一インスタンスに依存していない）。
        let rebuilt = established(LivenessSample(lastRecvAt: t0, establishedAt: t0))
        XCTAssertEqual(rebuilt, snapshot, "等価な snapshot を組み立てられていない（前提が崩れた）")
        XCTAssertEqual(TunnelUIReducer.state(from: rebuilt, now: now), first)

        // 時計を戻したら判定も戻る（単調に悪化するラッチを持っていない）。
        XCTAssertEqual(UIFixtures.rung(TunnelUIReducer.state(from: snapshot, now: t0)),
                       "established:\(LivenessBadge.alive.rawValue)")
    }

    // MARK: - 2b. ★決定性を「性質」として固定する（逸話ではなく）

    /// reducer が **あらゆる代表 snapshot** について決定的であること。
    ///
    /// なぜこのテストがこの形でなければならないか（実際に起きたこと）:
    ///   旧契約は `since: s.establishedAtWall ?? Date()` と書いており、
    ///   `establishedAtWall == nil` のとき reducer が内部で `Date()` を呼んでいた。
    ///   同じ `(snapshot, now)` でも `TunnelUIState` の等価性が壊れる
    ///   （U1 実測: 1000 ペア中 110 ペアが非等価）。
    ///   このとき **「表示が決定的」というテストは緑のまま通った** — `present` は
    ///   `since` を使わないから。だから決定性は**表示ではなく state の等価性**で、
    ///   かつ 1 例ではなく代表集合上の性質として測らなければならない。
    ///   （リードが `since` を削除して修正済み。このテストは再発を止めるためのもの。）
    func testTheReducerIsDeterministicForEveryRepresentativeSnapshot() throws {
        let snapshots = Self.representativeSnapshots(t0: t0)

        // 観測の床 1: 代表集合が縮んでいないこと。
        XCTAssertGreaterThanOrEqual(snapshots.count, 16,
                                    "代表 snapshot が \(snapshots.count) 件しかない — "
                                    + "性質テストが空疎になる")
        // 観測の床 2: 全 Phase を覆っていること（phase ごとに分岐が違う）。
        // ★ 下限は**ソースの case 数から導く**。数字をここに書くと、phase を足したのに
        //   下限を上げ忘れて「覆っていないことに気づけない」状態になる（実際になった:
        //   phase が 7 つあるのに下限が 6 のままで、`notConfigured` の代表が無かった）。
        let declaredPhases = try ContractSource.declaredCaseNames(
            ofEnum: "Phase",
            in: try ContractSource.text(of: "Sources/SSTPUI/UIState.swift"))
        XCTAssertGreaterThanOrEqual(declaredPhases.count, 9,
                                    "Phase の宣言を読めていない（pin が空振りする）")
        XCTAssertEqual(Set(snapshots.map { Self.phaseLabel($0.snapshot.phase) }).count,
                       declaredPhases.count,
                       "代表 snapshot が覆っていない Phase がある。宣言=\(declaredPhases)")
        // 観測の床 3: 旧欠陥をちょうど踏む形（established × establishedAtWall == nil）が
        // 代表集合に**実在する**こと。ここが抜けると、直したはずの経路を誰も踏まない。
        XCTAssertTrue(snapshots.contains {
            $0.snapshot.phase == .established && $0.snapshot.establishedAtWall == nil
        }, "旧欠陥の経路（established かつ establishedAtWall == nil）が代表集合に無い")
        // 観測の床 4: 結果が 1 種類に潰れていないこと（全部 .loading なら何も測れない）。
        let nowForAll = t0.advanced(by: SSTPTiming.sstpFreshnessStale / 2)
        let produced = Set(snapshots.map {
            UIFixtures.rung(TunnelUIReducer.state(from: $0.snapshot, now: nowForAll))
        })
        XCTAssertGreaterThanOrEqual(produced.count, 4,
                                    "代表集合の出力が \(produced) しかない — 分岐を踏んでいない")

        // 本体: 各 snapshot について、同じ (snapshot, now) を何度読んでも同一。
        // `now` も複数点で試す（分岐ごとに時計への依存が違う）。
        let nows: [Duration] = [.zero,
                                SSTPTiming.sstpFreshnessStale / 2,
                                SSTPTiming.sstpFreshnessStale,
                                SSTPTiming.ownTimeout]
        for fixture in snapshots {
            for offset in nows {
                let now = t0.advanced(by: offset)
                let disagreement = firstDisagreement(reps: 200) {
                    TunnelUIReducer.state(from: fixture.snapshot, now: now)
                }
                XCTAssertNil(disagreement,
                             "\(fixture.label) / now = t0 + \(offset) で "
                             + "\(disagreement ?? -1) 回目の読みが 1 回目と違った — "
                             + "reducer が (snapshot, now) 以外の何かを読んでいる")
            }
        }
    }

    /// 上の検査の**検出力**を常設で確認する decoy。
    ///
    /// 「渡された now ではなく自分で読んだ値を出力に混ぜる」形（＝旧欠陥と同じ形）を
    /// 再現する。実時計だと 2 回の呼び出しが同じ tick に入って偶然一致しうるので
    /// （実測: 同じ tick に入る確率がおよそ 9 割）、**必ず進む時計**を使って
    /// 非決定性を確定させる。偶然に依存する decoy は decoy ではない。
    func testTheDeterminismCheckActuallyDetectsAReducerThatReadsItsOwnClock() {
        let decoy = SelfReadingClockDecoy()
        let snapshot = established(LivenessSample(lastRecvAt: t0, establishedAt: t0))

        let disagreement = firstDisagreement(reps: 200) {
            decoy.state(from: snapshot, now: t0)
        }
        XCTAssertEqual(disagreement, 0,
                       "自分で時計を読む reducer を検出できていない — 検査が無意味")

        // 逆向き: 同じ検査を本物に掛けたら nil（決定的）。
        XCTAssertNil(firstDisagreement(reps: 200) {
            TunnelUIReducer.state(from: snapshot, now: t0)
        })
    }

    // MARK: - 3. unknown / unverifiable は「死」ではない（D10）

    /// サンプルがまだ無いセッションは、いくら時間が経っても `unknown` のまま。
    /// ここが時間で悪化すると、echo をまだ 1 往復もしていない起動直後の
    /// セッションが「応答が途絶えています」に化ける。
    func testASessionWithNoLivenessSamplesStaysUnknownNoMatterHowLateItIsRead() {
        let snapshot = established(LivenessSample(establishedAt: t0))   // lastRecvAt: nil
        for offset in [Duration.zero, SSTPTiming.sstpFreshnessStale,
                       SSTPTiming.ownTimeout, SSTPTiming.ownTimeout * 1000] {
            let state = TunnelUIReducer.state(from: snapshot, now: t0.advanced(by: offset))
            XCTAssertEqual(UIFixtures.badge(of: state), .unknown,
                           "サンプル無しの状態が now = t0 + \(offset) で unknown から動いた")
        }
    }

    /// D10 の fail-open。ピアの自発往復が学習できなかった場合は
    /// 「確認できない」であって「切れた」ではない。
    func testFailOpenReportsUnverifiableRatherThanDead() {
        let notLearned = LivenessSample(lastRecvAt: t0, establishedAt: t0,
                                        lcpEchoEverAnswered: false,
                                        sstpFreshnessEnabled: false)
        // freshness が無効なので、どれだけ時間が経っても noResponse / dead にはならない。
        for offset in [Duration.zero, SSTPTiming.ownTimeout * 10] {
            XCTAssertEqual(
                UIFixtures.badge(of: TunnelUIReducer.state(from: established(notLearned),
                                                           now: t0.advanced(by: offset))),
                .unverifiable,
                "fail-open が死として描かれた（D10 違反）")
        }

        // LCP Echo に一度でも応答があれば、freshness 無効でも `alive` を主張してよい
        // （主オラクルが生きていると言っているので）。
        let echoAnswered = LivenessSample(lastRecvAt: t0, establishedAt: t0,
                                          lcpEchoEverAnswered: true,
                                          sstpFreshnessEnabled: false)
        XCTAssertEqual(
            UIFixtures.badge(of: TunnelUIReducer.state(from: established(echoAnswered),
                                                       now: t0.advanced(by: SSTPTiming.ownTimeout * 10))),
            .alive)
    }

    /// D10 のラッチ。**一度も応答が無いうちは miss カウンタを武装しない**。
    /// ここを取り違えると、echo に応答しない（が生きている）ピアを死と誤判定する。
    func testTheEchoMissCounterIsNotArmedBeforeTheFirstAnsweredEcho() {
        let neverAnswered = LivenessSample(lastRecvAt: t0, establishedAt: t0,
                                           lcpEchoConsecutiveMisses:
                                               SSTPTiming.lcpEchoMissThreshold * 10,
                                           lcpEchoEverAnswered: false)
        XCTAssertEqual(UIFixtures.badge(of: TunnelUIReducer.state(from: established(neverAnswered),
                                                                  now: t0)),
                       .alive,
                       "ラッチ前の miss で死と判定された（D10 のラッチが外れている）")

        // 武装後は閾値で死。閾値の 1 つ下ではまだ死なない（境界の両側を踏む）。
        let armedBelow = LivenessSample(lastRecvAt: t0, establishedAt: t0,
                                        lcpEchoConsecutiveMisses:
                                            SSTPTiming.lcpEchoMissThreshold - 1,
                                        lcpEchoEverAnswered: true)
        XCTAssertEqual(UIFixtures.badge(of: TunnelUIReducer.state(from: established(armedBelow),
                                                                  now: t0)),
                       .alive)

        let armedAt = LivenessSample(lastRecvAt: t0, establishedAt: t0,
                                     lcpEchoConsecutiveMisses: SSTPTiming.lcpEchoMissThreshold,
                                     lcpEchoEverAnswered: true)
        XCTAssertEqual(TunnelUIReducer.state(from: established(armedAt), now: t0),
                       .failed(.reconnectGaveUp),
                       "主オラクル（LCP Echo）の死宣告が UI に届いていない")
    }

    // MARK: - 4. 非確立フェーズは now に依存しない

    /// 確立以外のフェーズは時計に一切依存しない。ここが時間依存になると、
    /// 「読むたびに画面が変わる」不安定な UI になる。
    func testNonEstablishedPhasesIgnoreNowEntirely() {
        let phases: [(TunnelSnapshot.Phase, TunnelUIState)] = [
            (.loading, .loading),
            (.idle, .off),
            (.connecting(.auth), .connecting(stage: .auth)),
            (.disconnecting, .disconnecting),
        ]
        for (phase, expected) in phases {
            for offset in [Duration.zero, SSTPTiming.ownTimeout * 1000] {
                let snapshot = TunnelSnapshot(phase: phase, liveness:
                                                LivenessSample(lastRecvAt: t0))
                XCTAssertEqual(TunnelUIReducer.state(from: snapshot,
                                                     now: t0.advanced(by: offset)),
                               expected,
                               "\(phase) が now = t0 + \(offset) で変化した")
            }
        }
    }

    /// `failed` フェーズで理由が記録されていない場合の落ち先。
    /// 「無言で成功に見える」ことを防ぐための fallback がある、という事実の pin。
    func testAFailedPhaseWithoutARecordedErrorFallsBackToUnexpectedRatherThanLookingFine() {
        let snapshot = TunnelSnapshot(phase: .failed)     // lastError: nil
        let state = TunnelUIReducer.state(from: snapshot, now: t0)
        guard case .failed(let error) = state else {
            return XCTFail("理由の無い failed が failed 以外になった: \(state)")
        }
        XCTAssertEqual(error.code, TunnelUIError.unexpected(detail: "").code)
        XCTAssertFalse(error.message.isEmpty, "fallback の文言が空だと画面が無言になる")

        // 理由が記録されていれば、そちらが優先される（fallback に塗り潰されない）。
        var withReason = snapshot
        withReason.lastError = .credentialsRejected
        XCTAssertEqual(TunnelUIReducer.state(from: withReason, now: t0),
                       .failed(.credentialsRejected))
    }

    /// アドレスが無い確立（起こりうる: IPCP が address だけ Reject された等）でも
    /// 空文字ではなく `-` で描く。空文字だと「アドレス 」という壊れた行になる。
    func testAnEstablishedSessionWithoutAnAddressRendersAPlaceholderNotAnEmptyString() {
        var snapshot = established(LivenessSample(lastRecvAt: t0, establishedAt: t0))
        snapshot.address = nil
        guard case .sessionEstablished(let address, _, _, _) =
                TunnelUIReducer.state(from: snapshot, now: t0) else {
            return XCTFail("確立フェーズが確立状態にならなかった")
        }
        XCTAssertEqual(address, "-")
        XCTAssertFalse(address.isEmpty)
    }

    // MARK: - 代表 snapshot 集合（決定性の性質テスト用）

    struct SnapshotFixture {
        let label: String
        let snapshot: TunnelSnapshot
    }

    static func phaseLabel(_ phase: TunnelSnapshot.Phase) -> String {
        switch phase {
        case .loading:        return "loading"
        case .notConfigured:  return "notConfigured"
        case .idle:           return "idle"
        case .connecting:     return "connecting"
        case .established:    return "established"
        case .reconnecting:   return "reconnecting"
        case .autoConnectPaused: return "autoConnectPaused"
        case .disconnecting:  return "disconnecting"
        case .failed:         return "failed"
        }
    }

    /// 決定性を測るための代表 snapshot。**全 Phase**、死活の全構成、
    /// および欠落形（`address == nil` / `dns == []` / `establishedAtWall == nil`）を含める。
    /// 旧欠陥は「established かつ `establishedAtWall == nil`」でしか出なかったので、
    /// 欠落形を入れない代表集合では性質テストが空振りする。
    static func representativeSnapshots(t0: ContinuousClock.Instant) -> [SnapshotFixture] {
        let fresh = LivenessSample(lastRecvAt: t0, establishedAt: t0)
        let livenessCases: [(String, LivenessSample)] = [
            ("fresh", fresh),
            // サンプル無し（起動直後）
            ("noSamples", LivenessSample(establishedAt: t0)),
            // D10 の fail-open: 学習できず、echo にも一度も応答が無い
            ("failOpen/neverAnswered",
             LivenessSample(lastRecvAt: t0, establishedAt: t0,
                            lcpEchoEverAnswered: false, sstpFreshnessEnabled: false)),
            // fail-open だが echo には応答があった
            ("failOpen/answered",
             LivenessSample(lastRecvAt: t0, establishedAt: t0,
                            lcpEchoEverAnswered: true, sstpFreshnessEnabled: false)),
            // 主オラクルが死を宣告
            ("echoDead",
             LivenessSample(lastRecvAt: t0, establishedAt: t0,
                            lcpEchoConsecutiveMisses: SSTPTiming.lcpEchoMissThreshold,
                            lcpEchoEverAnswered: true)),
            // ラッチ未武装のまま miss が積まれている（死と判定してはならない形）
            ("echoUnarmed",
             LivenessSample(lastRecvAt: t0, establishedAt: t0,
                            lcpEchoConsecutiveMisses: SSTPTiming.lcpEchoMissThreshold * 5,
                            lcpEchoEverAnswered: false)),
        ]

        var out: [SnapshotFixture] = [
            .init(label: "loading", snapshot: TunnelSnapshot(phase: .loading, liveness: fresh)),
            .init(label: "idle", snapshot: TunnelSnapshot(phase: .idle, liveness: fresh)),
            .init(label: "disconnecting",
                  snapshot: TunnelSnapshot(phase: .disconnecting,
                                           address: UIFixtures.address, liveness: fresh)),
            .init(label: "failed/withReason",
                  snapshot: TunnelSnapshot(phase: .failed, liveness: fresh,
                                           lastError: .credentialsRejected)),
            // 理由なしの failed は reducer が fallback を作る経路（ここも決定的でなければならない）
            .init(label: "failed/noReason",
                  snapshot: TunnelSnapshot(phase: .failed, liveness: fresh, lastError: nil)),
            // ★ 以下 3 つは代表集合に**無かった**（`notConfigured` は 2026-08-29 に、
            //   `reconnecting` / `autoConnectPaused` は 2026-08-30 に足した phase）。
            //   下限が 6 のままだったので、覆っていないことに気づけなかった。
            //   いまは下限をソースの case 数から導くので、足し忘れが落ちる。
            .init(label: "notConfigured",
                  snapshot: TunnelSnapshot(phase: .notConfigured, liveness: fresh)),
            .init(label: "reconnecting",
                  snapshot: TunnelSnapshot(phase: .reconnecting(attempt: 2, of: 5),
                                           liveness: fresh)),
            .init(label: "autoConnectPaused",
                  snapshot: TunnelSnapshot(phase: .autoConnectPaused, liveness: fresh)),
        ]
        for stage in ConnectingStage.allCases {
            out.append(.init(label: "connecting(\(stage.rawValue))",
                             snapshot: TunnelSnapshot(phase: .connecting(stage), liveness: fresh)))
        }
        for (name, sample) in livenessCases {
            for wall in [UIFixtures.establishedAtWall, nil] as [Date?] {
                out.append(.init(
                    label: "established/\(name)/wall=\(wall == nil ? "nil" : "set")",
                    snapshot: TunnelSnapshot(phase: .established,
                                             address: UIFixtures.address,
                                             dns: UIFixtures.dns,
                                             establishedAtWall: wall,
                                             liveness: sample,
                                             scope: .noRoutes)))
            }
        }
        // 欠落形と routed == true（この build では作れないが reducer は通せる）
        out.append(.init(label: "established/noAddress/emptyDNS/noWall",
                         snapshot: TunnelSnapshot(phase: .established, address: nil, dns: [],
                                                  establishedAtWall: nil, liveness: fresh,
                                                  scope: .noRoutes)))
        out.append(.init(label: "established/routed/noWall",
                         snapshot: TunnelSnapshot(phase: .established,
                                                  address: UIFixtures.address, dns: [],
                                                  establishedAtWall: nil, liveness: fresh,
                                                  scope: .all)))
        return out
    }
}
