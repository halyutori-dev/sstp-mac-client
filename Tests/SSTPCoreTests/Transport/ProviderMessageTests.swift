// ProviderMessageTests.swift — アプリ ⇄ プロバイダ間の枠組みの pin。
//
// この枠組みは**秘密を運ぶ**ので、拒否経路を happy path と同じ密度で固定する。
// 「復号できた」だけを見て「正しい」と読まないため、長さ宣言と実長の不一致・
// 上限超過・空・不正 UTF-8 をすべて赤にできることを確かめる。

import XCTest
@testable import SSTPCore

final class ProviderMessageTests: XCTestCase {

    func testEphemeralEnvelopeRoundTripsWithoutPuttingSecretInStartMarker() throws {
        let sender = EphemeralCredentialSender()
        let marker = sender.startMarker()
        XCTAssertEqual(EphemeralCredentialSender.startMarkerKey, "sstp.session.start.v2")
        XCTAssertEqual(marker.count, EphemeralCredentialSender.markerCount)
        XCTAssertEqual(marker.count, 2 + 16 + 32)
        XCTAssertFalse(String(decoding: marker, as: UTF8.self).contains("synthetic-password"))

        let receiver = try EphemeralCredentialReceiver(marker: marker)
        let secret = Array("synthetic-password-7Q4Z".utf8)
        let envelope = try sender.seal(username: "synthetic-user", secret: secret,
                                        providerPublicKey: Data(receiver.keyResponse().suffix(
                                            EphemeralCredentialSender.publicKeyCount)))
        XCTAssertNil(envelope.range(of: Data(secret)),
                       "AEAD envelopeに資格情報の平文が残っている")
        let opened = try receiver.open(envelope)
        XCTAssertEqual(opened.username, "synthetic-user")
        XCTAssertEqual(opened.secret, secret)
        XCTAssertFalse(opened.duplicate)
        let duplicate = try receiver.open(envelope)
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertTrue(duplicate.secret.isEmpty, "ACK再送で資格情報を再配送している")

        XCTAssertThrowsError(try receiver.open(envelope, expectedUsername: "other-user"))
    }

    func testCredentialWaitWindowsGiveSenderRoomToFailBeforeProvider() {
        XCTAssertLessThan(EphemeralCredentialSender.senderExchangeTimeout,
                          EphemeralCredentialSender.providerCredentialWait)
    }

    func testKeyRequestRequiresExactLengthAndCurrentNonce() throws {
        let sender = EphemeralCredentialSender()
        let receiver = try EphemeralCredentialReceiver(marker: sender.startMarker())
        XCTAssertNoThrow(try receiver.keyResponse(to: sender.keyRequest()))

        var wrongNonce = sender.keyRequest()
        wrongNonce[2] ^= 0x01
        XCTAssertThrowsError(try receiver.keyResponse(to: wrongNonce))

        var trailing = sender.keyRequest()
        trailing.append(0)
        XCTAssertThrowsError(try receiver.keyResponse(to: trailing))
    }

    func testEphemeralEnvelopeRejectsTamperingAndWrongSession() throws {
        let sender = EphemeralCredentialSender()
        let receiver = try EphemeralCredentialReceiver(marker: sender.startMarker())
        var envelope = try sender.seal(username: "u", secret: [1, 2, 3],
                                       providerPublicKey: Data(receiver.keyResponse().suffix(
                                           EphemeralCredentialSender.publicKeyCount)))
        envelope[envelope.index(before: envelope.endIndex)] ^= 0x01
        XCTAssertThrowsError(try receiver.open(envelope))

        let otherSender = EphemeralCredentialSender()
        var otherEnvelope = try otherSender.seal(username: "u", secret: [1],
                                                  providerPublicKey: Data(receiver.keyResponse().suffix(
                                                      EphemeralCredentialSender.publicKeyCount)))
        otherEnvelope[2] ^= 0x01
        XCTAssertThrowsError(try receiver.open(otherEnvelope))

        let second = EphemeralCredentialSender()
        let secondReceiver = try EphemeralCredentialReceiver(marker: second.startMarker())
        let secondEnvelope = try second.seal(username: "u", secret: [9],
                                              providerPublicKey: Data(secondReceiver.keyResponse().suffix(
                                                  EphemeralCredentialSender.publicKeyCount)))
        _ = try secondReceiver.open(secondEnvelope)
        XCTAssertThrowsError(try secondReceiver.open(envelope), "別の暗号文を二通目として受け入れた")

        // Same sender/receiver/session, but a newly sealed valid envelope.
        // Replay acceptance must be limited to the exact first envelope.
        let sameSessionReceiver = try EphemeralCredentialReceiver(marker: sender.startMarker())
        let providerKey = Data(sameSessionReceiver.keyResponse().suffix(
            EphemeralCredentialSender.publicKeyCount))
        let first = try sender.seal(username: "u", secret: [7], providerPublicKey: providerKey)
        let different = try sender.seal(username: "u", secret: [8], providerPublicKey: providerKey)
        _ = try sameSessionReceiver.open(first)
        XCTAssertThrowsError(try sameSessionReceiver.open(different),
                             "同一 session の別 envelope を二通目として受け入れた")
    }

    func testReceiverRejectsOversizeEnvelopeBeforeParsing() throws {
        let sender = EphemeralCredentialSender()
        let receiver = try EphemeralCredentialReceiver(marker: sender.startMarker())
        let oversize = Data(repeating: 0, count: EphemeralCredentialSender.maxEnvelope + 1)
        XCTAssertThrowsError(try receiver.open(oversize)) { error in
            XCTAssertEqual(error as? EphemeralCredentialTransportError, .tooLarge)
        }
    }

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
