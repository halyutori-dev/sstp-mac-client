// RFC2759Tests.swift
//
// Pins MSCHAPv2 (and, indirectly, DES) against RFC 2759 §9.2 "Hash
// Example" and §9.3 "Example of DES Key Generation" -- fetched and read
// directly from rfc-editor.org/rfc/rfc2759.txt (not from the WebFetch
// paraphrase; the exact byte values below were confirmed by reading the
// raw RFC text at lines 871-939).
//
// These are the ONLY oracle for NtPasswordHash / ChallengeHash /
// GenerateNTResponse / GenerateAuthenticatorResponse: sstp-client's own
// C code does not implement MS-CHAPv2 itself (it snoops an
// already-computed NT-Response out of pppd), so there is no C-reference
// parity check possible for this file's assertions -- only these
// published spec vectors.

import XCTest
@testable import SSTPCore

final class RFC2759Tests: XCTestCase {

    // RFC 2759 §9.2 "Hash Example": UserName "User", Password "clientPass".
    let userName: [UInt8] = [0x55, 0x73, 0x65, 0x72] // "User"

    // W1-7a: the RFC's own example password, restated as the input shape the
    // production API now takes. It is deliberately fed through the REAL secret
    // boundary (`MSCHAPv2.ntPasswordHash(_ secret: borrowing SecretBytes)`) so
    // these vectors keep exercising the production path rather than a
    // hand-transcribed NT hash. The expected values below are unchanged.
    static let rfcExamplePassword = "clientPass"
    var ntHashOfExamplePassword: NTHash {
        MSCHAPv2.ntPasswordHash(SecretBytes(utf8Of: Self.rfcExamplePassword))
    }

    let authenticatorChallenge: [UInt8] = [
        0x5B, 0x5D, 0x7C, 0x7D, 0x7B, 0x3F, 0x2F, 0x3E, 0x3C, 0x2C, 0x60, 0x21, 0x32, 0x26, 0x26, 0x28,
    ]
    let peerChallenge: [UInt8] = [
        0x21, 0x40, 0x23, 0x24, 0x25, 0x5E, 0x26, 0x2A, 0x28, 0x29, 0x5F, 0x2B, 0x3A, 0x33, 0x7C, 0x7E,
    ]
    let expectedChallenge: [UInt8] = [0xD0, 0x2E, 0x43, 0x86, 0xBC, 0xE9, 0x12, 0x26] // 8-octet Challenge
    let expectedPasswordHash: [UInt8] = [
        0x44, 0xEB, 0xBA, 0x8D, 0x53, 0x12, 0xB8, 0xD6, 0x11, 0x47, 0x44, 0x11, 0xF5, 0x69, 0x89, 0xAE,
    ]
    let expectedNTResponse: [UInt8] = [
        0x82, 0x30, 0x9E, 0xCD, 0x8D, 0x70, 0x8B, 0x5E, 0xA0, 0x8F, 0xAA, 0x39,
        0x81, 0xCD, 0x83, 0x54, 0x42, 0x33, 0x11, 0x4A, 0x3D, 0x85, 0xD6, 0xDF,
    ]
    let expectedPasswordHashHash: [UInt8] = [
        0x41, 0xC0, 0x0C, 0x58, 0x4B, 0xD2, 0xD9, 0x1C, 0x40, 0x17, 0xA2, 0xA1, 0x2F, 0xA5, 0x9F, 0x3F,
    ]
    let expectedAuthenticatorResponse = "S=407A5589115FD0D6209F510FE9C04566932CDA56"

    func testNtPasswordHash() {
        XCTAssertEqual(ntHashOfExamplePassword.bytes, expectedPasswordHash)
    }

    func testHashNtPasswordHash() {
        XCTAssertEqual(MSCHAPv2.hashNtPasswordHash(NTHash(expectedPasswordHash)), expectedPasswordHashHash)
    }

    func testChallengeHash() {
        let challenge = MSCHAPv2.challengeHash(
            peerChallenge: peerChallenge, authenticatorChallenge: authenticatorChallenge, userName: userName)
        XCTAssertEqual(challenge, expectedChallenge)
    }

    func testChallengeResponse_givenChallengeAndPasswordHash() {
        // Isolates §8.5 ChallengeResponse (and therefore DES) from the
        // SHA1-based ChallengeHash step, using the RFC's own Challenge
        // and PasswordHash directly.
        let response = MSCHAPv2.challengeResponse(
            challenge: expectedChallenge, ntHash: NTHash(expectedPasswordHash))
        XCTAssertEqual(response, expectedNTResponse)
    }

    func testGenerateNTResponse_endToEnd() {
        // Full §8.1 pipeline: ChallengeHash -> NtPasswordHash -> ChallengeResponse.
        // The NT hash comes from the RFC's own password via the production
        // secret boundary, so this stays an end-to-end check.
        let response = MSCHAPv2.generateNTResponse(
            authenticatorChallenge: authenticatorChallenge, peerChallenge: peerChallenge,
            userName: userName, ntHash: ntHashOfExamplePassword)
        XCTAssertEqual(response, expectedNTResponse)
    }

    func testGenerateAuthenticatorResponse() {
        let resp = MSCHAPv2.generateAuthenticatorResponse(
            ntHash: ntHashOfExamplePassword, ntResponse: expectedNTResponse, peerChallenge: peerChallenge,
            authenticatorChallenge: authenticatorChallenge, userName: userName)
        XCTAssertEqual(resp, expectedAuthenticatorResponse)
    }

    // RFC 2759 §9.3 "Example of DES Key Generation": isolates the 7-byte
    // raw-key -> 8-byte odd-parity-key expansion from the DES Feistel
    // network entirely. PasswordHash here is a SEPARATE example (from the
    // password "MyPw"), given directly by the RFC -- not derived via
    // NtPasswordHash in this test.
    func testDesKeyParityExpansion() {
        let passwordHash: [UInt8] = [
            0xFC, 0x15, 0x6A, 0xF7, 0xED, 0xCD, 0x6C, 0x0E, 0xDD, 0xE3, 0x33, 0x7D, 0x42, 0x7F, 0x4E, 0xAC,
        ]
        let firstRaw = Array(passwordHash[0..<7])
        let secondRaw = Array(passwordHash[7..<14])

        let firstExpected: [UInt8] = [0xFD, 0x0B, 0x5B, 0x5E, 0x7F, 0x6E, 0x34, 0xD9]
        let secondExpected: [UInt8] = [0x0E, 0x6E, 0x79, 0x67, 0x37, 0xEA, 0x08, 0xFE]

        XCTAssertEqual(DES.parityAdjust(firstRaw), firstExpected)
        XCTAssertEqual(DES.parityAdjust(secondRaw), secondExpected)
    }
}
