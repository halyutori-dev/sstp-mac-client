// SSTPConnectionWatcher.swift — 状態の移り変わりから「接続の結果」を作る（アプリの表示用。純粋な値）。
//
// ★ startVPNTunnel() は開始を受け付けただけで、結果は状態の変化でしか分からない。実機（T-07）で
//   誤ったパスワードのとき画面が「接続を開始しました」のまま変わらなかったので、SDK が結果を出す。
//   理由（code / stage）は `.failed` / `.dropped` を受けたアプリが `lastDisconnectError(for:)` で読む。
// ★ 要求直後は状態がまだ disconnected のことがある（OS が connecting を出す前）。それだけでは
//   失敗にしない。connecting を一度も見ないまま時間切れになったら失敗（`timeoutElapsed(for:)`。その要求にだけ効く）。

import Foundation

public struct SSTPConnectionWatcher: Sendable, Equatable {

    public enum Event: Sendable, Equatable {
        /// 接続が完了した（初回、または自動再接続の後）。
        case connected
        /// 接続を要求したが確立しなかった。
        case failed
        /// 確立後に回線が切れ、自動で張り直している。
        case reconnecting
        /// 確立後に切れ、張り直せなかった（`disconnectRequested()` を経ない切断。設定アプリからの切断も含む）。
        case dropped
    }

    private enum Phase: Sendable, Equatable {
        case idle
        case awaiting(seenProgress: Bool)
        case established(reconnecting: Bool)
    }

    /// 接続要求の番号。時間切れは、その番号の要求にだけ効く。
    public struct Request: Sendable, Equatable {
        fileprivate let value: UInt64
    }

    private var phase: Phase = .idle
    private var latest: UInt64 = 0
    /// 最後に受け取った状態が動いている（connecting / connected / reasserting）か。
    private var lastActive = false

    public init() {}

    /// 利用者が接続を要求した（`connect` を呼ぶ直前に呼ぶ）。返る番号を `timeoutElapsed(for:)` に渡す。
    /// ★ 確立中（最後の状態が動いている）の要求は確立の扱いを保つ（再接続中・切断を正しく出す）。
    ///   畳んでいる最中（disconnecting）の要求は、新しい接続として待つ。
    @discardableResult
    public mutating func connectRequested() -> Request {
        latest &+= 1
        if case .established = phase, lastActive { return Request(value: latest) }
        phase = .awaiting(seenProgress: false)
        return Request(value: latest)
    }

    /// 利用者が切断を要求した。以後の disconnected は結果として出さない。
    public mutating func disconnectRequested() {
        phase = .idle
    }

    /// 状態を 1 つ受け取り、結果が出れば返す。
    public mutating func observe(_ status: SSTPStatus) -> Event? {
        lastActive = status.isActive
        switch (phase, status) {
        case (.awaiting, .connected):
            phase = .established(reconnecting: false)
            return .connected
        case (.awaiting, .connecting), (.awaiting, .reasserting):
            phase = .awaiting(seenProgress: true)
            return nil
        case (.awaiting(seenProgress: true), .disconnected), (.awaiting(seenProgress: true), .invalid):
            phase = .idle
            return .failed
        case (.established(let reconnecting), .reasserting):
            phase = .established(reconnecting: true)
            return reconnecting ? nil : .reconnecting
        case (.established(reconnecting: true), .connected):
            phase = .established(reconnecting: false)
            return .connected
        case (.established, .disconnected), (.established, .invalid):
            phase = .idle
            return .dropped
        default:
            return nil
        }
    }

    /// 接続を要求してから一定時間たった（アプリが要求ごとに 1 回だけ呼ぶ）。進捗を一度も見ていなければ失敗。
    /// ★ 前の要求の時間切れは、新しい要求に効かない（新しい要求を失敗にして、その後の connected を捨てない）。
    public mutating func timeoutElapsed(for request: Request) -> Event? {
        guard request.value == latest, phase == .awaiting(seenProgress: false) else { return nil }
        phase = .idle
        return .failed
    }
}
