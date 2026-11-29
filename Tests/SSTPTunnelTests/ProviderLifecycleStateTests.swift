import XCTest
import SSTPCore
@testable import SSTPTunnelKit

/// `ProviderLifecycleState` の世代ゲートの振る舞い。production が呼ぶ API だけで書く
/// （`begin(startedAt:)` / `claimSettlement(_:cleanup:)` / `withTeardownCurrent` /
/// `claimReadLoop` / `isCurrent` / `invalidate`）。
final class ProviderLifecycleStateTests: XCTestCase {

    // MARK: - 世代

    func testLifecycleGenerationRejectsStaleSettlesAndAllowsRestart() {
        let state = ProviderLifecycleState()
        let first = state.begin(startedAt: .now).generation
        XCTAssertNotNil(state.claimSettlement(first, cleanup: false))

        state.invalidate()
        let second = state.begin(startedAt: .now).generation
        XCTAssertNotEqual(first, second)
        XCTAssertNil(state.claimSettlement(first, cleanup: false),
                     "old lifecycle settled the new start")
        XCTAssertNotNil(state.claimSettlement(second, cleanup: false))
        XCTAssertNil(state.claimSettlement(second, cleanup: false),
                     "completion was delivered twice")
    }

    func testLifecycleGenerationRejectsOldPacketReadLoop() {
        let state = ProviderLifecycleState()
        let first = state.begin(startedAt: .now).generation
        XCTAssertTrue(state.claimReadLoop(first))

        let second = state.begin(startedAt: .now).generation
        XCTAssertFalse(state.claimReadLoop(first), "old read callback claimed the new lifecycle")
        XCTAssertTrue(state.claimReadLoop(second))
        XCTAssertFalse(state.claimReadLoop(second), "read loop was started twice")
    }

    // MARK: - context への結びつき

    func testStartedAtAndErrorSettlementAreBoundToTheirContext() {
        let state = ProviderLifecycleState()
        let startedAt = ContinuousClock.now.advanced(by: .seconds(-5))
        let first = state.begin(startedAt: startedAt)
        XCTAssertEqual(first.startedAt, startedAt)
        XCTAssertEqual(state.currentStartedAt(), startedAt)

        let secondStartedAt = ContinuousClock.now
        let second = state.begin(startedAt: secondStartedAt)
        XCTAssertEqual(second.startedAt, secondStartedAt)
        XCTAssertEqual(state.currentStartedAt(), secondStartedAt,
                       "startedAt が前の世代の context に結びついたまま")

        // エラー完了（cleanup: true）はその世代が持つ資源を畳む。
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        second.sessionTask = task
        XCTAssertTrue(state.claimSettlement(second.generation, cleanup: true) === second)
        XCTAssertTrue(task.isCancelled, "エラー完了がセッションを畳んでいない")
        XCTAssertNil(second.sessionTask)
    }

    // ★ 「前の lifecycle の資格情報が新しい lifecycle を満たさない」の引き受け先。
    //   資格情報は start ごとに局所変数へ解決し、context には預けない。残る共有面は
    //   context の資源だけなので、再起動で古い context の資源が畳まれ、新しい
    //   context が空で始まることを固定する。
    func testRestartCancelsTheOldContextAndStartsTheNewOneEmpty() {
        let state = ProviderLifecycleState()
        let first = state.begin(startedAt: .now)
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        first.sessionTask = task
        first.networkSource = .mode(.all)
        first.readBatches = 7

        let second = state.begin(startedAt: .now)
        XCTAssertFalse(second === first)
        XCTAssertTrue(task.isCancelled, "再起動で古い世代のセッションが生き残った")
        XCTAssertNil(first.sessionTask)
        XCTAssertNil(second.sessionTask)
        XCTAssertNil(second.heartbeat)
        XCTAssertNil(second.transport)
        XCTAssertEqual(second.networkSource, .mode(.vpnSubnet), "古い世代の状態が新しい世代へ漏れた")
        XCTAssertEqual(second.readBatches, 0)
        XCTAssertFalse(state.isCurrent(first.generation))
        XCTAssertTrue(state.isCurrent(second.generation))
    }

    // MARK: - 後始末の権利

    // ★ 実測（2026-10-01）: 接続後に Wi-Fi が落ちてセッションが失敗しても、
    //   startTunnel の完了は IPCP で済んでいるため後始末が走らず、OS 上は
    //   Connected のまま残った。完了の配達と、トンネルの後始末は別の権利である。
    func testTeardownAfterASuccessfulStartStillRunsButDoesNotCompleteTwice() {
        let state = ProviderLifecycleState()
        let context = state.begin(startedAt: .now)
        // IPCP 到達時の成功完了（PacketTunnelProvider.settle(…, nil) と同じ呼び方）。
        XCTAssertNotNil(state.claimSettlement(context.generation, cleanup: false))

        let pending = state.withTeardownCurrent(context.generation) { $0 }
        XCTAssertEqual(pending, false,
                       "接続済みのセッションが落ちたのに後始末が走らない（または完了を二重に配る）")
        XCTAssertNil(state.withTeardownCurrent(context.generation) { $0 },
                     "同じ世代の後始末が 2 回走った")
    }

    func testTeardownBeforeCompletionDeliversCompletionExactlyOnce() {
        let state = ProviderLifecycleState()
        let context = state.begin(startedAt: .now)

        XCTAssertEqual(state.withTeardownCurrent(context.generation) { $0 }, true,
                       "未完了の startTunnel に失敗を配れない")
        XCTAssertNil(state.claimSettlement(context.generation, cleanup: false),
                     "後始末で完了を配ったあとに、もう一度完了できてしまう")
    }

    // ★ IPCP 後に utun 設定の適用が失敗した経路: settle(error) が失敗の完了を配り、
    //   その場で後始末も済ませている。続く session の CancellationError で
    //   もう一度 cancelTunnelWithError を呼ぶと、アプリが読む切断理由を
    //   設定失敗から `session` へ上書きしうる。エラー完了は後始末を兼ねる。
    func testAnErrorCompletionAlreadyCountsAsTheTeardown() {
        let state = ProviderLifecycleState()
        let context = state.begin(startedAt: .now)
        XCTAssertNotNil(state.claimSettlement(context.generation, cleanup: true))

        XCTAssertNil(state.withTeardownCurrent(context.generation) { $0 },
                     "失敗で完了した世代に、もう一度トンネル停止と理由の上書きが走る")
    }

    func testTeardownIgnoresAStaleOrStoppedGeneration() {
        let state = ProviderLifecycleState()
        let old = state.begin(startedAt: .now)
        let current = state.begin(startedAt: .now)
        XCTAssertNil(state.withTeardownCurrent(old.generation) { $0 },
                     "古い世代の失敗が新しい接続を止めた")

        state.invalidate()
        XCTAssertNil(state.withTeardownCurrent(current.generation) { $0 },
                     "stopTunnel 済みの世代でもう一度後始末が走った")

        let restarted = state.begin(startedAt: .now)
        XCTAssertEqual(state.withTeardownCurrent(restarted.generation) { $0 }, true,
                       "再起動した世代の後始末が前の世代の印で塞がれた")
    }

    // MARK: - ゲートの直列化

    func testLifecycleGateSerializesTeardownAgainstRestart() {
        let state = ProviderLifecycleState()
        let first = state.begin(startedAt: .now).generation
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let restartAttempted = DispatchSemaphore(value: 0)
        let restartFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            state.withTeardownCurrent(first) { _ in
                entered.signal()
                _ = release.wait(timeout: .now() + 1)
            }
        }

        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        DispatchQueue.global().async {
            // Signal immediately before begin so the timed-out assertion
            // cannot pass merely because this worker was not scheduled yet.
            restartAttempted.signal()
            _ = state.begin(startedAt: .now)
            restartFinished.signal()
        }

        XCTAssertEqual(restartAttempted.wait(timeout: .now() + 1), .success)
        // The restart cannot pass the lifecycle gate while the old provider-
        // wide teardown action is still in progress.
        XCTAssertEqual(restartFinished.wait(timeout: .now() + .milliseconds(50)), .timedOut)
        release.signal()
        XCTAssertEqual(restartFinished.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(state.isCurrent(first), "restart did not invalidate old generation")
    }

    // 古い世代の完了・後始末が `begin` と競っても、新しい世代の「完了済み」「後始末済み」の
    // 印を立てない。どちらの順で interleave しても最終状態は同じでなければならない。
    func testStaleSettlementRacingRestartNeverPoisonsTheNewGeneration() {
        for iteration in 0..<200 {
            for useTeardown in [false, true] {
                let state = ProviderLifecycleState()
                let first = state.begin(startedAt: .now)
                let group = DispatchGroup()
                let outcome = Outcome()

                DispatchQueue.global().async(group: group) {
                    if useTeardown {
                        _ = state.withTeardownCurrent(first.generation) { _ in true }
                    } else {
                        outcome.claimed = state.claimSettlement(first.generation, cleanup: true)
                    }
                }
                DispatchQueue.global().async(group: group) {
                    outcome.second = state.begin(startedAt: .now)
                }
                XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

                guard let second = outcome.second else { return XCTFail("restart did not finish") }
                if let claimed = outcome.claimed {
                    XCTAssertTrue(claimed === first, "settlement returned a context of another generation")
                }
                XCTAssertFalse(state.isCurrent(first.generation), "iteration \(iteration)")
                XCTAssertTrue(state.isCurrent(second.generation))
                XCTAssertNil(state.claimSettlement(first.generation, cleanup: false),
                             "old generation settled after the restart")
                XCTAssertNotNil(state.claimSettlement(second.generation, cleanup: false),
                                "a stale settle/teardown poisoned the new generation (iteration \(iteration))")
            }
        }
    }

    // MARK: - 表: (phase × op × token の新旧) → 現コードの結果（WP8）

    // ★ 期待値は「あるべき姿」ではなく、表を書いた時点（2026-10-04）の実装が返した値。
    //   各行は新しい `ProviderLifecycleState` で「begin（古い token）→ begin（新しい token）
    //   → setup → op」を流し、そのあと次の状態を読む（`probe`。tornDown の区別と
    //   読み取りループの印はテスト専用アクセサで読む — 計画 C C12）。
    //   同じ行を `LifecycleMachine` にも直接流す（純粋版の表）。片方だけ変えると赤になる。
    //   行を反転させるのは §5 の承認を得た変更だけ（例: S5）。
    //
    //   列: allowed = op が受け付けられたか（begin は常に true、invalidate は context が
    //   あったか、settle は context を返したか、teardown は body が走ったか、claimReadLoop /
    //   isCurrent / withCurrent は真偽そのもの）。pending = この op が startTunnel の完了を
    //   配る番を得たか（settle は allowed と同じ、teardown は body に渡る値、他は false）。
    //   next = op 後の phase。readLoop = op 後に読み取りループが開始済みか。
    //   cancels = op の前に「現在」だった context の `cancel()` を op 自身が呼んだか
    //   （teardown の cancel は provider が渡す body が呼ぶので、ここでは false）。
    //   settle が返す context は常にその token を begin した context と同一（`settle` の
    //   `settled === context` が冗長である根拠。`runStateRow` が allowed の全行で確かめる）。
    //   「0 回」の行: 世代が差し替えられた（stale）settle は allowed=false・pending=false。

    enum TablePhase: Equatable { case starting, completed, tornDown, stopped }
    enum TableSetup {
        case starting, completed, tornDownByTeardown, tornDownAfterCompleted, tornDownBySettleErr, stopped
        case startingReadLoop, completedReadLoop, tornDownReadLoop, stoppedReadLoop
    }
    enum TableOp { case begin, invalidate, settleOK, settleErr, teardown, claimReadLoop, isCurrent, withCurrent }
    enum TableToken { case new, stale }

    struct TableRow {
        let setup: TableSetup, op: TableOp, token: TableToken
        let allowed: Bool, pending: Bool, next: TablePhase, readLoop: Bool, cancels: Bool
        let line: UInt
    }

    /// setup を現在の token に対する op の列で表す（両 driver が同じ手順を踏む）。
    static func steps(_ setup: TableSetup) -> [TableOp] {
        switch setup {
        case .starting: return []
        case .completed: return [.settleOK]
        case .tornDownByTeardown: return [.teardown]
        case .tornDownAfterCompleted: return [.settleOK, .teardown]
        case .tornDownBySettleErr: return [.settleErr]
        case .stopped: return [.invalidate]
        case .startingReadLoop: return [.claimReadLoop]
        case .completedReadLoop: return [.claimReadLoop, .settleOK]
        case .tornDownReadLoop: return [.claimReadLoop, .teardown]
        case .stoppedReadLoop: return [.claimReadLoop, .invalidate]
        }
    }

    private static func row(_ setup: TableSetup, _ op: TableOp, _ token: TableToken,
                            allowed: Bool, pending: Bool = false, next: TablePhase,
                            readLoop: Bool = false, cancels: Bool = false,
                            line: UInt = #line) -> TableRow {
        TableRow(setup: setup, op: op, token: token, allowed: allowed, pending: pending,
                 next: next, readLoop: readLoop, cancels: cancels, line: line)
    }

    /// starting / completed / tornDown の 3 経路 / stopped で共通の「何もしない」行。
    private static func rejected(_ setup: TableSetup, _ ops: [TableOp], _ token: TableToken,
                                 next: TablePhase, line: UInt = #line) -> [TableRow] {
        ops.map { row(setup, $0, token, allowed: false, next: next, line: line) }
    }

    private static func tornDownRows(_ s: TableSetup) -> [TableRow] {
        [row(s, .begin, .new, allowed: true, next: .starting, cancels: true),
         row(s, .begin, .stale, allowed: true, next: .starting, cancels: true),
         row(s, .invalidate, .new, allowed: true, next: .stopped, cancels: true),
         row(s, .invalidate, .stale, allowed: true, next: .stopped, cancels: true),
         row(s, .settleOK, .new, allowed: false, next: .tornDown),
         row(s, .settleErr, .new, allowed: false, next: .tornDown),
         row(s, .teardown, .new, allowed: false, next: .tornDown),
         // §5 S5 で修正済み（計画 C C12）: 畳んだ世代は「現在」ではない。読み取りループは
         //   開始されず（印も立たない）、withCurrent の body も走らない
         row(s, .claimReadLoop, .new, allowed: false, next: .tornDown),
         // §5 S5 で修正済み（計画 C C12）: 畳んだ世代の isCurrent は false
         row(s, .isCurrent, .new, allowed: false, next: .tornDown),
         // §5 S5 で修正済み（計画 C C12）: 畳んだ世代の withCurrent は body を呼ばず nil
         row(s, .withCurrent, .new, allowed: false, next: .tornDown)]
        + rejected(s, [.settleOK, .settleErr, .teardown, .claimReadLoop, .isCurrent, .withCurrent],
                   .stale, next: .tornDown)
    }

    static let lifecycleTable: [TableRow] = {
        var rows: [TableRow] = []
        // starting（begin 済み・未 settle）
        rows += [
            row(.starting, .begin, .new, allowed: true, next: .starting, cancels: true),
            row(.starting, .begin, .stale, allowed: true, next: .starting, cancels: true),
            row(.starting, .invalidate, .new, allowed: true, next: .stopped, cancels: true),
            row(.starting, .invalidate, .stale, allowed: true, next: .stopped, cancels: true),
            row(.starting, .settleOK, .new, allowed: true, pending: true, next: .completed),
            row(.starting, .settleErr, .new, allowed: true, pending: true, next: .tornDown, cancels: true),
            row(.starting, .teardown, .new, allowed: true, pending: true, next: .tornDown),
            row(.starting, .claimReadLoop, .new, allowed: true, next: .starting, readLoop: true),
            row(.starting, .isCurrent, .new, allowed: true, next: .starting),
            row(.starting, .withCurrent, .new, allowed: true, next: .starting),
        ]
        // 「0 回」: 世代が差し替えられた settle は完了を配らない（stale の settleOK / settleErr）。
        rows += rejected(.starting, [.settleOK, .settleErr, .teardown, .claimReadLoop, .isCurrent, .withCurrent],
                         .stale, next: .starting)
        // completed（settleOK を配った）
        rows += [
            row(.completed, .begin, .new, allowed: true, next: .starting, cancels: true),
            row(.completed, .begin, .stale, allowed: true, next: .starting, cancels: true),
            row(.completed, .invalidate, .new, allowed: true, next: .stopped, cancels: true),
            row(.completed, .invalidate, .stale, allowed: true, next: .stopped, cancels: true),
            row(.completed, .settleOK, .new, allowed: false, next: .completed),
            // 完了後の失敗 settle は何もしない（tornDown へ進まず、cancel もしない）。
            row(.completed, .settleErr, .new, allowed: false, next: .completed),
            row(.completed, .teardown, .new, allowed: true, pending: false, next: .tornDown),
            row(.completed, .claimReadLoop, .new, allowed: true, next: .completed, readLoop: true),
            row(.completed, .isCurrent, .new, allowed: true, next: .completed),
            row(.completed, .withCurrent, .new, allowed: true, next: .completed),
        ]
        rows += rejected(.completed, [.settleOK, .settleErr, .teardown, .claimReadLoop, .isCurrent, .withCurrent],
                         .stale, next: .completed)
        // tornDown（teardown または settleErr）: 入口 3 つで同じ振る舞い
        rows += tornDownRows(.tornDownByTeardown)
        rows += tornDownRows(.tornDownAfterCompleted)
        rows += tornDownRows(.tornDownBySettleErr)
        // stopped（invalidate 後・context なし）
        rows += [
            row(.stopped, .begin, .new, allowed: true, next: .starting),
            row(.stopped, .begin, .stale, allowed: true, next: .starting),
            row(.stopped, .invalidate, .new, allowed: false, next: .stopped),
            row(.stopped, .invalidate, .stale, allowed: false, next: .stopped),
        ]
        for token in [TableToken.new, .stale] {
            rows += rejected(.stopped, [.settleOK, .settleErr, .teardown, .claimReadLoop, .isCurrent, .withCurrent],
                             token, next: .stopped)
        }
        // 読み取りループ開始済み（新しい token のみ）
        rows += [
            row(.startingReadLoop, .begin, .new, allowed: true, next: .starting, cancels: true),
            row(.startingReadLoop, .invalidate, .new, allowed: true, next: .stopped, cancels: true),
            row(.startingReadLoop, .settleOK, .new, allowed: true, pending: true, next: .completed, readLoop: true),
            row(.startingReadLoop, .settleErr, .new, allowed: true, pending: true, next: .tornDown,
                readLoop: true, cancels: true),
            row(.startingReadLoop, .teardown, .new, allowed: true, pending: true, next: .tornDown, readLoop: true),
            row(.startingReadLoop, .claimReadLoop, .new, allowed: false, next: .starting, readLoop: true),
            row(.startingReadLoop, .isCurrent, .new, allowed: true, next: .starting, readLoop: true),
            row(.startingReadLoop, .withCurrent, .new, allowed: true, next: .starting, readLoop: true),
            row(.completedReadLoop, .claimReadLoop, .new, allowed: false, next: .completed, readLoop: true),
            row(.tornDownReadLoop, .claimReadLoop, .new, allowed: false, next: .tornDown, readLoop: true),
            row(.stoppedReadLoop, .claimReadLoop, .new, allowed: false, next: .stopped),
            row(.stoppedReadLoop, .begin, .new, allowed: true, next: .starting),
        ]
        return rows
    }()

    func testLifecycleTableCoversEveryPhaseOpAndToken() {
        // 表が空振りしない: 行数の下限と、(phase × op × token) の全組合せの被覆。
        XCTAssertEqual(Self.lifecycleTable.count, 108)
        let ops: [TableOp] = [.begin, .invalidate, .settleOK, .settleErr, .teardown,
                              .claimReadLoop, .isCurrent, .withCurrent]
        for setup in [TableSetup.starting, .completed, .tornDownByTeardown,
                      .tornDownAfterCompleted, .tornDownBySettleErr, .stopped] {
            for op in ops {
                for token in [TableToken.new, .stale] {
                    let n = Self.lifecycleTable.filter {
                        $0.setup == setup && $0.op == op && $0.token == token
                    }.count
                    XCTAssertEqual(n, 1, "表に (\(setup), \(op), \(token)) の行が \(n) 本ある")
                }
            }
        }
    }

    func testLifecycleTableOnTheLockedState() {
        for row in Self.lifecycleTable { runStateRow(row) }
    }

    private func runStateRow(_ row: TableRow) {
        let where_ = "(\(row.setup), \(row.op), \(row.token))"
        let state = ProviderLifecycleState()
        let stale = state.begin(startedAt: .now)
        var current = state.begin(startedAt: .now)

        @discardableResult
        func perform(_ op: TableOp, _ token: UInt64) -> (allowed: Bool, pending: Bool) {
            switch op {
            case .begin:
                current = state.begin(startedAt: .now)
                return (true, false)
            case .invalidate:
                return (state.invalidate() != nil, false)
            case .settleOK, .settleErr:
                let settled = state.claimSettlement(token, cleanup: op == .settleErr)
                if let settled {
                    let begun = token == current.generation ? current : stale
                    XCTAssertTrue(settled === begun && settled.generation == token,
                                  "settle が token を begin した context 以外を返した \(where_)",
                                  line: row.line)
                }
                return (settled != nil, settled != nil)
            case .teardown:
                guard let pending = state.withTeardownCurrent(token, { $0 }) else { return (false, false) }
                return (true, pending)
            case .claimReadLoop:
                return (state.claimReadLoop(token), false)
            case .isCurrent:
                return (state.isCurrent(token), false)
            case .withCurrent:
                return (state.withCurrent(token) { true } != nil, false)
            }
        }

        for step in Self.steps(row.setup) { perform(step, current.generation) }

        let sentinel = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { sentinel.cancel() }
        current.sessionTask = sentinel
        let token = row.token == .new ? current.generation : stale.generation
        let result = perform(row.op, token)
        let cancelled = sentinel.isCancelled
        let (next, readLoop) = Self.probe(state, current.generation)

        XCTAssertEqual(result.allowed, row.allowed, "allowed \(where_)", line: row.line)
        XCTAssertEqual(result.pending, row.pending, "pending \(where_)", line: row.line)
        XCTAssertEqual(next, row.next, "next \(where_)", line: row.line)
        XCTAssertEqual(readLoop, row.readLoop, "readLoop \(where_)", line: row.line)
        XCTAssertEqual(cancelled, row.cancels, "cancels \(where_)", line: row.line)
    }

    // 純粋版: 同じ行をロックも context も無い `LifecycleMachine` に直接流す。
    //   cancels 列は context を持たない機械では観測できないので見ない（ロック側の表が見る）。
    //   withCurrent は機械では `.isCurrent` と同じ判定。
    func testLifecycleTableOnThePureMachine() {
        for row in Self.lifecycleTable { runMachineRow(row) }
    }

    private func runMachineRow(_ row: TableRow) {
        let where_ = "(\(row.setup), \(row.op), \(row.token))"
        var machine = LifecycleMachine()
        _ = machine.apply(.begin, token: 0)
        let stale = machine.generation
        _ = machine.apply(.begin, token: 0)
        var current = machine.generation

        func perform(_ op: TableOp, _ token: UInt64) -> LifecycleMachine.Outcome {
            let mapped: LifecycleMachine.Op
            switch op {
            case .begin: mapped = .begin
            case .invalidate: mapped = .invalidate
            case .settleOK: mapped = .settleOK
            case .settleErr: mapped = .settleErr
            case .teardown: mapped = .teardown
            case .claimReadLoop: mapped = .claimReadLoop
            case .isCurrent, .withCurrent: mapped = .isCurrent
            }
            let outcome = machine.apply(mapped, token: token)
            if op == .begin { current = machine.generation }
            return outcome
        }

        for step in Self.steps(row.setup) { _ = perform(step, current) }
        let outcome = perform(row.op, row.token == .new ? current : stale)

        let next: TablePhase
        if machine.hasContext && machine.generation == current {
            switch machine.phase {
            case .starting: next = .starting
            case .completed: next = .completed
            case .tornDown: next = .tornDown
            }
        } else {
            next = .stopped
        }
        let readLoop = next != .stopped && machine.readLoopStarted

        XCTAssertEqual(outcome, LifecycleMachine.Outcome(allowed: row.allowed, completionPending: row.pending),
                       "outcome \(where_)", line: row.line)
        XCTAssertEqual(next, row.next, "next \(where_)", line: row.line)
        XCTAssertEqual(readLoop, row.readLoop, "readLoop \(where_)", line: row.line)
    }

    /// (phase, readLoop) を読む。状態は変えない。
    /// ★ §5 S5 の修正（計画 C C12）で畳んだ世代の `isCurrent` / `claimReadLoop` は false に
    ///   なったので、tornDown と stopped の区別はテスト専用の `phaseForTesting` で、
    ///   読み取りループの印は `readLoopStartedForTesting` で読む。`invalidate` / `begin` は
    ///   phase を starting に戻すので、「現在でない & tornDown」は畳んだ現世代に限られる。
    private static func probe(_ state: ProviderLifecycleState, _ token: UInt64) -> (TablePhase, Bool) {
        let phase = state.phaseForTesting
        let readLoop = state.readLoopStartedForTesting
        guard state.isCurrent(token) else {
            return phase == .tornDown ? (.tornDown, readLoop) : (.stopped, false)
        }
        XCTAssertNotNil(state.withCurrent(token, { true }), "isCurrent と withCurrent が食い違った")
        switch phase {
        case .starting: return (.starting, readLoop)
        case .completed: return (.completed, readLoop)
        case .tornDown:
            XCTFail("tornDown なのに isCurrent が true")
            return (.tornDown, readLoop)
        }
    }

    // MARK: - source pin: 死んだ API・field を戻さない

    func testLifecycleContextHasNoDeadFields() throws {
        let src = try Self.providerSource()
        let context = try Self.section(of: src,
                                       from: "final class ProviderLifecycleContext",
                                       to: "final class ProviderLifecycleState")
        for dead in ["let inbox", "var credentialReceiver", "var expectedUsername",
                     "var appliedAddress", "var appliedMode"] {
            XCTAssertFalse(context.contains(dead),
                           "ProviderLifecycleContext に production が読まない field `\(dead)` が戻っている")
        }
        let inboxSource = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/CredentialInbox.swift"), encoding: .utf8)
        XCTAssertFalse(inboxSource.contains("final class CredentialInbox"),
                       "配達も待機もされない受け口 CredentialInbox が戻っている")
    }

    func testLifecycleStateHasNoDeadAPIs() throws {
        let src = try Self.providerSource()
        let state = try Self.section(of: src,
                                     from: "final class ProviderLifecycleState",
                                     to: "@objc(SSTPPacketTunnelProvider)")
        for dead in ["func withCurrentContext", "func withSettledCurrent",
                     "func claimSettle(", "func begin()"] {
            XCTAssertFalse(state.contains(dead),
                           "ProviderLifecycleState に production が呼ばない API `\(dead)` が戻っている")
        }
    }

    // MARK: - helpers

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var _claimed: ProviderLifecycleContext?
        private var _second: ProviderLifecycleContext?
        var claimed: ProviderLifecycleContext? {
            get { lock.lock(); defer { lock.unlock() }; return _claimed }
            set { lock.lock(); _claimed = newValue; lock.unlock() }
        }
        var second: ProviderLifecycleContext? {
            get { lock.lock(); defer { lock.unlock() }; return _second }
            set { lock.lock(); _second = newValue; lock.unlock() }
        }
    }

    private struct PinRangeError: Error {}

    private static func providerSource() throws -> String {
        try String(contentsOf: repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
    }

    private static func section(of src: String, from start: String, to end: String) throws -> String {
        guard let s = src.range(of: start),
              let e = src.range(of: end, range: s.upperBound..<src.endIndex) else {
            XCTFail("pin の範囲を読めていない（\(start) … \(end)）。pin が空振りする")
            throw PinRangeError()
        }
        return String(src[s.upperBound..<e.lowerBound])
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
