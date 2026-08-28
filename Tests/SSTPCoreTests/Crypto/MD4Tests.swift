// MD4Tests.swift
//
// Pins MD4 against RFC 1320 Appendix A.5's own published test suite
// (fetched & read directly from rfc-editor.org/rfc/rfc1320.txt lines
// 1053-1062). This is deliberately independent of MS-CHAPv2's UTF-16LE
// password wrapping -- it pins raw MD4 correctness on its own, decoupled
// from RFC2759Tests' integration-level NtPasswordHash check.

import XCTest
@testable import SSTPCore

final class MD4Tests: XCTestCase {

    private func md4Hex(_ ascii: String) -> String {
        MD4.hash(Array(ascii.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func testEmptyString() {
        XCTAssertEqual(md4Hex(""), "31d6cfe0d16ae931b73c59d7e0c089c0")
    }

    func testSingleChar() {
        XCTAssertEqual(md4Hex("a"), "bde52cb31de33e46245e05fbdbd6fb24")
    }

    func testAbc() {
        XCTAssertEqual(md4Hex("abc"), "a448017aaf21d8525fc10ae87aa6729d")
    }

    func testMessageDigest() {
        XCTAssertEqual(md4Hex("message digest"), "d9130a8164549fe818874806e1c7014b")
    }

    func testAlphabet() {
        XCTAssertEqual(md4Hex("abcdefghijklmnopqrstuvwxyz"), "d79e1c308aa5bbcdeea8ed63df412da9")
    }

    func testAlphanumeric62() {
        XCTAssertEqual(
            md4Hex("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"),
            "043f8582f241db351ce627e153e7f0e4")
    }

    func testEightyDigits() {
        XCTAssertEqual(
            md4Hex("12345678901234567890123456789012345678901234567890123456789012345678901234567890"),
            "e33b4ddc9c38f2199c3e7b164fcc0536")
    }
}
