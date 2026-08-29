// TLSTransport.swift — W2-1. The seam between "bytes on a TLS connection" and
// everything the protocol lanes already do.
//
// Kept deliberately small: `send` / `takeAvailable` / `cancel`. The driver polls
// `takeAvailable()` instead of awaiting a future, because the session has TWO
// independent clocks it must serve (the LCP restart timer and the two echo
// cadences) and an await that only wakes on inbound bytes cannot serve them —
// a silent peer would freeze the timers, which is exactly the failure D9/D10
// exist to prevent. Polling at ~20 ms against 2 s / 5 s cadences is free.

import Foundation
import Network

public enum TLSTransportError: Error, Equatable, Sendable {
    /// SNI resolution refused to guess. RFC 6066 §3 forbids an IP literal in
    /// server_name, and the measured fact from CONTEXT §4.1 is that the VPN Azure
    /// relay routes BY SNI — a wrong or absent one gets a TCP reset before any
    /// HTTP. So "no server name" is an error, never a default.
    case serverNameRequired(host: String)
    case invalidPort(Int)
    case handshakeTimedOut(seconds: Double)
    case connectionFailed(String)
    /// The peer closed, or the connection failed after opening. Raised only once
    /// the inbound buffer has been drained, so no received byte is lost.
    case closed(String?)
    case notConnected
}

/// A duplex byte stream. `AnyObject` because the implementation owns OS
/// resources and must not be copied.
public protocol SSTPTransportStream: AnyObject {
    func send(_ bytes: [UInt8]) async throws
    /// Bytes received since the last call; empty array means "nothing yet".
    /// Throws `TLSTransportError.closed` once the stream ended AND is drained.
    func takeAvailable() throws -> [UInt8]
    func cancel()
}

// MARK: - Endpoint / SNI

/// Where to connect and — separately — what name to put in SNI.
///
/// The two are separate on purpose. Against the relay the TCP destination and
/// the SNI are both `<something>.vpnazure.net`; against the local container the
/// destination is `127.0.0.1` and the SNI must be a real name (`localhost`)
/// because an IP literal is not a legal server_name.
public struct TLSEndpoint: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    /// The value that goes on the wire. Never empty, never derived from an IP.
    public let serverName: String

    public init(host: String, port: Int, sniOverride: String?) throws(TLSTransportError) {
        guard port > 0, port <= 65535 else { throw .invalidPort(port) }
        self.host = host
        self.port = UInt16(port)
        self.serverName = try Self.resolveServerName(host: host, sniOverride: sniOverride)
    }

    /// Explicit override wins; otherwise the host, but only if the host is a
    /// name. An IP-literal host with no override is an error rather than a
    /// silently-omitted SNI.
    public static func resolveServerName(host: String,
                                         sniOverride: String?) throws(TLSTransportError) -> String {
        if let sniOverride {
            let trimmed = sniOverride.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !Self.isIPLiteral(trimmed) else {
                throw .serverNameRequired(host: host)
            }
            return trimmed
        }
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !Self.isIPLiteral(trimmed) else {
            throw .serverNameRequired(host: host)
        }
        return trimmed
    }

    /// Enough to recognise the forms a CLI can actually be handed: dotted-quad
    /// IPv4 and anything containing a colon (IPv6, with or without brackets).
    /// A hostname cannot contain a colon and cannot be all-digits-and-dots.
    public static func isIPLiteral(_ s: String) -> Bool {
        if s.contains(":") { return true }
        let stripped = s.hasSuffix(".") ? String(s.dropLast()) : s
        let parts = stripped.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isNumber)
        }
    }
}

// MARK: - Certificate capture

/// The leaf DER copied out of the live handshake once, at connect time, and held
/// as plain bytes.
///
/// Captured eagerly rather than lazily so that "we could not read the peer
/// certificate" fails at TLS time with a clear stage, instead of surfacing much
/// later while assembling `CALL_CONNECTED` (where SoftEther would not diagnose it
/// for us — see PeerCertificateSource.swift's note on C4).
public struct CapturedLeafCertificateSource: PeerCertificateSource, Sendable {
    public let der: [UInt8]
    public init(der: [UInt8]) { self.der = der }
    public func leafCertificateDER() throws -> [UInt8] { der }
}

/// TLS ピアの leaf 証明書 DER を接続から取り出す関数。
///
/// ★ 注入可能にしてある理由: 実測した OS 側の競合（`peer_certificate_chain` が
///   `.ready` の後に publish されることがある）への対処として `NWTLSTransport` が
///   **有界の読み直し**を行う。その挙動は TLS 無しでは検証できないので、
///   「2 回失敗して 3 回目に出る」「何度読んでも出ない」を数える偽物で固定する。
typealias LeafDERReader = @Sendable (NWConnection) throws -> [UInt8]
