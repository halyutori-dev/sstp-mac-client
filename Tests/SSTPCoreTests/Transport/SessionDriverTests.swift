// SessionDriverTests.swift — W2-1. The driver's wiring and its D5 budget.
//
// HONEST SCOPE, stated up front: the scripted transport below is something we
// wrote, so it proves WIRING only — that the driver reads an HTTP head, frames
// packets, steps the control machine, and opens LCP. It proves nothing about the
// protocol being right. The oracle for that is `scripts/local-e2e.sh` against the
// real SoftEther container (PLAN §6.1: a mock we wrote is the false-green this
// project explicitly forbids as a primary oracle).
//
// The bytes the script replays are taken from a real captured exchange with that
// container, not invented — see `syntheticACK`'s comment.

import XCTest
@testable import SSTPCore

// MARK: - Scripted transport

final class ScriptedTransport: SSTPTransportStream, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [UInt8] = []
    private var writes: [[UInt8]] = []
    private var closed: TLSTransportError?

    /// Called on every write with the zero-based write index. The test uses it to
    /// answer the request that was actually sent.
    var onWrite: ((Int, [UInt8], ScriptedTransport) -> Void)?

    var written: [[UInt8]] { lock.withLock { writes } }

    func enqueue(_ bytes: [UInt8]) { lock.withLock { inbound += bytes } }
    func closeStream(_ error: TLSTransportError = .closed(nil)) {
        lock.withLock { if closed == nil { closed = error } }
    }

    func send(_ bytes: [UInt8]) async throws {
        let index = lock.withLock { () -> Int in
            writes.append(bytes)
            return writes.count - 1
        }
        onWrite?(index, bytes, self)
    }

    func takeAvailable() throws -> [UInt8] {
        try lock.withLock { () throws -> [UInt8] in
            if !inbound.isEmpty {
                let out = inbound
                inbound = []
                return out
            }
            if let closed { throw closed }
            return []
        }
    }

    func cancel() { closeStream(.closed("local cancel")) }
}

// MARK: - Tests

final class SessionDriverTests: XCTestCase {

    private let okHead = Array("HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551615\r\n\r\n".utf8)

    /// Shaped from a real `CALL_CONNECT_ACK` observed from the local container:
    /// 48 octets, one CRYPTO_BINDING_REQ attribute of 40, bitmask 0x02 (SHA-256
    /// only, corroborating N5), 32-octet nonce. Only the nonce value is ours.
    private func syntheticACK(nonce: [UInt8]) throws -> [UInt8] {
        try SSTPControlPacket(messageType: .callConnectAck, attributes: [
            SSTPAttribute(id: .cryptoBindingRequest, value: [0x00, 0x00, 0x00, 0x02] + nonce),
        ]).encoded()
    }

    private func makeDriver(transport: ScriptedTransport,
                            deadline: Duration,
                            startedAt: ContinuousClock.Instant,
                            events: @escaping (SSTPSessionEvent) -> Void) -> SSTPSessionDriver {
        SSTPSessionDriver(
            transport: transport,
            certificateSource: CapturedLeafCertificateSource(
                der: [UInt8](repeating: 0x30, count: 64)),
            credentials: InMemoryCredentialProvider(username: "test",
                                                    syntheticPassword: "synthetic-only"),
            options: SSTPSessionOptions(host: "localhost",
                                       requestedAuth: .msChapV2,
                                       connectDeadline: deadline,
                                       holdDuration: .seconds(1),
                                       pollInterval: .milliseconds(5)),
            attemptStartedAt: startedAt,
            onEvent: events)
    }

    // MARK: D5 — the per-attempt deadline

    /// The default must come from the seam. A local literal here would let the
    /// budget drift away from `connectAttemptDeadline` silently.
    func testDefaultConnectDeadlineIsTheSeamValue() {
        let options = SSTPSessionOptions(host: "h", requestedAuth: .msChapV2)
        XCTAssertEqual(options.connectDeadline, SSTPTiming.connectAttemptDeadline)
    }

    /// The arithmetic D5 exists for: LCP's own retransmission budget must fit
    /// inside one attempt. RFC 1661's defaults (3 s x 10) do not, which is why the
    /// driver passes the seam values explicitly.
    func testSeamNegotiationBudgetFitsInsideTheAttemptDeadline() {
        let seamBudget = SSTPTiming.lcpRestartInterval * SSTPTiming.lcpMaxConfigure
        XCTAssertLessThan(seamBudget, SSTPTiming.connectAttemptDeadline)
        let rfcBudget = Duration.seconds(3) * 10
        XCTAssertGreaterThan(rfcBudget, SSTPTiming.connectAttemptDeadline,
                             "if RFC 1661's defaults ever fit, the explicit seam wiring in "
                             + "SSTPSessionDriver.startLCP can be reconsidered")
    }

    func testSilentPeerFailsAtTheDeadlineAndNotLater() async throws {
        let transport = ScriptedTransport()
        let started = ContinuousClock.now
        let driver = makeDriver(transport: transport, deadline: .milliseconds(600),
                                startedAt: started, events: { _ in })
        do {
            _ = try await driver.run()
            XCTFail("a peer that never answers must not produce a session")
        } catch let failure as SSTPSessionFailure {
            XCTAssertEqual(failure.stage, .deadline)
            XCTAssertTrue(failure.reason.contains("attempt_exceeded"), failure.reason)
        }
        let elapsed = started.duration(to: ContinuousClock.now)
        XCTAssertLessThan(elapsed, .seconds(3), "the attempt must be bounded, not merely finite")
        XCTAssertFalse(transport.written.isEmpty, "the HTTP request should still have been sent")
    }

    // MARK: The first two rungs, over a scripted stream

    func testHTTPHeadThenACKProducesTheAckRungAndOpensLCP() async throws {
        let nonce = (0..<32).map { UInt8(0xC0 &+ $0) }
        let transport = ScriptedTransport()
        let ack = try syntheticACK(nonce: nonce)
        transport.onWrite = { index, bytes, transport in
            switch index {
            case 0:
                // The HTTP request. Answer with the head AND the ACK in one
                // segment — the shape that broke naive framers.
                XCTAssertTrue(bytes.starts(with: Array("SSTP_DUPLEX_POST ".utf8)))
                transport.enqueue(self.okHead + ack)
            default:
                break
            }
        }

        var events: [SSTPSessionEvent] = []
        let driver = makeDriver(transport: transport, deadline: .seconds(2),
                                startedAt: .now, events: { events.append($0) })
        _ = try? await driver.run()

        XCTAssertEqual(events.first, .ack(nonce: nonce),
                       "the ACK rung must carry the peer's nonce verbatim")
        XCTAssertEqual(SSTPLadder.line(for: events[0]), "ACK nonce=" + SSTPLadder.hex(nonce))

        let writes = transport.written
        XCTAssertGreaterThanOrEqual(writes.count, 3,
                                    "expected HTTP request, CALL_CONNECT_REQUEST, LCP ConfReq")
        // CALL_CONNECT_REQUEST — the 14-byte golden from W1-2.
        XCTAssertEqual(writes[1],
                       [0x10, 0x01, 0x00, 0x0e, 0x00, 0x01, 0x00, 0x01,
                        0x00, 0x01, 0x00, 0x06, 0x00, 0x01])
        // The third write must be an SSTP DATA packet carrying an LCP
        // Configure-Request: the peer's PPP module is created by the FIRST data
        // packet, so if the client waits for the server to speak, nothing happens.
        let dataPacket = writes[2]
        XCTAssertEqual(Array(dataPacket.prefix(2)), [0x10, 0x00], "flags must say DATA")
        let frame = try SSTPDataPacket.decode(dataPacket)
        let decoded = try PPPFramer.sstp.decode(frame)
        XCTAssertEqual(decoded.proto, .lcp)
        let packet = try LCPPacket.decode(decoded.payload)
        guard case .configure(.configureRequest, _, let options) = packet else {
            return XCTFail("expected an LCP Configure-Request, got \(packet)")
        }
        // MRU and a Magic-Number, and nothing we do not implement.
        XCTAssertTrue(options.contains { if case .mru = $0 { return true } else { return false } })
        XCTAssertTrue(options.contains {
            if case .magicNumber = $0 { return true } else { return false }
        })
    }

    func testNonOKHTTPStatusStopsTheAttemptInsteadOfProceeding() async throws {
        let transport = ScriptedTransport()
        transport.onWrite = { index, _, transport in
            if index == 0 {
                transport.enqueue(Array("HTTP/1.1 503 Service Unavailable\r\n\r\n".utf8))
            }
        }
        var events: [SSTPSessionEvent] = []
        let driver = makeDriver(transport: transport, deadline: .seconds(2),
                                startedAt: .now, events: { events.append($0) })
        do {
            _ = try await driver.run()
            XCTFail("503 must not produce a session")
        } catch let failure as SSTPSessionFailure {
            XCTAssertTrue(failure.reason.contains("503") || failure.reason.contains("httpRejected"),
                          failure.reason)
        }
        XCTAssertTrue(events.isEmpty, "no ladder rung may be printed for a rejected POST")
        XCTAssertEqual(transport.written.count, 1,
                       "nothing may be sent after the POST was rejected")
    }

    /// A desynchronised stream (N2) must stop the attempt, not be read past.
    func testFrameDesyncStopsTheAttempt() async throws {
        let transport = ScriptedTransport()
        transport.onWrite = { index, _, transport in
            if index == 0 {
                // Declared length 0 after the 12-bit mask: nothing can advance.
                transport.enqueue(self.okHead + [0x10, 0x01, 0x10, 0x00, 0x00, 0x08])
            }
        }
        let driver = makeDriver(transport: transport, deadline: .seconds(2),
                                startedAt: .now, events: { _ in })
        do {
            _ = try await driver.run()
            XCTFail("a desynchronised stream must not be treated as a session")
        } catch let failure as SSTPSessionFailure {
            XCTAssertTrue(failure.reason.contains("frame_desync"), failure.reason)
        }
    }

    /// A peer that hangs up mid-handshake is a failure at the stage we were in,
    /// not a silent success.
    func testPeerCloseIsReportedWithAStage() async throws {
        let transport = ScriptedTransport()
        transport.onWrite = { index, _, transport in
            if index == 0 { transport.closeStream(.closed("eof")) }
        }
        let driver = makeDriver(transport: transport, deadline: .seconds(2),
                                startedAt: .now, events: { _ in })
        do {
            _ = try await driver.run()
            XCTFail("EOF must not produce a session")
        } catch let failure as SSTPSessionFailure {
            XCTAssertEqual(failure.stage, .http)
            XCTAssertTrue(failure.reason.contains("transport_closed"), failure.reason)
        }
    }
}
