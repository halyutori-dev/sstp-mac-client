// ProviderLifecycleMachine.swift — `ProviderLifecycleState` の判断だけを取り出した純粋な状態機械。
//
// ★ ロックも context も持たない値型。`ProviderLifecycleState` がロックを取ったうえで
//   `apply` に委譲し、`Outcome.allowed` のときだけ context の `cancel()` や body を呼ぶ。
//   判断（どの op を受け付けるか、完了を配る番は誰か）はここだけにある。
//
// ★ 世代ごとの「一度だけ」の印は `phase` と `readLoopStarted` の 2 つに集約する。
//   以前は settled / teardown / readLoop の 3 つの世代番号で持ち、「teardown 済みで
//   未 settle」という到達しない組合せを表現できた。teardown は必ず settled も立てるので、
//   (settled, teardown) の到達可能な組は starting / completed / tornDown の 3 つだけ。
//
// ★ 世代の同一性は `hasContext && generation == token` の 1 本。begin が配った token は
//   世代ごとに一意なので、ロック側の `currentContext?.generation == token` と同値。
//   「現在」（`isCurrent` / `claimReadLoop` が通る）はそれに `phase != .tornDown` を足したもの。
//   ⇒ `isCurrent == false` は「停止後（invalidate）・差し替え後（begin）」だけでなく
//   「畳んだ後（teardown / settleErr）」も含む。畳んだ世代の後続作業（utun 設定の完了、
//   読み取りループ、heartbeat、writePackets）はここで止まる。
//
// ★ §5 S5 で修正済み（計画 C C12）: tornDown の `isCurrent` / `claimReadLoop` は false。
//   表テスト（`ProviderLifecycleStateTests`）の S5 行がこれを固定している。

/// One provider's start/stop lifecycle decisions, without locks or resources.
struct LifecycleMachine: Equatable {
    enum Phase: Equatable {
        /// begin 済みで、startTunnel の完了をまだ配っていない。
        case starting
        /// 成功の完了（settleOK）を配った。後始末の権利はまだ残っている。
        case completed
        /// 後始末（teardown）か失敗の完了（settleErr）が済んだ。完了ももう配らない。
        case tornDown
    }

    /// `begin` / `invalidate` は token を見ない（世代を進める側なので）。
    enum Op: Equatable {
        case begin, invalidate, settleOK, settleErr, teardown, claimReadLoop, isCurrent
    }

    struct Outcome: Equatable {
        /// op を受け付けたか。begin は常に true、invalidate は context があったか。
        let allowed: Bool
        /// この op が startTunnel の完了を配る番を得たか。settleOK / settleErr は
        /// allowed と同じ、teardown は未完了の世代を畳んだか。それ以外は常に false。
        let completionPending: Bool
    }

    private(set) var phase: Phase = .starting
    private(set) var readLoopStarted = false
    private(set) var generation: UInt64 = 0
    private(set) var hasContext = false

    mutating func apply(_ op: Op, token: UInt64) -> Outcome {
        let current = hasContext && generation == token
        switch op {
        case .begin:
            generation &+= 1
            hasContext = true
            phase = .starting
            readLoopStarted = false
            return Outcome(allowed: true, completionPending: false)
        case .invalidate:
            let had = hasContext
            hasContext = false
            generation &+= 1
            phase = .starting
            readLoopStarted = false
            return Outcome(allowed: had, completionPending: false)
        case .isCurrent:
            return Outcome(allowed: current && phase != .tornDown, completionPending: false)
        case .settleOK, .settleErr:
            guard current, phase == .starting else {
                return Outcome(allowed: false, completionPending: false)
            }
            // An error completion is this generation's teardown. A later
            // teardown (the session's CancellationError) must not cancel again
            // and overwrite the reason the app reads.
            phase = op == .settleErr ? .tornDown : .completed
            return Outcome(allowed: true, completionPending: true)
        case .teardown:
            guard current, phase != .tornDown else {
                return Outcome(allowed: false, completionPending: false)
            }
            let completionPending = phase == .starting
            phase = .tornDown
            return Outcome(allowed: true, completionPending: completionPending)
        case .claimReadLoop:
            guard current, phase != .tornDown, !readLoopStarted else {
                return Outcome(allowed: false, completionPending: false)
            }
            readLoopStarted = true
            return Outcome(allowed: true, completionPending: false)
        }
    }
}
