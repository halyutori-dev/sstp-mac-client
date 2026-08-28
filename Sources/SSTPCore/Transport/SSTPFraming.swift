// SSTPFraming.swift — W2-1. Turning a TLS byte stream into the units the
// already-tested layers expect.
//
// `SSTPControlStateMachine.receive(_:now:)` takes exactly ONE complete SSTP
// packet. TLS gives us arbitrary chunk boundaries. Something has to sit between
// them, and that something is the most likely place to introduce N2's failure
// mode (a length field read wrong => the stream desynchronises and the peer goes
// silent forever), so it lives here as a pure value type with its own tests
// rather than inline in the driver.
//
// Two deliberate non-decisions:
//
//  * The framer does NOT validate the version byte. `SSTPPacket.decode` already
//    rejects anything but 0x10 with a named error, and the state machine turns
//    that into an ABORT + close (fail-closed, N2). Checking it twice would mean
//    the desync path had two owners and the machine's ABORT branch would become
//    unreachable — i.e. untested in production.
//
//  * The framer DOES reject a declared length below the 4-byte header, because
//    it cannot make progress on one: consuming 0 bytes would spin forever and
//    consuming 4 would invent a boundary the peer never sent. This is the same
//    ruling `SSTPPacketHeader.decode` makes (`declaredLengthTooSmall`), and it is
//    where the 12-bit mask lands a 0x1000-length packet.
//
// The declared length is already bounded by `SSTPWire.declaredLength` masking to
// 12 bits, so it can never exceed `SSTPLimits.maxSSTPPacket` (4095). There is a
// test pinning that, so nobody has to trust the sentence.

import Foundation

public enum SSTPFramingError: Error, Equatable, Sendable {
    /// The HTTP response head grew past `HTTPResponseHeadParser.maxHeadBytes`
    /// without a CRLFCRLF. Refusing to buffer without bound.
    case httpHeadTooLong(bufferedBytes: Int)
    /// The status line was not `HTTP/<v> <code> …`.
    case malformedHTTPStatusLine(String)
    /// N2: a declared length below the 4-byte header. The stream is desynchronised;
    /// no forward progress is possible without inventing a boundary.
    case invalidDeclaredLength(Int)
}

// MARK: - HTTP response head

/// Reads the `SSTP_DUPLEX_POST` response head and hands back whatever bytes
/// followed it, because SoftEther can put the first SSTP packet in the same TCP
/// segment as the header block.
public struct HTTPResponseHeadParser: Sendable {
    /// Bounded so a peer that never terminates the head cannot make us allocate.
    /// SoftEther's response is ~150 bytes; a real HTTP head is well under 8 KiB.
    public static let maxHeadBytes = 8192

    private static let terminator: [UInt8] = Array("\r\n\r\n".utf8)

    private var buffer: [UInt8] = []
    public private(set) var statusCode: Int?
    /// Bytes that arrived after the head terminator. The caller feeds these to
    /// `SSTPPacketFramer`; dropping them loses the first control packet.
    public private(set) var leftover: [UInt8] = []
    public var isComplete: Bool { statusCode != nil }

    public init() {}

    /// Feed one chunk. Idempotent once complete: extra bytes are appended to
    /// `leftover` so nothing is dropped if the caller keeps feeding.
    public mutating func feed(_ bytes: [UInt8]) throws(SSTPFramingError) {
        if isComplete {
            leftover += bytes
            return
        }
        buffer += bytes
        guard let end = Self.indexOfTerminator(in: buffer) else {
            guard buffer.count <= Self.maxHeadBytes else {
                throw .httpHeadTooLong(bufferedBytes: buffer.count)
            }
            return
        }
        let head = Array(buffer[0..<end])
        leftover = Array(buffer[(end + Self.terminator.count)...])
        buffer = []
        statusCode = try Self.parseStatusCode(head)
    }

    /// Takes the post-head bytes exactly once, so a caller in a loop cannot feed
    /// the same bytes to the packet framer twice.
    public mutating func takeLeftover() -> [UInt8] {
        defer { leftover = [] }
        return leftover
    }

    static func indexOfTerminator(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= terminator.count else { return nil }
        for i in 0...(bytes.count - terminator.count) {
            if Array(bytes[i..<(i + terminator.count)]) == terminator { return i }
        }
        return nil
    }

    static func parseStatusCode(_ head: [UInt8]) throws(SSTPFramingError) -> Int {
        let text = String(decoding: head, as: UTF8.self)
        let firstLine = text.split(separator: "\r\n", maxSplits: 1,
                                   omittingEmptySubsequences: false).first.map(String.init) ?? text
        let fields = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 2, fields[0].uppercased().hasPrefix("HTTP/"),
              let code = Int(fields[1]), (100...599).contains(code) else {
            throw .malformedHTTPStatusLine(firstLine)
        }
        return code
    }
}

// MARK: - SSTP packet framing

/// Splits a byte stream into whole SSTP packets using the 12-bit-masked length
/// field. Nothing here interprets a packet: that is `SSTPPacket.decode`'s job.
public struct SSTPPacketFramer: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    public mutating func feed(_ bytes: [UInt8]) {
        buffer += bytes
    }

    /// The next whole packet, or `nil` when more bytes are needed.
    public mutating func next() throws(SSTPFramingError) -> [UInt8]? {
        guard let declared = SSTPWire.declaredLength(of: buffer) else { return nil }
        guard declared >= SSTPWire.headerLength else {
            throw .invalidDeclaredLength(declared)
        }
        guard buffer.count >= declared else { return nil }
        let packet = Array(buffer[0..<declared])
        buffer.removeFirst(declared)
        return packet
    }

    /// Drains every whole packet currently buffered.
    public mutating func drain() throws(SSTPFramingError) -> [[UInt8]] {
        var out: [[UInt8]] = []
        while let packet = try next() { out.append(packet) }
        return out
    }
}
