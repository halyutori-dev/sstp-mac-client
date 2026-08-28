// DES.swift
//
// Pure-Swift single-block DES-ECB (FIPS 46-3), plus the MS-CHAP "7 raw
// bytes -> 8-byte odd-parity DES key" expansion that RFC 2759 §8.6
// describes in prose ("you will need to insert the parity bits
// yourself") without giving a bit-exact table.
//
// CryptoKit has no DES (by design -- it's a broken/legacy cipher), and
// RFC 2759's ChallengeResponse is defined in terms of it regardless, so
// this file hand-implements the classic Feistel network from the
// standard FIPS 46-3 tables (IP, PC-1, PC-2, E, S-boxes, P, FP). These
// tables are extremely well-known and did not come from a primary
// source fetched in this session -- see the top-level report for how
// their correctness is pinned instead (RFC 2759 §9.2 end-to-end vector
// + the §9.3 parity-only vector, verified by hand before being encoded
// as a test).
//
// Bit numbering follows the FIPS convention used by every published
// version of these tables: bit 1 is the most-significant bit of the
// first byte of the block being permuted. Every function below that
// takes a `table:` operates on BIT arrays (one UInt8, 0 or 1, per bit),
// never on raw byte arrays -- `bitsFromBytes`/`bytesFromBits` are the
// only conversion points, which keeps the 1-indexed FIPS tables usable
// verbatim with no risk of a bits-vs-bytes indexing mismatch.

import Foundation

enum DES {

    // MARK: - Public API

    /// Encrypts a single 8-byte block under a single 8-byte (56-bit +
    /// parity) DES key, ECB mode (i.e. just the raw block cipher).
    static func encryptBlock(key: [UInt8], block: [UInt8]) -> [UInt8] {
        precondition(key.count == 8 && block.count == 8)
        let roundKeys = keySchedule(bitsFromBytes(key))
        let permuted = permute(bitsFromBytes(block), table: ipTable)
        var l = Array(permuted[0..<32])
        var r = Array(permuted[32..<64])
        for round in 0..<16 {
            let newL = r
            let fr = feistel(r, roundKeys[round])
            let newR = xorBits(l, fr)
            l = newL
            r = newR
        }
        // FIPS 46-3: the preoutput block is R16 || L16 (the halves are
        // swapped one final time relative to the loop's own L/R naming).
        let preOutput = r + l
        return bytesFromBits(permute(preOutput, table: fpTable))
    }

    /// RFC 2759 §8.6 / §9.3: expands 7 raw bytes into an 8-byte DES key
    /// by inserting an odd-parity bit as the low bit of each output byte.
    /// Verified by hand against RFC 2759 §9.3's own worked example
    /// (PasswordHash -> two raw-7/parity-corrected-8 pairs) before being
    /// encoded as DESParityTests.swift.
    static func parityAdjust(_ seven: [UInt8]) -> [UInt8] {
        precondition(seven.count == 7)
        let bits = bitsFromBytes(seven) // 56 bits, MSB-first
        var out = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            let group = Array(bits[(i * 7)..<(i * 7 + 7)])
            var value: UInt8 = 0
            for b in group { value = (value << 1) | b }
            let ones = group.reduce(0) { $0 + Int($1) }
            let parity: UInt8 = (ones % 2 == 0) ? 1 : 0 // make total count odd
            out[i] = (value << 1) | parity
        }
        return out
    }

    // MARK: - Key schedule

    /// Produces the 16 48-bit round keys (each returned as 48 bits, one
    /// UInt8 per bit for simplicity) from the 64-bit (8-byte) key, given
    /// already as a bit array.
    private static func keySchedule(_ keyBits: [UInt8]) -> [[UInt8]] {
        precondition(keyBits.count == 64)
        let pc1 = permute(keyBits, table: pc1Table) // 56 bits
        var c = Array(pc1[0..<28])
        var d = Array(pc1[28..<56])
        var roundKeys: [[UInt8]] = []
        for shift in keyShiftSchedule {
            c = rotateLeft(c, by: shift)
            d = rotateLeft(d, by: shift)
            let cd = c + d // 56 bits
            roundKeys.append(permute(cd, table: pc2Table))
        }
        return roundKeys
    }

    private static let keyShiftSchedule = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]

    // MARK: - Feistel round function f(R, K) = P(S(E(R) xor K))

    private static func feistel(_ r: [UInt8], _ roundKey: [UInt8]) -> [UInt8] {
        let expanded = permute(r, table: eTable) // 32 -> 48 bits
        let x = xorBits(expanded, roundKey)      // 48 bits
        var sboxOut = [UInt8]()
        sboxOut.reserveCapacity(32)
        for box in 0..<8 {
            let chunk = Array(x[(box * 6)..<(box * 6 + 6)])
            let row = Int(chunk[0] << 1 | chunk[5])           // outer bits: row 0-3
            let col = Int(chunk[1] << 3 | chunk[2] << 2 | chunk[3] << 1 | chunk[4]) // inner 4 bits: col 0-15
            let value = sBoxes[box][row][col]
            for shift in stride(from: 3, through: 0, by: -1) {
                sboxOut.append(UInt8((value >> shift) & 1))
            }
        }
        return permute(sboxOut, table: pTable) // 32 bits
    }

    // MARK: - Bit-level helpers

    /// `table` entries are 1-indexed positions into `bits` (bit 1 = the
    /// first element of `bits`), matching FIPS 46-3 exactly so the
    /// published tables can be transcribed verbatim with no off-by-one
    /// translation. `bits` must already be a bit array, never raw bytes.
    private static func permute(_ bits: [UInt8], table: [Int]) -> [UInt8] {
        table.map { bits[$0 - 1] }
    }

    private static func xorBits(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        precondition(a.count == b.count)
        return zip(a, b).map { $0 ^ $1 }
    }

    private static func rotateLeft(_ bits: [UInt8], by n: Int) -> [UInt8] {
        Array(bits[n...] + bits[..<n])
    }

    private static func bitsFromBytes(_ bytes: [UInt8]) -> [UInt8] {
        var bits = [UInt8]()
        bits.reserveCapacity(bytes.count * 8)
        for byte in bytes {
            for shift in stride(from: 7, through: 0, by: -1) {
                bits.append((byte >> shift) & 1)
            }
        }
        return bits
    }

    private static func bytesFromBits(_ bits: [UInt8]) -> [UInt8] {
        precondition(bits.count % 8 == 0)
        var bytes = [UInt8]()
        bytes.reserveCapacity(bits.count / 8)
        var i = 0
        while i < bits.count {
            var v: UInt8 = 0
            for j in 0..<8 { v = (v << 1) | bits[i + j] }
            bytes.append(v)
            i += 8
        }
        return bytes
    }

    // MARK: - FIPS 46-3 tables

    private static let ipTable = [
        58, 50, 42, 34, 26, 18, 10, 2,
        60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6,
        64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1,
        59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5,
        63, 55, 47, 39, 31, 23, 15, 7,
    ]

    private static let fpTable = [
        40, 8, 48, 16, 56, 24, 64, 32,
        39, 7, 47, 15, 55, 23, 63, 31,
        38, 6, 46, 14, 54, 22, 62, 30,
        37, 5, 45, 13, 53, 21, 61, 29,
        36, 4, 44, 12, 52, 20, 60, 28,
        35, 3, 43, 11, 51, 19, 59, 27,
        34, 2, 42, 10, 50, 18, 58, 26,
        33, 1, 41, 9, 49, 17, 57, 25,
    ]

    private static let eTable = [
        32, 1, 2, 3, 4, 5,
        4, 5, 6, 7, 8, 9,
        8, 9, 10, 11, 12, 13,
        12, 13, 14, 15, 16, 17,
        16, 17, 18, 19, 20, 21,
        20, 21, 22, 23, 24, 25,
        24, 25, 26, 27, 28, 29,
        28, 29, 30, 31, 32, 1,
    ]

    private static let pTable = [
        16, 7, 20, 21,
        29, 12, 28, 17,
        1, 15, 23, 26,
        5, 18, 31, 10,
        2, 8, 24, 14,
        32, 27, 3, 9,
        19, 13, 30, 6,
        22, 11, 4, 25,
    ]

    private static let pc1Table = [
        57, 49, 41, 33, 25, 17, 9,
        1, 58, 50, 42, 34, 26, 18,
        10, 2, 59, 51, 43, 35, 27,
        19, 11, 3, 60, 52, 44, 36,
        63, 55, 47, 39, 31, 23, 15,
        7, 62, 54, 46, 38, 30, 22,
        14, 6, 61, 53, 45, 37, 29,
        21, 13, 5, 28, 20, 12, 4,
    ]

    private static let pc2Table = [
        14, 17, 11, 24, 1, 5,
        3, 28, 15, 6, 21, 10,
        23, 19, 12, 4, 26, 8,
        16, 7, 27, 20, 13, 2,
        41, 52, 31, 37, 47, 55,
        30, 40, 51, 45, 33, 48,
        44, 49, 39, 56, 34, 53,
        46, 42, 50, 36, 29, 32,
    ]

    private static let sBoxes: [[[Int]]] = [
        [ // S1
            [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7],
            [0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8],
            [4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0],
            [15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        ],
        [ // S2
            [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10],
            [3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5],
            [0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15],
            [13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        ],
        [ // S3
            [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8],
            [13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1],
            [13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7],
            [1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        ],
        [ // S4
            [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15],
            [13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9],
            [10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4],
            [3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        ],
        [ // S5
            [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9],
            [14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6],
            [4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14],
            [11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        ],
        [ // S6
            [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11],
            [10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8],
            [9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6],
            [4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        ],
        [ // S7
            [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1],
            [13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6],
            [1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2],
            [6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        ],
        [ // S8
            [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7],
            [1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2],
            [7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8],
            [2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
        ],
    ]
}
