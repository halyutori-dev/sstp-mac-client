// SSTPSessionDriver.swift — W2-1. The convergence: one object that walks the
// golden path of PLAN §4 using the lanes as they were built.
//
//   TLS (caller) → SSTP_DUPLEX_POST → 200 OK → CALL_CONNECT_REQUEST →
//   CALL_CONNECT_ACK → LCP → auth → IPCP → CALL_CONNECTED → the two echo loops
//
// What this file is allowed to decide, and nothing more: WHEN each already-tested
// machine is stepped, and where its output goes. It contains no protocol
// arithmetic, no timing constants of its own (every one comes from `SSTPTiming`),
// and no second copy of a threshold.
//
// ── Facts that shaped the loop (measured / read in primary sources) ───────────
//
// * `SSTPTiming` supplies the LCP/IPCP restart timers. RFC 1661 §4.6's own
//   defaults are 3 s x 10 = 30 s, which cannot fit inside D5's 12 s per-attempt
//   deadline, so negotiation would still be retransmitting after the attempt had
//   been abandoned. `LCPConfig`'s default initialiser still carries the RFC
//   values, so the seam values must be passed explicitly here — that is the whole
//   reason this file constructs `LCPConfig` by hand.
//
// * The peer's PPP module is created by the FIRST data packet
//   (softether-5x src/Cedar/Proto_SSTP.c `SstpProcessDataPacket`, pin
//   84069c1238bcd53822a930a292560f58266958e6: `if (s->PPPThread == NULL) …
//   NewPPPSession(...)`). So the client must open LCP; waiting for the server to
//   speak first deadlocks.
//
// * The peer offers EAP first, then MS-CHAPv2 after we Configure-Nak
//   (Proto_PPP.c:321-328 then :946-968). Our LCP already Naks unknown auth
//   protocols towards CHAP/MS-CHAPv2, so MS-CHAPv2 arrives on the second round
//   with no help from here. PAP needs one extra nudge; see `papSteeringReply`.
//
// * Polling, not awaiting. The session serves three clocks that must keep
//   turning while the peer is silent (LCP restart, LCP Echo, SSTP echo), and D10
//   only detects a black hole if those ticks happen. An inbound-byte-driven await
//   freezes exactly when detection matters.

import Foundation

// MARK: - Options

public enum RequestedAuthMethod: String, Sendable, CaseIterable {
    case msChapV2 = "mschapv2"
    case pap = "pap"
}

/// D3: the plaintext-password capability is NOT minted here. The caller owns the
/// grant and lends it, so the number of `PAPConsent.grant` call sites inside
/// `Sources/SSTPCore` stays zero and W4-4b remains the only mint path.
///
/// Shaped as a lend (like `CredentialProvider.withSecret`) rather than a return,
/// because `PlaintextPasswordUse` is `~Copyable` and a borrow crosses an
/// existential boundary cleanly where a return does not.
public protocol PAPConsentProviding {
    /// Calls `body` with the grant. Throws if no grant exists — a refusal must be
    /// named, never silently turned into "no PAP".
    func withConsent<R>(forServer server: String,
                        _ body: (borrowing PlaintextPasswordUse) throws -> R) throws -> R
}

public struct SSTPSessionOptions: Sendable {
    /// Goes in the HTTP `Host:` header and binds the PAP consent (W4-4b's rule:
    /// consent is per-server).
    public var host: String
    public var requestedAuth: RequestedAuthMethod
    /// D5. Defaults to the seam; a harness may shorten it for a decoy but the
    /// default must be the seam value (there is a test).
    public var connectDeadline: Duration
    /// How long to hold an established session before disconnecting cleanly.
    /// 確立後にこの時間だけ保持してから clean disconnect する。
    /// **`nil` = 無期限**（呼び出し側が止めるまで保持する）。GUI はこれを使う。
    /// 以前は非 optional だったため、GUI 側が「365 日」という実質到達しない値を渡す
    /// 回避を強いられていた（U2 レーンの申し送り）。回避を消すのが正しい。
    public var holdDuration: Duration?
    public var pollInterval: Duration
    /// Stop at `CALL_CONNECT_ACK` and disconnect cleanly, without opening PPP.
    ///
    /// This is exactly W5-1's M1 done-definition ("our own Swift prints the
    /// nonce"), and it needs NO credential: authentication happens two rungs
    /// later. Separating it matters because the two failures are unrelated — the
    /// server can be refusing sessions, or our credential can be unavailable, and
    /// a run that cannot tell them apart is a run that cannot report anything.
    public var stopAfterACK: Bool

    public init(host: String,
                requestedAuth: RequestedAuthMethod,
                connectDeadline: Duration = SSTPTiming.connectAttemptDeadline,
                holdDuration: Duration? = .seconds(30),
                pollInterval: Duration = .milliseconds(20),
                stopAfterACK: Bool = false) {
        self.host = host
        self.requestedAuth = requestedAuth
        self.connectDeadline = connectDeadline
        self.holdDuration = holdDuration
        self.pollInterval = pollInterval
        self.stopAfterACK = stopAfterACK
    }
}

/// What a completed attempt observed. Counts only; nothing derived from secrets.
public struct SSTPSessionSummary: Sendable, Equatable {
    public var lcpEchoRoundTrips = 0
    public var inboundLCPEchoRequestsAnswered = 0
    public var ownSSTPEchoesSent = 0
    public var inboundSSTPEchoRequestsAnswered = 0
    public var heldFor: Duration = .zero
    public var livenessVerdict: String = "unknown"
    /// トンネル内 IPv4 の実データ。**0 のまま「動いた」と言わないため**に数える。
    public var ipv4In = 0
    public var ipv4Out = 0
    public var ipv4OutDropped = 0
}

// MARK: - Driver

public final class SSTPSessionDriver {

    private let transport: any SSTPTransportStream
    private let certificateSource: any PeerCertificateSource
    private let credentials: (any CredentialProvider)?
    private let consentProvider: (any PAPConsentProviding)?
    private let random: any RandomSource
    private let options: SSTPSessionOptions
    private let emit: (SSTPSessionEvent) -> Void
    private let emitIPv4: ([UInt8]) -> Void
    private let outboundIPv4: IPv4PacketQueue?
    private let note: (String) -> Void
    private let attemptStartedAt: ContinuousClock.Instant

    private var machine: SSTPControlStateMachine
    private var http = HTTPResponseHeadParser()
    private var framer = SSTPPacketFramer()
    private var lcp: LCP?
    private let echoDriver = LCPEchoDriver()
    private var ipcp: IPCP?
    private var auth: AuthSession?
    private var negotiated: LCPNegotiated?
    private var mppe: MPPEKeyPair?
    private var lcpRestartDeadline: ContinuousClock.Instant?
    private var ipcpRestartDeadline: ContinuousClock.Instant?
    private var pendingPPP: [[UInt8]] = []
    private var stage: SSTPSessionStage = .tls
    private var establishedAt: ContinuousClock.Instant?
    private var reportedEchoCount = 0
    private var pendingFailure: SSTPSessionFailure?
    private var summary = SSTPSessionSummary()
    /// Set once the peer has been steered to PAP, so the nudge happens once.
    private var papSteeringSent = false
    /// `stopAfterACK` reached its stopping point.
    private var ackOnlyComplete = false

    public init(transport: any SSTPTransportStream,
                certificateSource: any PeerCertificateSource,
                credentials: (any CredentialProvider)?,
                consentProvider: (any PAPConsentProviding)? = nil,
                options: SSTPSessionOptions,
                attemptStartedAt: ContinuousClock.Instant,
                random: any RandomSource = SecRandomSource(),
                /// トンネルへ送る IPv4 の入口。プロバイダが `packetFlow` から積む。
                /// nil なら送信側のデータプレーンは無効（ハーネスの既定）。
                outboundIPv4: IPv4PacketQueue? = nil,
                onEvent: @escaping (SSTPSessionEvent) -> Void,
                /// トンネルから出てきた IPv4 の出口。プロバイダが `packetFlow` へ書く。
                onIPv4: @escaping ([UInt8]) -> Void = { _ in },
                onNote: @escaping (String) -> Void = { _ in }) {
        self.transport = transport
        self.certificateSource = certificateSource
        self.credentials = credentials
        self.consentProvider = consentProvider
        self.options = options
        self.attemptStartedAt = attemptStartedAt
        self.random = random
        self.emit = onEvent
        self.emitIPv4 = onIPv4
        self.outboundIPv4 = outboundIPv4
        self.note = onNote
        self.machine = SSTPControlStateMachine(host: options.host, startedAt: attemptStartedAt)
    }

    // MARK: Entry point

    @discardableResult
    public func run() async throws -> SSTPSessionSummary {
        stage = .http
        try await applySSTP(machine.start(now: ContinuousClock.now))

        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now

            try await pumpInbound(now: now)
            try await pumpPPP(now: now)
            try await pumpOutboundIPv4(now: now)
            try await pumpClocks(now: now)

            if let failure = pendingFailure { throw failure }
            if let failure = terminalMachineFailure() { throw failure }
            // Checked BEFORE the deadline: if the ACK landed in the same tick the
            // budget expired, the run succeeded and must not be reported as a
            // timeout.
            if ackOnlyComplete {
                summary.livenessVerdict = "not_measured_ack_only"
                try await applySSTP(machine.requestDisconnect(now: now))
                try? await Task.sleep(for: .milliseconds(200))
                transport.cancel()
                return summary
            }
            if let failure = deadlineFailure(now: now) { throw failure }
            if let established = establishedAt,
               let hold = options.holdDuration,
               established.duration(to: now) >= hold {
                summary.heldFor = established.duration(to: now)
                summary.livenessVerdict = Self.describe(machine.livenessVerdict(now: now))
                try await applySSTP(machine.requestDisconnect(now: now))
                // Give the DISCONNECT a moment to leave before tearing the socket
                // down, so the server logs a clean session end rather than a reset.
                try? await Task.sleep(for: .milliseconds(200))
                transport.cancel()
                return summary
            }
            try await Task.sleep(for: options.pollInterval)
        }
    }

    // MARK: Inbound bytes

    private func pumpInbound(now: ContinuousClock.Instant) async throws {
        let chunk: [UInt8]
        do {
            chunk = try transport.takeAvailable()
        } catch {
            // A close during the hold window is the peer hanging up, not a
            // handshake failure; report it at the stage we were actually in.
            throw SSTPSessionFailure(stage: stage, reason: "transport_closed:\(short(error))")
        }
        guard !chunk.isEmpty else { return }

        if !http.isComplete {
            do {
                try http.feed(chunk)
            } catch {
                throw SSTPSessionFailure(stage: .http, reason: short(error))
            }
            guard http.isComplete, let code = http.statusCode else { return }
            note("http status=\(code)")
            stage = .ack
            try await applySSTP(machine.httpResponseReceived(statusCode: code, now: now))
            framer.feed(http.takeLeftover())
        } else {
            framer.feed(chunk)
        }

        let packets: [[UInt8]]
        do {
            packets = try framer.drain()
        } catch {
            // N2: a length field we cannot make progress on means the stream is
            // desynchronised. Do not keep reading as if nothing happened.
            throw SSTPSessionFailure(stage: stage, reason: "frame_desync:\(short(error))")
        }
        for packet in packets {
            try await applySSTP(machine.receive(packet, now: now))
        }
    }

    // MARK: SSTP actions

    private func applySSTP(_ actions: [SSTPAction]) async throws {
        try await applySSTP(actions, now: ContinuousClock.now)
    }

    private func applySSTP(_ actions: [SSTPAction], now: ContinuousClock.Instant) async throws {
        for action in actions {
            switch action {
            case .send(let bytes):
                try await write(bytes)
            case .deliverToPPP(let frame):
                pendingPPP.append(frame)
            case .authenticationMayStart(let request):
                emit(.ack(nonce: request.nonce))
                if options.stopAfterACK {
                    // M1 only. Nothing below this rung is attempted, so nothing
                    // below it may be claimed.
                    note("stopping at CALL_CONNECT_ACK (--ack-only): no PPP, no "
                         + "authentication, no credential was read")
                    ackOnlyComplete = true
                    return
                }
                stage = .lcp
                try await startLCP(now: now)
            case .established:
                establishedAt = now
                emit(.callConnectedSent)
                stage = .echo
            case .closeTransport:
                // The machine has decided; record why before the socket dies so a
                // later "transport closed" cannot mask the real reason.
                if pendingFailure == nil, let failure = terminalMachineFailure() {
                    pendingFailure = failure
                }
                transport.cancel()
            case .log(let event):
                note("sstp \(event)")
            }
        }
    }

    private func write(_ bytes: [UInt8]) async throws {
        do {
            try await transport.send(bytes)
        } catch {
            throw SSTPSessionFailure(stage: stage, reason: "send_failed:\(short(error))")
        }
    }

    /// キューに積まれた IPv4 をトンネルへ流す。
    ///
    /// ★ **IPCP が開くまで送らない**。開く前に送っても相手は捨てるだけで、
    ///   「送った」件数だけが増えて動いているように見える。
    /// ★ 1 tick で流す上限を持つ。無制限に流すと 1 tick が長くなり、
    ///   echo とタイムアウトの処理が遅れて死活判定が壊れる。
    private func pumpOutboundIPv4(now: ContinuousClock.Instant) async throws {
        guard let queue = outboundIPv4, establishedAt != nil else { return }
        let batch = queue.drain(max: 32)
        guard !batch.isEmpty else { return }
        for packet in batch {
            let frame: [UInt8]
            do {
                frame = try PPPEnvelope.encode(.ipv4, payload: packet)
            } catch {
                // 上限超過は捨てる。IP は best-effort。**黙らずに数える。**
                summary.ipv4OutDropped += 1
                continue
            }
            try await sendPPP(frame, now: now)
            summary.ipv4Out += 1
        }
    }

    private func sendPPP(_ frame: [UInt8], now: ContinuousClock.Instant) async throws {
        let actions: [SSTPAction]
        do {
            actions = try machine.sendPPP(frame: frame, now: now)
        } catch {
            throw SSTPSessionFailure(stage: stage, reason: "ppp_send_rejected:\(short(error))")
        }
        try await applySSTP(actions, now: now)
    }

    // MARK: LCP

    private func startLCP(now: ContinuousClock.Instant) async throws {
        // The seam's timers, NOT LCPConfig's RFC defaults: 2 s x 5 = 10 s fits
        // inside D5's 12 s, 3 s x 10 = 30 s does not.
        let magic: UInt32
        do {
            magic = try LCPConfig.randomMagicNumber(
                using: ForwardingRandomSource(base: random))
        } catch {
            throw SSTPSessionFailure(stage: .lcp, reason: "magic_number:\(short(error))")
        }
        var machineLCP = LCP(config: LCPConfig(magicNumber: magic,
                                               restartInterval: SSTPTiming.lcpRestartInterval,
                                               maxConfigure: SSTPTiming.lcpMaxConfigure,
                                               maxTerminate: SSTPTiming.lcpMaxTerminate))
        let actions = machineLCP.start()
        lcp = machineLCP
        try await applyLCP(actions, now: now)
    }

    private func pumpPPP(now: ContinuousClock.Instant) async throws {
        while !pendingPPP.isEmpty {
            let frame = pendingPPP.removeFirst()
            if let nak = papSteeringReply(for: frame) {
                // Deliberately NOT fed to LCP: from LCP's point of view this
                // Configure-Request simply never arrived, which is a state it
                // already handles (it keeps retransmitting its own request).
                note("ppp steering: Configure-Nak(auth=PAP) instead of accepting MS-CHAPv2")
                papSteeringSent = true
                try await sendPPP(nak, now: now)
                continue
            }
            guard var current = lcp else {
                note("ppp frame before LCP started, dropped (\(frame.count) octets)")
                continue
            }
            let actions = current.receive(frame: frame)
            lcp = current
            try await applyLCP(actions, now: now)
        }
    }

    private func applyLCP(_ actions: [LCPAction], now: ContinuousClock.Instant) async throws {
        // The echo driver must see the whole batch (it owns `.opened`,
        // `.echoReceived`, and the stop on layer-down). Skipping this drain is
        // how the primary liveness oracle silently fails open.
        let echoActions = echoDriver.ingest(actions, now: now)

        for action in actions {
            switch action {
            case .send(let frame):
                try await sendPPP(frame, now: now)
            case .armRestartTimer(let interval):
                lcpRestartDeadline = now.advanced(by: interval)
            case .cancelRestartTimer:
                lcpRestartDeadline = nil
            case .opened(let negotiated):
                self.negotiated = negotiated
                // MEASURED: against SoftEther this prints OUR MRU, not a
                // negotiated one. Its LCP Configure-Requests carry ONLY the
                // Authentication-Protocol option (Proto_PPP.c:321-328 for EAP,
                // :946-968 for the MS-CHAPv2/PAP re-requests) — no MRU, no
                // Magic-Number — so `peerMRU` is nil for the whole session. Do
                // not read `mru=1400` as "the peer agreed to 1400".
                emit(.lcpOpened(mru: negotiated.peerMRU ?? negotiated.ourMRU,
                                auth: SSTPLadder.name(negotiated.authMethod)))
                stage = .auth
                try await startAuthentication(negotiated: negotiated, now: now)
            case .layerDown:
                note("lcp layer down")
            case .closed(let reason):
                pendingFailure = pendingFailure
                    ?? SSTPSessionFailure(stage: stage, reason: "lcp_closed:\(reason)")
            case .failed(let failure):
                pendingFailure = pendingFailure
                    ?? SSTPSessionFailure(stage: .lcp, reason: "lcp_failed:\(failure)")
            case .echoReceived:
                break                        // owned by echoDriver via ingest
            case .deliver(let proto, let payload):
                try await deliver(proto: proto, payload: payload, now: now)
            case .peerRejectedProtocol(let raw):
                note(String(format: "peer Protocol-Reject 0x%04x", raw))
            case .discarded(let reason):
                note("lcp discarded: \(reason)")
            }
        }
        try await applyEcho(echoActions, now: now)
    }

    private func applyEcho(_ actions: [LCPEchoAction],
                           now: ContinuousClock.Instant) async throws {
        for action in actions {
            switch action {
            case .send(let frame):
                try await sendPPP(frame, now: now)
            case .discarded(let reason):
                note("lcp echo discarded: \(reason)")
            }
        }
    }

    // MARK: Authentication

    private func startAuthentication(negotiated: LCPNegotiated,
                                     now: ContinuousClock.Instant) async throws {
        guard let method = negotiated.authMethod else {
            throw SSTPSessionFailure(stage: .auth, reason: "peer_offered_no_auth_protocol")
        }
        // No automatic downgrade, ever (D3): if the peer settled on something
        // other than what the operator asked for, stop.
        switch (options.requestedAuth, method) {
        case (.msChapV2, .msChapV2), (.pap, .pap):
            break
        case (.msChapV2, .pap):
            throw SSTPSessionFailure(stage: .auth,
                                     reason: "peer_requires_pap_but_mschapv2_was_requested")
        case (.pap, .msChapV2):
            throw SSTPSessionFailure(stage: .auth,
                                     reason: "peer_settled_on_mschapv2_but_pap_was_requested")
        }

        guard let credentials else {
            throw SSTPSessionFailure(stage: .auth, reason: "no_credential_supplied")
        }
        var session: AuthSession
        switch method {
        case .msChapV2:
            do {
                session = AuthSession(try MSCHAPv2Authenticator(credentials: credentials,
                                                                random: random))
            } catch {
                throw SSTPSessionFailure(stage: .auth, reason: short(error))
            }
        case .pap:
            guard let consentProvider else {
                throw SSTPSessionFailure(stage: .auth, reason: "pap_consent_not_supplied")
            }
            do {
                session = AuthSession(try consentProvider.withConsent(forServer: options.host) {
                    grant in
                    try PAPClient(consent: grant,
                                  server: options.host,
                                  credentials: credentials,
                                  identifier: 1)
                })
            } catch {
                throw SSTPSessionFailure(stage: .auth, reason: short(error))
            }
        }
        let step: AuthStep?
        do {
            step = try session.start()
        } catch {
            auth = session
            throw SSTPSessionFailure(stage: .auth, reason: short(error))
        }
        auth = session
        if let step { try await applyAuth(step, proto: authProtocol(method), now: now) }
    }

    private func applyAuth(_ step: AuthStep,
                           proto: PPPProtocol,
                           now: ContinuousClock.Instant) async throws {
        switch step {
        case .send(let payload):
            let frame: [UInt8]
            do {
                frame = try PPPFramer.sstp.encode(proto, payload: payload)
            } catch {
                throw SSTPSessionFailure(stage: .auth, reason: "auth_frame:\(short(error))")
            }
            try await sendPPP(frame, now: now)
        case .ignore:
            note("auth frame ignored (not ours)")
        case .succeeded(let success):
            mppe = success.mppeKeys
            emit(.authOK(method: options.requestedAuth.rawValue))
            stage = .ipcp
            try await startIPCP(now: now)
        }
    }

    private func authProtocol(_ method: LCPAuthMethod) -> PPPProtocol {
        switch method {
        case .msChapV2: return .chap
        case .pap: return .pap
        }
    }

    // MARK: IPCP

    private func startIPCP(now: ContinuousClock.Instant) async throws {
        var machineIPCP = IPCP(config: IPCPConfig())      // already seam-timed
        let actions = machineIPCP.start()
        ipcp = machineIPCP
        try await applyIPCP(actions, now: now)
    }

    private func applyIPCP(_ actions: [IPCPAction],
                           now: ContinuousClock.Instant) async throws {
        for action in actions {
            switch action {
            case .send(let frame):
                try await sendPPP(frame, now: now)
            case .armRestartTimer(let interval):
                ipcpRestartDeadline = now.advanced(by: interval)
            case .cancelRestartTimer:
                ipcpRestartDeadline = nil
            case .opened(let config):
                // IPv4Config.netmask is ALWAYS nil — PPP has no netmask option at
                // all (RFC 1332 §3 + RFC 1877 §1). Nothing here waits for one.
                emit(.ipcpOpened(address: config.address.description,
                                 dns: config.dnsServers.map(\.description)))
                stage = .callConnected
                try await sendCallConnected(now: now)
            case .layerDown:
                note("ipcp layer down")
            case .closed(let reason):
                pendingFailure = pendingFailure
                    ?? SSTPSessionFailure(stage: stage, reason: "ipcp_closed:\(reason)")
            case .failed(let failure):
                pendingFailure = pendingFailure
                    ?? SSTPSessionFailure(stage: .ipcp, reason: "ipcp_failed:\(failure)")
            case .discarded(let reason):
                note("ipcp discarded: \(reason)")
            }
        }
    }

    private func deliver(proto: PPPProtocol, payload: [UInt8],
                         now: ContinuousClock.Instant) async throws {
        switch proto {
        case .pap, .chap:
            guard var session = auth else {
                note("auth frame before authentication started, dropped")
                return
            }
            let step: AuthStep
            do {
                step = try session.receive(payload)
            } catch {
                auth = session
                throw SSTPSessionFailure(stage: .auth, reason: short(error))
            }
            auth = session
            try await applyAuth(step, proto: proto, now: now)
        case .ipcp:
            guard var current = ipcp else {
                note("ipcp frame before IPCP started, dropped")
                return
            }
            let actions = current.receive(payload: payload)
            ipcp = current
            try await applyIPCP(actions, now: now)
        case .ipv4:
            // ★ データプレーン。捨てずに上へ渡す。件数も数える
            //   （0 のまま「通った」と言わないため）。
            guard !payload.isEmpty else {
                note("ipv4 frame with empty payload, dropped")
                return
            }
            summary.ipv4In += 1
            emitIPv4(payload)
        case .lcp, .ipv6cp, .ccp, .ipv6:
            note("unexpected delivered protocol \(proto)")
        }
    }

    // MARK: CALL_CONNECTED

    private func sendCallConnected(now: ContinuousClock.Instant) async throws {
        guard case .awaitingCallConnected(let request) = machine.state else {
            throw SSTPSessionFailure(stage: .callConnected,
                                     reason: "unexpected_state:\(machine.state)")
        }
        // [MS-SSTP]: the HLAK is the inner method's derived key material. PAP
        // derives none, and the MIT reference sends 32 zero bytes there, so two
        // 16-byte zero keys reproduce it. `CallConnectedAssembly` does not know
        // the method, and must not learn it.
        let zero = [UInt8](repeating: 0, count: 16)
        let send = mppe?.sendKey ?? zero
        let recv = mppe?.recvKey ?? zero
        let message: [UInt8]
        do {
            message = try CallConnectedAssembly.build(request: request,
                                                      certificateSource: certificateSource,
                                                      mppeSendKey: send,
                                                      mppeRecvKey: recv)
        } catch {
            throw SSTPSessionFailure(stage: .callConnected, reason: short(error))
        }
        try await applySSTP(machine.callConnectedReady(message: message, now: now), now: now)
    }

    // MARK: Clocks

    private func pumpClocks(now: ContinuousClock.Instant) async throws {
        if let deadline = lcpRestartDeadline, now >= deadline, var current = lcp {
            lcpRestartDeadline = nil
            let actions = current.restartTimerExpired()
            lcp = current
            try await applyLCP(actions, now: now)
        }
        if let deadline = ipcpRestartDeadline, now >= deadline, var current = ipcp {
            ipcpRestartDeadline = nil
            let actions = current.restartTimerExpired()
            ipcp = current
            try await applyIPCP(actions, now: now)
        }

        // LCP Echo (D10's primary oracle) and then the mandatory drain into the
        // liveness sample. Ticking without draining fails OPEN — the misses are
        // observed and then thrown away.
        try await applyEcho(echoDriver.tick(now: now), now: now)
        try await applySSTP(machine.ingestLCPEchoEvents(from: echoDriver, now: now), now: now)

        // SSTP-layer echo + freshness (auxiliary; N11).
        try await applySSTP(machine.tick(now: now), now: now)

        summary.lcpEchoRoundTrips = echoDriver.repliesMatched
        summary.inboundLCPEchoRequestsAnswered = echoDriver.inboundRequestsAnswered
        summary.ownSSTPEchoesSent = machine.ownEchoesSent
        summary.inboundSSTPEchoRequestsAnswered = machine.inboundEchoRequestsAnswered
        if echoDriver.repliesMatched > reportedEchoCount {
            reportedEchoCount = echoDriver.repliesMatched
            emit(.echoOK(count: reportedEchoCount))
        }
    }

    // MARK: Failure detection

    private func deadlineFailure(now: ContinuousClock.Instant) -> SSTPSessionFailure? {
        guard establishedAt == nil else { return nil }        // D5 bounds the ATTEMPT
        guard attemptStartedAt.duration(to: now) >= options.connectDeadline else { return nil }
        return SSTPSessionFailure(stage: .deadline,
                                  reason: "attempt_exceeded_\(options.connectDeadline)_at_stage_\(stage.rawValue)")
    }

    private func terminalMachineFailure() -> SSTPSessionFailure? {
        switch machine.state {
        case .rejected(let status):
            return SSTPSessionFailure(stage: .ack,
                                      reason: "call_connect_nak:\(status.map { "status=\($0.status)" } ?? "no_status")")
        case .timedOut(let kind):
            return SSTPSessionFailure(stage: kind == .liveness ? .echo : stage,
                                      reason: "timed_out:\(kind)")
        case .closed(let reason):
            switch reason {
            case .localDisconnectAcked:
                return nil                          // our own clean shutdown
            default:
                return SSTPSessionFailure(stage: stage, reason: "closed:\(reason)")
            }
        default:
            return nil
        }
    }

    // MARK: PAP steering
    //
    // The peer decides the auth protocol. Its ladder (Proto_PPP.c:946-1020) is:
    // it offers EAP, then MS-CHAPv2 after a Nak, and only offers PAP if the
    // client Naks or Rejects the MS-CHAPv2 option — `p->EnableMSCHAPv2` is
    // hard-assigned `true` at Proto_PPP.c:598 with no configuration path, so
    // server-side configuration cannot produce a PAP offer either.
    //
    // `LCP` hard-wires "accept CHAP/MS-CHAPv2" with no preference knob, so `--auth
    // pap` is unreachable through it. Rather than modify a frozen lane, the
    // harness answers that ONE Configure-Request itself with a Configure-Nak
    // naming PAP (a legal RFC 1661 §5.3 response), and withholds the request from
    // LCP so LCP's state stays self-consistent — from its side the packet was
    // simply lost, which is a case it already handles by retransmitting.
    //
    // Withholding that one packet costs nothing measurable, because SoftEther's
    // LCP Configure-Requests carry ONLY the auth option in the first place (see
    // the note on `.opened` above): there is no MRU or Magic-Number in it for LCP
    // to miss.
    //
    // This belongs in LCPConfig as a `preferredAuthMethod`; it lives here only so
    // that a frozen file is not edited by this lane. See the W2-1 report.
    private func papSteeringReply(for frame: [UInt8]) -> [UInt8]? {
        guard options.requestedAuth == .pap, !papSteeringSent, negotiated == nil else { return nil }
        guard let parts = try? PPPFramer.sstp.decodeTolerantly(frame), parts.proto == .lcp,
              let packet = try? LCPPacket.decode(parts.payload),
              case .configure(.configureRequest, let identifier, let offered) = packet else {
            return nil
        }
        let offersMSCHAPv2 = offered.contains { option in
            guard case .authenticationProtocol(let proto, let data) = option else { return false }
            return proto == LCPAuthProtocol.chap && data == [LCPCHAPAlgorithm.msCHAPv2]
        }
        guard offersMSCHAPv2 else { return nil }
        let nak = LCPPacket.configure(
            code: .configureNak, identifier: identifier,
            options: [.authenticationProtocol(protocol: LCPAuthProtocol.pap, data: [])])
        return try? nak.frame()
    }

    // MARK: Diagnostics

    /// `LCPConfig.randomMagicNumber` takes `some RandomSource`, and the driver
    /// holds an existential so the harness can inject one. A forwarding shim is
    /// the whole bridge; it adds no randomness of its own.
    private struct ForwardingRandomSource: RandomSource {
        let base: any RandomSource
        func randomBytes(_ count: Int) throws(AuthFailure) -> [UInt8] {
            try base.randomBytes(count)
        }
    }

    /// One short token from a typed error. Never interpolates a received payload,
    /// so a rendered reason cannot carry peer bytes.
    private func short(_ error: any Error) -> String {
        SSTPLadder.sanitize(String(describing: error))
    }

    static func describe(_ verdict: LivenessVerdict) -> String {
        switch verdict {
        case .unknown: return "unknown"
        case .alive: return "alive"
        case .noResponse(let age): return "noResponse(\(age))"
        case .dead: return "dead"
        case .unverifiable: return "unverifiable"
        }
    }
}
