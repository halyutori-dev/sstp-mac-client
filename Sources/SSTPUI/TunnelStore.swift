// TunnelStore.swift — W4-1 / U1。UI が状態を読む**唯一の場所**。
//
// 責務は「最新の TunnelSnapshot を持つ」と「そこから状態と表示を導出する」だけ。
// ネットワーク・タイマ・資格情報は一切持たない（持たせた瞬間に UI の検証が実 I/O に
// 依存し、純関数として swift test で確かめられなくなる。SSTPUI が AppKit/SwiftUI を
// import しないのと同じ理由の分離）。
//
// ★D9 の要点 — ここが本ファイルの存在理由:
//   `state` / `presentation` は **保存しない**。読むたびに f(snapshot, now()) を評価する。
//   保存（キャッシュ）すると「新しい snapshot は届かないが時間だけ経った」場合に判定が
//   凍り、応答が途絶えたセッションを「応答あり」と描き続ける。これは UI が嘘をつく形の
//   一つで、W4-1 の拒否権に直接反する。
//   時計は注入する（既定は実時計）。テストは `now` を進めるだけで
//   alive → noResponse → failed(.reconnectGaveUp) を歩けなければならない。

import Foundation
import Combine
import SSTPCore

@MainActor
public final class TunnelStore: ObservableObject {

    /// 注入された時計。テストは進めたいだけ進められる箱を渡す。
    /// **`Date` ではなく `ContinuousClock.Instant`**（時計合わせやスリープで巻き戻らない）。
    private let clock: () -> ContinuousClock.Instant

    /// セッション側から届いた最新のスナップショット。**唯一の保存状態**。
    public private(set) var snapshot: TunnelSnapshot

    public init(snapshot: TunnelSnapshot = TunnelSnapshot(),
                clock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.snapshot = snapshot
        self.clock = clock
    }

    // MARK: - 導出（読むたびに評価する。絶対にキャッシュしない）

    /// 現在の状態。**計算プロパティであることが契約**。
    public var state: TunnelUIState {
        TunnelUIReducer.state(from: snapshot, now: clock())
    }

    /// 現在の表示語彙。状態と同じく読み取り時評価。
    public var presentation: TunnelPresentation {
        TunnelCopy.present(state)
    }

    // MARK: - 更新（すべて apply を通す）

    /// セッション側からのスナップショット反映。変更通知はここ 1 箇所だけが出す。
    public func apply(_ newSnapshot: TunnelSnapshot) {
        objectWillChange.send()
        snapshot = newSnapshot
    }

    /// 接続開始。前回のセッションの残骸（アドレス・DNS・死活・エラー）を**必ず捨てる**。
    /// 残すと、失敗直後の再接続中に古いアドレスが表示され続ける。
    public func beginConnecting(stage: ConnectingStage = .tls) {
        apply(TunnelSnapshot(phase: .connecting(stage)))
    }

    /// 段だけを進める。IPCP で得たアドレス等は保つ（仕上げ中に消さない）。
    /// `beginConnecting` との違いは「捨てるか保つか」。取り違えると表示が飛ぶ。
    public func advance(to stage: ConnectingStage) {
        var s = snapshot
        s.phase = .connecting(stage)
        apply(s)
    }

    /// セッション確立。**`scope` に既定値を置かない** — 呼び出し側に毎回宣言させる。
    /// 既定を置くと「渡し忘れ」が型で落ちず、どこまでがトンネルを通るのかという
    /// 最も重要な事実が黙って決まってしまう。
    public func established(address: String, dns: [String], scope: RouteScope) {
        apply(TunnelSnapshot(phase: .established,
                             address: address,
                             dns: dns,
                             establishedAtWall: Date(),
                             liveness: LivenessSample(establishedAt: clock()),
                             lastError: nil,
                             scope: scope))
    }

    /// 死活サンプルの差し替え。判定はしない（判定は reducer が now と一緒に行う）。
    public func updateLiveness(_ sample: LivenessSample) {
        var s = snapshot
        s.liveness = sample
        apply(s)
    }

    /// 切断中。アドレス等は残す（切断中の画面が空欄になるのを避ける）。
    public func beginDisconnecting() {
        var s = snapshot
        s.phase = .disconnecting
        apply(s)
    }

    /// 切断完了 → 未接続。セッションの痕跡はすべて捨てる。
    public func finished() {
        apply(TunnelSnapshot(phase: .idle))
    }

    /// 接続先が 1 件も無い。**`finished()`（未接続）と混同してはならない**:
    /// 未接続として描くと「接続」ボタンが出て、押すと宛先の無い接続を試し、
    /// 画面は理由も出さずに戻る（黙った失敗）。ここは「未設定」を出す入口。
    public func noProfiles() {
        apply(TunnelSnapshot(phase: .notConfigured))
    }

    /// 自動再接続の待ち／試行中。
    ///
    /// ★ **前のセッションの痕跡は捨てる**（`failed()` と同じ理由）。
    ///   死んだセッションのアドレスと経路範囲が残ると、再接続中の画面に
    ///   「まだ 10.255.0.0/16 が通っている」という嘘が出る。
    public func beginReconnecting(attempt: Int, of total: Int) {
        apply(TunnelSnapshot(phase: .reconnecting(attempt: attempt, of: total)))
    }

    /// 自動再接続を止めた（短時間に多すぎた）。手で再開するまで動かない。
    public func autoConnectPaused() {
        apply(TunnelSnapshot(phase: .autoConnectPaused))
    }

    /// 失敗。理由を必ず載せる（載せないと reducer が `.unexpected` に落ちる）。
    /// 経路の範囲は `none` に戻す — 失敗したのに範囲が残ると「経路がある」嘘が残る。
    public func failed(_ error: TunnelUIError) {
        var s = snapshot
        s.phase = .failed
        s.lastError = error
        s.scope = .noRoutes
        apply(s)
    }
}
