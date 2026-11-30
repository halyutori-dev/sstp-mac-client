// TunnelReconnectPlanner.swift — provider 内の自動再接続の判断（SDK 計画 §9.5）。
//
// ★ iOS ではアプリがバックグラウンドで止まるので、確立後に切れたセッションは provider が
//   張り直す（macOS アプリは従来どおりアプリ側で再接続し、こちらは構成で無効のまま）。
// ★ 回数・待ち時間・ループガードは既存の純粋な `ReconnectPolicy` に任せる（二重に持たない）。
//   ここが足すのは「失敗の種類」による打ち切りだけ: 認証拒否・資格情報が読めない・構成の誤りは
//   待っても直らないので張り直さない（認証拒否を繰り返すとアカウントがロックされうる）。

import Foundation

public struct TunnelReconnectPlanner: Sendable, Equatable {

    public enum FailureKind: Sendable, Equatable {
        /// 回線断・TLS の失敗・相手の切断・死活判定の失敗など。待てば直りうる。
        case transient
        /// MS-CHAPv2 の 691。
        case authenticationRejected
        /// 資格情報（keychain の参照など）が読めない。
        case credentialUnavailable
        /// 構成の誤り。
        case configuration
    }

    public enum Decision: Sendable, Equatable {
        case reconnect(after: Duration, attempt: Int, of: Int)
        case stop
    }

    /// providerConfiguration のキー。明示の true のときだけ有効（無い・型違いは無効）。
    /// macOS アプリはこのキーを書かない（アプリ側で再接続するので二重にしない）。
    public static let configurationKey = "autoReconnect"

    public static func isEnabled(in configuration: [String: Any]) -> Bool {
        configuration[configurationKey] as? Bool == true
    }

    public let enabled: Bool
    private var policy = ReconnectPolicy()

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    /// 確立していたセッションが切れた。
    public mutating func sessionDropped(_ kind: FailureKind, now: ContinuousClock.Instant) -> Decision {
        guard enabled, abandon(kind) == false else { return .stop }
        switch policy.registerDropAndDecide(autoReconnectEnabled: true, now: now) {
        case .wait(let d, let attempt, let of): return .reconnect(after: d, attempt: attempt, of: of)
        case .doNotReconnect, .loopGuardTripped: return .stop
        }
    }

    /// 張り直しの試行が、確立する前に失敗した。
    public mutating func attemptFailed(_ kind: FailureKind, now: ContinuousClock.Instant) -> Decision {
        guard enabled, abandon(kind) == false else { return .stop }
        switch policy.registerAttemptFailureAndDecide(now: now) {
        case .wait(let d, let attempt, let of): return .reconnect(after: d, attempt: attempt, of: of)
        case .doNotReconnect, .giveUp: return .stop
        }
    }

    /// 1 回の試行が失敗した後に provider が取る行動。
    public enum Step: Sendable, Equatable {
        /// 一度も確立していない・セッションより前の失敗: startTunnel を失敗で完了する。
        case settle
        /// トンネルを畳む（一度も確立していないセッション中の失敗、または張り直しを諦めた）。
        case settleAndCancel
        case reconnect(after: Duration, attempt: Int, of: Int)
    }

    /// 試行の結果から次の行動を決める（provider のループの判断をここに集める）。
    /// - connectedBefore / connectedAfter: この試行の前後で utun の設定を適用できた回数。
    public mutating func nextStep(failedBeforeSession: Bool, connectedBefore: Int, connectedAfter: Int,
                                  kind: FailureKind, now: ContinuousClock.Instant) -> Step {
        // 一度も確立していない（初回の）失敗は張り直さない（宛先や資格情報の誤りが多い）。
        guard connectedAfter > 0 else { return failedBeforeSession ? .settle : .settleAndCancel }
        let decision: Decision
        if connectedAfter > connectedBefore {
            connected()                      // この試行は確立まで行ってから切れた
            decision = sessionDropped(kind, now: now)
        } else {
            decision = attemptFailed(kind, now: now)
        }
        switch decision {
        case .reconnect(let d, let attempt, let of): return .reconnect(after: d, attempt: attempt, of: of)
        case .stop: return .settleAndCancel
        }
    }

    /// 張り直しが確立した（回数を数え直す）。
    public mutating func connected() {
        policy.registerConnected()
    }

    /// 待っても直らない失敗なら true（以後は張り直さない）。
    private mutating func abandon(_ kind: FailureKind) -> Bool {
        switch kind {
        case .transient:
            return false
        case .authenticationRejected:
            policy.forceGiveUpForAuthenticationRejection()
            return true
        case .credentialUnavailable, .configuration:
            policy.cancel()
            return true
        }
    }
}
