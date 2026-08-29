// ProviderMessageTests.swift — アプリ ⇄ プロバイダ間の枠組みの pin。
//
// この枠組みは**秘密を運ぶ**ので、拒否経路を happy path と同じ密度で固定する。
// 「復号できた」だけを見て「正しい」と読まないため、長さ宣言と実長の不一致・
// 上限超過・空・不正 UTF-8 をすべて赤にできることを確かめる。

import XCTest
@testable import SSTPCore

final class ProviderMessageTests: XCTestCase {

    func testRoundTripCarriesUsernameAndSecretByteForByte() throws {
        let secret: [UInt8] = Array("synthetic-pw-DO-NOT-LEAK".utf8)
        let wire = try ProviderMessage.encodeCredential(username: "test", secret: secret)
        // ヘッダ + 本体の長さが宣言どおりであること（observation floor）。
        XCTAssertEqual(wire.count, ProviderMessage.headerCount + 4 + secret.count)
        let back = try ProviderMessage.decode(wire)
        XCTAssertEqual(back.kind, .credential)
        XCTAssertEqual(back.username, "test")
        XCTAssertEqual(back.secret, secret, "秘密がバイト単位で一致しなければ認証が黙って失敗する")
    }

    func testPingCarriesNoSecret() throws {
        let back = try ProviderMessage.decode(ProviderMessage.encodePing())
        XCTAssertEqual(back.kind, .ping)
        XCTAssertTrue(back.secret.isEmpty)
        XCTAssertTrue(back.username.isEmpty)
    }

    // MARK: - 拒否経路（受け入れと同じ密度で置く）

    func testRejectsTruncatedPayload() throws {
        let wire = try ProviderMessage.encodeCredential(username: "test", secret: [1, 2, 3])
        // 1 バイト削る。**長さ宣言と実長の不一致**として拒否されなければならない。
        let cut = Array(wire.dropLast())
        XCTAssertThrowsError(try ProviderMessage.decode(cut)) { error in
            guard case ProviderMessageError.lengthMismatch = error else {
                return XCTFail("lengthMismatch を期待したが \(error)")
            }
        }
    }

    func testRejectsExtraTrailingBytes() throws {
        let wire = try ProviderMessage.encodeCredential(username: "test", secret: [1, 2, 3])
        XCTAssertThrowsError(try ProviderMessage.decode(wire + [0])) { error in
            guard case ProviderMessageError.lengthMismatch = error else {
                return XCTFail("lengthMismatch を期待したが \(error)")
            }
        }
    }

    func testRejectsHeaderOnlyAndShorter() {
        for n in 0 ..< ProviderMessage.headerCount {
            XCTAssertThrowsError(try ProviderMessage.decode([UInt8](repeating: 0, count: n)))
        }
    }

    func testRejectsWrongVersion() throws {
        var wire = try ProviderMessage.encodeCredential(username: "test", secret: [1])
        wire[0] = 99
        XCTAssertThrowsError(try ProviderMessage.decode(wire)) { error in
            XCTAssertEqual(error as? ProviderMessageError, .badVersion(99))
        }
    }

    func testRejectsUnknownType() throws {
        var wire = try ProviderMessage.encodeCredential(username: "test", secret: [1])
        wire[1] = 42
        XCTAssertThrowsError(try ProviderMessage.decode(wire)) { error in
            XCTAssertEqual(error as? ProviderMessageError, .unknownType(42))
        }
    }

    func testRejectsOversizeBeforeParsing() {
        // parse 前に size で弾く。上限 +1 で拒否されること。
        let big = [UInt8](repeating: 0, count: ProviderMessage.maxTotal + 1)
        XCTAssertThrowsError(try ProviderMessage.decode(big)) { error in
            XCTAssertEqual(error as? ProviderMessageError, .tooLarge(big.count))
        }
    }

    func testRejectsEmptyUsernameAndEmptySecretOnEncode() {
        XCTAssertThrowsError(try ProviderMessage.encodeCredential(username: "", secret: [1])) {
            XCTAssertEqual($0 as? ProviderMessageError, .emptyUsername)
        }
        XCTAssertThrowsError(try ProviderMessage.encodeCredential(username: "u", secret: [])) {
            XCTAssertEqual($0 as? ProviderMessageError, .emptySecret)
        }
    }

    func testRejectsOversizeSecretOnEncode() {
        let huge = [UInt8](repeating: 0x41, count: ProviderMessage.maxSecret + 1)
        XCTAssertThrowsError(try ProviderMessage.encodeCredential(username: "u", secret: huge))
    }

    func testRejectsInvalidUTF8Username() throws {
        // 不正な UTF-8 を username 領域に置く。**復号できたことを正しさと読まない**ための pin。
        var wire = try ProviderMessage.encodeCredential(username: "AB", secret: [9])
        wire[ProviderMessage.headerCount] = 0xFF
        wire[ProviderMessage.headerCount + 1] = 0xFE
        XCTAssertThrowsError(try ProviderMessage.decode(wire)) { error in
            XCTAssertEqual(error as? ProviderMessageError, .invalidUTF8)
        }
    }

    /// 秘密が長さゼロや境界長でも往復すること（off-by-one を塞ぐ）。
    func testBoundarySecretLengths() throws {
        for n in [1, 2, 255, 256, 257, ProviderMessage.maxSecret] {
            let secret = [UInt8](repeating: 0x5A, count: n)
            let wire = try ProviderMessage.encodeCredential(username: "u", secret: secret)
            let back = try ProviderMessage.decode(wire)
            XCTAssertEqual(back.secret.count, n, "n=\(n)")
            XCTAssertEqual(back.secret, secret, "n=\(n)")
        }
    }

    /// 2 バイト長フィールドの上位バイトが実際に使われていること。
    /// 下位だけ読む実装でも 255 以下では全緑になるので、256 超で確かめる。
    func testHighByteOfLengthIsHonoured() throws {
        let secret = [UInt8](repeating: 7, count: 300)
        let wire = try ProviderMessage.encodeCredential(username: "u", secret: secret)
        XCTAssertEqual(Int(wire[4]) << 8 | Int(wire[5]), 300)
        XCTAssertEqual(try ProviderMessage.decode(wire).secret.count, 300)
    }
}
