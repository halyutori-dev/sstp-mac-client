// IPCPPacket.swift — W1-8. IPCP packet and option shapes (RFC 1332 + RFC 1877)
// on top of the frozen PPPControlHeader and the W1-4 option TLV codec.
//
// RFC 1332 §2: "IPCP uses the same packet exchange mechanism as the Link
// Control Protocol." So the code/identifier/length header is the same frozen
// `PPPControlHeader`, the option field is the same `PPPOptionCodec` TLV field,
// and the code numbers are the same as LCP's — which is why `LCPCode` is reused
// here rather than mirrored into a second enum (a mirrored wire constant is
// exactly the kind of copy that drifts; see PPPEnvelope.swift on PPPCHAPAlgorithm).
//
// The reuse is NOT total, and the difference is the fail-closed part: RFC 1332 §2
// admits only codes 1-7. Codes 8-11 (Protocol-Reject, Echo-Request/Reply,
// Discard-Request) are LCP-only, so an IPCP packet carrying one is not an echo —
// it is a packet we must Code-Reject. `IPCPPacket.validCodes` is that allowlist,
// pinned by IPCPTests.

import Foundation

// MARK: - An IPv4 address on the wire

/// A 4-octet IPv4 address as it appears inside an IPCP option.
///
/// Deliberately NOT called `IPv4Address`: the consumer of this type is the
/// NetworkExtension provider (W3-2), which imports `Network` and would then have
/// two unqualified `IPv4Address` types in scope.
public struct PPPIPv4Address: Sendable, Equatable, Hashable, CustomStringConvertible {
    /// The address as a 32-bit value in host order; the wire form is big-endian.
    public let raw: UInt32

    public init(_ raw: UInt32) { self.raw = raw }

    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        raw = UInt32(a) << 24 | UInt32(b) << 16 | UInt32(c) << 8 | UInt32(d)
    }

    /// `nil` unless exactly 4 octets — a 3- or 5-octet "address" is a malformed
    /// option, not an address to guess at.
    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 else { return nil }
        self.init(bytes[0], bytes[1], bytes[2], bytes[3])
    }

    public var bytes: [UInt8] {
        [UInt8(raw >> 24 & 0xFF), UInt8(raw >> 16 & 0xFF),
         UInt8(raw >> 8 & 0xFF), UInt8(raw & 0xFF)]
    }

    /// RFC 1332 §3.3: 0.0.0.0 in a Configure-Request means "please tell me".
    /// It is therefore never a usable *result*, which is what makes it safe to
    /// treat as "absent" everywhere in this lane.
    public static let unspecified = PPPIPv4Address(0)

    public var isUnspecified: Bool { raw == 0 }

    public var description: String { bytes.map(String.init).joined(separator: ".") }
}

// MARK: - Option semantics (RFC 1332 §3, RFC 1877 §1)

/// The IPCP option numbers.
///
/// Values cross-checked against the reference implementation at the pinned
/// commit the W0-1 local server runs — `src/Cedar/Proto_PPP.h:95-99`
/// (SoftEtherVPN 5.x @ 84069c1238bcd53822a930a292560f58266958e6).
public enum IPCPOptionType: UInt8, Sendable, CaseIterable {
    /// RFC 1332 §3.1. Deprecated by §3.3 and never offered; listed so a peer
    /// asking for it is recognisably a *known* option we still refuse.
    case ipAddresses = 1
    /// RFC 1332 §3.2 (Van Jacobson header compression). We do not implement it.
    case ipCompressionProtocol = 2
    /// RFC 1332 §3.3.
    case ipAddress = 3
    /// RFC 1877 §1.1.
    case primaryDNS = 129
    /// RFC 1877 §1.2 (NetBIOS name server). Never offered.
    case primaryNBNS = 130
    /// RFC 1877 §1.3.
    case secondaryDNS = 131
    /// RFC 1877 §1.4 (NetBIOS name server). Never offered.
    case secondaryNBNS = 132
}

/// A typed view of one IPCP option.
///
/// Only the three options this client negotiates get a typed case. Everything
/// else — including the known-but-unimplemented ones (1, 2, 130, 132) — stays
/// `.unrecognized` with its raw bytes intact, so the state machine can
/// Configure-Reject it verbatim (RFC 1661 §5.4 requires the *received* bytes).
/// Fail-closed: we never coerce an option whose shape we did not understand.
public enum IPCPOption: Sendable, Equatable {
    case ipAddress(PPPIPv4Address)
    case primaryDNS(PPPIPv4Address)
    case secondaryDNS(PPPIPv4Address)
    case unrecognized(PPPOption)

    public init(_ tlv: PPPOption) {
        switch IPCPOptionType(rawValue: tlv.type) {
        case .ipAddress:
            self = PPPIPv4Address(bytes: tlv.value).map { .ipAddress($0) } ?? .unrecognized(tlv)
        case .primaryDNS:
            self = PPPIPv4Address(bytes: tlv.value).map { .primaryDNS($0) } ?? .unrecognized(tlv)
        case .secondaryDNS:
            self = PPPIPv4Address(bytes: tlv.value).map { .secondaryDNS($0) } ?? .unrecognized(tlv)
        case .ipAddresses, .ipCompressionProtocol, .primaryNBNS, .secondaryNBNS, nil:
            self = .unrecognized(tlv)
        }
    }

    public var tlv: PPPOption {
        switch self {
        case .ipAddress(let a):
            return PPPOption(type: IPCPOptionType.ipAddress.rawValue, value: a.bytes)
        case .primaryDNS(let a):
            return PPPOption(type: IPCPOptionType.primaryDNS.rawValue, value: a.bytes)
        case .secondaryDNS(let a):
            return PPPOption(type: IPCPOptionType.secondaryDNS.rawValue, value: a.bytes)
        case .unrecognized(let tlv):
            return tlv
        }
    }

    /// The on-wire option type, including for options we could not parse.
    public var typeCode: UInt8 { tlv.type }

    /// The address this option carries, for the three options that carry one.
    public var address: PPPIPv4Address? {
        switch self {
        case .ipAddress(let a), .primaryDNS(let a), .secondaryDNS(let a): return a
        case .unrecognized: return nil
        }
    }
}

// MARK: - Packets

public enum IPCPPacketError: Error, Equatable {
    case header(PPPEnvelopeError)
    case options(PPPOptionError)
}

public enum IPCPPacket: Sendable, Equatable {
    case configure(code: LCPCode, identifier: UInt8, options: [IPCPOption])
    case terminate(code: LCPCode, identifier: UInt8, data: [UInt8])
    case codeReject(identifier: UInt8, rejected: [UInt8])
    /// A code IPCP has no meaning for — an unassigned code, or one of LCP's
    /// link-layer-only codes 8-11. Kept rather than dropped so the state machine
    /// can answer with a Code-Reject (RFC 1661 §5.6).
    case unknownCode(code: UInt8, identifier: UInt8, data: [UInt8])

    /// RFC 1332 §2: IPCP admits LCP codes 1-7 only. An allowlist, so a code we
    /// never considered is refused instead of being silently reinterpreted.
    public static let validCodes: Set<LCPCode> = [
        .configureRequest, .configureAck, .configureNak, .configureReject,
        .terminateRequest, .terminateAck, .codeReject,
    ]

    public var code: UInt8 {
        switch self {
        case .configure(let c, _, _): return c.rawValue
        case .terminate(let c, _, _): return c.rawValue
        case .codeReject: return LCPCode.codeReject.rawValue
        case .unknownCode(let c, _, _): return c
        }
    }

    /// The IPCP packet bytes — i.e. what follows `FF 03 80 21`.
    public func encoded() -> [UInt8] {
        let header: PPPControlHeader
        switch self {
        case .configure(let c, let id, let options):
            header = PPPControlHeader(code: c.rawValue, identifier: id,
                                      payload: PPPOptionCodec.encode(options.map(\.tlv)))
        case .terminate(let c, let id, let data):
            header = PPPControlHeader(code: c.rawValue, identifier: id, payload: data)
        case .codeReject(let id, let rejected):
            header = PPPControlHeader(code: LCPCode.codeReject.rawValue, identifier: id,
                                      payload: rejected)
        case .unknownCode(let c, let id, let data):
            header = PPPControlHeader(code: c, identifier: id, payload: data)
        }
        return header.encoded()
    }

    /// A complete PPP frame, raw-framed (N4).
    public func frame() throws -> [UInt8] {
        try PPPFramer.sstp.encode(.ipcp, payload: encoded())
    }

    public static func decode(_ bytes: [UInt8]) throws -> IPCPPacket {
        // The code / identifier / length arithmetic belongs to the FROZEN
        // PPPControlHeader; reusing it keeps one source of truth for the header.
        let header: PPPControlHeader
        do {
            header = try PPPControlHeader.decode(bytes)
        } catch let error as PPPEnvelopeError {
            throw IPCPPacketError.header(error)
        }
        let code = header.code
        let identifier = header.identifier
        let body = header.payload          // already sliced to Length (RFC 1661 §5.1)

        guard let known = LCPCode(rawValue: code), Self.validCodes.contains(known) else {
            return .unknownCode(code: code, identifier: identifier, data: body)
        }

        switch known {
        case .configureRequest, .configureAck, .configureNak, .configureReject:
            do {
                let options = try PPPOptionCodec.decode(body).map(IPCPOption.init)
                return .configure(code: known, identifier: identifier, options: options)
            } catch let e as PPPOptionError {
                throw IPCPPacketError.options(e)
            }
        case .terminateRequest, .terminateAck:
            return .terminate(code: known, identifier: identifier, data: body)
        case .codeReject:
            return .codeReject(identifier: identifier, rejected: body)
        case .protocolReject, .echoRequest, .echoReply, .discardRequest:
            // Unreachable: excluded by `validCodes` above. Kept explicit so
            // adding a code to LCPCode cannot fall into a `default` silently.
            return .unknownCode(code: code, identifier: identifier, data: body)
        }
    }
}
