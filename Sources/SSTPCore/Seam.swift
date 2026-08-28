// Seam.swift — 凍結された契約。ここはリードが所有し、実装レーンは消費するだけ。
//
// PLAN.md の以下を実体化したもの。変更が必要になったらレーンで直さず報告すること
// （seam の二重実装がマルチエージェント最大の失敗モード）:
//   N1  … SSTP / PPP / IP の 3 つの長さ上限（超過は「長さ 0」として読まれる無言の破壊）
//   D9  … 死活時計の配線（絶対時刻で運ぶ・reducer は f(sample, now)）
//   D10 … 死活判定の fail-open（LCP Echo を主オラクル、SSTP 層は補助）
//   D3  … PAP は capability 型なしでは呼べない
//   D8/C5 … 資格情報の受け渡しは配布形態に依存する（CredentialProvider）
//   W1-7a … 秘密は ~Copyable で持ち、文字列補間や Codable に載らない

import Foundation

// MARK: - N1: 長さの上限（一度だけ定義する）

public enum SSTPLimits {
    /// SSTP パケット全体の上限。長さフィールドは 12bit マスクされるため 4096 は「0」と読まれる。
    public static let maxSSTPPacket = 4095
    /// PPP フレーム（`FF 03 <proto:2>` を含む）の上限 = 4095 - SSTP ヘッダ 4。
    public static let maxPPPFrame = 4091
    /// トンネルに入れられる IP パケットの上限 = 4091 - PPP ヘッダ 4。
    public static let maxIPPacket = 4087
}

// MARK: - D9/D10: 死活監視の時間定数（単一の出典。二重実装は parity pin で禁止）

public enum SSTPTiming {
    /// クライアント発 SSTP echo の間隔。N3: サーバのタイマはこちらの送信でしか回らない。
    public static let clientEchoInterval: Duration = .seconds(5)
    /// SSTP 層の freshness がこれを超えたら `noResponse`（サーバ echo は 2.5–4.8 秒間隔）。
    public static let sstpFreshnessStale: Duration = .seconds(10)
    /// 自前のタイムアウト。ピアの 20 秒より厳密に短く取り、失敗の主語を自分にする（D5 と同じ規律）。
    public static let ownTimeout: Duration = .seconds(15)
    /// ピア側のタイムアウト。記録用（Proto_SSTP.h の SSTP_TIMEOUT）。
    public static let peerTimeout: Duration = .seconds(20)
    /// LCP Echo の間隔。**検出時間 = interval × (missThreshold + 1)** なので、
    /// 9 秒だと 27 秒かかり ownTimeout(15 秒) を超えてしまう（W1-5c が実測で指摘）。
    /// 5 秒なら 5×3 = 15 秒 = ownTimeout に一致し、SSTP 層の echo と同じ tick に乗る。
    public static let lcpEchoInterval: Duration = .seconds(5)
    /// LCP Echo の連続欠落でこの数に達したら死と判定する。
    public static let lcpEchoMissThreshold = 2
    /// ESTABLISHED 後、ピアの往復を学習する窓。ここで観測できなければ fail-open（D10）。
    public static let peerLearnWindow: Duration = .seconds(20)
    /// startTunnel の 60 秒上限（C3/A1）に対する 1 試行あたりのデッドライン（D5）。
    ///
    /// ★12 秒から 20 秒へ引き上げた（2026-08-29 のライブ実測）。VPN Azure リレー経由では
    /// **TLS の確立だけで約 8 秒**かかっており、12 秒だと PPP のラダー全体に 4 秒弱しか
    /// 残らない。実際には完走したが余裕がゼロで、遅いだけの健全なサーバを「失敗」と
    /// 誤判定する。`connectMaxAttempts`(2) × 20 秒 = 40 秒 < `connectTotalBudget`(45 秒)
    /// に収まることを `TimingBudgetTests` が pin する。
    public static let connectAttemptDeadline: Duration = .seconds(20)
    /// startTunnel 内での試行回数と総予算（D5）。
    public static let connectMaxAttempts = 2
    public static let connectTotalBudget: Duration = .seconds(45)
    /// LCP の restart timer と Max-Configure。**RFC 1661 §4.6 の既定（3 秒 × 10）は
    /// 30 秒で `connectAttemptDeadline`(20 秒) を超えるため、そのままでは負けになる。**
    /// ここは RFC の既定ではなく「予算に収まる値」を選ぶ: 2 秒 × 5 = 10 秒 < 20 秒。
    public static let lcpRestartInterval: Duration = .seconds(2)
    public static let lcpMaxConfigure = 5
    public static let lcpMaxTerminate = 2
}

// MARK: - D9: 死活のサンプルと判定（reducer は f(sample, now) の純関数）

/// 拡張が測り、`sendProviderMessage` で**絶対時刻として**アプリへ渡す。
/// 事前計算した age を渡してはならない（キャッシュされた snapshot の age は永遠に同じ値で、状態が進まない）。
public struct LivenessSample: Codable, Sendable, Equatable {
    /// 最後に何かを受信した時刻。`nil` = まだサンプルが無い。
    public var lastRecvAt: ContinuousClock.Instant?
    /// 最後に送信した時刻。「ピアが死んだ」と「自分の writer が詰まった」を区別するため。
    public var lastSendAt: ContinuousClock.Instant?
    /// ESTABLISHED に到達した時刻。学習窓の起点。
    public var establishedAt: ContinuousClock.Instant?
    /// 未応答の LCP Echo の連続数。
    public var lcpEchoConsecutiveMisses: Int
    /// D10 の latch: 一度でも LCP Echo に応答があったか。false のうちは miss カウンタを武装しない。
    public var lcpEchoEverAnswered: Bool
    /// D10 の fail-open: ピアの自発往復が学習できなかったら false にして SSTP 層の判定を無効化する。
    public var sstpFreshnessEnabled: Bool

    public init(lastRecvAt: ContinuousClock.Instant? = nil,
                lastSendAt: ContinuousClock.Instant? = nil,
                establishedAt: ContinuousClock.Instant? = nil,
                lcpEchoConsecutiveMisses: Int = 0,
                lcpEchoEverAnswered: Bool = false,
                sstpFreshnessEnabled: Bool = true) {
        self.lastRecvAt = lastRecvAt
        self.lastSendAt = lastSendAt
        self.establishedAt = establishedAt
        self.lcpEchoConsecutiveMisses = lcpEchoConsecutiveMisses
        self.lcpEchoEverAnswered = lcpEchoEverAnswered
        self.sstpFreshnessEnabled = sstpFreshnessEnabled
    }
}

public enum LivenessVerdict: Sendable, Equatable {
    /// サンプルが無い（起動直後など）。**警告色を出してはいけない**。
    case unknown
    case alive
    /// SSTP 層の freshness が古い。UI は「応答なし」ではなく確認できない旨を出す。
    case noResponse(age: Duration)
    /// LCP Echo の連続欠落が閾値に達した。
    case dead
    /// ピアの自発往復が学習できず freshness 判定を無効化した（D10 の fail-open）。
    /// 死ではない。UI は接続中として扱い、死活は「確認できない」と表示する。
    case unverifiable
}

public enum Liveness {
    /// D9: 純関数。`now` を進めるだけで verdict が変わらなければ配線が間違っている。
    public static func verdict(_ s: LivenessSample, now: ContinuousClock.Instant) -> LivenessVerdict {
        // LCP Echo（主オラクル）。latch: 一度でも応答を得た後にのみ武装する。
        if s.lcpEchoEverAnswered, s.lcpEchoConsecutiveMisses >= SSTPTiming.lcpEchoMissThreshold {
            return .dead
        }
        // D10 の fail-open: 学習窓を過ぎてもピアの往復が観測できていない。
        if !s.sstpFreshnessEnabled {
            return s.lcpEchoEverAnswered ? .alive : .unverifiable
        }
        guard let last = s.lastRecvAt else { return .unknown }
        let age = last.duration(to: now)
        if age >= SSTPTiming.ownTimeout { return .dead }
        if age >= SSTPTiming.sstpFreshnessStale { return .noResponse(age: age) }
        return .alive
    }
}

// MARK: - W1-7a: 秘密の器（~Copyable なので文字列補間にも Codable にも載らない）

/// 秘密のバイト列。`deinit` で `memset_s` により消去する。
/// `CustomStringConvertible` / `CustomDebugStringConvertible` / `Codable` に**適合させない**
/// （`~Copyable` はそれらに適合できないため、意図的にプロトコルではなく素のメソッドで出す）。
public struct SecretBytes: ~Copyable {
    private let buffer: UnsafeMutableRawBufferPointer
    public let count: Int

    public init(_ bytes: [UInt8]) {
        count = bytes.count
        buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 1), alignment: 1)
        bytes.withUnsafeBytes { buffer.copyMemory(from: $0) }
    }

    /// 文字列からの生成。**Swift の String は確実に消去できない**ので、
    /// 呼び出し側は String の生存期間を最小に保つこと（Keychain から取り出した直後に 1 回だけ）。
    public init(utf8Of string: String) { self.init(Array(string.utf8)) }

    deinit {
        if let base = buffer.baseAddress {
            memset_s(base, buffer.count, 0, buffer.count)
        }
        buffer.deallocate()
    }

    /// 生バイト（UTF-8）への借用アクセス。
    public borrowing func withBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(start: buffer.baseAddress, count: count))
    }

    /// MS-CHAPv2 用の UTF-16LE 表現への借用アクセス。**BOM も終端 NUL も付けない**（RFC 2759）。
    /// 一時バッファは使用後に消去する。
    public borrowing func withUTF16LEBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        let utf8 = UnsafeRawBufferPointer(start: buffer.baseAddress, count: count)
        let s = String(decoding: utf8, as: UTF8.self)
        var le: [UInt8] = []
        le.reserveCapacity(s.utf16.count * 2)
        for u in s.utf16 { le.append(UInt8(u & 0xFF)); le.append(UInt8(u >> 8)) }
        defer { for i in le.indices { le[i] = 0 } }
        return try le.withUnsafeBytes(body)
    }

    /// 診断出力用。値は絶対に出さない。
    public borrowing func redactedDescription() -> String { "<redacted len=\(count)>" }
}

extension String {
    fileprivate init(decoding buf: UnsafeRawBufferPointer, as _: UTF8.Type) {
        self = String(decoding: buf.bindMemory(to: UInt8.self), as: UTF8.self)
    }
}

/// MS-CHAPv2 の NT ハッシュ（16 バイト）。ここから先は秘密ではない中間値。
public struct NTHash: Sendable, Equatable {
    public let bytes: [UInt8]
    public init(_ bytes: [UInt8]) {
        precondition(bytes.count == 16, "NT hash は 16 バイト")
        self.bytes = bytes
    }
}

// MARK: - D3: PAP の capability 型（この型なしでは PAPClient を呼べない）

/// 平文パスワードをネットワークに出すことへの同意。
/// **`PAPConsent.grant` 以外からは生成できない**（`init` は非公開）。
public struct PlaintextPasswordUse: ~Copyable {
    /// 同意が紐づく接続先。ここが変わったら同意は無効（W4-4b）。
    public let grantedForServer: String
    fileprivate init(server: String) { grantedForServer = server }
}

public enum PAPConsent {
    /// 同意を発行する唯一の入口。所定フレーズ以外は拒否する。
    /// **本番の呼び出し箇所はちょうど 1 つ**（W4-4b の同意画面）であることを pin で強制する。
    public static let requiredPhrase = "send my password in cleartext to this server"

    public static func grant(server: String, typedPhrase: String) -> PlaintextPasswordUse? {
        guard typedPhrase == requiredPhrase, !server.isEmpty else { return nil }
        return PlaintextPasswordUse(server: server)
    }
}

// MARK: - D8/C5: 資格情報の受け渡し（配布形態に依存するので seam を切る）

/// 拡張は**単独で**これを解決できなければならない（N8: `startTunnel(options:)` は
/// アプリが起動していない全てのケースで nil）。
/// appex は data-protection keychain + access group、sysex は root で System keychain。
public protocol CredentialProvider {
    var username: String { get }
    /// 秘密は返さずに借用させる（`~Copyable` を戻り値にしないため）。
    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R
}

/// テストと開発用。**本番の資格情報を入れてはならない**（合成値のみ）。
public struct InMemoryCredentialProvider: CredentialProvider {
    public let username: String
    private let raw: [UInt8]
    public init(username: String, syntheticPassword: String) {
        self.username = username
        self.raw = Array(syntheticPassword.utf8)
    }
    public func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        let s = SecretBytes(raw)
        return try body(s)
    }
}
