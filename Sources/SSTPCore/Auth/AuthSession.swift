// AuthSession.swift — W1-6 / D3: 「自動ダウングレードが存在しない」ことを構造で表す。
//
// D3（PLAN §2）: **自動フォールバック（MS-CHAPv2 失敗 → PAP 再試行）は実装しない。**
// 理由（CONTEXT §0 / §4.1）: リレーが TLS を終端しているので、PAP は平文パスワードを
// 第三者（リレー運営者）に渡す。MS-CHAPv2 が落ちた状況で黙って PAP に落ちるのは
// 「弱くなる」ではなく「秘密を渡す」であり、程度の差ではない。
//
// ここが単一の認証器しか持たないこと自体が仕様である。フォールバックを足すと
// `attemptedProtocols` に 2 つ目のプロトコルが現れ、`PAPTests` / `MSCHAPv2AuthTests` が赤くなる。

import Foundation

/// 認証セッション。認証器をちょうど 1 つ持ち、失敗したら latch して終わる。
public struct AuthSession {
    public enum State: Sendable, Equatable {
        case notStarted
        case running
        case succeeded(AuthSuccess)
        case terminated(AuthFailure)
    }

    private var authenticator: any Authenticator
    public private(set) var state: State = .notStarted

    /// **実際に着手した認証プロトコルの記録。** 自動ダウングレードが無いことの観測点。
    /// 正常なセッションではちょうど 1 要素。2 要素になったらフォールバックが混入している。
    public private(set) var attemptedProtocols: [PPPProtocol] = []

    public init(_ authenticator: any Authenticator) {
        self.authenticator = authenticator
    }

    public mutating func start() throws(AuthFailure) -> AuthStep? {
        guard case .notStarted = state else { throw .sessionAlreadyTerminated }
        attemptedProtocols.append(authenticator.pppProtocol)
        state = .running
        do {
            return try authenticator.start()
        } catch {
            state = .terminated(error)
            throw error
        }
    }

    public mutating func receive(_ payload: [UInt8]) throws(AuthFailure) -> AuthStep {
        switch state {
        case .notStarted, .succeeded, .terminated:
            // fail-closed: 終了済み / 未開始のセッションを黙って再開しない。
            throw .sessionAlreadyTerminated
        case .running:
            break
        }
        do {
            let step = try authenticator.receive(payload)
            if case .succeeded(let success) = step { state = .succeeded(success) }
            return step
        } catch {
            // ここが「もう一方の方式で試す」誘惑の場所。**そうしない。**
            state = .terminated(error)
            throw error
        }
    }

    /// Erase authenticator-owned derived material when the driver leaves the
    /// session. The protocol existential otherwise keeps the authenticator alive.
    mutating func clearSensitiveState() {
        if var clearable = authenticator as? any SensitiveStateClearable {
            clearable.clearSensitiveState()
            authenticator = clearable
        }
        // A successful AuthSession also retains the derived MPPE result in its
        // public state. Clear that copy before the session is released.
        if case .succeeded(let success) = state, var keys = success.mppeKeys {
            keys.zeroize()
            state = .succeeded(AuthSuccess(mppeKeys: keys))
        }
    }
}
