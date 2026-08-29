// LCPStateMachine.swift — W1-5a (negotiation to Opened) and W1-5b (CCP
// rejection, loopback, termination).
//
// A client-side RFC 1661 automaton, written as a deterministic value type:
// every input is an explicit call, every output is an `LCPAction`, and the only
// clock is the caller calling `restartTimerExpired()`. That is what makes the
// transcripts in LCPOpenTests / LCPRejectTests byte-assertable.
//
// What we offer (PLAN §3 W1-5a): MRU 1400 and a random Magic-Number.
// We do NOT offer PFC (7) or ACFC (8), and we Configure-Reject them when the
// peer asks for them, because we do not implement them.
//
// What we never do (PLAN §10.2, verified against the MIT reference — a grep for
// `0x80fd|mppe|rc4|ccp` over its 78 Kotlin files returns nothing): negotiate
// CCP, and therefore never emit an MPPE option. SSTP is already inside TLS.
//
// Not owned here: LCP Echo scheduling and the liveness wiring are W1-5c. An
// inbound Echo surfaces as `.echoReceived` rather than being answered here, so
// that the reply and the miss counter live in one place instead of two.

import Foundation

// MARK: - Configuration

public struct LCPConfig: Sendable, Equatable {
    /// PLAN §3 W1-5a. Not a timing constant, so not in `SSTPTiming`.
    public static let defaultMRU: UInt16 = 1400
    /// RFC 1661 §6.1: the MRU must not be negotiated below 128.
    public static let minimumMRU: UInt16 = 128
    /// RFC 1661 §6.1: the MRU when the option is not negotiated at all.
    public static let unnegotiatedMRU: UInt16 = 1500

    public var magicNumber: UInt32
    public var mru: UInt16
    public var firstIdentifier: UInt8
    /// RFC 1661 §4.6 default Restart timer.
    ///
    /// NOTE for the caller: `restartInterval * maxConfigure` is 30 s with the RFC
    /// defaults, which is longer than `SSTPTiming.connectAttemptDeadline` (12 s).
    /// Max-Configure is therefore NOT a sufficient bound on negotiation — the
    /// connect path must impose its own deadline. Pinned by
    /// LCPOpenTests.testMaxConfigureBudget_exceedsConnectAttemptDeadline.
    public var restartInterval: Duration
    /// RFC 1661 §4.6 default Max-Configure.
    public var maxConfigure: Int
    /// RFC 1661 §4.6 default Max-Terminate.
    public var maxTerminate: Int

    /// `magicNumber` has no default on purpose: it must come from an injectable
    /// random source (see `randomMagicNumber(using:)`), which is also what
    /// MSCHAPv2AuthTests.testNoRNGOrChallengeLiteralsOutsideTests enforces
    /// across `Sources/`.
    public init(magicNumber: UInt32,
                mru: UInt16 = Self.defaultMRU,
                firstIdentifier: UInt8 = 1,
                restartInterval: Duration = .seconds(3),
                maxConfigure: Int = 10,
                maxTerminate: Int = 2) {
        self.magicNumber = magicNumber
        self.mru = mru
        self.firstIdentifier = firstIdentifier
        self.restartInterval = restartInterval
        self.maxConfigure = maxConfigure
        self.maxTerminate = maxTerminate
    }

    /// RFC 1661 §6.4: the Magic-Number should be "as random as possible", and 0
    /// means "no Magic-Number", so it is never a legal draw.
    ///
    /// The randomness is injected rather than taken from the standard library,
    /// for the same reason as the MS-CHAPv2 Peer-Challenge (see RandomSource):
    /// the relay terminates TLS and can observe everything we send, so a
    /// predictable magic hands it a free loopback/replay oracle — while the byte
    /// transcripts in LCPOpenTests need a value they can pin.
    public static func randomMagicNumber(using random: some RandomSource) throws -> UInt32 {
        let b = try random.randomBytes(4)
        let v = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        return v == 0 ? 1 : v          // 2^-32 of draws; 0 is reserved
    }
}

extension LCP {
    /// 認証方式を LCP オプションに写す。**2 箇所で書式を作らない**ため 1 関数に集める。
    static func authOption(for method: LCPAuthMethod) -> LCPOption {
        switch method {
        case .msChapV2:
            return .authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                           data: [LCPCHAPAlgorithm.msCHAPv2])
        }
    }
}

// MARK: - Observable surface

/// こちらが受理できる認証方式。
///
/// ★ **PAP は意図的に含まれていない**（2026-08-29 に削除）。含まれていない方式は
///   「未対応の提案」として Nak され、MS-CHAPv2 が対案される。つまり PAP を
///   受理する経路がコードとして存在しない。
///   EAP を実装したらここに `case eap` を足す（そのときも PAP は足さない）。
public enum LCPAuthMethod: Sendable, Equatable, CaseIterable {
    case msChapV2
}

extension LCPAuthMethod {
    /// ★ **強い順**に並べた、こちらが受理できる認証方式。
    ///
    /// 使い方は 2 つ:
    ///   * 提案がこの並びに含まれていれば受理する
    ///   * 含まれていなければ **先頭（＝最も強い方式）を対案**して Nak する
    ///
    /// 「弱い方式へ降格する」経路が存在しないことが、この並びの存在理由。
    /// 相手が最強を蹴っても、こちらは 2 番目を*受理する*だけで、自分から
    /// 弱い方式を提案し直すことはしない。
    ///
    /// ★ **PAP は含まれない**（そもそも `LCPAuthMethod` に無い）。
    ///   Windows 組み込みの SSTP も PAP を選ばない。
    ///
    /// ★ EAP について（2026-08-29 実測）: SoftEther 5.x のソースは EAP を第一提案するが、
    ///   実サーバ `vpn624027891.vpnazure.net` は **EAP を対案しても EAP を提案しない**:
    ///       lcp rx configureRequest [auth=PAP]
    ///       lcp tx configureNak     [auth=EAP]
    ///       lcp rx configureRequest [auth=CHAP/MS-CHAPv2]   ← EAP ではない
    ///   つまりこのサーバで使える最強は MS-CHAPv2。EAP を実装しても交渉が成立しない。
    ///   なお EAP-MSCHAPv2 は**内側が同じ MSCHAPv2 なので暗号論的には同等**で、
    ///   強度が上がるのは EAP-TLS のように内側が別方式のときだけ。
    ///   実装するときはここの先頭に `.eap` を足す（`.pap` は足さない）。
    public static let byDescendingStrength: [LCPAuthMethod] = [.msChapV2]

    /// 提案が受理できないときに対案する方式（＝最も強い方式）。
    static var strongestAcceptable: LCPAuthMethod {
        // 並びが空になったら「認証しない」になってしまう。空は設定ミスなので落とす。
        guard let first = byDescendingStrength.first else {
            preconditionFailure("byDescendingStrength が空: 受理できる認証方式が無い")
        }
        return first
    }
}

public struct LCPNegotiated: Sendable, Equatable {
    public var authMethod: LCPAuthMethod?
    public var ourMagic: UInt32
    public var peerMagic: UInt32?
    public var ourMRU: UInt16
    public var peerMRU: UInt16?
}

public enum LCPFailure: Error, Sendable, Equatable {
    /// The Restart counter ran out (RFC 1661 §4.6).
    case maxConfigureExceeded(sent: Int)
    /// The peer handed back our own Magic-Number: the link is looped (RFC 1661 §6.4).
    case magicNumberLoopback(UInt32)
    /// The peer Code-Rejected a code LCP cannot work without (RFC 1661 §5.6, RXJ-).
    case peerRejectedEssentialCode(UInt8)
}

public enum LCPCloseReason: Sendable, Equatable {
    case localRequest
    case peerRequest
}

public enum LCPState: Sendable, Equatable {
    case initial
    case reqSent
    case ackRcvd
    case ackSent
    case opened
    /// We sent a Terminate-Request and are waiting for the Terminate-Ack.
    case closing
    case closed(LCPCloseReason)
    case failed(LCPFailure)
}

public enum LCPAction: Sendable, Equatable {
    /// A complete, raw-framed PPP frame to put on the wire.
    case send([UInt8])
    case armRestartTimer(Duration)
    case cancelRestartTimer
    case opened(LCPNegotiated)
    /// We left `opened` to renegotiate (RFC 1661's This-Layer-Down).
    case layerDown
    case closed(LCPCloseReason)
    case failed(LCPFailure)
    /// An inbound Echo-Request / Echo-Reply / Discard-Request. W1-5c owns the
    /// reply and the miss counter; this lane only surfaces the event.
    case echoReceived(code: LCPCode, identifier: UInt8, magicNumber: UInt32, data: [UInt8])
    /// A protocol another lane owns (auth, IPCP, IP data).
    case deliver(protocol: PPPProtocol, payload: [UInt8])
    /// The peer told us it does not implement a protocol we sent.
    case peerRejectedProtocol(UInt16)
    /// Nothing was emitted, and here is why. Never a silent swallow.
    case discarded(reason: String)
}

// MARK: - The automaton

public struct LCP: Sendable {
    public let config: LCPConfig
    public private(set) var state: LCPState = .initial
    public private(set) var negotiated: LCPNegotiated
    /// How many Configure-Requests we have put on the wire, retransmissions included.
    public private(set) var configureRequestsSent = 0
    /// Every frame this machine has ever emitted. The W1-5b pin asserts over
    /// this whole stream that no CCP frame and therefore no MPPE option exists.
    public private(set) var emittedFrames: [[UInt8]] = []

    /// Protocols we implement and hand to their owning lane.
    /// Everything else is Protocol-Rejected — an allowlist, so a protocol we
    /// forgot about fails closed instead of being silently accepted.
    ///
    /// ★ `.pap` は**含めない**（2026-08-29）。PAP で認証する経路が無いので、PAP フレームが
    ///   来ることは想定外。allowlist から外して Protocol-Reject させる
    ///   （「実装していない」と「受け取らない」を一致させる）。
    public static let deliverableProtocols: Set<PPPProtocol> = [.chap, .ipcp, .ipv4]
    /// Protocols we deliberately refuse. `ccp` is PLAN §10.2 (MPPE out of
    /// scope); `ipv6cp` is out of the MVP.
    ///
    /// ★ `.pap` は 2026-08-29 にここへ移した。PAP で認証する経路を型から削除したので、
    ///   「配信する」側ではなく「明示的に拒否する」側に属する。allowlist と
    ///   refuse-list の**分割が全プロトコルを覆う**ことは
    ///   `LCPRejectTests.testProtocolAllowlistPartitionsEveryKnownProtocol` が pin する。
    public static let refusedProtocols: Set<PPPProtocol> = [.pap, .ccp, .ipv6cp, .ipv6]

    /// The identifier of the Configure-Request currently outstanding. Exposed so
    /// a transcript (test or diagnostic replay) can answer the request we
    /// actually sent instead of guessing.
    public private(set) var currentRequestIdentifier: UInt8 = 0

    private var nextIdentifier: UInt8
    private var requestOptions: [LCPOption] = []
    private var offerMRU = true
    private var offerMagic = true
    private var ourMagicIsLive = true
    private var weReady = false
    private var peerReady = false
    private var restartCounter: Int
    private var terminateCounter: Int

    public init(config: LCPConfig) {
        self.config = config
        self.negotiated = LCPNegotiated(authMethod: nil, ourMagic: config.magicNumber,
                                        peerMagic: nil, ourMRU: config.mru, peerMRU: nil)
        self.nextIdentifier = config.firstIdentifier
        self.restartCounter = config.maxConfigure
        self.terminateCounter = config.maxTerminate
    }

    // MARK: Inputs

    /// RFC 1661 "Up" + "Open": initialise the Restart counter and send our
    /// Configure-Request.
    public mutating func start() -> [LCPAction] {
        state = .reqSent
        weReady = false
        peerReady = false
        restartCounter = config.maxConfigure
        requestOptions = currentOffer()
        return sendConfigureRequest(withNewIdentifier: true)
    }

    /// RFC 1661 "Close": send a Terminate-Request.
    public mutating func closeLocally() -> [LCPAction] {
        if case .closed = state { return [.discarded(reason: "already closed")] }
        if case .failed = state { return [.discarded(reason: "already failed")] }
        // RFC 1661 §4.1, Close in Initial: go to Closed without sending anything.
        // Nothing was ever negotiated, so there is nothing to terminate.
        if state == .initial {
            state = .closed(.localRequest)
            return [.closed(.localRequest)]
        }
        var actions: [LCPAction] = []
        if state == .opened { actions.append(.layerDown) }
        state = .closing
        terminateCounter = config.maxTerminate
        actions += sendTerminateRequest()
        return actions
    }

    public mutating func restartTimerExpired() -> [LCPAction] {
        switch state {
        case .reqSent, .ackRcvd, .ackSent:
            guard restartCounter > 0 else {
                let failure = LCPFailure.maxConfigureExceeded(sent: configureRequestsSent)
                state = .failed(failure)
                return [.cancelRestartTimer, .failed(failure)]
            }
            // RFC 1661 TO+: retransmit the Configure-Request. Ack-Rcvd falls back
            // to Req-Sent; Ack-Sent stays Ack-Sent.
            weReady = false
            if state == .ackRcvd { state = .reqSent }
            return sendConfigureRequest(withNewIdentifier: false)

        case .closing:
            guard terminateCounter > 0 else {
                state = .closed(.localRequest)
                return [.cancelRestartTimer, .closed(.localRequest)]
            }
            return sendTerminateRequest()

        case .initial, .opened, .closed, .failed:
            return [.discarded(reason: "restart timer expired in \(state)")]
        }
    }

    /// One inbound PPP frame (with or without `FF 03`).
    public mutating func receive(frame: [UInt8]) -> [LCPAction] {
        switch state {
        case .closed, .failed:
            return [.discarded(reason: "frame received in terminal state \(state)")]
        case .initial:
            // RFC 1661 §4.1: LCP is not negotiating until "Up"+"Open". Answering a
            // Configure-Request here would Ack the peer while we have never sent a
            // request of our own, leaving a half-open link that never opens.
            return [.discarded(reason: "frame received before start()")]
        default:
            break
        }

        let parts: (proto: PPPProtocol?, rawProtocol: UInt16, payload: [UInt8])
        do {
            parts = try PPPFramer.sstp.decodeTolerantly(frame)
        } catch {
            return [.discarded(reason: "envelope: \(error)")]
        }

        guard parts.proto == .lcp else {
            return handleNonLCP(proto: parts.proto, raw: parts.rawProtocol, payload: parts.payload)
        }

        let packet: LCPPacket
        do {
            packet = try LCPPacket.decode(parts.payload)
        } catch {
            return [.discarded(reason: "lcp packet: \(error)")]
        }
        return handle(packet)
    }

    // MARK: LCP packet dispatch

    private mutating func handle(_ packet: LCPPacket) -> [LCPAction] {
        switch packet {
        case .configure(.configureRequest, let id, let options):
            return receiveConfigureRequest(identifier: id, options: options)
        case .configure(.configureAck, let id, _):
            return receiveConfigureAck(identifier: id)
        case .configure(.configureNak, let id, let options):
            return receiveConfigureNak(identifier: id, options: options)
        case .configure(.configureReject, let id, let options):
            return receiveConfigureReject(identifier: id, options: options)
        case .configure(let code, _, _):
            return [.discarded(reason: "configure family with code \(code)")]

        case .terminate(.terminateRequest, let id, _):
            // RFC 1661 §5.5 RTR: acknowledge, then the link is down.
            var actions: [LCPAction] = []
            if state == .opened { actions.append(.layerDown) }
            actions += emit(.terminate(code: .terminateAck, identifier: id, data: []))
            state = .closed(.peerRequest)
            actions.append(.cancelRestartTimer)
            actions.append(.closed(.peerRequest))
            return actions

        case .terminate(.terminateAck, _, _):
            guard state == .closing else {
                return [.discarded(reason: "unsolicited Terminate-Ack in \(state)")]
            }
            state = .closed(.localRequest)
            return [.cancelRestartTimer, .closed(.localRequest)]

        case .terminate(let code, _, _):
            return [.discarded(reason: "terminate family with code \(code)")]

        case .codeReject(_, let rejected):
            // RFC 1661 §5.6: rejecting one of the Configure-* codes is RXJ-.
            if let code = rejected.first, (1...4).contains(code) {
                let failure = LCPFailure.peerRejectedEssentialCode(code)
                state = .failed(failure)
                return [.cancelRestartTimer, .failed(failure)]
            }
            return [.discarded(reason: "peer Code-Reject of code \(rejected.first.map(String.init) ?? "?")")]

        case .protocolReject(_, let proto, _):
            return [.peerRejectedProtocol(proto)]

        case .echo(let code, let id, let magic, let data):
            // RFC 1661 §6.4: our own Magic-Number coming back means the link is looped
            // -- but NOT in an Echo-Reply.
            //
            // SoftEther clones the request's Data verbatim into its reply
            // (softether-5x src/Cedar/Proto_PPP.c, the ECHO_REQUEST branch:
            //  `pp2->Lcp = NewPPPLCP(PPP_LCP_CODE_ECHO_RESPONSE, ...Lcp->Id);`
            //  `pp2->Lcp->Data = Clone(p->CurrentPacket->Lcp->Data, ...);`)
            // and an Echo-Request's Data begins with the SENDER's Magic-Number
            // (RFC 1661 §5.8) -- ours. So the peer hands our own magic straight back
            // on every healthy liveness check. Applying §6.4 to Echo-Reply would abort
            // the session faster the healthier the link is, and would invert the
            // primary liveness oracle (D10). The exemption is deliberately narrow:
            // an Echo-Request or Discard-Request carrying our magic is still a loop.
            if ourMagicIsLive, magic == negotiated.ourMagic, code != .echoReply {
                return failLoopback(magic)
            }
            return [.echoReceived(code: code, identifier: id, magicNumber: magic, data: data)]

        case .unknownCode:
            // RFC 1661 §5.6: answer with the packet we could not interpret.
            return emit(.codeReject(identifier: allocateIdentifier(),
                                    rejected: truncatedForPeer(packet.encoded(), reserving: 4)))
        }
    }

    // MARK: Configure-Request from the peer

    private mutating func receiveConfigureRequest(identifier: UInt8,
                                                  options: [LCPOption]) -> [LCPAction] {
        var rejects: [LCPOption] = []
        var naks: [LCPOption] = []
        var proposedAuth: LCPAuthMethod?
        var proposedPeerMRU: UInt16?
        var proposedPeerMagic: UInt32?

        for option in options {
            switch option {
            case .mru(let v):
                proposedPeerMRU = v

            case .asyncControlCharacterMap:
                // N4: this link is not HDLC-framed, so the map is inert. Accepting
                // it is correct; rejecting it would stall a conformant peer.
                break

            case .authenticationProtocol(let proto, let data):
                // ★ 受理できるのは `LCPAuthMethod.byDescendingStrength` に載っている
                //   方式だけ。載っていなければ **最も強い方式を対案**して Nak する
                //   （RFC 1661 §5.3）。自分から弱い方式を提案し直す経路は無い。
                let offered: LCPAuthMethod? =
                    (proto == LCPAuthProtocol.chap && data == [LCPCHAPAlgorithm.msCHAPv2])
                    ? .msChapV2 : nil
                if let offered, LCPAuthMethod.byDescendingStrength.contains(offered) {
                    proposedAuth = offered
                } else {
                    naks.append(Self.authOption(for: LCPAuthMethod.strongestAcceptable))
                }

            case .magicNumber(let v):
                if ourMagicIsLive, v == negotiated.ourMagic { return failLoopback(v) }
                proposedPeerMagic = v

            case .protocolFieldCompression, .addressAndControlFieldCompression:
                // We do not implement either. Reject exactly these, nothing else.
                rejects.append(option)

            case .unrecognized:
                rejects.append(option)
            }
        }

        var actions: [LCPAction] = []
        let acked: Bool

        if state == .opened {
            // RFC 1661 RCR in Opened: tld, scr, then sca/scn.
            actions.append(.layerDown)
            weReady = false
            requestOptions = currentOffer()
            actions += sendConfigureRequest(withNewIdentifier: true)
        }

        if !rejects.isEmpty {
            actions += emit(.configure(code: .configureReject, identifier: identifier,
                                       options: rejects))
            acked = false
        } else if !naks.isEmpty {
            actions += emit(.configure(code: .configureNak, identifier: identifier,
                                       options: naks))
            acked = false
        } else {
            // RFC 1661 §5.2: the Ack echoes the received options unchanged.
            let ack = emit(.configure(code: .configureAck, identifier: identifier,
                                      options: options))
            actions += ack
            // Commit what we learned only if the Ack actually reached the wire.
            // Believing the peer is configured while having emitted nothing is the
            // failure mode worth closing here, even though the N1 receive ceiling
            // makes an over-long echo unreachable in practice.
            acked = ack.contains { if case .send = $0 { return true } else { return false } }
            if acked {
                if let auth = proposedAuth { negotiated.authMethod = auth }
                if let mru = proposedPeerMRU { negotiated.peerMRU = mru }
                if let magic = proposedPeerMagic { negotiated.peerMagic = magic }
            }
        }

        peerReady = acked
        switch state {
        case .reqSent:  state = acked ? .ackSent : .reqSent
        case .ackSent:  state = acked ? .ackSent : .reqSent
        case .ackRcvd:  break
        case .opened:   state = acked ? .ackSent : .reqSent
        default:        break
        }
        actions += maybeOpen()
        return actions
    }

    // MARK: Replies to our Configure-Request

    private mutating func receiveConfigureAck(identifier: UInt8) -> [LCPAction] {
        guard identifier == currentRequestIdentifier else {
            return [.discarded(reason: "Configure-Ack for identifier \(identifier), "
                               + "ours is \(currentRequestIdentifier)")]
        }
        weReady = true
        restartCounter = config.maxConfigure                  // RFC 1661 irc

        switch state {
        case .ackRcvd:
            // RFC 1661 §4.2: a second Ack means a crossed connection; re-request.
            weReady = false
            state = .reqSent
            return sendConfigureRequest(withNewIdentifier: false)
        case .reqSent:
            state = .ackRcvd
        case .ackSent:
            break
        default:
            return [.discarded(reason: "Configure-Ack in \(state)")]
        }

        let opened = maybeOpen()
        if !opened.isEmpty { return opened }
        // Still waiting for the peer's Configure-Request; the timer keeps running
        // so TO+ can re-send ours (RFC 1661 TO+ in Ack-Rcvd = scr).
        return [.armRestartTimer(config.restartInterval)]
    }

    private mutating func receiveConfigureNak(identifier: UInt8,
                                              options: [LCPOption]) -> [LCPAction] {
        guard identifier == currentRequestIdentifier else {
            return [.discarded(reason: "Configure-Nak for identifier \(identifier), "
                               + "ours is \(currentRequestIdentifier)")]
        }
        for option in options {
            switch option {
            case .mru(let v):
                // RFC 1661 §6.1: never below 128.
                negotiated.ourMRU = max(v, LCPConfig.minimumMRU)
            case .magicNumber(let v):
                if v == negotiated.ourMagic { return failLoopback(v) }
                negotiated.ourMagic = v
            default:
                // We offer nothing else, so nothing else can legitimately be Naked.
                break
            }
        }
        weReady = false
        requestOptions = currentOffer()
        if state == .reqSent || state == .ackRcvd { state = .reqSent }
        return sendConfigureRequest(withNewIdentifier: true)
    }

    private mutating func receiveConfigureReject(identifier: UInt8,
                                                 options: [LCPOption]) -> [LCPAction] {
        guard identifier == currentRequestIdentifier else {
            return [.discarded(reason: "Configure-Reject for identifier \(identifier), "
                               + "ours is \(currentRequestIdentifier)")]
        }
        for option in options {
            switch LCPOptionType(rawValue: option.typeCode) {
            case .mru:
                offerMRU = false
                negotiated.ourMRU = LCPConfig.unnegotiatedMRU     // RFC 1661 §6.1
            case .magicNumber:
                offerMagic = false
                ourMagicIsLive = false                            // no loopback oracle left
            default:
                break
            }
        }
        weReady = false
        requestOptions = currentOffer()
        if state == .reqSent || state == .ackRcvd { state = .reqSent }
        return sendConfigureRequest(withNewIdentifier: true)
    }

    // MARK: Non-LCP protocols (W1-5b)

    private mutating func handleNonLCP(proto: PPPProtocol?, raw: UInt16,
                                       payload: [UInt8]) -> [LCPAction] {
        if let proto, Self.deliverableProtocols.contains(proto) {
            return [.deliver(protocol: proto, payload: payload)]
        }
        // Anything else is refused. `refusedProtocols` is not consulted as a
        // condition — a known protocol nobody classified must still fail closed —
        // but the two sets are pinned to partition PPPProtocol by
        // LCPRejectTests.testProtocolAllowlistPartitionsEveryKnownProtocol, so a
        // new case cannot land unclassified and be silently rejected either.
        // RFC 1661 §5.7: Protocol-Reject may only be sent in the Opened state.
        guard state == .opened else {
            return [.discarded(reason: "protocol 0x\(String(raw, radix: 16)) "
                               + "before LCP opened (\(state))")]
        }
        // Rejected-Information is the rejected packet's information field,
        // truncated to the peer's MRU. 6 = LCP header (4) + protocol number (2).
        return emit(.protocolReject(identifier: allocateIdentifier(),
                                    rejectedProtocol: raw,
                                    info: truncatedForPeer(payload, reserving: 6)))
    }

    // MARK: Emission

    private mutating func sendConfigureRequest(withNewIdentifier newID: Bool) -> [LCPAction] {
        if newID { currentRequestIdentifier = allocateIdentifier() }
        restartCounter -= 1
        configureRequestsSent += 1
        return emit(.configure(code: .configureRequest, identifier: currentRequestIdentifier,
                               options: requestOptions))
            + [.armRestartTimer(config.restartInterval)]
    }

    private mutating func sendTerminateRequest() -> [LCPAction] {
        terminateCounter -= 1
        return emit(.terminate(code: .terminateRequest, identifier: allocateIdentifier(),
                               data: []))
            + [.armRestartTimer(config.restartInterval)]
    }

    /// The single place a frame is produced. Everything that reaches the wire is
    /// recorded in `emittedFrames`, which is what the "no MPPE, ever" pin reads.
    private mutating func emit(_ packet: LCPPacket) -> [LCPAction] {
        guard let frame = try? packet.frame() else {
            return [.discarded(reason: "refusing to emit an over-long \(packet.code) packet")]
        }
        emittedFrames.append(frame)
        return [.send(frame)]
    }

    private mutating func maybeOpen() -> [LCPAction] {
        guard weReady, peerReady, state != .opened else { return [] }
        state = .opened
        restartCounter = config.maxConfigure
        return [.cancelRestartTimer, .opened(negotiated)]
    }

    private mutating func failLoopback(_ magic: UInt32) -> [LCPAction] {
        let failure = LCPFailure.magicNumberLoopback(magic)
        state = .failed(failure)
        return [.cancelRestartTimer, .failed(failure)]
    }

    private func currentOffer() -> [LCPOption] {
        var out: [LCPOption] = []
        if offerMRU { out.append(.mru(negotiated.ourMRU)) }
        if offerMagic { out.append(.magicNumber(negotiated.ourMagic)) }
        return out
    }

    private mutating func allocateIdentifier() -> UInt8 {
        let id = nextIdentifier
        nextIdentifier = nextIdentifier &+ 1
        return id
    }

    /// RFC 1661 §5.6/§5.7: the echoed information is truncated to the peer's MRU.
    /// `reserving` is the LCP header plus any fixed prefix of the packet.
    private func truncatedForPeer(_ info: [UInt8], reserving: Int) -> [UInt8] {
        let mruCeiling = Int(negotiated.peerMRU ?? LCPConfig.unnegotiatedMRU)
        let frameCeiling = SSTPLimits.maxPPPFrame - 4          // FF 03 <proto:2>
        let budget = min(mruCeiling, frameCeiling) - reserving
        guard budget > 0 else { return [] }
        return info.count <= budget ? info : Array(info.prefix(budget))
    }
}
