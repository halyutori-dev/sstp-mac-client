// LCPEchoTests.swift — W1-5c DoD. The LCP Echo driver, which D10 promoted to the
// project's PRIMARY liveness oracle.
//
// The driver is deterministic: the caller passes `now`, exactly like
// `LCPStateMachine`. No test here waits on a real clock.
//
// FIXTURE PROVENANCE (docs/fixture-provenance.md):
//
//   * The EXPECTED Echo-Request / Echo-Reply byte strings are (a) RFC:
//     RFC 1661 §5.8 fixes the packet as `<code> <id> <length:2> <magic:4> <data>`
//     and §5.1 fixes the header arithmetic. The same encoder is additionally
//     proved byte-identical against a real third-party frame in PPPOptionTests
//     (category (c)), so a header mistake would be red there first.
//
//   * The PEER's behaviour that these tests replay is (c) reference implementation:
//     Tree:  SoftEtherVPN 5.x (Apache-2.0, outside repo)
//            commit 84069c1238bcd53822a930a292560f58266958e6
//     Cite:  src/Cedar/Proto_PPP.c:90-108   Echo-Request -> Echo-Response;
//                                           `Id` echoed, `Data` cloned VERBATIM
//                                           (so the reply carries OUR magic — trap 1)
//            src/Cedar/Proto_PPP.c:766-782  the server's own Echo-Request:
//                                           `NewPPPLCP(..., 0)` (Id always 0) and
//                                           `char echo_data[] = "\0\0\0\0Aho Baka Manuke"`
//                                           (Magic-Number 0 — trap 2)
//            src/Cedar/Proto_PPP.h:74-76    codes 9 / 10 / 11
//     Re-verified by grep against that tree on 2026-08-29; behaviour written up in
//     docs/softether-ppp-liveness.md.
//
//   * `ourMagic`, the identifiers we choose, and the peer's magic are
//     FIXTURE INPUT (not oracles) — labelled at each use.
//
// All time constants come from `SSTPTiming` (Seam.swift). The literals `9`/`18`/`27`
// below are tied to it by testTiming_intervalAndThresholdComeFromTheSeam.

import XCTest
@testable import SSTPCore

/// FIXTURE INPUT (not an oracle): our Magic-Number. 0x376724C2 is reused from
/// LCPOpenTests (where it comes from the (c) reference frame in PPPOptionTests)
/// purely so the frames we emit are byte-deterministic. Production draws it from
/// an injected RandomSource (`LCPConfig.randomMagicNumber`).
private let ourMagic: UInt32 = 0x3767_24C2
/// FIXTURE INPUT (not an oracle): the peer's Magic-Number in the negotiation.
private let peerMagic: UInt32 = 0x1122_3344

/// (c) Proto_PPP.c:770 — the Data field of the server's own Echo-Request, i.e.
/// everything after the 4 Magic-Number octets: "Aho Baka Manuke" + the
/// terminating NUL that `sizeof(echo_data)` includes. 16 octets.
private let serverEchoData: [UInt8] = Array("Aho Baka Manuke".utf8) + [0x00]

private func openedNegotiation(magic: UInt32 = ourMagic) -> LCPNegotiated {
    LCPNegotiated(authMethod: .msChapV2, ourMagic: magic, peerMagic: peerMagic,
                  ourMRU: 1400, peerMRU: 1500)
}

/// Only the `.send` payloads, in order.
private func sent(_ actions: [LCPEchoAction]) -> [[UInt8]] {
    actions.compactMap { if case .send(let f) = $0 { return f } else { return nil } }
}

/// Only the `.discarded` reasons, in order.
private func discarded(_ actions: [LCPEchoAction]) -> [String] {
    actions.compactMap { if case .discarded(let r) = $0 { return r } else { return nil } }
}

/// Frame `index` as hex, or a marker rather than a crash: an out-of-range index
/// aborts the whole xctest process and hides every other failure in the file.
private func hexFrame(_ frames: [[UInt8]], _ index: Int) -> String {
    index < frames.count ? hex(frames[index]) : "<no frame at index \(index)>"
}

final class LCPEchoTests: XCTestCase {

    /// Script base time. `ContinuousClock.Instant` arithmetic only — no waiting.
    let t0 = ContinuousClock.now

    private func at(_ seconds: Int) -> ContinuousClock.Instant {
        t0.advanced(by: .seconds(seconds))
    }
    private func at(ms: Int) -> ContinuousClock.Instant {
        t0.advanced(by: .milliseconds(ms))
    }

    /// A driver already told that LCP reached `opened` at `t0`.
    /// FIXTURE INPUT: `firstIdentifier` is ours to choose (RFC 1661 §5.8 only
    /// requires that a reply be matchable to its request).
    private func openedDriver(firstIdentifier: UInt8 = 0x2A) -> LCPEchoDriver {
        let d = LCPEchoDriver(firstIdentifier: firstIdentifier)
        let out = d.opened(openedNegotiation(), now: t0)
        XCTAssertTrue(sent(out).isEmpty,
                      "reaching `opened` must not itself put an Echo-Request on the wire")
        return d
    }

    /// A driver whose peer never answers: requests at 9 s / 18 s / 27 s, so the
    /// 9 s one is charged a miss at 18 s and the 18 s one at 27 s.
    private func neverAnsweredDriver() -> LCPEchoDriver {
        let d = openedDriver()
        for s in [9, 18, 27] { _ = d.tick(now: at(s)) }
        return d
    }

    /// An ESTABLISHED SSTP machine (lane B), used to fold this driver's events
    /// through the PRODUCTION port instead of a test-local reducer.
    private func establishedMachine() -> SSTPControlStateMachine {
        var m = SSTPControlStateMachine(host: "vpn624027891.vpnazure.net",
                                        correlationID: UUID(), startedAt: t0)
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)
        _ = m.receive(SSTPFixtures.callConnectAck(), now: t0)
        _ = m.callConnectedReady(message: [UInt8](repeating: 0x00, count: 112), now: t0)
        XCTAssertEqual(m.state, .established)
        return m
    }

    // MARK: - ① The cadence (derived from the seam, never restated)

    /// The interval is read from `SSTPTiming`, not written here. A test that
    /// restates a seam constant silently passes when the seam changes and the
    /// implementation does not (and it broke exactly that way when the lead
    /// retuned the interval from 9 s to 5 s to bring detection inside ownTimeout).
    func testEchoRequest_isEmittedAtTheIntervalAndNeverBefore() {
        let d = openedDriver()
        let iv = Int(SSTPTiming.lcpEchoInterval.components.seconds)
        XCTAssertGreaterThan(iv, 1, "sanity: the interval must be large enough for this test to discriminate")

        for s in [0, 1, iv - 1] {
            XCTAssertEqual(sent(d.tick(now: at(s))).count, 0,
                           "nothing may go out at \(s) s (interval is \(iv) s)")
        }
        // One millisecond short of the boundary must still be silent (the guard is `>=`).
        XCTAssertEqual(sent(d.tick(now: at(ms: iv * 1_000 - 1))).count, 0)

        XCTAssertEqual(sent(d.tick(now: at(iv))).count, 1, "the \(iv) s mark emits one request")
        XCTAssertEqual(sent(d.tick(now: at(iv))).count, 0,
                       "ticking twice at the same instant must not double-send")

        for s in [iv + 1, 2 * iv - 1] {
            XCTAssertEqual(sent(d.tick(now: at(s))).count, 0, "nothing at \(s) s")
        }
        XCTAssertEqual(sent(d.tick(now: at(2 * iv))).count, 1, "the \(2 * iv) s mark emits the second")
        XCTAssertEqual(d.requestsSent, 2)
    }

    func testTick_beforeOpenedEmitsNothing() {
        let d = LCPEchoDriver(firstIdentifier: 1)
        for s in [9, 18, 27] {
            XCTAssertTrue(d.tick(now: at(s)).isEmpty,
                          "Echo is gated on LCP `opened` (PLAN §3 W1-5c)")
        }
        XCTAssertEqual(d.requestsSent, 0)
        XCTAssertTrue(d.drainLCPEchoEvents().isEmpty)
    }

    // MARK: - ② The emitted bytes carry our negotiated magic

    func testEmittedEchoRequest_carriesOurNegotiatedMagicNumber() throws {
        let d = openedDriver(firstIdentifier: 0x2A)
        let frames = sent(d.tick(now: at(9)))
        XCTAssertEqual(frames.count, 1)

        // (a) RFC 1661 §5.8 + §5.1: ff 03 c0 21 | 09 <id> 00 08 | <our magic>
        XCTAssertEqual(hexFrame(frames, 0),
                       "ff03c021" + "09" + "2a" + "0008" + "376724c2")

        // Read back through the decoder too, so a failure names the field.
        let (proto, payload) = try PPPFramer.sstp.decode(try XCTUnwrap(frames.first))
        XCTAssertEqual(proto, .lcp)
        XCTAssertEqual(try LCPPacket.decode(payload),
                       .echo(code: .echoRequest, identifier: 0x2A,
                             magicNumber: ourMagic, data: []))
        XCTAssertEqual(d.outstandingIdentifier, 0x2A)
    }

    func testConsecutiveEchoRequests_useDistinctIdentifiers() {
        let d = openedDriver(firstIdentifier: 0x2A)
        _ = d.tick(now: at(9))
        XCTAssertEqual(d.outstandingIdentifier, 0x2A)
        _ = d.tick(now: at(18))
        XCTAssertEqual(d.outstandingIdentifier, 0x2B,
                       "a reply must be matchable to one request, so identifiers advance")
    }

    // MARK: - ③ Inbound Echo-Request (magic 0, Id 0) is answered EVERY time

    func testInboundEchoRequestWithMagicZeroAndIdZero_isAnsweredEveryTime() {
        let d = openedDriver()

        // (c) Proto_PPP.c:766-782 — the server's unsolicited Echo-Request: Id is
        // ALWAYS 0 and the Magic-Number is 0. Sending it twice proves we do not
        // dedupe on `Id` and do not require a negotiated non-zero peer magic.
        var replies: [[UInt8]] = []
        for s in [3, 8] {
            replies += sent(d.receive(code: .echoRequest, identifier: 0, magicNumber: 0,
                                      data: serverEchoData, now: at(s)))
        }
        XCTAssertEqual(replies.count, 2, "both requests are answered — no Id dedupe")

        // RFC 1661 §5.8: the REPLIER puts its own Magic-Number in, and copies the
        // request's Data after the magic field. (We behave correctly even though
        // the peer does not: Proto_PPP.c:98-99 clones our Data verbatim instead.)
        let expected = "ff03c021" + "0a" + "00" + "0018"
            + "376724c2" + "41686f2042616b61204d616e756b6500"
        XCTAssertEqual(hexFrame(replies, 0), expected)
        XCTAssertEqual(hexFrame(replies, 1), expected)
        XCTAssertEqual(hex(serverEchoData), "41686f2042616b61204d616e756b6500",
                       "the copied Data is the reference payload, not something we made up")
        XCTAssertEqual(d.inboundRequestsAnswered, 2)

        // An inbound Echo-Request is NOT evidence that the peer answers OURS, so it
        // must not arm the D10 latch (that would let a peer which never answers be
        // declared dead — exactly what D10 forbids).
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened],
                       "answering the peer must not report `.replyReceived`")
    }

    func testInboundEchoRequest_beforeOpenedIsNotAnswered() {
        let d = LCPEchoDriver(firstIdentifier: 1)
        let out = d.receive(code: .echoRequest, identifier: 0, magicNumber: 0,
                            data: serverEchoData, now: at(1))
        XCTAssertTrue(sent(out).isEmpty)
        XCTAssertEqual(discarded(out).count, 1, "dropped with a reason, never silently")
        XCTAssertEqual(d.inboundRequestsAnswered, 0)
    }

    // MARK: - ④ Trap 1: an Echo-Reply carrying OUR OWN magic is a valid reply

    func testInboundEchoReplyCarryingOurOwnMagic_isAcceptedAndResetsTheMissCounter() {
        let d = openedDriver(firstIdentifier: 0x07)
        _ = d.tick(now: at(9))
        XCTAssertEqual(d.outstandingIdentifier, 0x07)

        // (c) Proto_PPP.c:98-99 — the reply is our request's Data cloned verbatim,
        // and an Echo-Request's Data begins with the SENDER's magic (RFC 1661 §5.8).
        // So a healthy reply carries OUR magic. Requiring the peer's magic here
        // would reject every healthy reply and invert the primary oracle.
        let out = d.receive(code: .echoReply, identifier: 0x07, magicNumber: ourMagic,
                            data: [], now: at(ms: 9_040))
        XCTAssertTrue(sent(out).isEmpty, "an Echo-Reply is not itself answered")
        XCTAssertNil(d.outstandingIdentifier, "the outstanding request is resolved")
        XCTAssertEqual(d.repliesMatched, 1)
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened, .replyReceived])

        // The answered request is not charged a miss when the next one goes out.
        XCTAssertEqual(sent(d.tick(now: at(18))).count, 1)
        XCTAssertEqual(d.drainLCPEchoEvents(), [],
                       "an answered request must never be reported unanswered")

        // And the fold that owns the counter (lane B, the single source of truth)
        // resets it: one miss, then a reply, leaves 0 consecutive misses.
        let e = openedDriver(firstIdentifier: 0x07)
        _ = e.tick(now: at(9))
        _ = e.tick(now: at(18))                                  // miss #1 + request 0x08
        _ = e.receive(code: .echoReply, identifier: 0x08, magicNumber: ourMagic,
                      data: [], now: at(ms: 18_040))
        var m = establishedMachine()
        _ = m.ingestLCPEchoEvents(from: e, now: at(19))
        XCTAssertTrue(m.liveness.lcpEchoEverAnswered, "the D10 latch is armed by a reply")
        XCTAssertEqual(m.liveness.lcpEchoConsecutiveMisses, 0, "any reply resets the counter")
        XCTAssertEqual(m.state, .established)
    }

    func testInboundEchoReply_forAnIdentifierWeNeverSentIsDiscarded() {
        let d = openedDriver(firstIdentifier: 0x07)
        _ = d.tick(now: at(9))
        let out = d.receive(code: .echoReply, identifier: 0x99, magicNumber: ourMagic,
                            data: [], now: at(10))
        XCTAssertEqual(discarded(out).count, 1)
        XCTAssertEqual(d.outstandingIdentifier, 0x07, "still outstanding")
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened], "not reported as an answer")
    }

    func testInboundEchoReply_arrivingLateStillCountsAsAnAnswer() {
        // A reply one interval late is evidence of life. Discarding it would let a
        // slow-but-alive peer be declared dead, which is the failure D10 forbids.
        let d = openedDriver(firstIdentifier: 0x07)
        _ = d.tick(now: at(9))                                   // request 0x07
        _ = d.tick(now: at(18))                                  // miss #1 + request 0x08
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened, .requestUnanswered])
        let out = d.receive(code: .echoReply, identifier: 0x07, magicNumber: ourMagic,
                            data: [], now: at(19))
        XCTAssertTrue(discarded(out).isEmpty)
        XCTAssertEqual(d.drainLCPEchoEvents(), [.replyReceived])
        XCTAssertEqual(d.outstandingIdentifier, 0x08,
                       "the late reply answers 0x07, not the request still in flight")
    }

    // MARK: - ⑤ Two consecutive misses are dead ONCE the latch is armed

    func testTwoConsecutiveMisses_reportTwoUnansweredEventsAndAreDeadWhenArmed() {
        let d = neverAnsweredDriver()
        let events = d.drainLCPEchoEvents()
        XCTAssertEqual(events, [.opened, .requestUnanswered, .requestUnanswered])
        XCTAssertEqual(events.filter { $0 == .requestUnanswered }.count,
                       SSTPTiming.lcpEchoMissThreshold)
        XCTAssertEqual(d.requestsSent, 3, "the third request is in flight, not yet a miss")

        // Fed into the frozen reducer with the latch armed: dead.
        let armed = LivenessSample(lastRecvAt: at(27), lastSendAt: at(27), establishedAt: t0,
                                   lcpEchoConsecutiveMisses: events
                                       .filter { $0 == .requestUnanswered }.count,
                                   lcpEchoEverAnswered: true,
                                   sstpFreshnessEnabled: false)
        XCTAssertEqual(Liveness.verdict(armed, now: at(27)), .dead)

        // Same thing through the PRODUCTION port: a peer that answers once and then
        // stops. Time-to-dead is interval * (threshold + 1) = 36 s from `opened`
        // here (the first exchange succeeded), which is the arithmetic pinned in
        // testTiming_intervalAndThresholdComeFromTheSeam.
        let e = openedDriver(firstIdentifier: 0x30)
        _ = e.tick(now: at(9))
        _ = e.receive(code: .echoReply, identifier: 0x30, magicNumber: ourMagic,
                      data: [], now: at(ms: 9_040))
        for s in [18, 27, 36] { _ = e.tick(now: at(s)) }
        var m = establishedMachine()
        let out = m.ingestLCPEchoEvents(from: e, now: at(36))
        XCTAssertEqual(m.liveness.lcpEchoConsecutiveMisses, 2)
        XCTAssertEqual(m.state, .timedOut(.liveness), "the primary oracle declares death")
        XCTAssertTrue(out.contains(.closeTransport))
    }

    // MARK: - ⑥ D10: the SAME two misses without a single answer are NOT dead

    func testTwoConsecutiveMissesWithoutEverAnAnswer_areNotDead() {
        let d = neverAnsweredDriver()
        let events = d.drainLCPEchoEvents()
        XCTAssertEqual(events.filter { $0 == .requestUnanswered }.count, 2)
        XCTAssertFalse(events.contains(.replyReceived))

        // A6 being false is not a dead link: the latch was never armed, so the
        // verdict is the D10 fail-open one.
        let unarmed = LivenessSample(lastRecvAt: at(27), lastSendAt: at(27), establishedAt: t0,
                                     lcpEchoConsecutiveMisses: 2,
                                     lcpEchoEverAnswered: false,
                                     sstpFreshnessEnabled: false)
        let verdict = Liveness.verdict(unarmed, now: at(27))
        XCTAssertNotEqual(verdict, .dead, "D10: a peer that never answers is A6 false")
        XCTAssertEqual(verdict, .unverifiable, "the fail-open verdict")

        // The same events through the production port leave the tunnel up.
        var m = establishedMachine()
        let out = m.ingestLCPEchoEvents(from: neverAnsweredDriver(), now: at(27))
        XCTAssertEqual(m.liveness.lcpEchoConsecutiveMisses, 2)
        XCTAssertFalse(m.liveness.lcpEchoEverAnswered)
        XCTAssertEqual(m.state, .established, "not dead — fail-open (D10)")
        XCTAssertFalse(out.contains(.closeTransport))

        // Mirror shape: with SSTP-layer freshness armed and recent, still not dead.
        let armedFreshness = LivenessSample(lastRecvAt: at(26), lastSendAt: at(27),
                                            establishedAt: t0,
                                            lcpEchoConsecutiveMisses: 2,
                                            lcpEchoEverAnswered: false,
                                            sstpFreshnessEnabled: true)
        XCTAssertEqual(Liveness.verdict(armedFreshness, now: at(27)), .alive)
    }

    // MARK: - ⑦ Discard-Request (code 11) is ignored, and is not a reply

    func testDiscardRequest_isNeitherAnsweredNorCountedAsAReply() {
        let d = openedDriver(firstIdentifier: 0x07)
        _ = d.tick(now: at(9))

        // RFC 1661 §5.9: the receiver of a Discard-Request does nothing. Magic 0 is
        // the peer shape from (c) Proto_PPP.c:770 (a Discard-Request carrying OUR
        // magic never reaches here — LCPStateMachine fails it as a loop).
        let out = d.receive(code: .discardRequest, identifier: 0, magicNumber: 0,
                            data: serverEchoData, now: at(12))
        XCTAssertTrue(sent(out).isEmpty, "a Discard-Request must not be answered")
        XCTAssertEqual(discarded(out).count, 1, "ignored with a reason, not silently")
        XCTAssertEqual(d.inboundRequestsAnswered, 0)
        XCTAssertEqual(d.repliesMatched, 0)
        XCTAssertEqual(d.outstandingIdentifier, 0x07, "it did not resolve our request")
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened], "not counted as a reply")

        // And it did not clear the miss: the outstanding request is still charged.
        _ = d.tick(now: at(18))
        XCTAssertEqual(d.drainLCPEchoEvents(), [.requestUnanswered])
    }

    // MARK: - The seam: driven by the real LCP state machine's actions

    func testDrivenByTheRealLCPStateMachine_answersAndMatchesThroughLCPActions() throws {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic, mru: 1400, firstIdentifier: 1))
        let d = LCPEchoDriver(firstIdentifier: 0x2A)

        var actions = lcp.start()
        // FIXTURE INPUT: the peer transcript that reaches `opened` (same shape as
        // LCPOpenTests). Identifiers and option values are ours to choose.
        actions += lcp.receive(frame: try LCPPacket.configure(
            code: .configureRequest, identifier: 0x40,
            options: [.authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                              data: [LCPCHAPAlgorithm.msCHAPv2]),
                      .magicNumber(peerMagic)]).frame())
        actions += lcp.receive(frame: try LCPPacket.configure(
            code: .configureAck, identifier: 1,
            options: [.mru(1400), .magicNumber(ourMagic)]).frame())
        XCTAssertEqual(lcp.state, .opened, "the transcript must actually reach `opened`")

        // The driver is wired to the state machine's action stream, not hand-fed.
        XCTAssertTrue(sent(d.ingest(actions, now: t0)).isEmpty)
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened])

        // A real inbound server Echo-Request, decoded by the real LCP machine.
        let serverRequest = try LCPPacket.echo(code: .echoRequest, identifier: 0,
                                               magicNumber: 0, data: serverEchoData).frame()
        let replies = sent(d.ingest(lcp.receive(frame: serverRequest), now: at(3)))
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(hexFrame(replies, 0), "ff03c021" + "0a" + "00" + "0018"
                       + "376724c2" + "41686f2042616b61204d616e756b6500")

        // Our own request, then the reply SoftEther actually sends: our Data cloned
        // back, i.e. OUR magic. It must survive both the narrowed loopback rule in
        // LCPStateMachine (trap 2) and the driver's matching (trap 1).
        _ = d.tick(now: at(9))
        let peerReply = try LCPPacket.echo(code: .echoReply, identifier: 0x2A,
                                          magicNumber: ourMagic, data: []).frame()
        let lcpActions = lcp.receive(frame: peerReply)
        XCTAssertEqual(lcp.state, .opened,
                       "an Echo-Reply carrying our magic must NOT trip loopback detection")
        _ = d.ingest(lcpActions, now: at(ms: 9_040))
        XCTAssertEqual(d.drainLCPEchoEvents(), [.replyReceived])
        XCTAssertNil(d.outstandingIdentifier)
    }

    func testLinkGoingDown_stopsTheEchoDriver() {
        let d = openedDriver()
        _ = d.tick(now: at(9))
        // RFC 1661: Echo is only legal in Opened. `.layerDown` / `.closed` /
        // `.failed` from the state machine must stop the cadence, or we would keep
        // writing Echo-Requests into a link that is no longer up.
        let iv = Int(SSTPTiming.lcpEchoInterval.components.seconds)
        _ = d.ingest([.layerDown], now: at(iv + 1))
        XCTAssertTrue(d.tick(now: at(2 * iv)).isEmpty)
        XCTAssertEqual(d.requestsSent, 1)
        XCTAssertNil(d.outstandingIdentifier)
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened],
                       "a request dropped by the link going down is not a peer miss")

        // Re-opening resumes the cadence from the new `opened` instant.
        let reopen = 2 * iv + 2
        _ = d.opened(openedNegotiation(), now: at(reopen))
        XCTAssertTrue(sent(d.tick(now: at(reopen + iv - 1))).isEmpty)
        XCTAssertEqual(sent(d.tick(now: at(reopen + iv))).count, 1)
    }

    func testReceive_withANonEchoCodeIsDiscarded() {
        // The state machine only surfaces echo codes today; if that ever changes,
        // the driver must refuse rather than treat it as liveness evidence.
        let d = openedDriver()
        let out = d.receive(code: .configureRequest, identifier: 1, magicNumber: ourMagic,
                            data: [], now: at(3))
        XCTAssertTrue(sent(out).isEmpty)
        XCTAssertEqual(discarded(out).count, 1)
        XCTAssertEqual(d.drainLCPEchoEvents(), [.opened])
    }

    // MARK: - The constants, and the budget they imply

    func testTiming_intervalAndThresholdComeFromTheSeam() {
        // 定数はここで再掲しない（seam が変わったのにテストが緑のまま残る事故を防ぐ）。
        // PLAN D10 が要求するのは「ownTimeout の内側で証拠を出せる間隔」であること。
        XCTAssertEqual(LCPEchoDriver(firstIdentifier: 1).interval, SSTPTiming.lcpEchoInterval,
                       "the driver must not carry a second copy of the interval")
        XCTAssertGreaterThanOrEqual(SSTPTiming.lcpEchoMissThreshold, 2,
                                    "a single lost packet must not declare death")

        // 検出時間は算術で主張せず**測る**。miss は次の要求が来る時点で計上されるので、
        // ピアが黙ってから `.dead` までの最悪値は threshold 番目の
        // `.requestUnanswered` が出た瞬間。
        let d = openedDriver()
        var deadAt: ContinuousClock.Instant?
        var misses = 0
        for s in 1...120 {
            _ = d.tick(now: at(s))
            misses += d.drainLCPEchoEvents().filter { $0 == .requestUnanswered }.count
            if misses >= SSTPTiming.lcpEchoMissThreshold { deadAt = at(s); break }
        }
        let detection = SSTPTiming.lcpEchoInterval * (SSTPTiming.lcpEchoMissThreshold + 1)
        XCTAssertEqual(deadAt, t0.advanced(by: detection),
                       "measured detection time must match interval × (threshold + 1)")

        // ★ これが本題。D10 の fail-open では LCP Echo が唯一のオラクルなので、
        // 検出時間が ownTimeout を超えると「自前のタイムアウトより後に死を知る」ことになり、
        // 失敗の主語を自分にする D5 の規律が崩れる。
        // 当初 interval=9s では 27s > 15s で破れていた（この検査が発見した）。
        // リードが interval を 5s に詰め、5×3 = 15s = ownTimeout に一致させた。
        XCTAssertLessThanOrEqual(detection, SSTPTiming.ownTimeout,
                                 "LCP Echo detection must land inside ownTimeout — it is the only oracle in the fail-open case")
    }
}
