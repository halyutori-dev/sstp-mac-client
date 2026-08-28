// SSTPControlStateMachine.swift — W1-3: SSTP 制御層の状態機械。
//
// **純粋**: バイト列と時刻を受け取り、action 列を返すだけ。ソケット・スレッド・Task は
// 一切登場しない（トランスポートは lane D が所有する）。時刻は必ず引数で渡す
// （D9: 絶対時刻で運び、reducer は f(sample, now)。内部で `.now` を読まない）。
//
// ── 一次資料で確認した「直感に反するが正しい」事実。**改善しないこと** ──────────
//
// C10 / N11（`sstp-reference-trees/softether-5x/src/Cedar/Proto_SSTP.c`,
//            pin 84069c1238bcd53822a930a292560f58266958e6）:
//   * `SstpProcessControlPacket` (:209-273) の switch は case が 5 個だけで
//     `default` も ECHO_REQUEST の case も無い。
//     → **サーバはクライアントの echo に応答しない。永久に来ない。**
//       自分の echo への応答を待つ設計にしてはならず、応答が無いことを異常と扱ってもならない。
//   * 一方サーバは ESTABLISHED 中のみ自発的に ECHO_REQUEST を送る (:420-440,
//     `SSTP_ECHO_SEND_INTERVAL_MIN 2500` / `_MAX 4792`)。
//     → **受信した ECHO_REQUEST には ECHO_RESPONSE を返す義務がある。**
//   * タイムアウトは `LastRecvTick + SSTP_TIMEOUT(20s) <= Now` (:448)。
//     `LastRecvTick` は「何かを受信した」で更新される。
//     → **死活は「最後に何かを受信してからの経過時間」で測る。**
//   * `SstpProcessInterrupt` は `SstpProcessData` の内側から呼ばれる（`PROTO_IMPL` に
//     timer/interrupt スロットが無い）。→ **サーバのタイマはこちらが送信したときにしか回らない**
//     ので、クライアントが keepalive の駆動側になる（N3, 5 秒間隔）。
//     同時に、サーバ発 echo は solicited であり**ピアの健全性の独立した証人ではない**。
//     真の死活オラクルは PPP の LCP Echo（W1-5c が所有。下の「死活入力ポート」）。
//
// D10 の fail-open — この型でいちばん壊しやすい部分:
//   ESTABLISHED 直後は SSTP 層の freshness 判定を**まだ武装しない**（`.learning`）。
//   `SSTPTiming.peerLearnWindow`(20s) の間に「自分の送信 → サーバ echo」の往復が
//   観測できたら武装し（`.armed`）、観測できなければ**恒久的に無効化してログに残す**
//   （`.failedOpen`。死んだと宣言しない）。
//   これを省くと `ownTimeout`(15s) が学習窓(20s)より短いため、**echo を出さない健全なピアを
//   15 秒で殺す**。逆に常に fail-open にすると本物の沈黙を検出できない。両側のテストが対で存在する。
//
// 接続完了の定義: 「往復が 1 回観測できたこと」は**観測**であって関門ではない。
//   観測できなくても接続は成立させ、fail-open に入る（ピアの自発性に接続の成否を依存させない）。

import Foundation

// MARK: - 状態

public enum SSTPControlState: Equatable, Sendable {
    case idle
    /// `SSTP_DUPLEX_POST` 送信済み・HTTP 応答待ち。
    case httpPosted
    /// `CALL_CONNECT_REQUEST` 送信済み・`CALL_CONNECT_ACK` 待ち。
    case connectRequestSent
    /// ACK 受領（nonce と bitmask を保持）。PPP 認証が終わるのを待っている。
    /// この状態でも PPP のデータパケットは流れる（LCP/認証はここで走る）。
    case awaitingCallConnected(CryptoBindingRequest)
    case established
    /// 自分から `CALL_DISCONNECT` を送った・ACK 待ち。
    case disconnecting
    /// `CALL_CONNECT_NAK` による終端。status を運ぶ。
    case rejected(SSTPStatusInfo?)
    case timedOut(SSTPTimeoutKind)
    case closed(SSTPCloseReason)

    /// 終端状態（以後 tick でも receive でも動かない）。
    public var isTerminal: Bool {
        switch self {
        case .rejected, .timedOut, .closed: return true
        default: return false
        }
    }
}

public enum SSTPTimeoutKind: Equatable, Sendable {
    /// ハンドシェイク中に `SSTPTiming.peerTimeout` の間何も受信できなかった。
    case handshake
    /// ESTABLISHED 後の死活判定（LCP Echo の連続欠落、または**武装済み**の SSTP freshness）。
    case liveness
    /// 自分から送った DISCONNECT に ACK が返らなかった。
    case disconnect
}

public enum SSTPCloseReason: Equatable, Sendable {
    case httpRejected(statusCode: Int)
    case abortedByPeer(SSTPStatusInfo?)
    case disconnectedByPeer(SSTPStatusInfo?)
    case localDisconnectAcked
    /// N2: 復号できないバイト列を受けた = フレーム同期ずれ。黙って続行しない。
    case localAbortOnDecodeFailure(SSTPCodecError)
    case localAbortOnUnexpectedMessage(SSTPMessageType)
}

// MARK: - 出力

public enum SSTPAction: Equatable, Sendable {
    /// TLS ストリームへそのまま書くバイト列（HTTP リクエストも制御パケットも同じ口）。
    case send([UInt8])
    /// データパケットから取り出した PPP フレーム（`FF 03 <proto:2> …`）。
    case deliverToPPP([UInt8])
    /// `CALL_CONNECT_ACK` を受けた。認証レーンは nonce と bitmask を使って進めてよい。
    case authenticationMayStart(CryptoBindingRequest)
    /// `CALL_CONNECTED` を送り ESTABLISHED に入った。
    case established
    case closeTransport
    case log(SSTPLogEvent)
}

public enum SSTPLogEvent: Equatable, Sendable {
    case httpRequestSent(correlationID: String)
    case httpRejected(statusCode: Int)
    case connectAckReceived(hashProtocolBitmask: UInt8)
    /// 受信した ECHO_REQUEST に ECHO_RESPONSE を返した（C10 ①）。
    case inboundEchoRequestAnswered
    /// 「自分の送信 → サーバ echo」の往復が観測できた。freshness 判定を武装する。
    case peerRoundTripObserved(after: Duration)
    /// D10: 学習窓で往復が観測できなかったので SSTP 層の freshness 判定を無効化した。
    /// **死んだと宣言していない。** UI は「確認できない」と表示する。
    case sstpFreshnessDisabledFailOpen(learnWindow: Duration)
    case peerAbort(SSTPStatusInfo?)
    case peerDisconnect(SSTPStatusInfo?)
    case handshakeTimedOut(silentFor: Duration)
    case livenessDead(LivenessVerdict)
    case unexpectedMessage(SSTPMessageType)
    case decodeFailed(SSTPCodecError)
}

// MARK: - 死活入力ポート（W1-5c = LCP レーンが conform する）

/// LCP Echo の観測結果。**LivenessSample が唯一の運び手**なので、この enum は
/// 「sample をどう畳み込むか」だけを表す（新しい死活の器を増やさない）。
public enum LCPEchoEvent: Equatable, Sendable {
    /// LCP が `opened` に到達した。ここから Echo の駆動が始まる（W1-5c 所有）。
    case opened
    /// Echo-Reply を受けた。`lcpEchoEverAnswered` を立て、miss カウンタを 0 に戻す。
    case replyReceived
    /// 自分の Echo-Request が期限内に応答されなかった。
    /// **latch（一度でも応答を得た）が立つまでは死の判定に使わない**
    /// — 一度も答えないピアは「2 連続欠落」ではなく A6 が否のケースで、fail-open に入る。
    case requestUnanswered
}

/// **死活入力ポート**。W1-5c（LCP Echo ドライバ）がこれに conform し、
/// 観測した Echo の結果を溜めておく。W1-3 は tick のたびに drain して
/// `LivenessSample` に畳み込む。
///
/// 実装側（lane C）の責務:
///   * `SSTPTiming.lcpEchoInterval`(9s) 間隔で Echo-Request を送る
///   * 受信した Echo-Request には Echo-Reply を返す
///   * 応答の欠落を `.requestUnanswered`、応答を `.replyReceived` として積む
///   * miss カウンタの latch 判定は**この型では行わない**（`LivenessSample` 側の
///     `lcpEchoEverAnswered` と `Liveness.verdict` が単一の正）
/// 呼び出し側（lane D）は `machine.ingestLCPEchoEvents(from: driver, now:)` を回す。
public protocol LCPEchoLivenessReporter: AnyObject {
    /// 前回の呼び出し以降に観測した事象を返し、内部のキューを空にする。
    func drainLCPEchoEvents() -> [LCPEchoEvent]
}

// MARK: - 状態機械

public struct SSTPControlStateMachine: Sendable {

    // MARK: 固定値（ワイヤに出る文字列。pin される）

    /// CONTEXT §4.3。`sstp-client` の `sstp-http.c` と SoftEther `Proto_SSTP.h:14` で一致。
    public static let duplexPostURI = "/sra_{BA195980-CD49-458b-9E23-C84EE0ADCD75}/"
    /// `UInt64.max`。**数値に丸めず文字列のまま送る**。
    public static let contentLengthValue = "18446744073709551615"

    // MARK: 公開状態

    public let host: String
    /// 接続ごとに新しい UUID（既定イニシャライザで生成）。
    public let correlationID: UUID
    public private(set) var state: SSTPControlState = .idle
    /// D9: 絶対時刻のサンプル。`sendProviderMessage` でこのままアプリへ渡す。
    public private(set) var liveness: LivenessSample
    /// 診断用。C10 により応答は永久に来ないので、**この数と応答数の差は異常ではない**。
    public private(set) var ownEchoesSent = 0
    public private(set) var inboundEchoResponsesReceived = 0
    public private(set) var inboundEchoRequestsAnswered = 0
    /// 「自分の送信 → サーバ echo」の往復が 1 回でも観測できたか。
    public var peerRoundTripObserved: Bool { freshness == .armed }

    // MARK: 内部状態

    /// D10: SSTP 層 freshness 判定の三値。`.learning` の間は死と宣言しない。
    enum FreshnessDecision: Equatable {
        case learning
        case armed
        case failedOpen
    }
    private var freshness: FreshnessDecision = .learning
    /// 自分の echo の刻みの基準。ECHO_RESPONSE 等の他の送信では動かさない。
    private var lastOwnEchoAt: ContinuousClock.Instant?
    private let startedAt: ContinuousClock.Instant

    public init(host: String,
                correlationID: UUID = UUID(),
                startedAt: ContinuousClock.Instant) {
        self.host = host
        self.correlationID = correlationID
        self.startedAt = startedAt
        // 学習が済むまで SSTP 層の判定は武装しない（D10）。
        self.liveness = LivenessSample(sstpFreshnessEnabled: false)
    }

    // MARK: - HTTP 層

    /// `SSTP_DUPLEX_POST`。ヘッダ順序は実測で 200 OK を得た並び（CONTEXT §4.3）。
    public var httpRequestBytes: [UInt8] {
        let request =
            "SSTP_DUPLEX_POST \(Self.duplexPostURI) HTTP/1.1\r\n"
          + "Host: \(host)\r\n"
          + "SSTPCORRELATIONID: {\(correlationID.uuidString)}\r\n"
          + "Content-Length: \(Self.contentLengthValue)\r\n"
          + "\r\n"
        return Array(request.utf8)
    }

    public mutating func start(now: ContinuousClock.Instant) -> [SSTPAction] {
        guard state == .idle else { return [] }
        state = .httpPosted
        liveness.lastSendAt = now
        return [.send(httpRequestBytes),
                .log(.httpRequestSent(correlationID: correlationID.uuidString))]
    }

    /// **200 OK は準備完了の証拠ではない**（CONTEXT §4.4: SoftEther は
    /// `SSTP_SERVER_STATUS_NOT_INITIALIZED` のとき最初のデータに無条件で 200 を書く）。
    /// ここでは HTTP 層の完了としてだけ扱い、実際の判定は ACK まで待つ。
    public mutating func httpResponseReceived(statusCode: Int,
                                              now: ContinuousClock.Instant) -> [SSTPAction] {
        guard state == .httpPosted else { return [] }
        liveness.lastRecvAt = now
        guard statusCode == 200 else {
            state = .closed(.httpRejected(statusCode: statusCode))
            return [.log(.httpRejected(statusCode: statusCode)), .closeTransport]
        }
        state = .connectRequestSent
        return emit(.callConnectRequest(), now: now)
    }

    // MARK: - 受信

    public mutating func receive(_ bytes: [UInt8],
                                 now: ContinuousClock.Instant) -> [SSTPAction] {
        guard !state.isTerminal else { return [] }

        let packet: SSTPPacket
        do {
            packet = try SSTPPacket.decode(bytes)
        } catch {
            // 型注釈は意図的: `SSTPPacket.decode` は `throws(SSTPCodecError)` なので
            // ここで型が確定する。誰かが untyped throws に戻したらこの行がコンパイル
            // エラーになり、「未知のエラーをどう閉じるか」を必ず考えることになる。
            let e: SSTPCodecError = error
            // N2: SoftEther は先頭が 0x10 でないと read_size == 0 で break し、
            // 以後**無言のまま**になる（disconnect 分岐に到達しない）。
            // こちらは同期ずれを黙って続行せず、ABORT を出して閉じる（fail-closed）。
            var out = [SSTPAction.log(.decodeFailed(e))]
            out += emit(.abort(), now: now)
            state = .closed(.localAbortOnDecodeFailure(e))
            out.append(.closeTransport)
            return out
        }

        // C10 ②: 「何かを受信した」で freshness を更新する。種類を問わない。
        liveness.lastRecvAt = now

        switch packet {
        case .data(let pppFrame):
            return [.deliverToPPP(pppFrame)]
        case .control(let control):
            return handleControl(control, now: now)
        }
    }

    private mutating func handleControl(_ control: SSTPControlPacket,
                                        now: ContinuousClock.Instant) -> [SSTPAction] {
        switch control.messageType {

        case .echoRequest:
            // C10 ①: サーバは ESTABLISHED 中 2.5–4.8 秒ごとにこれを送ってくる。
            var out = [SSTPAction]()
            out += observePeerLivenessTraffic(now: now)
            inboundEchoRequestsAnswered += 1
            out += emit(.echoResponse(), now: now)
            out.append(.log(.inboundEchoRequestAnswered))
            return out

        case .echoResponse:
            // C10: SoftEther からは来ない（case が無い）。RRAS 等が返す場合のために受理する。
            inboundEchoResponsesReceived += 1
            return observePeerLivenessTraffic(now: now)

        case .callConnectAck:
            guard state == .connectRequestSent else { return abort(unexpected: .callConnectAck, now: now) }
            do {
                let request = try CryptoBindingRequest.parse(control)
                state = .awaitingCallConnected(request)
                return [.log(.connectAckReceived(hashProtocolBitmask: request.hashProtocolBitmask)),
                        .authenticationMayStart(request)]
            } catch {
                let e: SSTPCodecError = error
                var out = [SSTPAction.log(.decodeFailed(e))]
                out += emit(.abort(), now: now)
                state = .closed(.localAbortOnDecodeFailure(e))
                out.append(.closeTransport)
                return out
            }

        case .callConnectNak:
            guard state == .connectRequestSent else { return abort(unexpected: .callConnectNak, now: now) }
            let status = SSTPStatusInfo.first(in: control)
            state = .rejected(status)
            return [.closeTransport]

        case .callAbort:
            let status = SSTPStatusInfo.first(in: control)
            var out = [SSTPAction.log(.peerAbort(status))]
            out += emit(.abort(), now: now)
            state = .closed(.abortedByPeer(status))
            out.append(.closeTransport)
            return out

        case .callDisconnect:
            let status = SSTPStatusInfo.first(in: control)
            var out = [SSTPAction.log(.peerDisconnect(status))]
            out += emit(.disconnectAck(), now: now)
            state = .closed(.disconnectedByPeer(status))
            out.append(.closeTransport)
            return out

        case .callDisconnectAck:
            guard state == .disconnecting else {
                return abort(unexpected: .callDisconnectAck, now: now)
            }
            state = .closed(.localDisconnectAcked)
            return [.closeTransport]

        case .callConnectRequest, .callConnected:
            // どちらもクライアント → サーバ方向のメッセージ。受信するのは異常。
            return abort(unexpected: control.messageType, now: now)
        }
    }

    // MARK: - 送信（上位レーンから駆動される）

    /// 認証レーン（W1-9 が組んだ 112 バイト）を送って ESTABLISHED に入る。
    /// **往復の観測は関門ではない**: 観測できなくても接続は成立させ、fail-open に入る。
    public mutating func callConnectedReady(message: [UInt8],
                                            now: ContinuousClock.Instant) -> [SSTPAction] {
        guard case .awaitingCallConnected = state else { return [] }
        state = .established
        liveness.establishedAt = now
        liveness.lastSendAt = now
        freshness = .learning
        liveness.sstpFreshnessEnabled = false
        return [.send(message), .established]
    }

    /// PPP フレームをデータパケットに包んで送る。N1 の上限超過は throw（無言のマスクを出さない）。
    public mutating func sendPPP(frame: [UInt8],
                                 now: ContinuousClock.Instant) throws -> [SSTPAction] {
        switch state {
        case .awaitingCallConnected, .established:
            let bytes = try SSTPDataPacket.encode(pppFrame: frame)
            liveness.lastSendAt = now
            return [.send(bytes)]
        default:
            throw SSTPStateMachineError.notReadyForPPP(state)
        }
    }

    public mutating func requestDisconnect(now: ContinuousClock.Instant) -> [SSTPAction] {
        guard !state.isTerminal else { return [] }
        state = .disconnecting
        return emit(.disconnect(), now: now)
    }

    // MARK: - 時計（tick）

    public mutating func tick(now: ContinuousClock.Instant) -> [SSTPAction] {
        guard !state.isTerminal else { return [] }
        switch state {
        case .idle:
            return []
        case .httpPosted, .connectRequestSent, .awaitingCallConnected:
            return tickHandshake(now: now)
        case .established:
            return tickEstablished(now: now)
        case .disconnecting:
            let since = liveness.lastSendAt ?? startedAt
            if since.duration(to: now) >= SSTPTiming.ownTimeout {
                state = .timedOut(.disconnect)
                return [.closeTransport]
            }
            return []
        case .rejected, .timedOut, .closed:
            return []
        }
    }

    private mutating func tickHandshake(now: ContinuousClock.Instant) -> [SSTPAction] {
        // ハンドシェイク中の物差しは**ピアの 20 秒**（N3 の SSTP_TIMEOUT）。
        // ESTABLISHED 後の 15 秒（D9④）とは別の時計であることを意図している。
        let since = liveness.lastRecvAt ?? startedAt
        let silence = since.duration(to: now)
        guard silence >= SSTPTiming.peerTimeout else { return [] }
        state = .timedOut(.handshake)
        return [.log(.handshakeTimedOut(silentFor: silence)), .closeTransport]
    }

    private mutating func tickEstablished(now: ContinuousClock.Instant) -> [SSTPAction] {
        var out = [SSTPAction]()

        // ① D10: 学習窓の締め切り判定。往復が観測できていなければ**無効化してログに残す**。
        if freshness == .learning, let established = liveness.establishedAt,
           established.duration(to: now) >= SSTPTiming.peerLearnWindow {
            freshness = .failedOpen
            liveness.sstpFreshnessEnabled = false
            out.append(.log(.sstpFreshnessDisabledFailOpen(learnWindow: SSTPTiming.peerLearnWindow)))
        }

        // ② 死活判定。`Liveness.verdict` が単一の正（ここに閾値を書かない）。
        //    `.learning` / `.failedOpen` のときは sstpFreshnessEnabled が false なので、
        //    SSTP 層の age では死にならない（LCP Echo の連続欠落だけが死を出せる）。
        let verdict = Liveness.verdict(liveness, now: now)
        if verdict == .dead {
            state = .timedOut(.liveness)
            out.append(.log(.livenessDead(verdict)))
            out.append(.closeTransport)
            return out
        }

        // ③ N3: サーバのタイマはこちらが送信したときにしか回らないので、
        //    こちらが 5 秒ごとに echo を出して駆動する。**応答は期待しない。**
        //
        //    刻みの基準は「最後に**自分の echo を**送った時刻」であって「最後に何かを
        //    送った時刻」ではない。ECHO_RESPONSE も N3 的にはサーバのタイマを回すが、
        //    それを基準にすると**おしゃべりなピアに対して自分の keepalive が消える**
        //    （W2-4 は 120 秒アイドルで client echo ≥20 回を要求する）。
        //    ピアの振る舞いに自分の刻みを依存させない。
        let lastEcho = lastOwnEchoAt ?? liveness.establishedAt ?? startedAt
        if lastEcho.duration(to: now) >= SSTPTiming.clientEchoInterval {
            ownEchoesSent += 1
            lastOwnEchoAt = now
            out += emit(.echoRequest(), now: now)
        }
        return out
    }

    // MARK: - 死活入力ポート

    @discardableResult
    public mutating func ingestLCPEcho(_ event: LCPEchoEvent,
                                       now: ContinuousClock.Instant) -> [SSTPAction] {
        guard !state.isTerminal else { return [] }
        switch event {
        case .opened:
            break
        case .replyReceived:
            // 主オラクル（別レイヤの本物の要求応答）が答えた。latch を武装する。
            liveness.lcpEchoEverAnswered = true
            liveness.lcpEchoConsecutiveMisses = 0
        case .requestUnanswered:
            liveness.lcpEchoConsecutiveMisses += 1
        }
        let verdict = Liveness.verdict(liveness, now: now)
        if verdict == .dead, state == .established {
            state = .timedOut(.liveness)
            return [.log(.livenessDead(verdict)), .closeTransport]
        }
        return []
    }

    @discardableResult
    public mutating func ingestLCPEchoEvents(from reporter: some LCPEchoLivenessReporter,
                                             now: ContinuousClock.Instant) -> [SSTPAction] {
        var out = [SSTPAction]()
        for event in reporter.drainLCPEchoEvents() {
            out += ingestLCPEcho(event, now: now)
        }
        return out
    }

    /// D9: 純関数の再評価。`now` を進めるだけで値が変わる。
    public func livenessVerdict(now: ContinuousClock.Instant) -> LivenessVerdict {
        Liveness.verdict(liveness, now: now)
    }

    // MARK: - 内部ヘルパ

    /// ピア発の liveness トラフィック（echo）を観測した = 往復が成立している。
    /// D10: 学習窓の中ならここで freshness 判定を武装する。
    /// **データパケットでは武装しない** — D10 が言う往復は「自分の送信 → サーバ echo」。
    private mutating func observePeerLivenessTraffic(now: ContinuousClock.Instant) -> [SSTPAction] {
        guard state == .established, freshness == .learning,
              let established = liveness.establishedAt else { return [] }
        freshness = .armed
        liveness.sstpFreshnessEnabled = true
        return [.log(.peerRoundTripObserved(after: established.duration(to: now)))]
    }

    /// 制御パケットを 1 つ送る（`lastSendAt` を更新する）。encode 失敗は
    /// 固定形状のパケットでは起こり得ないが、握り潰さずログに出す。
    private mutating func emit(_ packet: SSTPControlPacket,
                               now: ContinuousClock.Instant) -> [SSTPAction] {
        do {
            let bytes = try packet.encoded()
            liveness.lastSendAt = now
            return [.send(bytes)]
        } catch {
            // 固定形状のパケットでは起こり得ないが、握り潰さずログに出す。
            return [.log(.decodeFailed(error))]
        }
    }

    private mutating func abort(unexpected type: SSTPMessageType,
                                now: ContinuousClock.Instant) -> [SSTPAction] {
        var out = [SSTPAction.log(.unexpectedMessage(type))]
        out += emit(.abort(), now: now)
        state = .closed(.localAbortOnUnexpectedMessage(type))
        out.append(.closeTransport)
        return out
    }
}

public enum SSTPStateMachineError: Error, Equatable {
    case notReadyForPPP(SSTPControlState)
}
