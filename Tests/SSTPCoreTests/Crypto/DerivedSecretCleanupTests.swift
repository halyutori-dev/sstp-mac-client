// DerivedSecretCleanupTests.swift — RFC結果を保ったまま、credential-equivalentな
// 派生値のローカル一時領域を消去する構造を固定する。

import Foundation
import XCTest
@testable import SSTPCore

final class DerivedSecretCleanupTests: XCTestCase {

    func testRepeatedRFCDerivationsRemainStableAfterLocalCleanup() {
        let passwordHashHash = Array(repeating: UInt8(0x41), count: 16)
        let ntResponse = Array(repeating: UInt8(0x82), count: 24)
        let master = MPPE.getMasterKey(
            passwordHashHash: passwordHashHash, ntResponse: ntResponse)
        let start = MPPE.getAsymmetricStartKey(
            masterKey: master, sessionKeyLength: 16, isSend: true, isServer: false)
        let ntHash = NTHash(Array(repeating: UInt8(0x44), count: 16))
        let first = MPPE.getMppeKeys(ntHash: ntHash, ntResponse: ntResponse, isServer: false)

        for _ in 0..<8 {
            XCTAssertEqual(
                MPPE.getMasterKey(passwordHashHash: passwordHashHash, ntResponse: ntResponse),
                master)
            XCTAssertEqual(
                MPPE.getAsymmetricStartKey(
                    masterKey: master, sessionKeyLength: 16, isSend: true, isServer: false),
                start)
            let repeated = MPPE.getMppeKeys(
                ntHash: ntHash, ntResponse: ntResponse, isServer: false)
            XCTAssertEqual(repeated.sendKey, first.sendKey)
            XCTAssertEqual(repeated.recvKey, first.recvKey)
        }
    }

    func testCredentialDerivedTemporaryBuffersHaveCleanupDefers() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mppe = try String(
            contentsOf: root.appendingPathComponent("Sources/SSTPCore/Crypto/MPPEKeys.swift"),
            encoding: .utf8)
        let mschap = try String(
            contentsOf: root.appendingPathComponent("Sources/SSTPCore/Crypto/MSCHAPv2.swift"),
            encoding: .utf8)
        let authenticator = try String(
            contentsOf: root.appendingPathComponent("Sources/SSTPCore/Auth/MSCHAPv2Authenticator.swift"),
            encoding: .utf8)

        for marker in [
            "var data = Data()",
            "var digest = Array(Insecure.SHA1.hash(data: data))",
            "var passwordHashHash = MSCHAPv2.hashNtPasswordHash(ntHash)",
            "var masterKey = getMasterKey(passwordHashHash:",
        ] {
            XCTAssertTrue(mppe.contains(marker), "MPPEの観測床が見つからない: \(marker)")
        }
        XCTAssertGreaterThanOrEqual(mppe.components(separatedBy: "defer { zeroize(&data) }").count, 3)
        XCTAssertTrue(mppe.contains("defer { zeroize(&digest) }"))
        XCTAssertTrue(mppe.contains("defer { zeroize(&passwordHashHash) }"))
        XCTAssertTrue(mppe.contains("defer { zeroize(&masterKey) }"))

        for marker in [
            "var encoded = Array(utf16le.bindMemory(to: UInt8.self))",
            "var bytes = ntHash.bytes",
            "var zPasswordHash = ntHash.bytes",
            "var sevenRaw = Array(zPasswordHash[chunkStart..<(chunkStart + 7)])",
            "var key8 = DES.parityAdjust(sevenRaw)",
            "var passwordHashHash = hashNtPasswordHash(ntHash)",
            "var digest1 = Array(Insecure.SHA1.hash(data: d1))",
            "var digest2 = Array(Insecure.SHA1.hash(data: d2))",
        ] {
            XCTAssertTrue(mschap.contains(marker), "MS-CHAPv2の観測床が見つからない: \(marker)")
        }
        for name in ["encoded", "bytes", "zPasswordHash", "padding", "sevenRaw", "key8",
                     "passwordHashHash", "d1", "digest1", "d2", "digest2"] {
            XCTAssertTrue(mschap.contains("defer { zeroize(&\(name)) }"),
                          "ローカル派生値 \(name) の消去deferがない")
        }

        XCTAssertTrue(authenticator.contains("var keys = MPPE.getMppeKeys("),
                      "MPPEキーtupleが可変ローカルになっていない")
        XCTAssertTrue(authenticator.contains("Self.zeroize(&keys.sendKey)"),
                      "ローカルsendKeyの消去deferがない")
        XCTAssertTrue(authenticator.contains("Self.zeroize(&keys.recvKey)"),
                      "ローカルrecvKeyの消去deferがない")
    }
}
