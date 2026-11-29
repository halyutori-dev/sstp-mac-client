// ReconnectPolicy.swift — 自動再接続の「いつ・何回・いつ諦めるか」だけを持つ純粋な型。
//
// ★ ここに I/O もタイマーも無い。時計は**呼び出し側が渡す**。
//   理由: 再接続は時間に依存するので、実装に埋めると検証が sleep 待ちになり、
//   窓の境界（ちょうど内側／外側）を踏めない。境界を踏めない検証は、向きの
//   取り違え（`<` と `<=`、刈る側と残す側）を必ず見逃す。
//
// ★ この型が塞いでいる危険な失敗（どれも「回数を数える」だけでは塞げない）:
//
//   1. 無限に再試行する
//      → サーバを叩き続ける。しかも切断の理由が認証拒否だった場合、
//        繰り返すとアカウントをロックしうる。**上限で構造的に止める。**
//
//   2. 「回復しては落ちる」flap で永久に回る
//      → 各エピソードは個別には**成功**なので、試行回数のカウンタでは止まらない。
//        だから別に**エピソードの発生頻度**を見るループガードを持つ。
//
//   3. 諦めた後も裏で試行し続ける
//      → `isDormant`。手で接続し直すまで動かない。これを「呼び出し側が
//        呼ばなくなる」に任せると、呼び出し側の 1 行の抜けで復活する。型で持つ。
//
//   4. 利用者が OFF にしているのに再接続する
//      → OFF は `doNotReconnect` を返し、**エピソードとして数えない**
//        （数えると、後から ON にした利用者が既に消費された枠で罰される）。
//
// ★ 切断の**理由**で分類するのは 691（認証拒否）だけ。拡張が安定した NSError code
//   （`ProviderFailureCode`）で渡す理由のうち、認証拒否だけを呼び出し側が
//   `forceGiveUpForAuthenticationRejection()` で即座に休眠へ倒す。それ以外の理由は
//   「再試行しない」分類には使わない（使えない）。代わりに構造で被害を縛る:
//     * 再試行するのは **一度 connected に到達したセッション**が落ちた場合だけ
//       （その資格情報は直前に通っている ⇒ 認証起因の確率が低い）。
//       手動接続の失敗は再試行しない — 判断は呼び出し側が持つ。
//     * 1 エピソード 5 回まで（人が手で試す範囲。ロックアウトの閾値より下）。
//     * 諦めたら休眠。
//   これは 691 以外の理由を分類する代わりの**緩和**であって、分類できているという主張ではない。

import Foundation

public struct ReconnectPolicy: Sendable, Equatable {

    /// 1 エピソードの最大試行回数。
    public static let maxAttempts = 5
    /// n 回目の試行の**前**に待つ時間。合計 62 秒で、サーバ再起動・DHCP・
    /// Wi-Fi の再参加が収まる程度を狙っている。
    public static let backoff: [Duration] = [
        .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32),
    ]
    /// ループガードの窓（移動窓）。
    public static let loopGuardWindow: Duration = .seconds(600)
    /// 窓の中に許すエピソードの数。これを**超える**ものが止められる
    /// （= 4 つ目の開始で発火）。
    public static let loopGuardEpisodeLimit = 3

    /// 切断が起きたとき（`registerDropAndDecide`）の判断。
    /// ★ `giveUp` を持たない: 切断の時点では試行が 1 回も無いので、「上限まで試した」は起きえない。
    public enum DropDecision: Sendable, Equatable {
        /// 何もしない（OFF・休眠中）。
        case doNotReconnect
        /// この時間だけ待ってから `attempt` 回目を試す。
        case wait(Duration, attempt: Int, of: Int)
        /// 窓の中でエピソードが多すぎる。手で再開するまで休眠する。
        case loopGuardTripped
    }

    /// 試行が失敗したとき（`registerAttemptFailureAndDecide`）の判断。
    /// ★ `loopGuardTripped` を持たない: ループガードはエピソードの**開始**でだけ判定する。
    public enum AttemptDecision: Sendable, Equatable {
        /// 何もしない（休眠中・エピソード外）。
        case doNotReconnect
        /// この時間だけ待ってから `attempt` 回目を試す。
        case wait(Duration, attempt: Int, of: Int)
        /// 上限まで試して駄目だった。手で接続し直すまで休眠する。
        case giveUp
    }

    /// エピソードが**始まった**時刻。回復して落ちる flap を数えるためのもの。
    private var episodeStarts: [ContinuousClock.Instant] = []
    /// 現在のエピソードの試行回数（0 = エピソード外）。
    private var attempt = 0
    /// 休眠中か。`giveUp` / `loopGuardTripped` の後は true。
    public private(set) var isDormant = false

    public init() {}

    // MARK: - 切断が起きた

    /// 予期しない切断が起きたときの判断。
    ///
    /// - Parameter autoReconnectEnabled: **その時点で**プロファイルから読んだ値。
    ///   呼び出し側はこれをキャッシュしてはならない（利用者が編集したら即座に効くべき）。
    public mutating func registerDropAndDecide(autoReconnectEnabled: Bool,
                                               now: ContinuousClock.Instant) -> DropDecision {
        // OFF は数えない。数えると後から ON にしたときに枠が減っている。
        guard autoReconnectEnabled else { return .doNotReconnect }
        guard !isDormant else { return .doNotReconnect }

        pruneEpisodes(before: now)
        // ★ 「窓の中に既に limit 個ある」= これから始まるのが limit+1 個目。
        guard episodeStarts.count < Self.loopGuardEpisodeLimit else {
            isDormant = true
            return .loopGuardTripped
        }

        episodeStarts.append(now)
        attempt = 1
        return .wait(Self.backoff[0], attempt: 1, of: Self.maxAttempts)
    }

    /// 試行が失敗したときの判断（`connected` に到達しなかった）。
    public mutating func registerAttemptFailureAndDecide(
        now: ContinuousClock.Instant) -> AttemptDecision {
        guard !isDormant, attempt > 0 else { return .doNotReconnect }
        guard attempt < Self.maxAttempts else {
            isDormant = true
            attempt = 0
            return .giveUp
        }
        attempt += 1
        return .wait(Self.backoff[attempt - 1], attempt: attempt, of: Self.maxAttempts)
    }

    // MARK: - 状態の遷移

    /// `connected` に到達した。**試行回数だけ**戻す。
    /// エピソードの履歴は残す — 残さないと flap を数えられない（それが 2 番目の失敗）。
    public mutating func registerConnected() {
        attempt = 0
    }

    /// 利用者が中止した。
    public mutating func cancel() {
        attempt = 0
    }

    /// 利用者が手で接続した。休眠を解き、試行回数を戻す。
    /// **エピソードの履歴は残す**（手で押し直す操作で flap の検出を消さない）。
    public mutating func resetForManualConnect() {
        attempt = 0
        isDormant = false
    }

    /// 「自動接続を再開」。ガードの履歴も消す。
    public mutating func clearGuardHistoryAndResume() {
        episodeStarts.removeAll()
        attempt = 0
        isDormant = false
    }

    /// 認証拒否（691）を受けて、試行回数を残していても**即座に**諦める
    /// （V3 WP-C2）。誤ったパスワードのままサーバへ繰り返し試行すると、
    /// サーバ側のアカウントロックを招きうる — この型がそもそも `maxAttempts` を
    /// 置いた理由と同じ被害なので、回数を数えきる前に `giveUp` と同じ休眠へ倒す。
    ///
    /// ★ エピソードの履歴（`episodeStarts`）は消さない。ループガードは
    ///   「回復しては落ちる」を数える別の関心事で、認証拒否の停止とは無関係。
    public mutating func forceGiveUpForAuthenticationRejection() {
        attempt = 0
        isDormant = true
    }

    // MARK: - 内部

    /// 窓より古いエピソードを刈る。
    /// `<=` の側に注意: 経過が窓とちょうど同じものは**まだ窓の中**。
    private mutating func pruneEpisodes(before now: ContinuousClock.Instant) {
        episodeStarts.removeAll { $0.duration(to: now) > Self.loopGuardWindow }
    }
}
