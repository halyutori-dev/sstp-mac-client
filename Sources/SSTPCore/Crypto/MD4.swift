// MD4.swift
//
// Pure-Swift MD4 (RFC 1320), implemented directly from the RFC text
// (fetched and read section-by-section: 3.1 padding, 3.2 length append,
// 3.3 initial buffer, 3.4 the three rounds' [abcd k s] operation tables).
// CryptoKit does not provide MD4 (it only ships SHA-1/SHA-2/SHA-3), and
// MS-CHAPv2's NtPasswordHash / HashNtPasswordHash both require it, so this
// is a from-scratch implementation, not a wrapper.
//
// Correctness is pinned in MD4Tests.swift against RFC 1320 Appendix A.5's
// own published test suite (independent of any MS-CHAP-specific vector).

import Foundation

public enum MD4 {

    /// Computes the MD4 digest of `message`, returning 16 bytes.
    public static func hash(_ message: [UInt8]) -> [UInt8] {
        var a: UInt32 = 0x6745_2301
        var b: UInt32 = 0xefcd_ab89
        var c: UInt32 = 0x98ba_dcfe
        var d: UInt32 = 0x1032_5476

        let padded = pad(message)

        // Process each 512-bit (16-word) block.
        var offset = 0
        while offset < padded.count {
            var x = [UInt32](repeating: 0, count: 16)
            for j in 0..<16 {
                let base = offset + j * 4
                x[j] = UInt32(padded[base])
                    | (UInt32(padded[base + 1]) << 8)
                    | (UInt32(padded[base + 2]) << 16)
                    | (UInt32(padded[base + 3]) << 24)
            }

            let aa = a, bb = b, cc = c, dd = d

            // Round 1: a = (a + F(b,c,d) + X[k]) <<< s
            let r1: [(Int, UInt32)] = [
                (0, 3), (1, 7), (2, 11), (3, 19),
                (4, 3), (5, 7), (6, 11), (7, 19),
                (8, 3), (9, 7), (10, 11), (11, 19),
                (12, 3), (13, 7), (14, 11), (15, 19),
            ]
            (a, b, c, d) = round(a, b, c, d, x, r1, f, addend: 0)

            // Round 2: a = (a + G(b,c,d) + X[k] + 0x5A827999) <<< s
            let r2: [(Int, UInt32)] = [
                (0, 3), (4, 5), (8, 9), (12, 13),
                (1, 3), (5, 5), (9, 9), (13, 13),
                (2, 3), (6, 5), (10, 9), (14, 13),
                (3, 3), (7, 5), (11, 9), (15, 13),
            ]
            (a, b, c, d) = round(a, b, c, d, x, r2, g, addend: 0x5A82_7999)

            // Round 3: a = (a + H(b,c,d) + X[k] + 0x6ED9EBA1) <<< s
            let r3: [(Int, UInt32)] = [
                (0, 3), (8, 9), (4, 11), (12, 15),
                (2, 3), (10, 9), (6, 11), (14, 15),
                (1, 3), (9, 9), (5, 11), (13, 15),
                (3, 3), (11, 9), (7, 11), (15, 15),
            ]
            (a, b, c, d) = round(a, b, c, d, x, r3, h, addend: 0x6ED9_EBA1)

            a = a &+ aa
            b = b &+ bb
            c = c &+ cc
            d = d &+ dd

            offset += 64
        }

        var out = [UInt8](repeating: 0, count: 16)
        writeLE(a, into: &out, at: 0)
        writeLE(b, into: &out, at: 4)
        writeLE(c, into: &out, at: 8)
        writeLE(d, into: &out, at: 12)
        return out
    }

    // MARK: - Round helper

    /// Applies one 16-operation round. `ops` gives (messageWordIndex, shift)
    /// for each of the 16 operations, in order.
    ///
    /// The RFC's own listing cycles the register-to-role assignment every
    /// 4 operations as [ABCD][DABC][CDAB][BCDA] (identical cycle in all
    /// three rounds; only k/s and F/G/H/addend differ per round). Verified
    /// by hand against all 16 entries of the RFC 1320 §3.4 Round 1 table:
    /// at step i (0-based within the 16), the register that plays role "a"
    /// is regs[aIndexForStep[i % 4]], where aIndexForStep = [A,D,C,B] i.e.
    /// [0,3,2,1] -- e.g. step 1 is literally "[DABC 1 7]", so the register
    /// playing "a" at step 1 is D (index 3), not B (which index%4 alone
    /// would wrongly give).
    private static let aIndexForStep = [0, 3, 2, 1]

    private static func round(
        _ a0: UInt32, _ b0: UInt32, _ c0: UInt32, _ d0: UInt32,
        _ x: [UInt32], _ ops: [(Int, UInt32)],
        _ fn: (UInt32, UInt32, UInt32) -> UInt32, addend: UInt32
    ) -> (UInt32, UInt32, UInt32, UInt32) {
        var regs = [a0, b0, c0, d0] // regs[0]=A, regs[1]=B, regs[2]=C, regs[3]=D (identities, not roles)
        for (i, op) in ops.enumerated() {
            let (k, s) = op
            let ai = aIndexForStep[i % 4]   // which register plays role "a" this step
            let bi = (ai + 1) % 4
            let ci = (ai + 2) % 4
            let di = (ai + 3) % 4
            let sum = regs[ai] &+ fn(regs[bi], regs[ci], regs[di]) &+ x[k] &+ addend
            regs[ai] = rotl(sum, s)
        }
        return (regs[0], regs[1], regs[2], regs[3])
    }

    private static func f(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
        (x & y) | (~x & z)
    }
    private static func g(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
        (x & y) | (x & z) | (y & z)
    }
    private static func h(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
        x ^ y ^ z
    }
    private static func rotl(_ x: UInt32, _ s: UInt32) -> UInt32 {
        (x << s) | (x >> (32 - s))
    }
    private static func writeLE(_ v: UInt32, into out: inout [UInt8], at offset: Int) {
        out[offset] = UInt8(v & 0xff)
        out[offset + 1] = UInt8((v >> 8) & 0xff)
        out[offset + 2] = UInt8((v >> 16) & 0xff)
        out[offset + 3] = UInt8((v >> 24) & 0xff)
    }

    /// RFC 1320 §3.1/3.2: append a single 1 bit (0x80 byte, since inputs
    /// here are always byte-aligned), then zero bytes until length % 64
    /// == 56, then the ORIGINAL bit-length as a 64-bit little-endian
    /// integer (low-order word first).
    private static func pad(_ message: [UInt8]) -> [UInt8] {
        var out = message
        let bitLength = UInt64(message.count) &* 8
        out.append(0x80)
        while out.count % 64 != 56 {
            out.append(0)
        }
        for i in 0..<8 {
            out.append(UInt8((bitLength >> (8 * UInt64(i))) & 0xff))
        }
        return out
    }
}
