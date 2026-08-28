// SSTPControlCodec.swift — W1-2: SSTP 制御パケットと属性の encode/decode。
//
// 一次資料（参照ツリーはリポジトリ外。D11。pin: softether-5x @ 84069c12, 2026-08-22）:
//   `softether-5x/src/Cedar/Proto_SSTP.c:770-838`  SstpParsePacket
//       version != SSTP_VERSION_1 → 拒否 / `len = READ_USHORT(data) & 0xFFF` /
//       len < 4 → 拒否 / `(len - 4) > size` → 拒否（Oversized）
//   `softether-5x/src/Cedar/Proto_SSTP.c:840-880`  SstpParseAttributeList
//       size < 4（type + nattr が入らない）→ 拒否 / 属性を nattr 個読む
//   `softether-5x/src/Cedar/Proto_SSTP.c:905-946`  SstpParseAttribute
//       size < 4 → 拒否 / TotalLength < 4 → 拒否 / DataSize > size → 拒否
//   `softether-5x/src/Cedar/Proto_SSTP.h:16-21,45-46,69`
//       MAX_SSTP_PACKET_SIZE 4096 / SSTP_TIMEOUT 20s /
//       CERT_HASH_PROTOCOL_SHA1 0x01 / _SHA256 0x02 / SSTP_NONCE_SIZE 32
//   `third_party/open-sstp-client/.../unit/sstp/ControlPacket.kt`（MIT）
//       SSTP_PACKET_TYPE_CONTROL = 0x1001（= version 0x10 + flags 0x01）、
//       各メッセージの length（REQUEST 14 / ACK 48 / CONNECTED 112 / 属性無し 8）
//   `third_party/open-sstp-client/.../unit/sstp/Attribute.kt`（MIT）
//       属性 = reserved(1) + id(1) + length(2, 12bit) + 値
//
// N1（実装を縛る事実）: 長さフィールドは 12bit マスクされる。**上限超過を送ると
// 受信側は「長さ 0」として読む無言の破壊**になるので、encode 側で必ず throw する。
// 上限そのものは `SSTPLimits`（Seam.swift）に一度だけ定義されている。ここでは再定義しない。
//
// N5: ACK の hash bitmask は**可変**として parse する。SoftEther 5.x は
// `SstpNewCryptoBindingRequestAttribute(CERT_HASH_PROTOCOL_SHA256, ...)`（Proto_SSTP.c:216-233）
// で 0x02 固定だが、0x01 のみのピア（SHA-1）が居ても壊れないこと。受信側で SHA-256 を
// 決め打ちしない。

import Foundation

// MARK: - ワイヤ定数

public enum SSTPWire {
    /// `SSTP_VERSION_1`。
    public static let version: UInt8 = 0x10
    /// 制御パケットの flags（`SSTP_MSG_FLAG_CTRL`）。
    public static let flagControl: UInt8 = 0x01
    /// データパケットの flags。
    public static let flagData: UInt8 = 0x00
    /// 長さフィールドの有効ビット（低位 12 bit）。
    public static let lengthMask: UInt16 = 0x0FFF
    /// version(1) + flags(1) + length(2)。
    public static let headerLength = 4
    /// 上記 + messageType(2) + numAttributes(2)。
    public static let controlHeaderLength = 8
    /// 属性ヘッダ: reserved(1) + id(1) + totalLength(2)。
    public static let attributeHeaderLength = 4
    /// Crypto Binding の nonce 長（`SSTP_NONCE_SIZE`）。
    public static let nonceLength = 32

    /// トランスポート層のフレーミング補助: 先頭 4 バイトから宣言長（12bit マスク後）を読む。
    /// 4 バイト未満なら `nil`（まだ判定できない）。**この値をそのまま信じてはならない**
    /// — 妥当性検査は decode 側が行う（0 や 4 未満が返り得る）。
    public static func declaredLength(of prefix: [UInt8]) -> Int? {
        guard prefix.count >= headerLength else { return nil }
        return Int((UInt16(prefix[2]) << 8 | UInt16(prefix[3])) & lengthMask)
    }
}

// MARK: - メッセージ種別と属性 ID

public enum SSTPMessageType: UInt16, Sendable, CaseIterable {
    case callConnectRequest = 0x0001
    case callConnectAck     = 0x0002
    case callConnectNak     = 0x0003
    case callConnected      = 0x0004
    case callAbort          = 0x0005
    case callDisconnect     = 0x0006
    case callDisconnectAck  = 0x0007
    case echoRequest        = 0x0008
    case echoResponse       = 0x0009
}

public enum SSTPAttributeID: UInt8, Sendable, CaseIterable {
    case noError                = 0x00
    case encapsulatedProtocolID = 0x01
    case statusInfo             = 0x02
    case cryptoBinding          = 0x03
    case cryptoBindingRequest   = 0x04
}

/// Encapsulated Protocol ID の値。`SSTP_ENCAPSULATED_PROTOCOL_PPP`。
public enum SSTPEncapsulatedProtocol: UInt16, Sendable {
    case ppp = 0x0001
}

// MARK: - エラー（拒否表。すべて別の名前付きケース）

public enum SSTPCodecError: Error, Equatable, Sendable {
    /// version が 0x10 でない。
    case unsupportedVersion(UInt8)
    /// 4 バイトのヘッダすら無い。
    case truncatedHeader(available: Int)
    /// 長さフィールド（マスク後）が 4 未満。**0x1000 が 0 にマスクされる罠もここに落ちる**。
    case declaredLengthTooSmall(Int)
    /// 宣言長がバッファより大きい（`Proto_SSTP.c` の "Oversized"）。
    case declaredLengthExceedsBuffer(declared: Int, available: Int)
    /// 制御パケットなのに messageType + numAttributes が入る余地が無い。
    case truncatedControlHeader(available: Int)
    /// flags の制御ビットが立っていないものを制御デコーダに渡した。
    case notAControlPacket(flags: UInt8)
    case unknownMessageType(UInt16)
    case unknownAttributeID(UInt8)
    /// 属性の TotalLength が 4 未満。
    case attributeLengthTooSmall(Int)
    /// 属性のデータがパケット末尾を越えている。
    case attributeExceedsPacket(offset: Int, declaredLength: Int, available: Int)
    /// numAttributes が実在バイト数より多い（次の属性ヘッダ 4 バイトが無い）。
    case attributeCountExceedsPacket(declared: Int, decoded: Int)
    /// N1: encode 結果が上限を超えた。**マスクされた長さを出さずに throw する**。
    case packetTooLong(Int)
    /// 期待した属性が無い。
    case missingAttribute(SSTPAttributeID)
    case malformedCryptoBindingRequest(valueLength: Int)
    /// N5: 既知ビットが 1 つも立っていない bitmask（fail-closed）。
    case unknownHashProtocolBitmask(UInt8)
    case malformedStatusInfo(valueLength: Int)
}

// MARK: - 属性

public struct SSTPAttribute: Sendable, Equatable {
    public let id: SSTPAttributeID
    /// 4 バイトの属性ヘッダより後ろの生バイト列。
    public let value: [UInt8]

    public init(id: SSTPAttributeID, value: [UInt8]) {
        self.id = id
        self.value = value
    }

    /// ワイヤ上の TotalLength（ヘッダ込み）。
    public var totalLength: Int { SSTPWire.attributeHeaderLength + value.count }

    func encoded() -> [UInt8] {
        let len = UInt16(totalLength)
        return [0x00, id.rawValue, UInt8(len >> 8), UInt8(len & 0xFF)] + value
    }
}

// MARK: - 制御パケット

public struct SSTPControlPacket: Sendable, Equatable {
    public let messageType: SSTPMessageType
    public let attributes: [SSTPAttribute]

    public init(messageType: SSTPMessageType, attributes: [SSTPAttribute] = []) {
        self.messageType = messageType
        self.attributes = attributes
    }

    /// ワイヤ上の総長。
    public var totalLength: Int {
        SSTPWire.controlHeaderLength + attributes.reduce(0) { $0 + $1.totalLength }
    }

    public func encoded() throws(SSTPCodecError) -> [UInt8] {
        let total = totalLength
        // N1: ここで throw しないと、受信側が 12bit マスクで「長さ 0」と読む。
        guard total <= SSTPLimits.maxSSTPPacket else { throw SSTPCodecError.packetTooLong(total) }
        var out = [UInt8]()
        out.reserveCapacity(total)
        out.append(SSTPWire.version)
        out.append(SSTPWire.flagControl)
        out.append(UInt8(total >> 8))
        out.append(UInt8(total & 0xFF))
        out.append(UInt8(messageType.rawValue >> 8))
        out.append(UInt8(messageType.rawValue & 0xFF))
        let n = UInt16(attributes.count)
        out.append(UInt8(n >> 8))
        out.append(UInt8(n & 0xFF))
        for a in attributes { out.append(contentsOf: a.encoded()) }
        return out
    }

    public static func decode(_ bytes: [UInt8]) throws(SSTPCodecError) -> SSTPControlPacket {
        let header = try SSTPPacketHeader.decode(bytes)
        guard header.isControl else { throw SSTPCodecError.notAControlPacket(flags: header.flags) }
        return try decodeControlBody(payload: header.payload)
    }

    public func attribute(_ id: SSTPAttributeID) -> SSTPAttribute? {
        attributes.first { $0.id == id }
    }

    public func requireAttribute(_ id: SSTPAttributeID) throws(SSTPCodecError) -> SSTPAttribute {
        guard let a = attribute(id) else { throw SSTPCodecError.missingAttribute(id) }
        return a
    }

    static func decodeControlBody(payload: [UInt8]) throws(SSTPCodecError) -> SSTPControlPacket {
        // Proto_SSTP.c:850-862 — type(2) + nattr(2) が入らなければ拒否。
        guard payload.count >= 4 else {
            throw SSTPCodecError.truncatedControlHeader(available: payload.count)
        }
        let rawType = UInt16(payload[0]) << 8 | UInt16(payload[1])
        guard let type = SSTPMessageType(rawValue: rawType) else {
            throw SSTPCodecError.unknownMessageType(rawType)
        }
        let declaredCount = Int(UInt16(payload[2]) << 8 | UInt16(payload[3]))

        var attributes = [SSTPAttribute]()
        attributes.reserveCapacity(declaredCount)
        var offset = 4
        while attributes.count < declaredCount {
            let remaining = payload.count - offset
            guard remaining >= SSTPWire.attributeHeaderLength else {
                // numAttributes が実在バイト数より多い。
                throw SSTPCodecError.attributeCountExceedsPacket(declared: declaredCount,
                                                                 decoded: attributes.count)
            }
            let rawID = payload[offset + 1]
            guard let id = SSTPAttributeID(rawValue: rawID) else {
                throw SSTPCodecError.unknownAttributeID(rawID)
            }
            let total = Int((UInt16(payload[offset + 2]) << 8 | UInt16(payload[offset + 3]))
                            & SSTPWire.lengthMask)
            guard total >= SSTPWire.attributeHeaderLength else {
                throw SSTPCodecError.attributeLengthTooSmall(total)
            }
            guard total <= remaining else {
                // 属性のデータがパケット末尾を越えている。offset は payload 先頭からの位置に
                // 4（SSTP ヘッダ）を足してパケット先頭基準で報告する。
                throw SSTPCodecError.attributeExceedsPacket(
                    offset: offset + SSTPWire.headerLength,
                    declaredLength: total,
                    available: remaining)
            }
            let value = Array(payload[(offset + SSTPWire.attributeHeaderLength)..<(offset + total)])
            attributes.append(SSTPAttribute(id: id, value: value))
            offset += total
        }
        return SSTPControlPacket(messageType: type, attributes: attributes)
    }
}

// MARK: - 生成のショートカット（FSM と probe パリティのため）

extension SSTPControlPacket {
    /// CONTEXT §4.6 のバイト列 `10 01 00 0e 00 01 00 01 00 01 00 06 00 01` を作る。
    public static func callConnectRequest(
        protocolID: SSTPEncapsulatedProtocol = .ppp
    ) -> SSTPControlPacket {
        let v = protocolID.rawValue
        return SSTPControlPacket(
            messageType: .callConnectRequest,
            attributes: [SSTPAttribute(id: .encapsulatedProtocolID,
                                       value: [UInt8(v >> 8), UInt8(v & 0xFF)])])
    }

    public static func echoRequest() -> SSTPControlPacket { .init(messageType: .echoRequest) }
    public static func echoResponse() -> SSTPControlPacket { .init(messageType: .echoResponse) }
    public static func abort() -> SSTPControlPacket { .init(messageType: .callAbort) }
    public static func disconnect() -> SSTPControlPacket { .init(messageType: .callDisconnect) }
    public static func disconnectAck() -> SSTPControlPacket { .init(messageType: .callDisconnectAck) }
}

// MARK: - パケットヘッダ（制御/データ共通）

struct SSTPPacketHeader {
    let flags: UInt8
    let declaredLength: Int
    let payload: [UInt8]
    var isControl: Bool { (flags & SSTPWire.flagControl) != 0 }

    static func decode(_ bytes: [UInt8]) throws(SSTPCodecError) -> SSTPPacketHeader {
        guard bytes.count >= SSTPWire.headerLength else {
            throw SSTPCodecError.truncatedHeader(available: bytes.count)
        }
        guard bytes[0] == SSTPWire.version else {
            throw SSTPCodecError.unsupportedVersion(bytes[0])
        }
        let flags = bytes[1]
        let declared = Int((UInt16(bytes[2]) << 8 | UInt16(bytes[3])) & SSTPWire.lengthMask)
        guard declared >= SSTPWire.headerLength else {
            throw SSTPCodecError.declaredLengthTooSmall(declared)
        }
        guard declared <= bytes.count else {
            throw SSTPCodecError.declaredLengthExceedsBuffer(declared: declared,
                                                             available: bytes.count)
        }
        return SSTPPacketHeader(flags: flags,
                                declaredLength: declared,
                                payload: Array(bytes[SSTPWire.headerLength..<declared]))
    }
}

// MARK: - データパケット（PPP フレームの器）

public enum SSTPDataPacket {
    /// `10 00 <length:2> <FF 03 proto payload>`。N4: HDLC 化も FCS も無い。
    public static func encode(pppFrame: [UInt8]) throws(SSTPCodecError) -> [UInt8] {
        let total = SSTPWire.headerLength + pppFrame.count
        guard total <= SSTPLimits.maxSSTPPacket else { throw SSTPCodecError.packetTooLong(total) }
        var out = [UInt8]()
        out.reserveCapacity(total)
        out.append(SSTPWire.version)
        out.append(SSTPWire.flagData)
        out.append(UInt8(total >> 8))
        out.append(UInt8(total & 0xFF))
        out.append(contentsOf: pppFrame)
        return out
    }

    /// PPP フレームを取り出す。
    public static func decode(_ bytes: [UInt8]) throws(SSTPCodecError) -> [UInt8] {
        let header = try SSTPPacketHeader.decode(bytes)
        guard !header.isControl else {
            throw SSTPCodecError.notAControlPacket(flags: header.flags)
        }
        return header.payload
    }
}

/// 受信の入口。制御とデータを 1 回のヘッダ解析で振り分ける。
public enum SSTPPacket: Sendable, Equatable {
    case control(SSTPControlPacket)
    case data(pppFrame: [UInt8])

    public static func decode(_ bytes: [UInt8]) throws(SSTPCodecError) -> SSTPPacket {
        let header = try SSTPPacketHeader.decode(bytes)
        if header.isControl {
            return .control(try SSTPControlPacket.decodeControlBody(payload: header.payload))
        }
        return .data(pppFrame: header.payload)
    }
}

// MARK: - 型付き属性: Crypto Binding Request（ACK が運ぶ nonce と bitmask）

/// `SSTP_ATTRIB_CRYPTO_BINDING_REQ`。値 = 予約 3 + bitmask 1 + nonce 32。
public struct CryptoBindingRequest: Sendable, Equatable {
    /// **生の** bitmask。N5: ここを解釈で潰さずに保持する。
    public let hashProtocolBitmask: UInt8
    public let nonce: [UInt8]

    public init(hashProtocolBitmask: UInt8, nonce: [UInt8]) {
        self.hashProtocolBitmask = hashProtocolBitmask
        self.nonce = nonce
    }

    /// bitmask のビット定義（`Proto_SSTP.h:45-46`）。
    public static let sha1Bit: UInt8 = 0x01
    public static let sha256Bit: UInt8 = 0x02

    /// ピアが提示したハッシュプロトコル（弱い順）。**SHA-256 決め打ちにしない**。
    public var offeredHashProtocols: [SSTPCryptoBinding.HashProtocol] {
        var out = [SSTPCryptoBinding.HashProtocol]()
        if hashProtocolBitmask & Self.sha1Bit != 0 { out.append(.sha1) }
        if hashProtocolBitmask & Self.sha256Bit != 0 { out.append(.sha256) }
        return out
    }

    /// 提示された中で最も強いもの。既知ビットが無ければ `nil`。
    public var preferredHashProtocol: SSTPCryptoBinding.HashProtocol? {
        offeredHashProtocols.last
    }

    /// fail-closed 版。既知ビットが無ければ throw する。
    public func requireHashProtocol() throws(SSTPCodecError) -> SSTPCryptoBinding.HashProtocol {
        guard let p = preferredHashProtocol else {
            throw SSTPCodecError.unknownHashProtocolBitmask(hashProtocolBitmask)
        }
        return p
    }

    public static func parse(_ attribute: SSTPAttribute) throws(SSTPCodecError) -> CryptoBindingRequest {
        guard attribute.id == .cryptoBindingRequest else {
            throw SSTPCodecError.missingAttribute(.cryptoBindingRequest)
        }
        // 3 予約バイト + 1 bitmask + 32 nonce = 36（属性長 40）。
        guard attribute.value.count >= 4 + SSTPWire.nonceLength else {
            throw SSTPCodecError.malformedCryptoBindingRequest(valueLength: attribute.value.count)
        }
        let bitmask = attribute.value[3]
        let nonce = Array(attribute.value[4..<(4 + SSTPWire.nonceLength)])
        let req = CryptoBindingRequest(hashProtocolBitmask: bitmask, nonce: nonce)
        // fail-closed: 何を送ればよいか決まらない bitmask はここで弾く。
        _ = try req.requireHashProtocol()
        return req
    }

    /// CALL_CONNECT_ACK からまとめて取り出す。
    public static func parse(_ packet: SSTPControlPacket) throws(SSTPCodecError) -> CryptoBindingRequest {
        try parse(try packet.requireAttribute(.cryptoBindingRequest))
    }
}

// MARK: - 型付き属性: STATUS_INFO（NAK / ABORT が運ぶ理由）

public struct SSTPStatusInfo: Sendable, Equatable {
    /// どの属性についての状態か（`SstpNewStatusInfoAttribute` の第 1 引数）。
    public let targetAttributeID: UInt8
    public let status: UInt32
    /// 付随データ（`Attribute.kt` の holder。最大 64 バイト）。
    public let holder: [UInt8]

    public init(targetAttributeID: UInt8, status: UInt32, holder: [UInt8] = []) {
        self.targetAttributeID = targetAttributeID
        self.status = status
        self.holder = holder
    }

    /// 値 = 予約 3 + targetId 1 + status 4 (+ holder)。属性長の最小は 12。
    public static func parse(_ attribute: SSTPAttribute) throws(SSTPCodecError) -> SSTPStatusInfo {
        guard attribute.value.count >= 8 else {
            throw SSTPCodecError.malformedStatusInfo(valueLength: attribute.value.count)
        }
        let target = attribute.value[3]
        let status = UInt32(attribute.value[4]) << 24 | UInt32(attribute.value[5]) << 16
                   | UInt32(attribute.value[6]) << 8  | UInt32(attribute.value[7])
        return SSTPStatusInfo(targetAttributeID: target,
                              status: status,
                              holder: Array(attribute.value[8...]))
    }

    /// 制御パケットから最初の STATUS_INFO を取り出す（無ければ nil）。
    /// ABORT / NAK は status 属性を持たないこともある（`TerminatePacket` の numAttribute 0）。
    public static func first(in packet: SSTPControlPacket) -> SSTPStatusInfo? {
        guard let a = packet.attribute(.statusInfo) else { return nil }
        return try? parse(a)
    }

}

// MARK: - 他レーン所有の型への Sendable 付与

/// `SSTPCryptoBinding.HashProtocol` は連想値を持たない enum なので実質的に Sendable だが、
/// 宣言が `Crypto/SSTPCryptoBinding.swift`（他レーン所有・ここでは触らない）にあるため、
/// 別ファイルからの適合はコンパイラが `@unchecked` を要求する
/// （"conformance to 'Sendable' must occur in the same source file"）。
/// **検査の回避ではない**: 値を持たない enum は定義上データ競合を起こさない。
/// 本来の直し方は宣言側に `Sendable` を足すこと（Crypto レーンへの申し送り）。
extension SSTPCryptoBinding.HashProtocol: @unchecked Sendable {}
