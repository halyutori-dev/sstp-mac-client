// IPCPStateMachine.swift — W1-8. IPCP negotiation (RFC 1332 + RFC 1877).
//
// Same shape as LCPStateMachine: a deterministic value type, every input an
// explicit call, every output an `IPCPAction`, and the only clock is the caller
// calling `restartTimerExpired()`. That is what makes the transcripts in
// IPCPTests byte-assertable.
//
// What we offer: IP-Address (3) = 0.0.0.0, Primary-DNS-Server (129) = 0.0.0.0,
// Secondary-DNS-Server (131) = 0.0.0.0 — the standard "please tell me" form
// (RFC 1332 §3.3). We never offer IP-Compression-Protocol (2, Van Jacobson) or
// the NBNS options (130/132), and we Configure-Reject every option other than
// IP-Address in the peer's own request, because IP-Address is the only one we can
// serve. The reference implementation refuses the same set from its side
// (`app/src/main/java/kittoku/osc/client/ppp/IpcpClient.kt:29-46` in
// kittoku/Open-SSTP-Client @ 5f97511c3afff7dcf76b763882e0e29207ad1a36).
//
// What is NOT here, deliberately: IPv6CP (0x8057) and CCP (0x80FD). Both are out
// of scope (PLAN §10.2) and both are already Protocol-Rejected one layer down by
// `LCP.refusedProtocols`, so handling them here would be a second, divergent
// policy for the same decision. IPCPTests drives an IPv6CP Configure-Request
// through the real LCP machine to show IPCP is unaffected.
//
// Not owned here: when to call `start()`. RFC 1332 §2 allows IPCP only in the
// Network-Layer Protocol phase — after LCP is Opened and authentication has
// succeeded — and that sequencing belongs to the session driver (W2-1).

import Foundation

// MARK: - Configuration

public struct IPCPConfig: Sendable, Equatable {
    public var firstIdentifier: UInt8
    /// From the frozen seam, NOT from RFC 1661 §4.6.
    ///
    /// RFC 1661's own defaults are 3 s x 10 = 30 s, which does not fit inside
    /// `SSTPTiming.connectAttemptDeadline` (12 s), so negotiation would still be
    /// retransmitting when the connect attempt has already been abandoned. The
    /// seam picks 2 s x 5 = 10 s instead, which does fit. Pinned by
    /// IPCPTests.testMaxConfigure_isBoundedWithinTheConnectAttemptDeadline.
    public var restartInterval: Duration
    public var maxConfigure: Int
    public var maxTerminate: Int
    /// Whether to ask for DNS servers at all (RFC 1877). Offering them is the
    /// default; a Configure-Reject turns them off for the rest of the session
    /// without aborting IPCP.
    public var requestDNS: Bool

    public init(firstIdentifier: UInt8 = 1,
                restartInterval: Duration = SSTPTiming.lcpRestartInterval,
                maxConfigure: Int = SSTPTiming.lcpMaxConfigure,
                maxTerminate: Int = SSTPTiming.lcpMaxTerminate,
                requestDNS: Bool = true) {
        self.firstIdentifier = firstIdentifier
        self.restartInterval = restartInterval
        self.maxConfigure = maxConfigure
        self.maxTerminate = maxTerminate
        self.requestDNS = requestDNS
    }
}

// MARK: - Observable surface

/// What IPCP produces when it reaches `Opened` — the whole point of the layer.
public struct IPv4Config: Sendable, Equatable {
    /// The address the peer assigned us (RFC 1332 §3.3). Never 0.0.0.0: reaching
    /// `Opened` without an address is `IPCPFailure.noAddressOffered`.
    public var address: PPPIPv4Address

    /// Always `nil` from IPCP, and that is a fact about the protocol rather than
    /// a gap in this implementation: **PPP has no subnet-mask option.** RFC 1332
    /// §3 defines only IP-Addresses (1), IP-Compression-Protocol (2) and
    /// IP-Address (3); RFC 1877 §1 adds only the four name-server addresses. The
    /// reference implementation confirms it from the other side — SecureNAT holds
    /// a mask (`src/Cedar/Nat.c:1313`, 255.255.255.0) and still cannot send it,
    /// because the complete set of options its IPCP will ever emit is
    /// `src/Cedar/Proto_PPP.c:3374-3379` = {3, 129, 131, 130, 132}. The mask
    /// reaches Windows clients over DHCP-inside-the-tunnel, which this client
    /// does not implement.
    ///
    /// The field exists so the consumer (W3-2) reads an explicit "no mask" rather
    /// than inventing one; a PPP link is point-to-point, so /32 is the honest
    /// configuration. Pinned by IPCPTests.
    public var netmask: PPPIPv4Address?

    /// The DNS servers the peer offered (RFC 1877), primary first, with 0.0.0.0
    /// filtered out. May be EMPTY — a peer that Configure-Rejects or ignores the
    /// DNS options is not an error, it just means we learned no servers.
    ///
    /// **Consumed by decision D1 (W3-2)**: these become the tunnel's
    /// `NEDNSSettings.servers`, and D1 requires them to be *scoped* with
    /// `NEDNSSettings.matchDomains` — because C2 means a reasserting tunnel keeps
    /// its DNS settings, so unscoped settings would stop system-wide name
    /// resolution for the whole 30-second reassert window.
    ///
    /// **IPCP supplies servers, never search domains.** There is no PPP option
    /// for a search domain (RFC 1332 §3 and RFC 1877 §1 are addresses only), so
    /// `matchDomains` cannot come from here. That is exactly why D1 sources the
    /// match domains from the profile UI (W4-4a) instead, and why W3-2 installs
    /// no DNS settings at all when the search domain is unknown — leaving the
    /// system resolver alone is the fail-closed choice.
    public var dnsServers: [PPPIPv4Address]

    /// The address the peer asked to use for its own end of the link, from its
    /// own Configure-Request (`src/Cedar/Proto_PPP.c:2228-2232` — SoftEther sends
    /// one carrying its ServerAddress). `nil` if the peer never sent one. This is
    /// the point-to-point remote address; nothing else in the handshake carries it.
    public var peerAddress: PPPIPv4Address?

    public init(address: PPPIPv4Address, netmask: PPPIPv4Address? = nil,
                dnsServers: [PPPIPv4Address] = [], peerAddress: PPPIPv4Address? = nil) {
        self.address = address
        self.netmask = netmask
        self.dnsServers = dnsServers
        self.peerAddress = peerAddress
    }
}

public enum IPCPFailure: Error, Sendable, Equatable {
    /// The Restart counter ran out (RFC 1661 §4.6 via RFC 1332 §2).
    case maxConfigureExceeded(sent: Int)
    /// The peer Configure-Rejected the IP-Address option. Without an address
    /// there is no tunnel to configure, so this is fatal — unlike a DNS reject.
    /// (The reference implementation treats it the same way:
    /// `IpcpClient.kt:89-91`, `Result.ERR_OPTION_REJECTED`.)
    case addressOptionRejected
    /// Negotiation converged with the address still 0.0.0.0. Fail closed rather
    /// than reporting an "opened" layer that assigned us nothing.
    case noAddressOffered
    /// The peer Code-Rejected a code IPCP cannot work without (RFC 1661 §5.6).
    case peerRejectedEssentialCode(UInt8)
}

public enum IPCPState: Sendable, Equatable {
    case initial
    case reqSent
    case ackRcvd
    case ackSent
    case opened
    case closing
    case closed(LCPCloseReason)
    case failed(IPCPFailure)
}

public enum IPCPAction: Sendable, Equatable {
    /// A complete, raw-framed PPP frame to put on the wire.
    case send([UInt8])
    case armRestartTimer(Duration)
    case cancelRestartTimer
    /// IPCP is up, and here is what it negotiated.
    case opened(IPv4Config)
    /// We left `opened` to renegotiate (RFC 1661's This-Layer-Down).
    case layerDown
    /// `LCPCloseReason` is reused rather than mirrored — the two values mean the
    /// same thing at both layers, and a second copy would drift.
    case closed(LCPCloseReason)
    case failed(IPCPFailure)
    /// Nothing was emitted, and here is why. Never a silent swallow.
    case discarded(reason: String)
}

// MARK: - The automaton

public struct IPCP: Sendable {
    public let config: IPCPConfig
    public private(set) var state: IPCPState = .initial
    /// How many Configure-Requests we have put on the wire, retransmissions included.
    public private(set) var configureRequestsSent = 0
    /// Every frame this machine has ever emitted, so a pin can assert a property
    /// over the whole output stream (e.g. the N1 frame ceiling).
    public private(set) var emittedFrames: [[UInt8]] = []
    /// The identifier of the Configure-Request currently outstanding, exposed so
    /// a transcript can answer the request we actually sent instead of guessing.
    public private(set) var currentRequestIdentifier: UInt8 = 0

    /// What we have learned so far. Meaningful once `.opened` has been emitted.
    public var result: IPv4Config {
        var dns: [PPPIPv4Address] = []
        if offerPrimaryDNS, !primaryDNS.isUnspecified { dns.append(primaryDNS) }
        if offerSecondaryDNS, !secondaryDNS.isUnspecified { dns.append(secondaryDNS) }
        return IPv4Config(address: address, netmask: nil,
                          dnsServers: dns, peerAddress: peerAddress)
    }

    private var address: PPPIPv4Address = .unspecified
    private var primaryDNS: PPPIPv4Address = .unspecified
    private var secondaryDNS: PPPIPv4Address = .unspecified
    private var offerPrimaryDNS: Bool
    private var offerSecondaryDNS: Bool
    private var peerAddress: PPPIPv4Address?

    private var nextIdentifier: UInt8
    private var requestOptions: [IPCPOption] = []
    private var weReady = false
    private var peerReady = false
    private var restartCounter: Int
    private var terminateCounter: Int

    public init(config: IPCPConfig) {
        self.config = config
        self.nextIdentifier = config.firstIdentifier
        self.restartCounter = config.maxConfigure
        self.terminateCounter = config.maxTerminate
        self.offerPrimaryDNS = config.requestDNS
        self.offerSecondaryDNS = config.requestDNS
    }

    // MARK: Inputs

    /// RFC 1661 "Up" + "Open" (RFC 1332 §2 borrows the automaton): initialise the
    /// Restart counter and send our Configure-Request.
    ///
    /// The caller is responsible for only calling this once PPP has reached the
    /// Network-Layer Protocol phase (RFC 1332 §2) — i.e. after LCP is Opened and
    /// authentication has succeeded. IPCP cannot check that from here.
    public mutating func start() -> [IPCPAction] {
        state = .reqSent
        weReady = false
        peerReady = false
        restartCounter = config.maxConfigure
        requestOptions = currentOffer()
        return sendConfigureRequest(withNewIdentifier: true)
    }

    /// RFC 1661 "Close": send a Terminate-Request. The caller uses this to bring
    /// IPv4 down without dropping the whole PPP link (LCP owns that).
    public mutating func closeLocally() -> [IPCPAction] {
        if case .closed = state { return [.discarded(reason: "already closed")] }
        if case .failed = state { return [.discarded(reason: "already failed")] }
        // RFC 1661 §4.1, Close in Initial: nothing was negotiated, so there is
        // nothing to terminate.
        if state == .initial {
            state = .closed(.localRequest)
            return [.closed(.localRequest)]
        }
        var actions: [IPCPAction] = []
        if state == .opened { actions.append(.layerDown) }
        state = .closing
        terminateCounter = config.maxTerminate
        actions += sendTerminateRequest()
        return actions
    }

    public mutating func restartTimerExpired() -> [IPCPAction] {
        switch state {
        case .reqSent, .ackRcvd, .ackSent:
            guard restartCounter > 0 else {
                let failure = IPCPFailure.maxConfigureExceeded(sent: configureRequestsSent)
                state = .failed(failure)
                return [.cancelRestartTimer, .failed(failure)]
            }
            // RFC 1661 TO+: retransmit. Ack-Rcvd falls back to Req-Sent.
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

    /// One inbound PPP frame (with or without `FF 03`), for callers holding whole
    /// frames — tests and the diagnostic replay path.
    public mutating func receive(frame: [UInt8]) -> [IPCPAction] {
        let parts: (proto: PPPProtocol?, rawProtocol: UInt16, payload: [UInt8])
        do {
            parts = try PPPFramer.sstp.decodeTolerantly(frame)
        } catch {
            return [.discarded(reason: "envelope: \(error)")]
        }
        guard parts.proto == .ipcp else {
            return [.discarded(reason: "not an IPCP frame: protocol "
                               + "0x\(String(parts.rawProtocol, radix: 16))")]
        }
        return receive(payload: parts.payload)
    }

    /// One inbound IPCP packet, i.e. the bytes after `FF 03 80 21`. This is the
    /// shape `LCPAction.deliver(protocol: .ipcp, payload:)` hands over, and the
    /// only path that actually decides anything — `receive(frame:)` strips the
    /// envelope and lands here.
    public mutating func receive(payload: [UInt8]) -> [IPCPAction] {
        switch state {
        case .closed, .failed:
            return [.discarded(reason: "packet received in terminal state \(state)")]
        case .initial:
            // Answering before `start()` would acknowledge the peer while we have
            // never sent a request of our own, leaving a half-open layer.
            return [.discarded(reason: "packet received before start()")]
        default:
            break
        }

        let packet: IPCPPacket
        do {
            packet = try IPCPPacket.decode(payload)
        } catch {
            return [.discarded(reason: "ipcp packet: \(error)")]
        }
        return handle(packet)
    }

    // MARK: Packet dispatch

    private mutating func handle(_ packet: IPCPPacket) -> [IPCPAction] {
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
            // RFC 1661 §5.5 RTR: acknowledge, then IPv4 is down.
            var actions: [IPCPAction] = []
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
                let failure = IPCPFailure.peerRejectedEssentialCode(code)
                state = .failed(failure)
                return [.cancelRestartTimer, .failed(failure)]
            }
            return [.discarded(reason: "peer Code-Reject of code "
                               + "\(rejected.first.map(String.init) ?? "?")")]

        case .unknownCode:
            // RFC 1661 §5.6 (and RFC 1332 §2, which admits codes 1-7 only):
            // answer with the packet we could not interpret.
            return emit(.codeReject(identifier: allocateIdentifier(),
                                    rejected: truncatedForFrame(packet.encoded(),
                                                                reserving: 4)))
        }
    }

    // MARK: Configure-Request from the peer

    /// An allowlist, not a denylist: IP-Address is acknowledged, everything else
    /// is Configure-Rejected verbatim, so an option nobody classified fails closed
    /// instead of being silently accepted.
    ///
    /// There is no Configure-Nak branch: a Nak means "I want this option with a
    /// different value", and there is no value we could counter-offer — we cannot
    /// assign addresses or name servers. The reference implementation reaches the
    /// same conclusion (`IpcpClient.kt:48-50`, `tryCreateServerNak` returns null).
    private mutating func receiveConfigureRequest(identifier: UInt8,
                                                  options: [IPCPOption]) -> [IPCPAction] {
        var rejects: [IPCPOption] = []
        var proposedPeerAddress: PPPIPv4Address?

        for option in options {
            switch option {
            case .ipAddress(let a):
                // RFC 1332 §3.3: in a *request* this is the address the SENDER
                // wants to use, so the peer is telling us its own end of the link
                // — SoftEther sends its ServerAddress here (Proto_PPP.c:2228-2232).
                //
                // A peer asking US to supply one (0.0.0.0) is acknowledged as sent:
                // we have no address to give, and Configure-Rejecting the only
                // option IPCP cannot work without would abort the peer's IPCP and
                // with it the session. Nothing is learned in that case.
                proposedPeerAddress = a.isUnspecified ? nil : a

            case .primaryDNS, .secondaryDNS, .unrecognized:
                // We are not a DNS server, we do not implement Van Jacobson
                // compression, and we do not serve NBNS. Reject exactly what the
                // peer sent, byte for byte (RFC 1661 §5.4).
                rejects.append(option)
            }
        }

        var actions: [IPCPAction] = []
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
                                       options: optionsFittingFrame(rejects)))
            acked = false
        } else {
            // RFC 1661 §5.2: the Ack echoes the received options unchanged.
            let ack = emit(.configure(code: .configureAck, identifier: identifier,
                                      options: options))
            actions += ack
            // Commit what we learned only if the Ack actually reached the wire:
            // believing the peer is configured while having emitted nothing is the
            // failure worth closing here.
            acked = ack.contains { if case .send = $0 { return true } else { return false } }
            if acked, let a = proposedPeerAddress { peerAddress = a }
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

    private mutating func receiveConfigureAck(identifier: UInt8) -> [IPCPAction] {
        guard identifier == currentRequestIdentifier else {
            return [.discarded(reason: "Configure-Ack for identifier \(identifier), "
                               + "ours is \(currentRequestIdentifier)")]
        }
        // Deliberately NOT reading the Ack's option values. RFC 1661 §5.2 requires
        // an Ack to echo our options exactly, so the values are already ours; a
        // body that disagrees is the peer violating the protocol, and a packet
        // whose job is to confirm must not be able to change what it confirmed.
        // Pinned by IPCPTests.testConfigureAck_takesNoValuesFromTheAckBody.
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

    /// The normal path against SecureNAT: it Naks our zeros with the real address
    /// and DNS servers, and we re-request with exactly those values
    /// (Proto_PPP.c:3407-3482 -> 2430-2477).
    private mutating func receiveConfigureNak(identifier: UInt8,
                                              options: [IPCPOption]) -> [IPCPAction] {
        guard identifier == currentRequestIdentifier else {
            return [.discarded(reason: "Configure-Nak for identifier \(identifier), "
                               + "ours is \(currentRequestIdentifier)")]
        }
        for option in options {
            switch option {
            case .ipAddress(let a):
                address = a
            case .primaryDNS(let a):
                // Only learn about options we are still asking for: a value for an
                // option the peer already Configure-Rejected must not come back.
                if offerPrimaryDNS { primaryDNS = a }
            case .secondaryDNS(let a):
                if offerSecondaryDNS { secondaryDNS = a }
            case .unrecognized:
                // We offer only 3 / 129 / 131, so nothing else can legitimately be
                // Naked. Adopting it would put an option we do not implement on the
                // wire; RFC 1661 §5.3's remedy is simply not to offer it.
                break
            }
        }
        weReady = false
        requestOptions = currentOffer()
        if state == .reqSent || state == .ackRcvd { state = .reqSent }
        return sendConfigureRequest(withNewIdentifier: true)
    }

    /// A Configure-Reject of the DNS options must NOT abort IPCP: we stop asking
    /// and end up with no DNS servers, which is a valid outcome (and the shipped
    /// SecureNAT default, whose DNS2 is zero — Nat.c:1319 sets DnsServer1 only, so
    /// option 131 comes back rejected). A Configure-Reject of IP-Address is a
    /// different matter and is fatal.
    private mutating func receiveConfigureReject(identifier: UInt8,
                                                 options: [IPCPOption]) -> [IPCPAction] {
        guard identifier == currentRequestIdentifier else {
            return [.discarded(reason: "Configure-Reject for identifier \(identifier), "
                               + "ours is \(currentRequestIdentifier)")]
        }
        for option in options {
            switch IPCPOptionType(rawValue: option.typeCode) {
            case .ipAddress:
                // RFC 1332 §3.3 is the only way this protocol can tell us our
                // address. Without it there is nothing to configure, so fail with
                // a named reason rather than opening an empty layer.
                let failure = IPCPFailure.addressOptionRejected
                state = .failed(failure)
                return [.cancelRestartTimer, .failed(failure)]
            case .primaryDNS:
                offerPrimaryDNS = false
                primaryDNS = .unspecified
            case .secondaryDNS:
                offerSecondaryDNS = false
                secondaryDNS = .unspecified
            case .ipAddresses, .ipCompressionProtocol, .primaryNBNS, .secondaryNBNS, nil:
                // We never offered it, so there is nothing to stop offering.
                break
            }
        }
        weReady = false
        requestOptions = currentOffer()
        if state == .reqSent || state == .ackRcvd { state = .reqSent }
        return sendConfigureRequest(withNewIdentifier: true)
    }

    // MARK: Emission

    private mutating func sendConfigureRequest(withNewIdentifier newID: Bool) -> [IPCPAction] {
        if newID { currentRequestIdentifier = allocateIdentifier() }
        restartCounter -= 1
        configureRequestsSent += 1
        return emit(.configure(code: .configureRequest, identifier: currentRequestIdentifier,
                               options: requestOptions))
            + [.armRestartTimer(config.restartInterval)]
    }

    private mutating func sendTerminateRequest() -> [IPCPAction] {
        terminateCounter -= 1
        return emit(.terminate(code: .terminateRequest, identifier: allocateIdentifier(),
                               data: []))
            + [.armRestartTimer(config.restartInterval)]
    }

    /// The single place a frame is produced. Everything that reaches the wire is
    /// recorded in `emittedFrames`, which is what the N1 ceiling pin reads.
    private mutating func emit(_ packet: IPCPPacket) -> [IPCPAction] {
        guard let frame = try? packet.frame() else {
            return [.discarded(reason: "refusing to emit an over-long \(packet.code) packet")]
        }
        emittedFrames.append(frame)
        return [.send(frame)]
    }

    private mutating func maybeOpen() -> [IPCPAction] {
        guard weReady, peerReady, state != .opened else { return [] }
        // Fail closed. A peer that acknowledged our 0.0.0.0 has assigned us
        // nothing, and "opened" would hand the tunnel 0.0.0.0 to configure with.
        guard !address.isUnspecified else {
            let failure = IPCPFailure.noAddressOffered
            state = .failed(failure)
            return [.cancelRestartTimer, .failed(failure)]
        }
        state = .opened
        restartCounter = config.maxConfigure
        return [.cancelRestartTimer, .opened(result)]
    }

    /// The option-field budget for a frame we emit: the N1 ceiling less
    /// `FF 03 <proto:2>` and the code/identifier/length header.
    private static let optionFieldBudget = SSTPLimits.maxPPPFrame - 4 - 4

    /// Keep as many WHOLE options as fit. This matters because a peer using ACFC
    /// (no `FF 03`, which N4 says we must accept) has 2 more bytes of option room
    /// than we do, and we re-add `FF 03` on the way out — so echoing a maximal
    /// request back verbatim can overflow. RFC 1661 §5.4 permits a Configure-Reject
    /// to list a subset: the peer re-requests without them and the remainder is
    /// rejected next round. Splitting an option would instead produce a malformed
    /// packet, and an over-long frame is read by the peer as length 0 (N1) —
    /// silent corruption. Pinned by IPCPTests.testEveryEmittedFrame_fitsTheN1FrameCeiling.
    private func optionsFittingFrame(_ options: [IPCPOption]) -> [IPCPOption] {
        var out: [IPCPOption] = []
        var used = 0
        for option in options {
            let size = option.tlv.length
            guard used + size <= Self.optionFieldBudget else { break }
            out.append(option)
            used += size
        }
        return out
    }

    /// RFC 1661 §5.6: the Code-Reject's Rejected-Information is the packet we
    /// could not interpret, truncated to fit. Opaque bytes, so unlike an option
    /// field this one may legally be cut mid-way. `reserving` is our own header.
    private func truncatedForFrame(_ info: [UInt8], reserving: Int) -> [UInt8] {
        let budget = SSTPLimits.maxPPPFrame - 4 - reserving
        guard budget > 0 else { return [] }
        return info.count <= budget ? info : Array(info.prefix(budget))
    }

    private func currentOffer() -> [IPCPOption] {
        // RFC 1332 §3.3: IP-Address is always offered — 0.0.0.0 is how we ask the
        // peer to supply one. Without it there is nothing to negotiate.
        var out: [IPCPOption] = [.ipAddress(address)]
        if offerPrimaryDNS { out.append(.primaryDNS(primaryDNS)) }
        if offerSecondaryDNS { out.append(.secondaryDNS(secondaryDNS)) }
        return out
    }

    private mutating func allocateIdentifier() -> UInt8 {
        let id = nextIdentifier
        nextIdentifier = nextIdentifier &+ 1
        return id
    }
}
