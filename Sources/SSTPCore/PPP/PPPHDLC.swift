// PPPHDLC.swift — W1-4, SECONDARY path only.
//
// N4 (confirmed against primary sources): the PPP carried inside SSTP data
// packets is NOT HDLC-framed and carries NO FCS. The default send path is
// therefore raw (`PPPFramer`, which has no HDLC mode at all — see the pin in
// PPPOptionTests.testNoProductionCallSiteEncodesHDLC).
//
// This file exists for exactly two reasons:
//   1. receive tolerance, if some peer or intermediary ever hands us an
//      HDLC-framed frame we would otherwise silently misparse;
//   2. parity against `sstp-client-1.0.20/src/sstp-fcs.c`, which is the only
//      primary source on disk for the FCS-16 arithmetic.
//
// `PPPHDLC.encode` must never be called from production code.

import Foundation

/// FCS-16 per RFC 1662 §C.2.
///
/// The lookup table is DERIVED here from the RFC 1662 polynomial (0x8408, the
/// reversed representation of x^16 + x^12 + x^5 + 1). It is deliberately not
/// copied from the GPL reference's `fcstab`; the reference's *output* is the
/// oracle instead (PLAN §0.1 C11: numbers-as-test-vectors, not code).
public enum PPPFCS16 {
    /// PPPINITFCS16 (RFC 1662 §C.2).
    public static let initial: UInt16 = 0xFFFF
    /// PPPGOODFCS16 (RFC 1662 §C.2): the value a good frame re-checks to once
    /// its transmitted FCS is included.
    public static let good: UInt16 = 0xF0B8

    private static let polynomial: UInt16 = 0x8408

    private static let table: [UInt16] = {
        (0..<256).map { byte -> UInt16 in
            var v = UInt16(byte)
            for _ in 0..<8 {
                v = (v & 1) != 0 ? (v >> 1) ^ polynomial : (v >> 1)
            }
            return v
        }
    }()

    /// Incremental update, matching `sstp_frame_check(fcs, cp, len)`.
    public static func update<C: Collection>(_ fcs: UInt16, _ bytes: C) -> UInt16
    where C.Element == UInt8 {
        var f = fcs
        for c in bytes {
            f = (f >> 8) ^ table[Int((f ^ UInt16(c)) & 0xFF)]
        }
        return f
    }

    /// FCS over `bytes`, starting from PPPINITFCS16.
    public static func checksum<C: Collection>(_ bytes: C) -> UInt16 where C.Element == UInt8 {
        update(initial, bytes)
    }

    /// The two octets a transmitter appends, low byte first (RFC 1662 §3.1).
    public static func transmitted<C: Collection>(over bytes: C) -> [UInt8]
    where C.Element == UInt8 {
        let fcs = checksum(bytes) ^ initial
        return [UInt8(fcs & 0xFF), UInt8(fcs >> 8)]
    }
}

public enum PPPHDLCError: Error, Equatable {
    /// No 0x7E delimiter found — this is almost certainly a raw frame.
    case noFrameDelimiter
    /// Fewer bytes than an FCS.
    case tooShort(Int)
    /// An escape octet with nothing after it.
    case danglingEscape
    case badFCS
    case tooLong(Int)
}

/// RFC 1662 §4.2 asynchronous framing, and the exact escaping rule the C
/// reference implements (`sstp-fcs.c:168-176`: escape anything below 0x20, plus
/// the flag and the escape octet itself).
public enum PPPHDLC {
    public static let flag: UInt8 = 0x7E
    public static let escape: UInt8 = 0x7D
    public static let transparency: UInt8 = 0x20

    /// PARITY / TEST ONLY. The SSTP send path never HDLC-frames anything (N4).
    public static func encode(_ payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [flag]
        out.reserveCapacity(payload.count * 2 + 4)
        for c in payload + PPPFCS16.transmitted(over: payload) {
            if c < transparency || c == flag || c == escape {
                out.append(escape)
                out.append(c ^ transparency)
            } else {
                out.append(c)
            }
        }
        out.append(flag)
        return out
    }

    /// Receive tolerance: unwrap one HDLC frame and verify its FCS.
    /// Returns the payload with the FCS stripped.
    public static func decode(_ frame: [UInt8]) throws -> [UInt8] {
        guard frame.count <= SSTPLimits.maxSSTPPacket else {
            throw PPPHDLCError.tooLong(frame.count)
        }
        guard let start = frame.firstIndex(of: flag) else { throw PPPHDLCError.noFrameDelimiter }
        var i = start
        while i < frame.count, frame[i] == flag { i += 1 }
        var body: [UInt8] = []
        var closed = false
        while i < frame.count {
            let c = frame[i]
            if c == flag { closed = true; break }
            if c == escape {
                guard i + 1 < frame.count, frame[i + 1] != flag else {
                    throw PPPHDLCError.danglingEscape
                }
                body.append(frame[i + 1] ^ transparency)
                i += 2
                continue
            }
            body.append(c)
            i += 1
        }
        guard closed else { throw PPPHDLCError.noFrameDelimiter }
        guard body.count >= 4 else { throw PPPHDLCError.tooShort(body.count) }
        guard PPPFCS16.checksum(body) == PPPFCS16.good else { throw PPPHDLCError.badFCS }
        return Array(body.dropLast(2))
    }
}
