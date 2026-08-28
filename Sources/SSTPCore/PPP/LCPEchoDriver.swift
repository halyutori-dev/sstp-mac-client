// LCPEchoDriver.swift — W1-5c. The LCP Echo driver: D10's PRIMARY liveness oracle.
//
// Deterministic, like `LCPStateMachine`: every input is an explicit call, the only
// clock is the `now` the caller passes, and every output is an `LCPEchoAction`.
// Nothing here reads `.now`, so the transcripts in LCPEchoTests are byte-assertable.
//
// What this type owns (PLAN §3 W1-5c):
//   * send an Echo-Request every `SSTPTiming.lcpEchoInterval` once LCP is `opened`,
//     carrying our NEGOTIATED Magic-Number (not the configured one — the peer may
//     have Naked it) and a per-request identifier;
//   * answer an inbound Echo-Request with an Echo-Reply;
//   * match an inbound Echo-Reply to a request of ours and report the outcome.
//
// What this type must NOT own: the latch and the miss threshold. Those live in
// `Liveness.verdict` + `LivenessSample.lcpEchoEverAnswered` (Seam.swift), which is
// the single source of truth. This driver only reports `.replyReceived` /
// `.requestUnanswered` / `.opened` through `LCPEchoLivenessReporter` and never
// decides that the link is dead. Re-implementing the threshold here is the seam
// duplication D10 warns about: two copies drift, and the fail-open case (below)
// is exactly where they would drift apart.
//
// ── Two properties of the peer that invert the naive implementation ────────────
// Verified in source (`sstp-reference-trees/softether-5x`, pinned
// 84069c1238bcd53822a930a292560f58266958e6; write-up in
// docs/softether-ppp-liveness.md). Re-checked by grep on 2026-08-29.
//
// TRAP 1 — an Echo-Reply carries OUR Magic-Number, not the peer's.
//   `Proto_PPP.c:90-108` answers with `NewPPPLCP(PPP_LCP_CODE_ECHO_RESPONSE,
//   ...Lcp->Id)` and `Data = Clone(p->CurrentPacket->Lcp->Data, ...)` — our
//   request's Data cloned verbatim, and an Echo-Request's Data begins with the
//   SENDER's Magic-Number (RFC 1661 §5.8). So every healthy reply hands our own
//   magic straight back. A driver that validated "the reply must carry the peer's
//   magic" would reject every healthy reply, count misses, and declare a healthy
//   peer dead — the primary oracle inverted. **There is deliberately no magic
//   check on the reply path below.** (LCPStateMachine's RFC 1661 §6.4 loopback
//   rule is narrowed for the same reason; see its `.echo` case.)
//
// TRAP 2 — the peer's own Echo-Requests carry Magic-Number 0 and always Id 0.
//   `Proto_PPP.c:766-782`: `NewPPPLCP(PPP_LCP_CODE_ECHO_REQUEST, 0)` with
//   `echo_data[] = "\0\0\0\0Aho Baka Manuke"`. So inbound requests are neither
//   uniquely identified nor magic-bearing: **do not dedupe on `Id`, and do not
//   require a non-zero magic from the peer**, or the answers stop after the first.
//
// One asymmetry worth stating: we answer per RFC 1661 §5.8 (OUR magic, then the
// request's Data), which is *not* what the peer does. Answering correctly costs
// nothing and keeps us conformant against RRAS (N10), which may differ.

import Foundation

/// What the driver wants done. `discarded` exists so that an inbound packet we
/// deliberately ignore is visible to the caller's log instead of vanishing.
public enum LCPEchoAction: Sendable, Equatable {
    /// A complete, raw-framed PPP frame (`FF 03 C0 21 …`) to put on the wire.
    case send([UInt8])
    /// Nothing was emitted, and here is why. Never a silent swallow.
    case discarded(reason: String)
}

public final class LCPEchoDriver: LCPEchoLivenessReporter {

    /// The cadence. Defaults to the seam constant; there is no second copy of it
    /// here (pinned by LCPEchoTests.testTiming_intervalAndThresholdComeFromTheSeam).
    public let interval: Duration

    // MARK: Observable state (diagnostics; the verdict is NOT computed here)

    /// The request whose window has not closed yet. It is charged a miss when the
    /// next request becomes due, and cleared when a reply matches it.
    public private(set) var outstandingIdentifier: UInt8?
    public private(set) var requestsSent = 0
    public private(set) var inboundRequestsAnswered = 0
    public private(set) var repliesMatched = 0
    /// True between `opened(_:now:)` and `stop()`. Echo is legal only in Opened.
    public var isDriving: Bool { openedAt != nil }

    // MARK: Internal state

    private var ourMagic: UInt32 = 0
    private var openedAt: ContinuousClock.Instant?
    private var lastRequestSentAt: ContinuousClock.Instant?
    private var nextIdentifier: UInt8
    /// Identifiers we sent and have NOT seen a reply for, oldest first, bounded.
    /// A reply for one of these counts as an answer even if its window already
    /// closed: a reply that is one interval late is still proof of life, and
    /// discarding it would let a slow-but-alive peer be declared dead — the exact
    /// failure D10 exists to prevent. The bound keeps that generosity finite;
    /// evidence older than the threshold cannot change a verdict any more.
    private var unansweredIdentifiers: [UInt8] = []
    private var events: [LCPEchoEvent] = []

    private static let unansweredIdentifierCapacity = SSTPTiming.lcpEchoMissThreshold + 2

    public init(interval: Duration = SSTPTiming.lcpEchoInterval, firstIdentifier: UInt8 = 1) {
        self.interval = interval
        self.nextIdentifier = firstIdentifier
    }

    // MARK: - Inputs

    /// LCP reached `opened` (`LCPAction.opened`). Starts the cadence; the first
    /// Echo-Request goes out one `interval` later, not now.
    ///
    /// The magic comes from `LCPNegotiated`, so a peer Configure-Nak that changed
    /// our Magic-Number is honoured. A request outstanding from a previous Opened
    /// epoch is dropped rather than charged: the link went down and came back, so
    /// its silence says nothing about the peer.
    @discardableResult
    public func opened(_ negotiated: LCPNegotiated,
                       now: ContinuousClock.Instant) -> [LCPEchoAction] {
        ourMagic = negotiated.ourMagic
        openedAt = now
        lastRequestSentAt = nil
        outstandingIdentifier = nil
        unansweredIdentifiers.removeAll()
        events.append(.opened)
        return []
    }

    /// The link left Opened (RFC 1661 This-Layer-Down, Closed, or a failure).
    /// Echo-Requests are only legal in Opened, so the cadence stops until the next
    /// `opened(_:now:)`.
    public func stop() {
        openedAt = nil
        lastRequestSentAt = nil
        outstandingIdentifier = nil
        unansweredIdentifiers.removeAll()
    }

    /// The caller's clock. Emits at most one Echo-Request per call.
    public func tick(now: ContinuousClock.Instant) -> [LCPEchoAction] {
        // Before `opened` there is no cadence and nothing to report. (A tick is the
        // caller's clock, not an inbound packet, so there is nothing being swallowed.)
        guard let since = lastRequestSentAt ?? openedAt else { return [] }
        guard since.duration(to: now) >= interval else { return [] }

        var out: [LCPEchoAction] = []
        // The previous request's window closes as the next one becomes due. Note
        // the threshold is NOT applied here — `Liveness.verdict` owns it.
        if outstandingIdentifier != nil {
            outstandingIdentifier = nil
            events.append(.requestUnanswered)
        }

        let identifier = allocateIdentifier()
        // RFC 1661 §5.8: Magic-Number then Data. Our Data is empty; the peer clones
        // it back, so keeping it empty keeps both directions minimal.
        let request = LCPPacket.echo(code: .echoRequest, identifier: identifier,
                                     magicNumber: ourMagic, data: [])
        guard let frame = try? request.frame() else {
            // Unreachable for an 8-octet packet, but never force-try in Sources.
            out.append(.discarded(reason: "refusing to emit an over-long Echo-Request"))
            return out
        }
        lastRequestSentAt = now
        requestsSent += 1
        outstandingIdentifier = identifier
        remember(identifier)
        out.append(.send(frame))
        return out
    }

    /// One inbound Echo-Request / Echo-Reply / Discard-Request, i.e. the payload of
    /// `LCPAction.echoReceived`.
    public func receive(code: LCPCode, identifier: UInt8, magicNumber: UInt32,
                        data: [UInt8], now: ContinuousClock.Instant) -> [LCPEchoAction] {
        switch code {
        case .echoRequest:
            guard isDriving else {
                return [.discarded(reason: "Echo-Request before LCP opened")]
            }
            // TRAP 2: `identifier` is always 0 and `magicNumber` is always 0 from
            // this peer. Neither is checked, and no dedupe is applied — every
            // request gets its own reply.
            //
            // RFC 1661 §5.8: the replier's own Magic-Number, then the request's
            // Data (everything after the request's magic field, which is what
            // `data` already is).
            let reply = LCPPacket.echo(code: .echoReply, identifier: identifier,
                                       magicNumber: ourMagic, data: data)
            guard let frame = try? reply.frame() else {
                return [.discarded(reason: "Echo-Request with \(data.count) octets of Data "
                                   + "does not fit a reply frame")]
            }
            inboundRequestsAnswered += 1
            return [.send(frame)]

        case .echoReply:
            guard isDriving else {
                return [.discarded(reason: "Echo-Reply before LCP opened")]
            }
            // TRAP 1: `magicNumber` is OURS on every healthy reply. Deliberately
            // not validated — see the file header.
            guard let index = unansweredIdentifiers.firstIndex(of: identifier) else {
                return [.discarded(reason: "Echo-Reply for identifier \(identifier), "
                                   + "which we did not send or have already matched")]
            }
            unansweredIdentifiers.remove(at: index)
            if identifier == outstandingIdentifier { outstandingIdentifier = nil }
            repliesMatched += 1
            events.append(.replyReceived)
            return []

        case .discardRequest:
            // RFC 1661 §5.9: the receiver does nothing at all. In particular this is
            // NOT an answer: reporting it would arm D10's latch on evidence that the
            // peer answers our Echo-Requests, which a Discard-Request is not.
            return [.discarded(reason: "Discard-Request (RFC 1661 §5.9): ignored, not a reply")]

        case .configureRequest, .configureAck, .configureNak, .configureReject,
             .terminateRequest, .terminateAck, .codeReject, .protocolReject:
            // `LCPStateMachine` only surfaces echo codes today. Fail closed rather
            // than treat an unexpected code as liveness evidence.
            return [.discarded(reason: "code \(code.rawValue) is not an Echo or Discard packet")]
        }
    }

    /// Convenience for the transport lane: consume `LCPStateMachine`'s action
    /// stream directly, so the wiring ("which action means what") lives here once
    /// instead of at every call site.
    public func ingest(_ actions: [LCPAction],
                       now: ContinuousClock.Instant) -> [LCPEchoAction] {
        var out: [LCPEchoAction] = []
        for action in actions {
            switch action {
            case .opened(let negotiated):
                out += opened(negotiated, now: now)
            case .echoReceived(let code, let identifier, let magic, let data):
                out += receive(code: code, identifier: identifier, magicNumber: magic,
                               data: data, now: now)
            case .layerDown, .closed, .failed:
                stop()
            // Not this lane's business. Listed explicitly (no `default`) so that a
            // new LCPAction case forces a decision here instead of being ignored.
            case .send, .armRestartTimer, .cancelRestartTimer, .deliver,
                 .peerRejectedProtocol, .discarded:
                break
            }
        }
        return out
    }

    // MARK: - LCPEchoLivenessReporter

    public func drainLCPEchoEvents() -> [LCPEchoEvent] {
        defer { events.removeAll() }
        return events
    }

    // MARK: - Helpers

    private func allocateIdentifier() -> UInt8 {
        let identifier = nextIdentifier
        nextIdentifier = nextIdentifier &+ 1
        return identifier
    }

    private func remember(_ identifier: UInt8) {
        unansweredIdentifiers.append(identifier)
        if unansweredIdentifiers.count > Self.unansweredIdentifierCapacity {
            unansweredIdentifiers.removeFirst()
        }
    }
}
