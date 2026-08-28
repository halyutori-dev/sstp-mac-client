// LCPPacket.swift — W1-4/W1-5. LCP packet shapes on top of the frozen
// PPPControlHeader (code / identifier / length).
//
// Codes: RFC 1661 §5. The Configure-* family carries options; Terminate-*,
// Code-Reject carry opaque data; Protocol-Reject carries a protocol number then
// the rejected information; Echo-*/Discard carry a magic number then data.

import Foundation

public enum LCPCode: UInt8, Sendable, CaseIterable {
    case configureRequest = 1       // RFC 1661 §5.1
    case configureAck = 2           // RFC 1661 §5.2
    case configureNak = 3           // RFC 1661 §5.3
    case configureReject = 4        // RFC 1661 §5.4
    case terminateRequest = 5       // RFC 1661 §5.5
    case terminateAck = 6           // RFC 1661 §5.5
    case codeReject = 7             // RFC 1661 §5.6
    case protocolReject = 8         // RFC 1661 §5.7
    case echoRequest = 9            // RFC 1661 §5.8
    case echoReply = 10             // RFC 1661 §5.8
    case discardRequest = 11        // RFC 1661 §5.9
}

public enum LCPPacketError: Error, Equatable {
    /// The frozen `PPPControlHeader` rejected the code/identifier/length prefix.
    case header(PPPEnvelopeError)
    case options(PPPOptionError)
    /// Protocol-Reject / Echo bodies that cannot hold their fixed prefix.
    case truncatedBody(code: UInt8, need: Int, have: Int)
}

public enum LCPPacket: Sendable, Equatable {
    case configure(code: LCPCode, identifier: UInt8, options: [LCPOption])
    case terminate(code: LCPCode, identifier: UInt8, data: [UInt8])
    case codeReject(identifier: UInt8, rejected: [UInt8])
    case protocolReject(identifier: UInt8, rejectedProtocol: UInt16, info: [UInt8])
    case echo(code: LCPCode, identifier: UInt8, magicNumber: UInt32, data: [UInt8])
    /// A code this implementation has no case for. Kept (rather than dropped) so
    /// the state machine can answer with a Code-Reject (RFC 1661 §5.6).
    case unknownCode(code: UInt8, identifier: UInt8, data: [UInt8])

    public var code: UInt8 {
        switch self {
        case .configure(let c, _, _): return c.rawValue
        case .terminate(let c, _, _): return c.rawValue
        case .codeReject: return LCPCode.codeReject.rawValue
        case .protocolReject: return LCPCode.protocolReject.rawValue
        case .echo(let c, _, _, _): return c.rawValue
        case .unknownCode(let c, _, _): return c
        }
    }

    public var identifier: UInt8 {
        switch self {
        case .configure(_, let id, _), .terminate(_, let id, _), .codeReject(let id, _),
             .protocolReject(let id, _, _), .echo(_, let id, _, _), .unknownCode(_, let id, _):
            return id
        }
    }

    /// The LCP packet bytes — i.e. what follows `FF 03 C0 21`.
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
        case .protocolReject(let id, let proto, let info):
            header = PPPControlHeader(code: LCPCode.protocolReject.rawValue, identifier: id,
                                      payload: [UInt8(proto >> 8), UInt8(proto & 0xFF)] + info)
        case .echo(let c, let id, let magic, let data):
            let m = [UInt8(magic >> 24 & 0xFF), UInt8(magic >> 16 & 0xFF),
                     UInt8(magic >> 8 & 0xFF), UInt8(magic & 0xFF)]
            header = PPPControlHeader(code: c.rawValue, identifier: id, payload: m + data)
        case .unknownCode(let c, let id, let data):
            header = PPPControlHeader(code: c, identifier: id, payload: data)
        }
        return header.encoded()
    }

    /// A complete PPP frame, raw-framed (N4).
    public func frame() throws -> [UInt8] {
        try PPPFramer.sstp.encode(.lcp, payload: encoded())
    }

    public static func decode(_ bytes: [UInt8]) throws -> LCPPacket {
        // The code / identifier / length arithmetic belongs to the FROZEN
        // PPPControlHeader. Reusing it instead of re-deriving it here keeps one
        // source of truth for the header — a second copy is exactly the kind of
        // duplicate that drifts. Pinned by
        // PPPOptionTests.testLCPPacketDecode_agreesWithTheFrozenControlHeader.
        let header: PPPControlHeader
        do {
            header = try PPPControlHeader.decode(bytes)
        } catch let error as PPPEnvelopeError {
            throw LCPPacketError.header(error)
        }
        let code = header.code
        let identifier = header.identifier
        // RFC 1661 §5.1: octets beyond the Length field are padding and ignored,
        // which PPPControlHeader already does by slicing to `length`.
        let body = header.payload

        switch LCPCode(rawValue: code) {
        case .configureRequest, .configureAck, .configureNak, .configureReject:
            do {
                let options = try PPPOptionCodec.decode(body).map(LCPOption.init)
                return .configure(code: LCPCode(rawValue: code)!, identifier: identifier,
                                  options: options)
            } catch let e as PPPOptionError {
                throw LCPPacketError.options(e)
            }
        case .terminateRequest, .terminateAck:
            return .terminate(code: LCPCode(rawValue: code)!, identifier: identifier, data: body)
        case .codeReject:
            return .codeReject(identifier: identifier, rejected: body)
        case .protocolReject:
            guard body.count >= 2 else {
                throw LCPPacketError.truncatedBody(code: code, need: 2, have: body.count)
            }
            return .protocolReject(identifier: identifier,
                                   rejectedProtocol: UInt16(body[0]) << 8 | UInt16(body[1]),
                                   info: Array(body.dropFirst(2)))
        case .echoRequest, .echoReply, .discardRequest:
            guard body.count >= 4 else {
                throw LCPPacketError.truncatedBody(code: code, need: 4, have: body.count)
            }
            let magic = UInt32(body[0]) << 24 | UInt32(body[1]) << 16
                      | UInt32(body[2]) << 8 | UInt32(body[3])
            return .echo(code: LCPCode(rawValue: code)!, identifier: identifier,
                         magicNumber: magic, data: Array(body.dropFirst(4)))
        case nil:
            return .unknownCode(code: code, identifier: identifier, data: body)
        }
    }
}
