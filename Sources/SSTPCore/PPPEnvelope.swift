// PPPEnvelope.swift — 凍結された契約（リード所有）。
// PPP の「封筒」だけをここに置き、LCP のオプション TLV と各認証プロトコルは
// それぞれのレーンが実装する。これにより認証レーンと LCP レーンを並列化できる。
//
// N4（一次資料で確認）: SSTP データパケット内の PPP は HDLC フレーム化されず FCS も付かない。
// 送信は常に `FF 03 <protocol:2> <payload>`。受信は `FF 03` が無い形も受理する（ピアの ACFC）。

import Foundation

/// CHAP のアルゴリズム識別子（PPP のワイヤ定数）。
/// LCP の Authentication-Protocol オプションと CHAP の認証器の両方が参照するため、
/// **ここが唯一の出典**。レーンごとに定義すると必ずドリフトする。
public enum PPPCHAPAlgorithm {
    /// RFC 2759 の MS-CHAP-V2。
    public static let msCHAPv2: UInt8 = 0x81
}

/// PPP プロトコル番号。
public enum PPPProtocol: UInt16, Sendable, CaseIterable {
    case lcp    = 0xC021
    case pap    = 0xC023
    case chap   = 0xC223
    case ipcp   = 0x8021
    case ipv6cp = 0x8057
    case ccp    = 0x80FD
    case ipv4   = 0x0021
    case ipv6   = 0x0057
}

public enum PPPEnvelopeError: Error, Equatable {
    case tooShort(Int)
    case tooLong(Int)          // N1: PPP フレームは 4091 バイトまで
    case unknownProtocol(UInt16)
}

/// `FF 03 <protocol:2> <payload>` の組み立てと分解のみを担う。
public enum PPPEnvelope {
    public static let addressField: UInt8 = 0xFF
    public static let controlField: UInt8 = 0x03

    /// 送信用: 常に `FF 03` を付ける。
    public static func encode(_ proto: PPPProtocol, payload: [UInt8]) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(4 + payload.count)
        out.append(addressField); out.append(controlField)
        out.append(UInt8(proto.rawValue >> 8)); out.append(UInt8(proto.rawValue & 0xFF))
        out.append(contentsOf: payload)
        guard out.count <= SSTPLimits.maxPPPFrame else { throw PPPEnvelopeError.tooLong(out.count) }
        return out
    }

    /// 受信用: `FF 03` があっても無くても受理する（ピアが ACFC を使う場合がある）。
    public static func decode(_ frame: [UInt8]) throws -> (proto: PPPProtocol, payload: [UInt8]) {
        guard frame.count >= 2 else { throw PPPEnvelopeError.tooShort(frame.count) }
        var i = 0
        if frame.count >= 4, frame[0] == addressField, frame[1] == controlField { i = 2 }
        guard frame.count >= i + 2 else { throw PPPEnvelopeError.tooShort(frame.count) }
        let raw = (UInt16(frame[i]) << 8) | UInt16(frame[i + 1])
        guard let proto = PPPProtocol(rawValue: raw) else { throw PPPEnvelopeError.unknownProtocol(raw) }
        return (proto, Array(frame[(i + 2)...]))
    }
}

/// LCP / IPCP / 認証プロトコルが共有する「code / identifier / length + データ」のヘッダ。
public struct PPPControlHeader: Sendable, Equatable {
    public var code: UInt8
    public var identifier: UInt8
    public var payload: [UInt8]          // length フィールドは encode/decode で扱う

    public init(code: UInt8, identifier: UInt8, payload: [UInt8]) {
        self.code = code; self.identifier = identifier; self.payload = payload
    }

    public func encoded() -> [UInt8] {
        let len = UInt16(4 + payload.count)
        return [code, identifier, UInt8(len >> 8), UInt8(len & 0xFF)] + payload
    }

    public static func decode(_ bytes: [UInt8]) throws -> PPPControlHeader {
        guard bytes.count >= 4 else { throw PPPEnvelopeError.tooShort(bytes.count) }
        let len = Int((UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
        guard len >= 4, len <= bytes.count else { throw PPPEnvelopeError.tooShort(len) }
        return PPPControlHeader(code: bytes[0], identifier: bytes[1],
                                payload: Array(bytes[4..<len]))
    }
}
