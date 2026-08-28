// PPPOptionTests.swift — W1-4.
//
// FIXTURE PROVENANCE: (c) reference implementation
// Tree:  sstp-client 1.0.20 (GPL-2.0, outside repo — D11)
//        digest b28df8f0ede7657835188d737e5801da9bdf087055928a544e77fe9980049b2d
//        (docs/reference-trees.md; digest reproduced 2026-08-29)
// Cite:  src/sstp-fcs.c:205-210 — the 28-byte PPP frame that file carries as its
//        own `__SSTP_UNIT_TEST_FCS` vector.
// These are NUMERIC TEST VECTORS, not code. See W0-6 and open input I8.
//
//     0xff, 0x03, 0xc0, 0x21, 0x01, 0x01, 0x00, 0x18, 0x01, 0x04,
//     0x05, 0x78, 0x02, 0x06, 0x00, 0x00, 0x00, 0x00, 0x05, 0x06,
//     0x37, 0x67, 0x24, 0xc2, 0x07, 0x02, 0x08, 0x02
//
// It decodes as: PPP envelope FF 03 / proto C021 (LCP), LCP Configure-Request,
// identifier 1, length 0x0018 = 24, then six options:
//   01 04 05 78          MRU = 0x0578 = 1400
//   02 06 00 00 00 00    Async-Control-Character-Map = 0x00000000
//   05 06 37 67 24 c2    Magic-Number = 0x376724C2
//   07 02                Protocol-Field-Compression
//   08 02                Address-and-Control-Field-Compression
//
// The HDLC / FCS byte strings below are NOT read out of that source. They are the
// stdout of the same file COMPILED UNMODIFIED (src/sstp-fcs.c sha256
// f0794bca90765d94676a333d9210977559f2b75fbf44847f9fd443e70b9ce787) and RUN on
// this machine (Apple clang, arm64, macOS 26.5) through a harness that only calls
// its public API `sstp_frame_check` / `sstp_frame_encode` / `sstp_frame_decode`.
// Harness, shim headers and the exact commands are kept outside the repo at
//   sstp-reference-trees/harnesses/fcs-parity/   (see its README.md)
// so the numbers can be re-derived rather than trusted. Output on 2026-08-29:
//
//   PPPINITFCS16=ffff PPPGOODFCS16=f0b8
//   fcs_over_golden=3c3f
//   fcs_xor_init=c3c0
//   hdlc_encoded(52)=7eff7d23c0217d217d217d207d387d217d247d25787d227d267d207d20
//                    7d207d207d257d26376724c27d277d227d287d22c0c37e
//   hdlc_decoded(28)=ff03c02101010018010405780206000000000506376724c207020802
//   roundtrip_identical=1
//   hdlc_encoded_escape(14)=7e7d5e7d5d7d207d3f20ffb2817e
//   fcs_over_escape=7e4d
//
// Preference order (a) > (b) > (c) applied: `PPPINITFCS16` / `PPPGOODFCS16` and
// the "data + transmitted FCS re-checks to PPPGOODFCS16" property are pinned as
// (a) RFC 1662 §C.2, not as (c). Only the values with no published equivalent —
// the HDLC-framed byte strings and the two raw FCS values — stay (c). The FCS
// table itself is DERIVED in PPPHDLC.swift from RFC 1662's polynomial rather than
// copied, so this file pins behaviour, not the reference's data.
//
// Everything else in this file is marked FIXTURE INPUT where it applies.

import XCTest
@testable import SSTPCore

final class PPPOptionTests: XCTestCase {

    /// (c) src/sstp-fcs.c:207-209, verbatim. See the file header for tree digest.
    static let goldenFrame = bytes("ff03c021 01010018 01040578 020600000000 0506376724c2 0702 0802")

    // MARK: - The golden decode

    func testGoldenFrame_isTheReferenceVector() {
        // Guards the fixture itself: 28 bytes, and the length field agrees.
        XCTAssertEqual(Self.goldenFrame.count, 28)
        XCTAssertEqual(Int(Self.goldenFrame[6]) << 8 | Int(Self.goldenFrame[7]), 24)
    }

    func testGoldenFrame_decodesIntoTheSixOptions() throws {
        let (proto, lcpBytes) = try PPPFramer.sstp.decode(Self.goldenFrame)
        XCTAssertEqual(proto, .lcp)

        let packet = try LCPPacket.decode(lcpBytes)
        guard case .configure(let code, let identifier, let options) = packet else {
            return XCTFail("expected a configure packet, got \(packet)")
        }
        XCTAssertEqual(code, .configureRequest)
        XCTAssertEqual(identifier, 1)
        XCTAssertEqual(options, [
            .mru(1400),
            .asyncControlCharacterMap(0x0000_0000),
            .magicNumber(0x3767_24C2),
            .protocolFieldCompression,
            .addressAndControlFieldCompression,
        ])
    }

    func testGoldenFrame_reEncodesToIdenticalBytes() throws {
        let (proto, lcpBytes) = try PPPFramer.sstp.decode(Self.goldenFrame)
        let packet = try LCPPacket.decode(lcpBytes)
        let reEncoded = try PPPFramer.sstp.encode(proto, payload: packet.encoded())
        XCTAssertEqual(hex(reEncoded), hex(Self.goldenFrame))
    }

    /// The TLV codec on its own, below the LCP semantics layer.
    func testOptionTLVCodec_roundTripsRawTLVs() throws {
        let optionBytes = Array(Self.goldenFrame[8...])
        let tlvs = try PPPOptionCodec.decode(optionBytes)
        XCTAssertEqual(tlvs.map(\.type), [1, 2, 5, 7, 8])
        XCTAssertEqual(tlvs.map(\.value.count), [2, 4, 4, 0, 0])
        XCTAssertEqual(hex(PPPOptionCodec.encode(tlvs)), hex(optionBytes))
    }

    /// Parity with the frozen seam: LCPPacket must not re-derive the
    /// code/identifier/length arithmetic that PPPControlHeader already owns.
    ///
    /// FIXTURE INPUT (not an oracle): the frames below. The oracle is the frozen
    /// PPPControlHeader itself — the assertion is that the two decoders agree,
    /// not that any particular byte string is correct.
    ///
    /// Note the `code != identifier` cases. The (c) golden frame happens to carry
    /// code 1 AND identifier 1, so on its own it cannot tell the two fields
    /// apart: a decoder that read the identifier out of the code's octet passed.
    func testLCPPacketDecode_agreesWithTheFrozenControlHeader() throws {
        let (_, goldenLCP) = try PPPFramer.sstp.decode(Self.goldenFrame)
        let cases: [(name: String, bytes: [UInt8], trailing: Int)] = [
            ("golden ConfReq (code 1, id 1)", goldenLCP, 0),
            // Configure-Ack, code 2, identifier 0x5A -> code != identifier
            ("ConfAck code 2 id 0x5a", bytes("025a 0008 01040578"), 0),
            // Terminate-Request, code 5, identifier 0x91
            ("TermReq code 5 id 0x91", bytes("0591 0004"), 0),
            // Echo-Reply, code 10, identifier 3, with two octets of padding beyond
            // the Length field (RFC 1661 §5.1: padding, ignored on reception)
            ("EchoReply with padding", bytes("0a03 0008 11223344" + "eeff"), 2),
        ]
        var checked = 0
        for c in cases {
            let header = try PPPControlHeader.decode(c.bytes)
            let packet = try LCPPacket.decode(c.bytes)
            XCTAssertEqual(packet.code, header.code, c.name)
            XCTAssertEqual(packet.identifier, header.identifier, c.name)
            XCTAssertEqual(hex(packet.encoded()), hex(header.encoded()), c.name)
            XCTAssertEqual(hex(packet.encoded()),
                           hex(Array(c.bytes.dropLast(c.trailing))), c.name)
            checked += 1
        }
        XCTAssertEqual(checked, 4)
        // and at least one case really does distinguish the two octets
        XCTAssertTrue(cases.contains { $0.bytes[0] != $0.bytes[1] },
                      "no case has code != identifier; the pin cannot see a swap")
    }

    // MARK: - Envelope tolerance (N4)

    func testReceive_acceptsFrameWithoutAddressAndControl() throws {
        // FIXTURE INPUT (not an oracle): the (c) golden frame with its leading
        // FF 03 removed, standing in for a peer that uses ACFC. The oracle is
        // the same src/sstp-fcs.c:205-210 vector plus RFC 1662 §3.1.
        let noFF03 = Array(Self.goldenFrame[2...])
        XCTAssertEqual(noFF03.count, 26)
        let (proto, lcpBytes) = try PPPFramer.sstp.decode(noFF03)
        XCTAssertEqual(proto, .lcp)
        let packet = try LCPPacket.decode(lcpBytes)
        guard case .configure(_, _, let options) = packet else { return XCTFail("not configure") }
        XCTAssertEqual(options.first, .mru(1400))
    }

    func testSend_alwaysEmitsAddressAndControl() throws {
        let frame = try PPPFramer.sstp.encode(.lcp, payload: [0x01, 0x01, 0x00, 0x04])
        XCTAssertEqual(frame[0], 0xFF)
        XCTAssertEqual(frame[1], 0x03)
        XCTAssertEqual(hex(frame), "ff03c02101010004")
    }

    // MARK: - N1 length ceiling

    func testEncode_overMaxPPPFrame_throws() {
        // 4091 = FF 03 + proto + payload, so the largest legal payload is 4087.
        let tooBig = [UInt8](repeating: 0, count: SSTPLimits.maxPPPFrame - 4 + 1)
        XCTAssertThrowsError(try PPPFramer.sstp.encode(.lcp, payload: tooBig)) { error in
            XCTAssertEqual(error as? PPPEnvelopeError, .tooLong(SSTPLimits.maxPPPFrame + 1))
        }
        // and the boundary itself is legal
        let exact = [UInt8](repeating: 0, count: SSTPLimits.maxPPPFrame - 4)
        XCTAssertNoThrow(try PPPFramer.sstp.encode(.lcp, payload: exact))
    }

    func testDecode_overMaxPPPFrame_throws() {
        let tooBig = bytes("ff03c021") + [UInt8](repeating: 0, count: SSTPLimits.maxPPPFrame - 3)
        XCTAssertEqual(tooBig.count, SSTPLimits.maxPPPFrame + 1)
        XCTAssertThrowsError(try PPPFramer.sstp.decode(tooBig)) { error in
            XCTAssertEqual(error as? PPPEnvelopeError, .tooLong(SSTPLimits.maxPPPFrame + 1))
        }
    }

    // MARK: - Malformed options are rejectable, not silently reinterpreted

    func testMalformedKnownOption_surfacesAsUnrecognized() throws {
        // FIXTURE INPUT (not an oracle): option type 1 (MRU) with a 3-byte value.
        // The oracle is RFC 1661 §6.1, which fixes the MRU option's length at 4.
        let tlvs = try PPPOptionCodec.decode(bytes("0105 aabbcc"))
        XCTAssertEqual(tlvs.count, 1)
        let option = LCPOption(tlvs[0])
        XCTAssertEqual(option, .unrecognized(PPPOption(type: 1, value: bytes("aabbcc"))))
        // and it still re-encodes byte-for-byte, so we can Configure-Reject it verbatim
        XCTAssertEqual(hex(option.tlv.encoded()), "0105aabbcc")
    }

    func testOptionCodec_rejectsUnderlongAndTruncated() {
        // length field < 2 would make the decoder loop forever if unguarded
        XCTAssertThrowsError(try PPPOptionCodec.decode(bytes("0101"))) { error in
            XCTAssertEqual(error as? PPPOptionError, .badLength(type: 1, length: 1, offset: 0))
        }
        XCTAssertThrowsError(try PPPOptionCodec.decode(bytes("0104 05"))) { error in
            XCTAssertEqual(error as? PPPOptionError, .truncatedValue(type: 1, need: 4, have: 3))
        }
        XCTAssertThrowsError(try PPPOptionCodec.decode(bytes("01"))) { error in
            XCTAssertEqual(error as? PPPOptionError, .truncatedHeader(offset: 0))
        }
    }

    // MARK: - Every LCP option type this lane must encode

    func testAllSixOptionTypes_roundTrip() throws {
        let all: [LCPOption] = [
            .mru(1400),
            .asyncControlCharacterMap(0xFFFF_FFFF),
            .authenticationProtocol(protocol: 0xC223, data: [0x81]),
            .magicNumber(0xDEAD_BEEF),
            .protocolFieldCompression,
            .addressAndControlFieldCompression,
        ]
        let expected = "01040578"        // MRU 1400
            + "0206ffffffff"             // ACCM
            + "0305c22381"               // Auth-Protocol CHAP / MS-CHAPv2
            + "0506deadbeef"             // Magic-Number
            + "0702"                     // PFC
            + "0802"                     // ACFC
        XCTAssertEqual(hex(PPPOptionCodec.encode(all.map(\.tlv))), expected)
        let back = try PPPOptionCodec.decode(PPPOptionCodec.encode(all.map(\.tlv))).map(LCPOption.init)
        XCTAssertEqual(back, all)
        XCTAssertEqual(LCPOptionType.allCases.map(\.rawValue), [1, 2, 3, 5, 7, 8])
    }

    // MARK: - HDLC / FCS-16: secondary path only (N4)

    func testFCS16_constants_matchRFC1662() {
        XCTAssertEqual(PPPFCS16.initial, 0xFFFF)   // PPPINITFCS16
        XCTAssertEqual(PPPFCS16.good, 0xF0B8)      // PPPGOODFCS16
    }

    /// (c) values printed by the compiled reference; the table itself is derived
    /// from RFC 1662's polynomial (0x8408) rather than copied.
    func testFCS16_matchesCReferenceOutput() {
        XCTAssertEqual(PPPFCS16.checksum(Self.goldenFrame), 0x3C3F)          // fcs_over_golden
        XCTAssertEqual(PPPFCS16.checksum(Self.goldenFrame) ^ PPPFCS16.initial, 0xC3C0) // fcs_xor_init
        XCTAssertEqual(PPPFCS16.checksum(bytes("7e7d001f20ff")), 0x7E4D)     // fcs_over_escape
        // RFC 1662 §C.2: data + transmitted FCS re-checks to PPPGOODFCS16.
        let onWire = PPPFCS16.checksum(Self.goldenFrame) ^ PPPFCS16.initial
        let withFCS = Self.goldenFrame + [UInt8(onWire & 0xFF), UInt8(onWire >> 8)]
        XCTAssertEqual(PPPFCS16.checksum(withFCS), PPPFCS16.good)
    }

    func testHDLC_encode_matchesCReferenceByteForByte() {
        XCTAssertEqual(hex(PPPHDLC.encode(Self.goldenFrame)),
                       "7eff7d23c0217d217d217d207d387d217d247d25787d227d267d207d20"
                       + "7d207d207d257d26376724c27d277d227d287d22c0c37e")
        XCTAssertEqual(hex(PPPHDLC.encode(bytes("7e7d001f20ff"))),
                       "7e7d5e7d5d7d207d3f20ffb2817e")
    }

    func testHDLC_decode_recoversTheGolden() throws {
        let framed = PPPHDLC.encode(Self.goldenFrame)
        XCTAssertEqual(hex(try PPPHDLC.decode(framed)), hex(Self.goldenFrame))
    }

    func testHDLC_decode_rejectsBadFCS() {
        var framed = PPPHDLC.encode(Self.goldenFrame)
        framed[framed.count - 2] ^= 0x01          // corrupt the FCS
        XCTAssertThrowsError(try PPPHDLC.decode(framed)) { error in
            XCTAssertEqual(error as? PPPHDLCError, .badFCS)
        }
    }

    // MARK: - The pin that matters (PLAN W1-4): the SSTP send path is raw, never HDLC

    func testSSTPSendPath_neverProducesHDLCFraming() throws {
        // Structural: PPPFramer has no HDLC mode at all, so this cannot be
        // configured wrong at a call site. Behavioural check over a payload that
        // WOULD need escaping if HDLC were applied.
        let payload = bytes("01 01 00 08 7e 7d 00 03")
        let frame = try PPPFramer.sstp.encode(.lcp, payload: payload)
        XCTAssertEqual(hex(frame), "ff03c02101010008" + "7e7d0003")
        XCTAssertNotEqual(frame.first, PPPHDLC.flag)
        XCTAssertNotEqual(frame.last, PPPHDLC.flag)
        // The raw frame carries no FCS, so HDLC decoding it must fail.
        XCTAssertThrowsError(try PPPHDLC.decode(frame))
        // And the escapable bytes survive untouched.
        XCTAssertEqual(Array(frame.suffix(4)), bytes("7e7d0003"))
    }

    /// Source-grep pin: no production code calls the HDLC encoder. It exists only
    /// for receive tolerance and for parity against sstp-fcs.c.
    func testNoProductionCallSiteEncodesHDLC() throws {
        let files = try swiftSourceFiles()
        var offenders: [String] = []
        for url in files where url.lastPathComponent != "PPPHDLC.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("PPPHDLC.encode") { offenders.append(url.lastPathComponent) }
        }
        XCTAssertEqual(offenders, [], "HDLC framing must never be on the SSTP send path")
    }
}
