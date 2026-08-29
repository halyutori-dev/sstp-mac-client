// LCPRejectTests.swift — W1-5b. CCP rejection, loopback, termination, IPv6CP.
//
// This file is the FALSIFIABLE FORM of PLAN §10.2's decision that MPPE is out of
// scope. §10.2 rests on two facts:
//   * SSTP is already inside TLS, so MPPE adds no confidentiality; and
//   * the MIT reference contains no CCP, MPPE or RC4 at all. Re-confirmed here on
//     2026-08-29 against the pinned tree (docs/reference-trees.md,
//     kittoku/Open-SSTP-Client @ 5f97511c3afff7dcf76b763882e0e29207ad1a36):
//         grep -rniE "0x80fd|mppe|rc4|ccp" --include="*.kt" third_party/open-sstp-client
//     exits 1 over its 78 .kt files.
// `assertNoCCPFrameAndNoMPPEOptionEverEmitted` turns that into a property of our
// own output: not one frame we ever emit is a CCP frame, so an MPPE option
// cannot exist in it.
//
// FIXTURE PROVENANCE (docs/fixture-provenance.md):
//   * Expected byte strings: (a) RFC 1661 §5.5/§5.6/§5.7 packet layouts, on the
//     same footing as LCPOpenTests — the encoder they exercise is proved
//     byte-identical against the (c) reference frame in PPPOptionTests.
//   * Inbound CCP / IPv6CP / Echo frames and all identifiers: FIXTURE INPUT,
//     marked individually, with the layout RFC cited at each one.
//
// Every transcript reaches `.opened` before the interesting event, because
// RFC 1661 §5.7 only permits Protocol-Reject in the Opened state — a transcript
// that skipped Opened would exercise the discard branch instead.

import XCTest
@testable import SSTPCore

/// (c) src/sstp-fcs.c:207-209 Magic-Number (see PPPOptionTests for the digest).
private let ourMagic: UInt32 = 0x3767_24C2
/// FIXTURE INPUT: a value we chose to stand for the peer's Magic-Number.
private let peerMagic: UInt32 = 0x1122_3344

/// CCP configuration option type 18 (0x12) = MPPE (RFC 3078 §3). The byte pair
/// `12 06` is what an MPPE option header looks like on the wire.
private let mppeOptionHeader: [UInt8] = [0x12, 0x06]

/// FIXTURE INPUT: a CCP Configure-Request offering MPPE. Layout oracle:
/// RFC 1962 §3 (CCP Configure-Request) + RFC 3078 §3 (option type 18 = MPPE,
/// length 6, 4 supported-bits octets). The bit pattern itself is our choice.
private let ccpConfigureRequestOfferingMPPE = bytes("ff03 80fd 0101000a 1206000000e0")

/// FIXTURE INPUT: an IPv6CP Configure-Request. Layout oracle: RFC 5072 §4.1
/// (Interface-Identifier, type 1, length 10). The identifier value is our choice.
private let ipv6cpConfigureRequest = bytes("ff03 8057 0101000e 010a 0000000000000001")

private func sent(_ actions: [LCPAction]) -> [[UInt8]] {
    actions.compactMap { if case .send(let f) = $0 { return f } else { return nil } }
}

/// Drive a fresh machine all the way to `.opened`.
/// Identifier trace: `start()` takes 1, so the next allocation is 2.
private func openedLCP() throws -> LCP {
    var lcp = LCP(config: LCPConfig(magicNumber: ourMagic, mru: 1400, firstIdentifier: 1))
    _ = lcp.start()
    _ = lcp.receive(frame: try LCPPacket.configure(code: .configureRequest, identifier: 0x30,
        options: [.mru(1400),
                  .authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                          data: [LCPCHAPAlgorithm.msCHAPv2]),
                  .magicNumber(peerMagic)]).frame())
    _ = lcp.receive(frame: try LCPPacket.configure(code: .configureAck, identifier: 1,
        options: [.mru(1400), .magicNumber(ourMagic)]).frame())
    XCTAssertEqual(lcp.state, .opened, "the fixture must actually reach Opened")
    return lcp
}

final class LCPRejectTests: XCTestCase {

    // MARK: - CCP -> Protocol-Reject, and never an MPPE option

    func testCCPConfigureRequest_producesProtocolRejectFor80FD() throws {
        var lcp = try openedLCP()
        let actions = lcp.receive(frame: ccpConfigureRequestOfferingMPPE)

        guard let frame = sent(actions).first else {
            return XCTFail("a CCP Configure-Request must be answered with a Protocol-Reject")
        }
        XCTAssertEqual(hex(frame),
                       "ff03c021"       // envelope, LCP
                       + "0802"         // code 8 (Protocol-Reject), identifier 2
                       + "0010"         // length 16
                       + "80fd"         // the rejected protocol
                       + "0101000a1206000000e0")   // Rejected-Information, verbatim

        // and the same thing said structurally
        let (proto, lcpBytes) = try PPPFramer.sstp.decode(frame)
        XCTAssertEqual(proto, .lcp)
        guard case .protocolReject(let id, let rejected, let info) =
                try LCPPacket.decode(lcpBytes) else {
            return XCTFail("not a Protocol-Reject")
        }
        XCTAssertEqual(id, 2)
        XCTAssertEqual(rejected, 0x80FD)
        XCTAssertEqual(hex(info), "0101000a1206000000e0")
        XCTAssertEqual(lcp.state, .opened, "rejecting CCP must not disturb LCP")
        try assertNoCCPFrameAndNoMPPEOptionEverEmitted(lcp)
    }

    func testCCPBeforeOpened_isDiscardedNotAnswered() throws {
        // RFC 1661 §5.7: Protocol-Reject only in Opened.
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic))
        _ = lcp.start()
        let actions = lcp.receive(frame: ccpConfigureRequestOfferingMPPE)
        XCTAssertEqual(sent(actions), [])
        guard actions.count == 1, case .discarded = actions[0] else {
            return XCTFail("expected exactly one .discarded action, got \(actions)")
        }
        try assertNoCCPFrameAndNoMPPEOptionEverEmitted(lcp)
    }

    /// The whole-stream assertion, run over a machine that has been pushed
    /// through every branch this lane implements.
    func testNoMPPEOptionIsEverEmittedAcrossEveryBranch() throws {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic, mru: 1400, firstIdentifier: 1))
        _ = lcp.start()
        // a peer request we must reject (PFC/ACFC) ...
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureRequest, identifier: 0x31,
            options: [.protocolFieldCompression, .addressAndControlFieldCompression]).frame())
        // ... one we must Nak (EAP) ...
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureRequest, identifier: 0x32,
            options: [.authenticationProtocol(protocol: LCPAuthProtocol.eap, data: [])]).frame())
        // ... a Nak of ours, a Reject of ours ...
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureNak,
            identifier: lcp.currentRequestIdentifier, options: [.mru(1350)]).frame())
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureReject,
            identifier: lcp.currentRequestIdentifier, options: [.magicNumber(ourMagic)]).frame())
        // ... one we accept, and the peer's Ack, so we reach Opened ...
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureRequest, identifier: 0x33,
            options: [.mru(1400),
                      .authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                              data: [LCPCHAPAlgorithm.msCHAPv2])]).frame())
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureAck,
            identifier: lcp.currentRequestIdentifier, options: [.mru(1350)]).frame())
        XCTAssertEqual(lcp.state, .opened)
        // ... then CCP, IPv6CP, an unknown protocol, an unknown code, and a close.
        _ = lcp.receive(frame: ccpConfigureRequestOfferingMPPE)
        _ = lcp.receive(frame: ipv6cpConfigureRequest)
        // FIXTURE INPUT: 0x4021 is not assigned in the PPP DLL Protocol registry,
        // so it must take the fail-closed branch of the allowlist.
        _ = lcp.receive(frame: bytes("ff03 4021 010100 04"))
        _ = lcp.receive(frame: try PPPFramer.sstp.encode(.lcp, payload: bytes("6301 0006 aabb")))
        _ = lcp.closeLocally()

        XCTAssertGreaterThanOrEqual(lcp.emittedFrames.count, 8,
            "this transcript must actually have put frames on the wire")
        try assertNoCCPFrameAndNoMPPEOptionEverEmitted(lcp)
    }

    // MARK: - IPv6CP

    func testIPv6CPConfigureRequest_isProtocolRejected_andLCPStaysOpened() throws {
        var lcp = try openedLCP()
        let actions = lcp.receive(frame: ipv6cpConfigureRequest)
        guard let frame = sent(actions).first else { return XCTFail("no Protocol-Reject") }
        XCTAssertEqual(hex(frame),
                       "ff03c021" + "0802" + "0014" + "8057"
                       + "0101000e010a0000000000000001")
        XCTAssertEqual(lcp.state, .opened)
    }

    /// The allowlist must not over-reject: protocols other lanes own are handed on.
    func testProtocolsOwnedByOtherLanes_areDeliveredNotRejected() throws {
        var lcp = try openedLCP()
        // ★ `.pap` は allowlist から外した（PAP で認証する経路が無いので受け取らない）。
        for proto in [PPPProtocol.chap, .ipcp, .ipv4] {
            let payload = bytes("0102 0304")
            let actions = lcp.receive(frame: try PPPFramer.sstp.encode(proto, payload: payload))
            XCTAssertEqual(sent(actions), [], "\(proto) must not be rejected")
            XCTAssertEqual(actions, [.deliver(protocol: proto, payload: payload)])
        }
        XCTAssertEqual(lcp.state, .opened)
    }

    /// Enum-mirror pin: every protocol PPPProtocol knows about is classified as
    /// either deliverable or refused, and never both. Without this, adding a case
    /// to PPPProtocol would silently land it in the fail-closed branch with no
    /// decision recorded anywhere.
    func testProtocolAllowlistPartitionsEveryKnownProtocol() {
        XCTAssertTrue(LCP.deliverableProtocols.isDisjoint(with: LCP.refusedProtocols))
        XCTAssertEqual(Set(PPPProtocol.allCases).subtracting([.lcp]),
                       LCP.deliverableProtocols.union(LCP.refusedProtocols))
        XCTAssertFalse(LCP.deliverableProtocols.contains(.ccp), "PLAN §10.2")
        XCTAssertTrue(LCP.refusedProtocols.contains(.ccp), "PLAN §10.2")
    }

    // MARK: - Magic-Number loopback

    func testEchoCarryingOurOwnMagic_abortsWithNamedError() throws {
        var lcp = try openedLCP()
        // FIXTURE INPUT: an Echo-Request carrying OUR Magic-Number back. Oracle:
        // RFC 1661 §6.4 (own Magic-Number returned means a looped link) and §5.8
        // (an Echo carries the Magic-Number of whoever sent it).
        let looped = try LCPPacket.echo(code: .echoRequest, identifier: 7,
                                        magicNumber: ourMagic, data: []).frame()
        let actions = lcp.receive(frame: looped)
        XCTAssertEqual(sent(actions), [], "a looped link must not be answered")
        XCTAssertEqual(lcp.state, .failed(.magicNumberLoopback(ourMagic)))
        XCTAssertTrue(actions.contains(.failed(.magicNumberLoopback(ourMagic))))
    }

    func testPeerConfigureRequestCarryingOurMagic_abortsWithNamedError() {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic))
        _ = lcp.start()
        let actions = lcp.receive(frame: try! LCPPacket.configure(
            code: .configureRequest, identifier: 0x34,
            options: [.magicNumber(ourMagic)]).frame())
        XCTAssertEqual(sent(actions), [])
        XCTAssertEqual(lcp.state, .failed(.magicNumberLoopback(ourMagic)))
    }

    func testConfigureNakSuggestingOurOwnMagic_abortsWithNamedError() {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic, firstIdentifier: 1))
        _ = lcp.start()
        let actions = lcp.receive(frame: try! LCPPacket.configure(
            code: .configureNak, identifier: 1,
            options: [.magicNumber(ourMagic)]).frame())
        XCTAssertEqual(sent(actions), [])
        XCTAssertEqual(lcp.state, .failed(.magicNumberLoopback(ourMagic)))
    }

    /// ★ An Echo-REPLY carrying our own Magic-Number is the EXPECTED case against
    /// SoftEther, not a loopback — so it must NOT abort the session.
    ///
    /// Oracle (c): softether-5x `src/Cedar/Proto_PPP.c`, the ECHO_REQUEST branch —
    ///   `pp2->Lcp = NewPPPLCP(PPP_LCP_CODE_ECHO_RESPONSE, p->CurrentPacket->Lcp->Id);`
    ///   `pp2->Lcp->Data = Clone(p->CurrentPacket->Lcp->Data, ...);`
    /// The reply clones the request's Data verbatim, and an Echo-Request's Data
    /// begins with the SENDER's Magic-Number (RFC 1661 §5.8) — ours. SoftEther
    /// therefore hands our own magic back on every healthy liveness check.
    ///
    /// Without this exemption, the RFC 1661 §6.4 loopback rule aborts the session
    /// on every successful LCP Echo round trip: the healthier the link, the faster
    /// it dies. That is the collision between lane A's source read and lane C1's
    /// RFC-correct implementation, and it would only have shown up live.
    func testEchoReplyCarryingOurOwnMagic_isNotALoopback() throws {
        var lcp = try openedLCP()
        let reply = try LCPPacket.echo(code: .echoReply, identifier: 7,
                                       magicNumber: ourMagic, data: []).frame()
        let actions = lcp.receive(frame: reply)
        XCTAssertEqual(lcp.state, .opened,
                       "an Echo-Reply echoing our own magic must not abort — SoftEther always does this")
        XCTAssertFalse(actions.contains(.failed(.magicNumberLoopback(ourMagic))),
                       "loopback detection must not fire on an Echo-Reply")
        XCTAssertTrue(actions.contains { if case .echoReceived(let c, _, _, _) = $0 { return c == .echoReply }; return false },
                      "the reply must still be surfaced to W1-5c")
    }

    /// The exemption must be narrow: an Echo-REQUEST carrying our magic is still
    /// a genuine looped link (the peer would be replaying our request, not answering it).
    func testEchoRequestCarryingOurOwnMagic_stillAborts() throws {
        var lcp = try openedLCP()
        let looped = try LCPPacket.echo(code: .echoRequest, identifier: 9,
                                        magicNumber: ourMagic, data: []).frame()
        _ = lcp.receive(frame: looped)
        XCTAssertEqual(lcp.state, .failed(.magicNumberLoopback(ourMagic)),
                       "narrowing the rule must not disable it for Echo-Request")
    }

    /// A peer Echo carrying the PEER's magic is normal traffic, not a loopback.
    /// Answering it is W1-5c's job, so this lane only surfaces the event.
    func testEchoCarryingPeerMagic_isSurfacedNotTreatedAsLoopback() throws {
        var lcp = try openedLCP()
        let echo = try LCPPacket.echo(code: .echoRequest, identifier: 9,
                                      magicNumber: peerMagic, data: bytes("aabb")).frame()
        let actions = lcp.receive(frame: echo)
        XCTAssertEqual(lcp.state, .opened)
        XCTAssertEqual(actions, [.echoReceived(code: .echoRequest, identifier: 9,
                                               magicNumber: peerMagic, data: bytes("aabb"))])
    }

    /// Once the peer has Configure-Rejected our Magic-Number we no longer have a
    /// loopback oracle, so an Echo carrying that value must NOT be called a loop.
    func testAfterOurMagicIsRejected_noFalseLoopback() throws {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic, firstIdentifier: 1))
        _ = lcp.start()
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureReject, identifier: 1,
                                                      options: [.magicNumber(ourMagic)]).frame())
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureAck, identifier: 2,
                                                      options: [.mru(1400)]).frame())
        _ = lcp.receive(frame: try LCPPacket.configure(code: .configureRequest, identifier: 0x35,
            options: [.mru(1400),
                      .authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                              data: [LCPCHAPAlgorithm.msCHAPv2])]).frame())
        XCTAssertEqual(lcp.state, .opened)

        let echo = try LCPPacket.echo(code: .echoRequest, identifier: 11,
                                      magicNumber: ourMagic, data: []).frame()
        _ = lcp.receive(frame: echo)
        XCTAssertEqual(lcp.state, .opened, "no magic was negotiated, so there is no loop to detect")
    }

    // MARK: - Termination, both directions

    func testLocalClose_sendsTerminateRequest_andPeerAckCloses() throws {
        var lcp = try openedLCP()
        let a1 = lcp.closeLocally()
        XCTAssertTrue(a1.contains(.layerDown))
        XCTAssertEqual(hex(sent(a1)[0]), "ff03c021" + "0502" + "0004")
        XCTAssertEqual(lcp.state, .closing)

        let a2 = lcp.receive(frame: try LCPPacket.terminate(code: .terminateAck, identifier: 2,
                                                           data: []).frame())
        XCTAssertEqual(sent(a2), [])
        XCTAssertEqual(lcp.state, .closed(.localRequest))
        XCTAssertTrue(a2.contains(.closed(.localRequest)))
        XCTAssertTrue(a2.contains(.cancelRestartTimer))
    }

    func testLocalClose_retransmitsThenClosesAtMaxTerminate() throws {
        var lcp = try openedLCP()
        var frames = sent(lcp.closeLocally())
        frames += sent(lcp.restartTimerExpired())      // maxTerminate = 2 (RFC 1661 §4.6)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(lcp.state, .closing)
        let last = lcp.restartTimerExpired()
        XCTAssertEqual(sent(last), [])
        XCTAssertEqual(lcp.state, .closed(.localRequest))
    }

    func testPeerTerminateRequest_isAcknowledgedWithTheSameIdentifier() throws {
        var lcp = try openedLCP()
        let actions = lcp.receive(frame: try LCPPacket.terminate(
            code: .terminateRequest, identifier: 0x77, data: bytes("de ad")).frame())
        XCTAssertTrue(actions.contains(.layerDown))
        XCTAssertEqual(hex(sent(actions)[0]), "ff03c021" + "0677" + "0004")
        XCTAssertEqual(lcp.state, .closed(.peerRequest))
        XCTAssertTrue(actions.contains(.closed(.peerRequest)))
    }

    func testFramesAfterTermination_areDiscarded() throws {
        var lcp = try openedLCP()
        _ = lcp.receive(frame: try LCPPacket.terminate(code: .terminateRequest, identifier: 1,
                                                      data: []).frame())
        XCTAssertEqual(lcp.state, .closed(.peerRequest))
        let before = lcp.emittedFrames.count

        // Inputs chosen so that they WOULD each put a frame on the wire if the
        // terminal-state guard were missing (a CCP frame would not: the
        // Opened-only rule in RFC 1661 §5.7 already suppresses it, which is why
        // it cannot serve as the probe here).
        let wouldEmit: [[UInt8]] = [
            // a Configure-Request with PFC -> would draw a Configure-Reject
            try LCPPacket.configure(code: .configureRequest, identifier: 0x78,
                                    options: [.protocolFieldCompression]).frame(),
            // an unknown LCP code -> would draw a Code-Reject
            try PPPFramer.sstp.encode(.lcp, payload: bytes("6301 0006 aabb")),
            // a Terminate-Request -> would draw a Terminate-Ack
            try LCPPacket.terminate(code: .terminateRequest, identifier: 0x79, data: []).frame(),
            ccpConfigureRequestOfferingMPPE,
        ]
        for frame in wouldEmit {
            let actions = lcp.receive(frame: frame)
            XCTAssertEqual(sent(actions), [], "a closed machine answered \(hex(frame))")
            guard actions.count == 1, case .discarded = actions[0] else {
                return XCTFail("expected one .discarded action, got \(actions)")
            }
        }
        XCTAssertEqual(lcp.emittedFrames.count, before, "a closed machine must emit nothing")
    }

    // MARK: - Before start()

    /// Found on review, not by a failing transcript: without an explicit Initial
    /// guard, a peer Configure-Request arriving before `start()` drew a
    /// Configure-Ack, which tells the peer we are configured while we have never
    /// sent a request — a link that can never open.
    func testFramesBeforeStart_areDiscarded() throws {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic))
        XCTAssertEqual(lcp.state, .initial)
        let actions = lcp.receive(frame: try LCPPacket.configure(
            code: .configureRequest, identifier: 0x36,
            options: [.mru(1400)]).frame())
        XCTAssertEqual(sent(actions), [])
        XCTAssertTrue(lcp.emittedFrames.isEmpty)
        XCTAssertEqual(lcp.state, .initial)
    }

    /// RFC 1661 §4.1, Close in Initial: nothing was negotiated, so nothing is
    /// terminated and no packet goes out.
    func testCloseBeforeStart_emitsNothing() {
        var lcp = LCP(config: LCPConfig(magicNumber: ourMagic))
        let actions = lcp.closeLocally()
        XCTAssertEqual(sent(actions), [])
        XCTAssertTrue(lcp.emittedFrames.isEmpty)
        XCTAssertEqual(lcp.state, .closed(.localRequest))
    }

    // MARK: - The shared invariant

    /// 1. every emitted frame is an LCP frame (so no CCP frame exists, so no MPPE
    ///    option can exist — MPPE is a CCP option, RFC 3078 §3);
    /// 2. every Configure-Request we send offers only MRU and Magic-Number;
    /// 3. any occurrence of the MPPE option header in the emitted stream lies
    ///    inside a Protocol-Reject's Rejected-Information, i.e. it is the peer's
    ///    bytes quoted back, never an option we offered.
    private func assertNoCCPFrameAndNoMPPEOptionEverEmitted(
        _ lcp: LCP, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(lcp.emittedFrames.isEmpty,
                       "nothing was emitted; this assertion would be vacuous",
                       file: file, line: line)
        for frame in lcp.emittedFrames {
            let (proto, lcpBytes) = try PPPFramer.sstp.decode(frame)
            XCTAssertEqual(proto, .lcp, "emitted a non-LCP frame: \(hex(frame))",
                           file: file, line: line)
            let packet = try LCPPacket.decode(lcpBytes)

            if case .configure(let code, _, let options) = packet, code == .configureRequest {
                XCTAssertTrue(Set(options.map(\.typeCode)).isSubset(of: [1, 5]),
                              "our Configure-Request offered \(options.map(\.typeCode))",
                              file: file, line: line)
            }

            // Where may the MPPE option header appear at all?
            if let idx = indexOfSubsequence(mppeOptionHeader, in: frame) {
                guard case .protocolReject(_, _, let info) = packet else {
                    return XCTFail("MPPE option bytes at \(idx) in a \(packet) — "
                                   + "only quoted Rejected-Information may contain them: "
                                   + hex(frame), file: file, line: line)
                }
                XCTAssertNotNil(indexOfSubsequence(mppeOptionHeader, in: info),
                                "MPPE bytes present but not inside Rejected-Information",
                                file: file, line: line)
            }
        }
    }

    private func indexOfSubsequence(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for i in 0...(haystack.count - needle.count) {
            if Array(haystack[i..<(i + needle.count)]) == needle { return i }
        }
        return nil
    }
}
