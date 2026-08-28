// CReferenceParityTests.swift
//
// Implementation-parity check against the REAL, UNMODIFIED sstp-client
// 1.0.20 C reference (sstp-chap.c's sstp_chap_mppe_get, GPL-2.0-or-later,
// not reproduced or linked here -- read-only reference). That file is
// compiled and RUN as-is (no edits) via a separate harness.c that only
// calls its public API; see the top-level report for the exact commands
// and full harness.c listing. The expected values below are the actual
// stdout of that run on this machine (Apple clang 21.0.0 / OpenSSL 1.1.1
// via Homebrew, arm64, macOS 26.5.1), not values re-derived by hand.
//
// Two independent inputs are checked:
//  1. The password "DukeNuke3D" case, which is sstp-chap.c's OWN embedded
//     self-test (compiled with -D__SSTP_UNIT_TEST_CHAP=1 and run
//     separately too -- see CReferenceSelfTestSanityTests below -- to
//     confirm the harness's log-symbol stubs don't change behavior).
//  2. The password "clientPass" / RFC 2759 §9.2 NT-Response case, which
//     lets the SAME C code be cross-checked against RFC 3079 §3.5.3's
//     published SendStartKey128 too (see RFC3079Tests.testSendStartKey128)
//     -- i.e. this is a three-way agreement (RFC text, compiled C,
//     this Swift code), not just a two-way one.

import XCTest
@testable import SSTPCore

final class CReferenceParityTests: XCTestCase {

    func testMppeKeys_DukeNuke3D_matchesCReference() {
        let ntResponse: [UInt8] = [
            0x85, 0x9a, 0x0c, 0x0e, 0xce, 0x47, 0x4d, 0xf2,
            0x0d, 0x0a, 0xe8, 0x31, 0xac, 0x3a, 0xe3, 0xd2,
            0x4f, 0x82, 0x6e, 0x93, 0x67, 0x9e, 0x36, 0xbc,
        ]
        // W1-7a: the C reference's own embedded self-test password, run through the
        // production secret boundary to get the NT hash the API now takes.
        let ntHash = MSCHAPv2.ntPasswordHash(SecretBytes(utf8Of: "DukeNuke3D"))
        let keys = MPPE.getMppeKeys(ntHash: ntHash, ntResponse: ntResponse, isServer: false)

        // Actual bytes printed by the compiled C reference (harness.c run):
        //   mppe_send_key = 000BC1DEA2CB8516BC77F552B9EC5A03
        //   mppe_recv_key = 93D92706F513A2EA50F8CD9469573CDB
        // (these are also sstp-chap.c's own embedded cmp1/cmp2 literals,
        // which the compiled binary's memcmp() independently confirmed
        // against real OpenSSL MD4+SHA1 output before this Swift test
        // was written.)
        let expectedSend: [UInt8] = [
            0x00, 0x0B, 0xC1, 0xDE, 0xA2, 0xCB, 0x85, 0x16, 0xBC, 0x77, 0xF5, 0x52, 0xB9, 0xEC, 0x5A, 0x03,
        ]
        let expectedRecv: [UInt8] = [
            0x93, 0xD9, 0x27, 0x06, 0xF5, 0x13, 0xA2, 0xEA, 0x50, 0xF8, 0xCD, 0x94, 0x69, 0x57, 0x3C, 0xDB,
        ]
        XCTAssertEqual(keys.sendKey, expectedSend)
        XCTAssertEqual(keys.recvKey, expectedRecv)
    }

    func testMppeKeys_clientPass_matchesCReferenceAndRFC3079() {
        let ntResponse: [UInt8] = [
            0x82, 0x30, 0x9E, 0xCD, 0x8D, 0x70, 0x8B, 0x5E, 0xA0, 0x8F, 0xAA, 0x39,
            0x81, 0xCD, 0x83, 0x54, 0x42, 0x33, 0x11, 0x4A, 0x3D, 0x85, 0xD6, 0xDF,
        ]
        // W1-7a: RFC 2759 §9.2's own password, run through the production secret
        // boundary to get the NT hash the API now takes.
        let ntHash = MSCHAPv2.ntPasswordHash(SecretBytes(utf8Of: "clientPass"))
        let keys = MPPE.getMppeKeys(ntHash: ntHash, ntResponse: ntResponse, isServer: false)

        // Actual bytes printed by the compiled C reference (harness.c run):
        //   mppe_send_key = D5F0E9521E3EA9589645E86051C82226
        //   mppe_recv_key = 8B7CDC149B993A1BA118CB153F56DCCB
        let expectedSend: [UInt8] = [
            0xD5, 0xF0, 0xE9, 0x52, 0x1E, 0x3E, 0xA9, 0x58, 0x96, 0x45, 0xE8, 0x60, 0x51, 0xC8, 0x22, 0x26,
        ]
        let expectedRecv: [UInt8] = [
            0x8B, 0x7C, 0xDC, 0x14, 0x9B, 0x99, 0x3A, 0x1B, 0xA1, 0x18, 0xCB, 0x15, 0x3F, 0x56, 0xDC, 0xCB,
        ]
        XCTAssertEqual(keys.sendKey, expectedSend)
        XCTAssertEqual(keys.recvKey, expectedRecv)

        // recvKey (client, IsSend=false,IsServer=false -> Magic3) lands on
        // the same Magic3 branch as RFC 3079 §3.5.3's own worked example
        // (IsSend=true,IsServer=true -> Magic3), so it must equal
        // SendStartKey128 exactly -- tying this test to RFC3079Tests.
        let expectedFromRFC3079: [UInt8] = [
            0x8B, 0x7C, 0xDC, 0x14, 0x9B, 0x99, 0x3A, 0x1B, 0xA1, 0x18, 0xCB, 0x15, 0x3F, 0x56, 0xDC, 0xCB,
        ]
        XCTAssertEqual(keys.recvKey, expectedFromRFC3079)
    }
}
