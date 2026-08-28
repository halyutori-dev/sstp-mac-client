// RFC3079Tests.swift
//
// Pins MPPE.getMasterKey / MPPE.getAsymmetricStartKey against RFC 3079
// §3.5.3 "Sample 128-bit Key Derivation" -- fetched and read directly
// from rfc-editor.org/rfc/rfc3079.txt lines 798-836 (confirmed under the
// RFC's own §3 heading "Deriving Session Keys from MS-CHAP-2
// Credentials", not the older §2 MS-CHAP-v1 material).
//
// §3.5.3's own worked example explicitly calls
//   GetAsymmetricStartKey(MasterKey, MasterSendKey, 16, TRUE, TRUE)
// (rfc3079.txt line 535) -- i.e. isSend=true, isServer=true -- so that is
// exactly what testSendStartKey128 below calls; this test does not need
// to reason about which role the local machine plays.
//
// This vector uses the SAME PasswordHash/NTResponse as RFC2759Tests
// (password "clientPass", RFC 2759 §9.2's NT-Response), which is not a
// coincidence: RFC 3079's own worked examples reuse RFC 2759's example
// verbatim as their starting point.

import XCTest
@testable import SSTPCore

final class RFC3079Tests: XCTestCase {

    let ntResponse: [UInt8] = [
        0x82, 0x30, 0x9E, 0xCD, 0x8D, 0x70, 0x8B, 0x5E, 0xA0, 0x8F, 0xAA, 0x39,
        0x81, 0xCD, 0x83, 0x54, 0x42, 0x33, 0x11, 0x4A, 0x3D, 0x85, 0xD6, 0xDF,
    ]
    let passwordHashHash: [UInt8] = [
        0x41, 0xC0, 0x0C, 0x58, 0x4B, 0xD2, 0xD9, 0x1C, 0x40, 0x17, 0xA2, 0xA1, 0x2F, 0xA5, 0x9F, 0x3F,
    ]
    let expectedMasterKey: [UInt8] = [
        0xFD, 0xEC, 0xE3, 0x71, 0x7A, 0x8C, 0x83, 0x8C, 0xB3, 0x88, 0xE5, 0x27, 0xAE, 0x3C, 0xDD, 0x31,
    ]
    let expectedSendStartKey128: [UInt8] = [
        0x8B, 0x7C, 0xDC, 0x14, 0x9B, 0x99, 0x3A, 0x1B, 0xA1, 0x18, 0xCB, 0x15, 0x3F, 0x56, 0xDC, 0xCB,
    ]

    func testGetMasterKey() {
        let master = MPPE.getMasterKey(passwordHashHash: passwordHashHash, ntResponse: ntResponse)
        XCTAssertEqual(master, expectedMasterKey)
    }

    func testSendStartKey128() {
        // RFC's own worked example: IsSend=TRUE, IsServer=TRUE (rfc3079.txt line 535).
        let startKey = MPPE.getAsymmetricStartKey(
            masterKey: expectedMasterKey, sessionKeyLength: 16, isSend: true, isServer: true)
        XCTAssertEqual(startKey, expectedSendStartKey128)
    }

    /// §3.5.1/3.5.2 both publish an 8-byte "SendStartKey40"/"SendStartKey56"
    /// that is byte-identical to the first 8 bytes of SendStartKey128 above
    /// (all three are simple length-truncations of the same 20-byte SHA1
    /// digest -- GetAsymmetricStartKey's `MoveMemory(SessionKey, Digest,
    /// SessionKeyLength)` is a pure prefix-take, so this must hold
    /// regardless of the historical 40-/56-bit "effective key length"
    /// convention, which affects only how those shorter keys get consumed
    /// by RC4, not this derivation step). This is a structural corollary
    /// of testSendStartKey128, included as an explicit cross-check of the
    /// prefix relationship rather than a separately-sourced vector.
    func testStartKeyIsAPrefixOfTheLongerDerivation() {
        let startKey40 = MPPE.getAsymmetricStartKey(
            masterKey: expectedMasterKey, sessionKeyLength: 8, isSend: true, isServer: true)
        XCTAssertEqual(startKey40, Array(expectedSendStartKey128.prefix(8)))
    }
}
