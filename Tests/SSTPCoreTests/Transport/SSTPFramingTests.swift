// SSTPFramingTests.swift — W2-1. The byte-stream-to-packet boundary.
//
// This is where N2 lives: a length field read wrong desynchronises the stream and
// the peer goes silent forever, which looks identical to "the server is fine but
// nothing happens". Every case below has an accept/reject pair, because a test
// that only proves the good case cannot tell a strict framer from one that
// accepts everything.

import XCTest
@testable import SSTPCore

final class SSTPFramingTests: XCTestCase {

    // MARK: - HTTP response head

    func testStatusLineAndLeftoverAreSplitAtTheTerminator() throws {
        var parser = HTTPResponseHeadParser()
        let head = "HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551615\r\n\r\n"
        let firstPacket: [UInt8] = [0x10, 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00]
        try parser.feed(Array(head.utf8) + firstPacket)
        XCTAssertTrue(parser.isComplete)
        XCTAssertEqual(parser.statusCode, 200)
        XCTAssertEqual(parser.takeLeftover(), firstPacket,
                       "the first SSTP packet arrives in the same segment as the head; "
                       + "dropping it loses the peer's first control message")
        XCTAssertEqual(parser.takeLeftover(), [], "leftover must be taken exactly once")
    }

    func testHeadSplitAcrossManyChunksStillParses() throws {
        var parser = HTTPResponseHeadParser()
        let head = Array("HTTP/1.1 200 OK\r\nServer: SoftEther\r\n\r\n".utf8)
        for byte in head {
            XCTAssertFalse(parser.isComplete)
            try parser.feed([byte])
        }
        XCTAssertEqual(parser.statusCode, 200)
    }

    /// The terminator straddling a chunk boundary is the classic off-by-one.
    func testTerminatorStraddlingAChunkBoundary() throws {
        var parser = HTTPResponseHeadParser()
        try parser.feed(Array("HTTP/1.1 200 OK\r\n\r".utf8))
        XCTAssertFalse(parser.isComplete)
        try parser.feed(Array("\n".utf8) + [0xAA])
        XCTAssertEqual(parser.statusCode, 200)
        XCTAssertEqual(parser.takeLeftover(), [0xAA])
    }

    func testNonOKStatusIsReportedRatherThanTreatedAsSuccess() throws {
        var parser = HTTPResponseHeadParser()
        try parser.feed(Array("HTTP/1.1 503 Service Unavailable\r\n\r\n".utf8))
        XCTAssertEqual(parser.statusCode, 503)
    }

    func testMalformedStatusLineThrows() {
        var parser = HTTPResponseHeadParser()
        XCTAssertThrowsError(try parser.feed(Array("NOT-HTTP AT ALL\r\n\r\n".utf8))) { error in
            guard case .malformedHTTPStatusLine = error as? SSTPFramingError else {
                return XCTFail("expected malformedHTTPStatusLine, got \(error)")
            }
        }
    }

    /// Accept/reject pair on the head ceiling: one byte under is buffered, one
    /// byte over throws instead of growing without bound.
    func testHeadCeilingAcceptRejectPair() throws {
        var under = HTTPResponseHeadParser()
        XCTAssertNoThrow(try under.feed([UInt8](repeating: 0x41,
                                               count: HTTPResponseHeadParser.maxHeadBytes)))
        XCTAssertFalse(under.isComplete)

        var over = HTTPResponseHeadParser()
        XCTAssertThrowsError(try over.feed([UInt8](repeating: 0x41,
                                                  count: HTTPResponseHeadParser.maxHeadBytes + 1)))
    }

    // MARK: - SSTP packet framing

    func testTwoPacketsInOneChunkAreSplit() throws {
        let echoRequest = try SSTPControlPacket.echoRequest().encoded()
        let echoResponse = try SSTPControlPacket.echoResponse().encoded()
        var framer = SSTPPacketFramer()
        framer.feed(echoRequest + echoResponse)
        XCTAssertEqual(try framer.drain(), [echoRequest, echoResponse])
        XCTAssertEqual(framer.bufferedByteCount, 0)
    }

    func testOnePacketSplitByteByByteIsReassembled() throws {
        let ack = try SSTPControlPacket(messageType: .callConnectAck, attributes: [
            SSTPAttribute(id: .cryptoBindingRequest,
                          value: [0, 0, 0, 0x02] + [UInt8](repeating: 0x5A, count: 32)),
        ]).encoded()
        var framer = SSTPPacketFramer()
        for (index, byte) in ack.enumerated() {
            framer.feed([byte])
            if index < ack.count - 1 {
                XCTAssertNil(try framer.next(), "framed early at \(index + 1)/\(ack.count) octets")
            }
        }
        XCTAssertEqual(try framer.next(), ack)
    }

    func testTrailingPartialPacketIsHeldNotGuessed() throws {
        let echo = try SSTPControlPacket.echoRequest().encoded()
        var framer = SSTPPacketFramer()
        framer.feed(echo + Array(echo.prefix(3)))
        XCTAssertEqual(try framer.drain(), [echo])
        XCTAssertEqual(framer.bufferedByteCount, 3)
    }

    /// N2: a declared length under the 4-byte header cannot be advanced past, and
    /// 0x1000 is exactly what the 12-bit mask turns into 0. Fail closed.
    func testMaskedZeroLengthIsRejectedRatherThanSpinning() {
        for declared: UInt16 in [0x0000, 0x0003, 0x1000, 0x1002] {
            var framer = SSTPPacketFramer()
            framer.feed([0x10, 0x01, UInt8(declared >> 8), UInt8(declared & 0xFF),
                         0x00, 0x08, 0x00, 0x00])
            XCTAssertThrowsError(try framer.next(),
                                 "declared 0x\(String(declared, radix: 16)) must be rejected") { e in
                guard case .invalidDeclaredLength = e as? SSTPFramingError else {
                    return XCTFail("expected invalidDeclaredLength, got \(e)")
                }
            }
        }
        // The accept half of the pair: the smallest legal declared length frames.
        var ok = SSTPPacketFramer()
        ok.feed([0x10, 0x01, 0x00, 0x04])
        XCTAssertEqual(try? ok.next(), [0x10, 0x01, 0x00, 0x04])
    }

    /// The framer deliberately does NOT judge the version byte: `SSTPPacket.decode`
    /// owns that, so the state machine's ABORT-on-desync branch stays the one
    /// reachable path (and therefore stays tested).
    func testFramerDoesNotJudgeTheVersionByte() throws {
        var framer = SSTPPacketFramer()
        framer.feed([0xFF, 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00])
        let packet = try framer.next()
        XCTAssertEqual(packet?.first, 0xFF)
        XCTAssertThrowsError(try SSTPPacket.decode(packet ?? [])) { error in
            XCTAssertEqual(error as? SSTPCodecError, .unsupportedVersion(0xFF))
        }
    }

    /// The 12-bit mask means a framed packet can never exceed N1's ceiling, so the
    /// framer needs no separate ceiling check. Pinned so nobody adds one, and so
    /// nobody widens the mask.
    func testDeclaredLengthCanNeverExceedTheN1Ceiling() {
        for raw in stride(from: 0, through: 0xFFFF, by: 1) {
            let prefix: [UInt8] = [0x10, 0x01, UInt8(raw >> 8), UInt8(raw & 0xFF)]
            guard let declared = SSTPWire.declaredLength(of: prefix) else {
                return XCTFail("declaredLength returned nil for a 4-byte prefix")
            }
            XCTAssertLessThanOrEqual(declared, SSTPLimits.maxSSTPPacket)
        }
    }
}
