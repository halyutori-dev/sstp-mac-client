// PPPOption.swift — W1-4. The PPP configuration-option TLV codec.
//
// The `FF 03 <proto:2>` envelope and the `code/identifier/length` control header
// are FROZEN in PPPEnvelope.swift (lead-owned). This file adds only the layer
// above them: the `type / length / value` options that LCP and IPCP negotiate.
//
// Wire shape (RFC 1661 §6, RFC 1332 §3):
//     +--------+--------+--------+---
//     |  Type  | Length |    Data ...
//     +--------+--------+--------+---
// `Length` counts Type and Length themselves, so the minimum legal value is 2.
//
// Primary oracle: `sstp-fcs.c:207-209` in sstp-client 1.0.20 carries a real
// 28-byte LCP Configure-Request whose option field exercises 2-, 4-, and 6-byte
// options plus two flag options. See PPPOptionTests.

import Foundation

// MARK: - The generic TLV

/// One PPP configuration option, kept as raw bytes so it can be echoed back
/// verbatim in a Configure-Ack or Configure-Reject (RFC 1661 §5.2/5.4 both
/// require the *received* option bytes, not our re-interpretation of them).
public struct PPPOption: Sendable, Equatable {
    public var type: UInt8
    public var value: [UInt8]

    public init(type: UInt8, value: [UInt8]) {
        self.type = type
        self.value = value
    }

    /// The on-wire `Length` field: 2 header bytes + the value.
    public var length: Int { 2 + value.count }

    public func encoded() -> [UInt8] { [type, UInt8(truncatingIfNeeded: length)] + value }
}

public enum PPPOptionError: Error, Equatable {
    /// Fewer than the 2 header bytes remain.
    case truncatedHeader(offset: Int)
    /// `Length` < 2. Left unchecked this makes the decode loop non-terminating.
    case badLength(type: UInt8, length: Int, offset: Int)
    /// `Length` claims more bytes than remain in the option field.
    case truncatedValue(type: UInt8, need: Int, have: Int)
    /// A single option larger than any frame we may send.
    case optionTooLong(type: UInt8, length: Int)
}

public enum PPPOptionCodec {
    public static func encode(_ options: [PPPOption]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(options.reduce(0) { $0 + $1.length })
        for option in options { out.append(contentsOf: option.encoded()) }
        return out
    }

    /// Decodes the whole option field. Every failure is named; nothing is skipped
    /// silently, because a silently-dropped option becomes an option we neither
    /// acknowledged nor rejected, and the peer then waits forever.
    public static func decode(_ bytes: [UInt8]) throws -> [PPPOption] {
        var out: [PPPOption] = []
        var i = 0
        while i < bytes.count {
            guard i + 2 <= bytes.count else { throw PPPOptionError.truncatedHeader(offset: i) }
            let type = bytes[i]
            let length = Int(bytes[i + 1])
            guard length >= 2 else {
                throw PPPOptionError.badLength(type: type, length: length, offset: i)
            }
            guard i + length <= bytes.count else {
                throw PPPOptionError.truncatedValue(type: type, need: length, have: bytes.count - i)
            }
            out.append(PPPOption(type: type, value: Array(bytes[(i + 2)..<(i + length)])))
            i += length
        }
        return out
    }
}

// MARK: - LCP option semantics (RFC 1661 §6)

public enum LCPOptionType: UInt8, Sendable, CaseIterable {
    case mru = 1                                    // RFC 1661 §6.1
    case asyncControlCharacterMap = 2               // RFC 1662 §7.1
    case authenticationProtocol = 3                 // RFC 1661 §6.2
    case magicNumber = 5                            // RFC 1661 §6.4
    case protocolFieldCompression = 7               // RFC 1661 §6.5
    case addressAndControlFieldCompression = 8      // RFC 1661 §6.6
}

/// Authentication-Protocol values carried inside option type 3.
public enum LCPAuthProtocol {
    public static let pap: UInt16 = 0xC023          // RFC 1334
    public static let chap: UInt16 = 0xC223         // RFC 1994
    public static let eap: UInt16 = 0xC227          // RFC 3748
}

/// CHAP Algorithm byte (the single data octet after the protocol in option 3).
public enum LCPCHAPAlgorithm {
    /// MS-CHAP-V2 (RFC 2759 §3).
    /// 出典は PPPCHAPAlgorithm（seam）。ここでは再定義せず転送する。
    public static let msCHAPv2: UInt8 = PPPCHAPAlgorithm.msCHAPv2
}

/// A typed view of one LCP option.
///
/// A known type whose length or value shape is wrong becomes `.unrecognized`
/// rather than being coerced: that keeps the raw bytes available so the state
/// machine can Configure-Reject the option verbatim (fail-closed — we never
/// pretend to have understood something we did not).
public enum LCPOption: Sendable, Equatable {
    case mru(UInt16)
    case asyncControlCharacterMap(UInt32)
    case authenticationProtocol(protocol: UInt16, data: [UInt8])
    case magicNumber(UInt32)
    case protocolFieldCompression
    case addressAndControlFieldCompression
    /// An unknown type, or a known type we could not parse.
    case unrecognized(PPPOption)

    public init(_ tlv: PPPOption) {
        switch LCPOptionType(rawValue: tlv.type) {
        case .mru where tlv.value.count == 2:
            self = .mru(UInt16(tlv.value[0]) << 8 | UInt16(tlv.value[1]))
        case .asyncControlCharacterMap where tlv.value.count == 4:
            self = .asyncControlCharacterMap(Self.be32(tlv.value))
        case .authenticationProtocol where tlv.value.count >= 2:
            self = .authenticationProtocol(protocol: UInt16(tlv.value[0]) << 8 | UInt16(tlv.value[1]),
                                           data: Array(tlv.value.dropFirst(2)))
        case .magicNumber where tlv.value.count == 4:
            self = .magicNumber(Self.be32(tlv.value))
        case .protocolFieldCompression where tlv.value.isEmpty:
            self = .protocolFieldCompression
        case .addressAndControlFieldCompression where tlv.value.isEmpty:
            self = .addressAndControlFieldCompression
        default:
            self = .unrecognized(tlv)
        }
    }

    public var tlv: PPPOption {
        switch self {
        case .mru(let v):
            return PPPOption(type: LCPOptionType.mru.rawValue,
                             value: [UInt8(v >> 8), UInt8(v & 0xFF)])
        case .asyncControlCharacterMap(let v):
            return PPPOption(type: LCPOptionType.asyncControlCharacterMap.rawValue,
                             value: Self.bytes32(v))
        case .authenticationProtocol(let proto, let data):
            return PPPOption(type: LCPOptionType.authenticationProtocol.rawValue,
                             value: [UInt8(proto >> 8), UInt8(proto & 0xFF)] + data)
        case .magicNumber(let v):
            return PPPOption(type: LCPOptionType.magicNumber.rawValue, value: Self.bytes32(v))
        case .protocolFieldCompression:
            return PPPOption(type: LCPOptionType.protocolFieldCompression.rawValue, value: [])
        case .addressAndControlFieldCompression:
            return PPPOption(type: LCPOptionType.addressAndControlFieldCompression.rawValue,
                             value: [])
        case .unrecognized(let tlv):
            return tlv
        }
    }

    /// The on-wire option type, including for options we could not parse.
    public var typeCode: UInt8 { tlv.type }

    private static func be32(_ b: [UInt8]) -> UInt32 {
        UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    private static func bytes32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }
}
