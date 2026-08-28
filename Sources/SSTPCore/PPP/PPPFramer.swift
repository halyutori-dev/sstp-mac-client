// PPPFramer.swift — W1-4. The one framer the SSTP transport is allowed to build.
//
// N4: PPP inside SSTP is raw — `FF 03 <proto:2> <payload>`, no HDLC flags, no
// escaping, no FCS. PLAN W1-4 asks for a pin that "the SSTP transport only ever
// constructs the raw framer", so that a dual-mode framer cannot introduce the
// N2 desynchronisation. The pin here is STRUCTURAL rather than a runtime flag:
// this type has no HDLC mode to select. `PPPHDLC` is a separate, deliberately
// unwired utility.
//
// The envelope arithmetic itself lives in the frozen PPPEnvelope; this type adds
// the receive-side N1 ceiling that the envelope decoder does not enforce.

import Foundation

public struct PPPFramer: Sendable {
    /// The only framer. Raw, always emits `FF 03`, tolerates its absence on receive.
    public static let sstp = PPPFramer()

    private init() {}

    /// Always `FF 03 <proto:2> <payload>`. Throws `PPPEnvelopeError.tooLong`
    /// past `SSTPLimits.maxPPPFrame` (N1: an over-long frame's length field is
    /// masked to 12 bits and read as zero by the peer — silent corruption).
    public func encode(_ proto: PPPProtocol, payload: [UInt8]) throws -> [UInt8] {
        try PPPEnvelope.encode(proto, payload: payload)
    }

    /// Accepts a frame with or without `FF 03` (a peer may be using ACFC even
    /// though we never negotiate it).
    public func decode(_ frame: [UInt8]) throws -> (proto: PPPProtocol, payload: [UInt8]) {
        guard frame.count <= SSTPLimits.maxPPPFrame else {
            throw PPPEnvelopeError.tooLong(frame.count)
        }
        return try PPPEnvelope.decode(frame)
    }

    /// Like `decode`, but keeps the protocol number when it is one we have no
    /// case for, so LCP can Protocol-Reject it instead of dropping it silently
    /// (RFC 1661 §5.7).
    public func decodeTolerantly(_ frame: [UInt8]) throws
    -> (proto: PPPProtocol?, rawProtocol: UInt16, payload: [UInt8]) {
        guard frame.count <= SSTPLimits.maxPPPFrame else {
            throw PPPEnvelopeError.tooLong(frame.count)
        }
        guard frame.count >= 2 else { throw PPPEnvelopeError.tooShort(frame.count) }
        var i = 0
        if frame.count >= 4, frame[0] == PPPEnvelope.addressField,
           frame[1] == PPPEnvelope.controlField {
            i = 2
        }
        guard frame.count >= i + 2 else { throw PPPEnvelopeError.tooShort(frame.count) }
        let raw = UInt16(frame[i]) << 8 | UInt16(frame[i + 1])
        return (PPPProtocol(rawValue: raw), raw, Array(frame[(i + 2)...]))
    }
}
