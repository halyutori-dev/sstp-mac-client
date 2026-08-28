// SSTPCodecTests.swift — W1-2 の DoD。
//
// fixture の出所（すべて一次資料 or 合成である旨を明記）:
//
//  F1 `expectedCallConnectRequest` (14 バイト)
//     出所: CONTEXT.md §4.6 に記載された実プローブのバイト列。
//     生成元は `sstp-mac-plan/sstp_readiness_probe.py:37-43` の `call_connect_request()`。
//     形式は SoftEther 側の受信パーサ
//     `sstp-reference-trees/softether-5x/src/Cedar/Proto_SSTP.c:770-838`
//     （`SstpParsePacket`: version==SSTP_VERSION_1 / `len = READ_USHORT(data) & 0xFFF`）
//     と `ControlPacket.kt`（`third_party/open-sstp-client/.../unit/sstp/ControlPacket.kt`,
//     `SstpCallConnectRequest.length = 14`）の両方に照合済み。
//
//  F2 `syntheticAck` (48 バイト)
//     出所: `sstp_readiness_probe.py:77-81` の `build_synthetic_ack()`（**合成**。実サーバは
//     現在 NOT_READY なので実バイト列は取れていない）。形は SoftEther の
//     `SstpNewCryptoBindingRequestAttribute(CERT_HASH_PROTOCOL_SHA256, s->SentNonce)`
//     （`Proto_SSTP.c:216-233`）と `Attribute.kt` の `CryptoBindingRequest.length = 40`
//     （3 予約バイト + 1 bitmask + 32 nonce）に一致。
//
//  F3 hash bitmask の値
//     出所: `Proto_SSTP.h:45-46`
//       #define CERT_HASH_PROTOCOL_SHA1   0x01
//       #define CERT_HASH_PROTOCOL_SHA256 0x02
//     N5: **受信側で SHA-256 を決め打ちしてはならない**。bitmask は可変として parse する。
//
//  F4 拒否表の期待値
//     出所: `Proto_SSTP.c:775-820`（size<4 / version 不一致 / len<4 / `(len-4) > size`）と
//     `Proto_SSTP.c:905-946`（`SstpParseAttribute`: size<4 / TotalLength<4 / DataSize>size）。
//
// 参照ツリーの pin: softether-5x @ 84069c1238bcd53822a930a292560f58266958e6 (2026-08-22)
// （GPL/Apache ツリーはリポジトリ外。D11。ここに写しているのは「数値」ではなく検証規則の出所）

import XCTest
@testable import SSTPCore

final class SSTPCodecTests: XCTestCase {

    // MARK: - ヘルパ

    private func assertThrows<T>(_ expected: SSTPCodecError,
                                 _ expr: () throws -> T,
                                 _ message: String = "",
                                 file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try expr()
            XCTFail("throw を期待した（\(expected)）が値が返った。\(message)", file: file, line: line)
        } catch let e as SSTPCodecError {
            XCTAssertEqual(e, expected, message, file: file, line: line)
        } catch {
            XCTFail("SSTPCodecError 以外が投げられた: \(error). \(message)", file: file, line: line)
        }
    }

    // MARK: - DoD ① CALL_CONNECT_REQUEST が 14 バイト完全一致

    func testCallConnectRequest_encodesToTheExact14Bytes() throws {
        // F1
        let expected: [UInt8] = [0x10, 0x01, 0x00, 0x0E,
                                 0x00, 0x01, 0x00, 0x01,
                                 0x00, 0x01, 0x00, 0x06,
                                 0x00, 0x01]
        let packet = SSTPControlPacket.callConnectRequest()
        XCTAssertEqual(try packet.encoded(), expected)
        XCTAssertEqual(try packet.encoded().count, 14)
    }

    func testCallConnectRequest_roundTrips() throws {
        let bytes = try SSTPControlPacket.callConnectRequest().encoded()
        let decoded = try SSTPControlPacket.decode(bytes)
        XCTAssertEqual(decoded.messageType, .callConnectRequest)
        XCTAssertEqual(decoded.attributes.count, 1)
        XCTAssertEqual(decoded.attributes[0].id, .encapsulatedProtocolID)
        XCTAssertEqual(decoded.attributes[0].value, [0x00, 0x01])
    }

    // MARK: - DoD ② 合成 ACK を decode して bitmask + 32B nonce

    /// F2 と同形の ACK を組む（probe の `build_synthetic_ack` と同じ規則）。
    private func syntheticAck(bitmask: UInt8 = 0x02,
                              nonce: [UInt8] = [UInt8](repeating: 0xA5, count: 32)) -> [UInt8] {
        var out: [UInt8] = [0x10, 0x01, 0x00, 0x30,   // version, ctrl, length = 48
                            0x00, 0x02, 0x00, 0x01,   // msg = CALL_CONNECT_ACK, nattr = 1
                            0x00, 0x04, 0x00, 0x28]   // attr: reserved, id = 0x04, length = 40
        out += [0x00, 0x00, 0x00, bitmask]            // 3 予約バイト + bitmask
        out += nonce
        return out
    }

    func testDecodeSyntheticCallConnectAck_yieldsBitmaskAndNonce() throws {
        let bytes = syntheticAck()
        XCTAssertEqual(bytes.count, 48, "fixture 自体が 48 バイトであること")

        let packet = try SSTPControlPacket.decode(bytes)
        XCTAssertEqual(packet.messageType, .callConnectAck)
        XCTAssertEqual(packet.attributes.count, 1)

        let req = try CryptoBindingRequest.parse(packet)
        XCTAssertEqual(req.hashProtocolBitmask, 0x02)
        XCTAssertEqual(req.nonce.count, 32, "nonce は 32 バイト")
        XCTAssertEqual(req.nonce, [UInt8](repeating: 0xA5, count: 32))
    }

    // MARK: - DoD ⑤ N5: bitmask は可変（SHA-256 決め打ち禁止）

    func testHashBitmask_isParsedAsAVariableValue() throws {
        // 0x01 のみ = SHA-1 しか出せないピア。SHA-256 を決め打ちしていたらここで落ちる。
        let sha1Only = try CryptoBindingRequest.parse(try SSTPControlPacket.decode(syntheticAck(bitmask: 0x01)))
        XCTAssertEqual(sha1Only.offeredHashProtocols, [.sha1])
        XCTAssertEqual(sha1Only.preferredHashProtocol, .sha1)

        let sha256Only = try CryptoBindingRequest.parse(try SSTPControlPacket.decode(syntheticAck(bitmask: 0x02)))
        XCTAssertEqual(sha256Only.offeredHashProtocols, [.sha256])
        XCTAssertEqual(sha256Only.preferredHashProtocol, .sha256)

        // 0x03 = 両方可。強い方を選ぶ。
        let both = try CryptoBindingRequest.parse(try SSTPControlPacket.decode(syntheticAck(bitmask: 0x03)))
        XCTAssertEqual(both.offeredHashProtocols, [.sha1, .sha256])
        XCTAssertEqual(both.preferredHashProtocol, .sha256)
    }

    func testHashBitmask_withNoKnownBit_failsClosed() {
        // 既知ビットが 1 つも立っていない = 何を送ればいいか分からない。fail-closed。
        assertThrows(.unknownHashProtocolBitmask(0x00)) {
            try CryptoBindingRequest.parse(try SSTPControlPacket.decode(self.syntheticAck(bitmask: 0x00)))
        }
        assertThrows(.unknownHashProtocolBitmask(0x40)) {
            try CryptoBindingRequest.parse(try SSTPControlPacket.decode(self.syntheticAck(bitmask: 0x40)))
        }
    }

    func testCryptoBindingRequest_withTruncatedNonce_throws() {
        // probe の decoy「nonce を 8 バイトに切詰め」と同型（属性長 16）。
        var bytes: [UInt8] = [0x10, 0x01, 0x00, 0x18,
                              0x00, 0x02, 0x00, 0x01,
                              0x00, 0x04, 0x00, 0x10]
        bytes += [0x00, 0x00, 0x00, 0x02]
        bytes += [UInt8](repeating: 0xA5, count: 8)
        assertThrows(.malformedCryptoBindingRequest(valueLength: 12)) {
            try CryptoBindingRequest.parse(try SSTPControlPacket.decode(bytes))
        }
    }

    // MARK: - DoD ③ 拒否表（それぞれ別の名前付きエラー）

    func testRejection_versionNot0x10() {
        var bytes = syntheticAck()
        bytes[0] = 0x11
        assertThrows(.unsupportedVersion(0x11)) { try SSTPControlPacket.decode(bytes) }
    }

    func testRejection_declaredLengthBelow4() {
        var bytes = syntheticAck()
        bytes[2] = 0x00; bytes[3] = 0x02   // length = 2
        assertThrows(.declaredLengthTooSmall(2)) { try SSTPControlPacket.decode(bytes) }
    }

    /// N1 の無言の破壊: 長さフィールドは 12bit マスクされるので 0x1000 は「0」と読まれる。
    /// 0 バイトのパケットとして受理せず、必ず throw すること。
    func testRejection_lengthFieldOf4096MasksToZeroAndMustThrow() {
        var bytes = syntheticAck()
        bytes[2] = 0x10; bytes[3] = 0x00   // 0x1000 & 0x0FFF == 0
        assertThrows(.declaredLengthTooSmall(0)) { try SSTPControlPacket.decode(bytes) }
    }

    func testRejection_attributeTotalLengthBelow4() {
        var bytes = syntheticAck()
        bytes[10] = 0x00; bytes[11] = 0x03   // 属性長 = 3
        assertThrows(.attributeLengthTooSmall(3)) { try SSTPControlPacket.decode(bytes) }
    }

    func testRejection_attributeDataBeyondTheBuffer() {
        // 属性長だけを 40 → 44 に増やす（パケット長 48 は据え置き）。
        var bytes = syntheticAck()
        bytes[10] = 0x00; bytes[11] = 0x2C   // 44
        assertThrows(.attributeExceedsPacket(offset: 8, declaredLength: 44, available: 40)) {
            try SSTPControlPacket.decode(bytes)
        }
    }

    func testRejection_numAttributesLargerThanTheBytesPresent() {
        // nattr を 3 に増やす。属性 1 個分の 40 バイトしか無い。
        var bytes = syntheticAck()
        bytes[6] = 0x00; bytes[7] = 0x03
        assertThrows(.attributeCountExceedsPacket(declared: 3, decoded: 1)) {
            try SSTPControlPacket.decode(bytes)
        }
    }

    func testRejection_bufferShorterThanTheDeclaredLength() {
        let bytes = Array(syntheticAck().prefix(40))   // length は 48 のまま
        assertThrows(.declaredLengthExceedsBuffer(declared: 48, available: 40)) {
            try SSTPControlPacket.decode(bytes)
        }
    }

    func testRejection_controlPacketWithoutRoomForTypeAndCount() {
        // 制御パケットなのに payload が 4 バイト未満（type + nattr が入らない）。
        let bytes: [UInt8] = [0x10, 0x01, 0x00, 0x06, 0x00, 0x02]
        assertThrows(.truncatedControlHeader(available: 2)) { try SSTPControlPacket.decode(bytes) }
    }

    func testRejection_unknownMessageType() {
        var bytes = syntheticAck()
        bytes[4] = 0x00; bytes[5] = 0x63   // 0x0063
        assertThrows(.unknownMessageType(0x0063)) { try SSTPControlPacket.decode(bytes) }
    }

    func testRejection_unknownAttributeID() {
        var bytes = syntheticAck()
        bytes[9] = 0x7F
        assertThrows(.unknownAttributeID(0x7F)) { try SSTPControlPacket.decode(bytes) }
    }

    func testRejection_dataPacketPassedToControlDecoder() {
        let bytes: [UInt8] = [0x10, 0x00, 0x00, 0x08, 0xFF, 0x03, 0xC0, 0x21]
        assertThrows(.notAControlPacket(flags: 0x00)) { try SSTPControlPacket.decode(bytes) }
    }

    // MARK: - DoD ④ N1 の受理/拒否の**対**（片側だけのテストを禁止）

    func testN1_totalLength4095_isAccepted() throws {
        // 8 (ヘッダ+制御ヘッダ) + 4 (属性ヘッダ) + 4083 (値) = 4095
        let value = [UInt8](repeating: 0x5A, count: 4083)
        let packet = SSTPControlPacket(messageType: .callConnectNak,
                                       attributes: [SSTPAttribute(id: .statusInfo, value: value)])
        let bytes = try packet.encoded()
        XCTAssertEqual(bytes.count, SSTPLimits.maxSSTPPacket)
        XCTAssertEqual(bytes.count, 4095)
        // 長さフィールドが 0x0FFF であること（マスクで消えていない）。
        XCTAssertEqual(bytes[2], 0x0F)
        XCTAssertEqual(bytes[3], 0xFF)
        // 受理側でも読めること。
        let decoded = try SSTPControlPacket.decode(bytes)
        XCTAssertEqual(decoded.attributes[0].value.count, 4083)
    }

    func testN1_totalLength4096_throwsInsteadOfEmittingAMaskedLength() {
        let value = [UInt8](repeating: 0x5A, count: 4084)   // 合計 4096
        let packet = SSTPControlPacket(messageType: .callConnectNak,
                                       attributes: [SSTPAttribute(id: .statusInfo, value: value)])
        assertThrows(.packetTooLong(4096)) { try packet.encoded() }
    }

    func testN1_dataPacket_4091PPPFrameAccepted_4092Rejected() throws {
        let ok = [UInt8](repeating: 0x11, count: SSTPLimits.maxPPPFrame)
        let bytes = try SSTPDataPacket.encode(pppFrame: ok)
        XCTAssertEqual(bytes.count, 4095)
        XCTAssertEqual(bytes[0], 0x10)
        XCTAssertEqual(bytes[1], 0x00, "データパケットの flags は 0x00")
        XCTAssertEqual(bytes[2], 0x0F); XCTAssertEqual(bytes[3], 0xFF)

        let tooBig = [UInt8](repeating: 0x11, count: SSTPLimits.maxPPPFrame + 1)
        assertThrows(.packetTooLong(4096)) { try SSTPDataPacket.encode(pppFrame: tooBig) }
    }

    // MARK: - 8 バイトの制御パケット（echo / disconnect ack）

    func testEchoRequestAndResponse_areTheEightByteForm() throws {
        XCTAssertEqual(try SSTPControlPacket.echoRequest().encoded(),
                       [0x10, 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00])
        XCTAssertEqual(try SSTPControlPacket.echoResponse().encoded(),
                       [0x10, 0x01, 0x00, 0x08, 0x00, 0x09, 0x00, 0x00])
        XCTAssertEqual(try SSTPControlPacket.abort().encoded(),
                       [0x10, 0x01, 0x00, 0x08, 0x00, 0x05, 0x00, 0x00])
        XCTAssertEqual(try SSTPControlPacket.disconnect().encoded(),
                       [0x10, 0x01, 0x00, 0x08, 0x00, 0x06, 0x00, 0x00])

        let decoded = try SSTPControlPacket.decode([0x10, 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00])
        XCTAssertEqual(decoded.messageType, .echoRequest)
        XCTAssertTrue(decoded.attributes.isEmpty)
    }

    // MARK: - STATUS_INFO（NAK が運ぶ拒否理由）

    func testStatusInfo_parsesTargetAndStatus() throws {
        // Attribute.kt: minimumLength = 12（4 ヘッダ + 3 予約 + 1 targetId + 4 status）
        // SoftEther は SstpNewStatusInfoAttribute(SSTP_ATTRIB_ENCAPSULATED_PROTOCOL_ID,
        // ATTRIB_STATUS_VALUE_NOT_SUPPORTED) を NAK に載せる（Proto_SSTP.c:239-246）。
        var bytes: [UInt8] = [0x10, 0x01, 0x00, 0x14,   // length = 20
                              0x00, 0x03, 0x00, 0x01]   // NAK, nattr = 1
        bytes += [0x00, 0x02, 0x00, 0x0C]               // attr: id = STATUS_INFO, length = 12
        bytes += [0x00, 0x00, 0x00, 0x01]               // 予約 3 + targetId = 1
        bytes += [0x00, 0x00, 0x00, 0x02]               // status = 2 (NOT_SUPPORTED)

        let packet = try SSTPControlPacket.decode(bytes)
        XCTAssertEqual(packet.messageType, .callConnectNak)
        let info = try SSTPStatusInfo.parse(packet.attributes[0])
        XCTAssertEqual(info.targetAttributeID, 0x01)
        XCTAssertEqual(info.status, 2)
        XCTAssertTrue(info.holder.isEmpty)
    }

    func testStatusInfo_tooShort_throws() {
        assertThrows(.malformedStatusInfo(valueLength: 4)) {
            try SSTPStatusInfo.parse(SSTPAttribute(id: .statusInfo, value: [0, 0, 0, 0]))
        }
    }

    // MARK: - フレーミング補助（トランスポート層が使う）

    func testDeclaredLengthHelper_readsTheMaskedLength() {
        XCTAssertEqual(SSTPWire.declaredLength(of: [0x10, 0x01, 0x00, 0x30]), 48)
        XCTAssertEqual(SSTPWire.declaredLength(of: [0x10, 0x01, 0x10, 0x00]), 0, "12bit マスク")
        XCTAssertNil(SSTPWire.declaredLength(of: [0x10, 0x01, 0x00]), "4 バイト未満では判定不能")
    }

    // MARK: - どちらの種類か（FSM が使う入口）

    func testSSTPPacketDecode_classifiesControlAndData() throws {
        switch try SSTPPacket.decode(syntheticAck()) {
        case .control(let p): XCTAssertEqual(p.messageType, .callConnectAck)
        case .data: XCTFail("制御パケットのはず")
        }
        switch try SSTPPacket.decode([0x10, 0x00, 0x00, 0x08, 0xFF, 0x03, 0xC0, 0x21]) {
        case .control: XCTFail("データパケットのはず")
        case .data(let ppp): XCTAssertEqual(ppp, [0xFF, 0x03, 0xC0, 0x21])
        }
    }
}
