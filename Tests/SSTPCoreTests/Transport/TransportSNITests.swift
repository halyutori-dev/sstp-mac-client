// TransportSNITests.swift — W2-1. SNI is asserted from the ACTUAL ClientHello.
//
// Measured fact this defends (CONTEXT §4.1): the VPN Azure relay routes by SNI,
// and a wrong or absent server_name earns a TCP reset before any HTTP. A comment
// saying "we set SNI" is worth nothing, and neither is a test that reads back the
// value we passed in — `sec_protocol_options_*` has no getter, so a readback test
// would only prove our own variable.
//
// So the oracle is the wire: a plain-TCP `NWListener` on loopback accepts the
// connection, captures the first bytes (the TLS ClientHello), and never answers.
// The handshake then fails, which is expected and irrelevant — the ClientHello is
// already on the wire, and its server_name extension is parsed here.
//
// The parser has its own negative control (`testParserFindsNothingWhenThereIsNoSNI`)
// so that a parser which always returned the expected string could not pass, and
// the two live cases use DIFFERENT names so a hard-coded answer fails one of them.

import Network
import XCTest
@testable import SSTPCore

// MARK: - A loopback listener that only listens

private final class ClientHelloCollector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sni.test.listener")
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var listener: NWListener?
    private var connections: [NWConnection] = []

    var captured: [UInt8] { lock.withLock { bytes } }

    /// Starts on loopback and returns the bound port. Polls rather than blocking
    /// on a semaphore, because a semaphore wait would stall a cooperative thread.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        listener.stateUpdateHandler = { _ in }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.connections.append(connection) }
            connection.stateUpdateHandler = { _ in }
            connection.start(queue: self.queue)
            // One read is enough: a ClientHello with SNI is a few hundred bytes
            // and arrives in the first segment. We never write back.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
                data, _, _, _ in
                if let data, !data.isEmpty {
                    self.lock.withLock { self.bytes += [UInt8](data) }
                }
            }
        }
        listener.start(queue: queue)
        for _ in 0..<100 {
            if let port = listener.port, port.rawValue != 0 { return port.rawValue }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Red, not skipped: this rig is the only oracle for SNI, so failing to
        // bind must be a failure rather than a quiet pass.
        struct ListenerDidNotBind: Error {}
        throw ListenerDidNotBind()
    }

    func stop() {
        lock.withLock { connections }.forEach { $0.cancel() }
        listener?.cancel()
    }
}

// MARK: - ClientHello server_name parser (test-side only)

enum TLSClientHello {
    /// The `server_name` (host_name) from a TLS ClientHello, or nil if the
    /// extension is absent or the bytes are not a ClientHello.
    static func serverName(in bytes: [UInt8]) -> String? {
        guard bytes.count >= 5, bytes[0] == 0x16 else { return nil }   // handshake record
        var i = 5
        guard i + 4 <= bytes.count, bytes[i] == 0x01 else { return nil }  // client_hello
        let handshakeLength = Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
        i += 4
        let handshakeEnd = i + handshakeLength
        guard handshakeEnd <= bytes.count else { return nil }

        i += 2 + 32                                                   // version + random
        guard i < handshakeEnd else { return nil }
        i += 1 + Int(bytes[i])                                        // legacy_session_id
        guard i + 2 <= handshakeEnd else { return nil }
        i += 2 + (Int(bytes[i]) << 8 | Int(bytes[i + 1]))             // cipher_suites
        guard i < handshakeEnd else { return nil }
        i += 1 + Int(bytes[i])                                        // compression_methods
        guard i + 2 <= handshakeEnd else { return nil }
        let extensionsLength = Int(bytes[i]) << 8 | Int(bytes[i + 1])
        i += 2
        let extensionsEnd = min(i + extensionsLength, handshakeEnd)

        while i + 4 <= extensionsEnd {
            let type = Int(bytes[i]) << 8 | Int(bytes[i + 1])
            let length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            let body = i + 4
            guard body + length <= extensionsEnd else { return nil }
            if type == 0x0000 {                                       // server_name
                var j = body
                guard j + 2 <= body + length else { return nil }
                let listEnd = min(j + 2 + (Int(bytes[j]) << 8 | Int(bytes[j + 1])), body + length)
                j += 2
                while j + 3 <= listEnd {
                    let nameType = bytes[j]
                    let nameLength = Int(bytes[j + 1]) << 8 | Int(bytes[j + 2])
                    j += 3
                    guard j + nameLength <= listEnd else { return nil }
                    if nameType == 0x00 {
                        return String(decoding: bytes[j..<(j + nameLength)], as: UTF8.self)
                    }
                    j += nameLength
                }
                return nil
            }
            i = body + length
        }
        return nil
    }
}

// MARK: - Tests

final class TransportSNITests: XCTestCase {

    /// Drives a real connect attempt at a listener that never answers, and returns
    /// the server_name it observed on the wire.
    private func observedServerName(host: String, sni: String?) async throws -> String? {
        let collector = ClientHelloCollector()
        let port = try await collector.start()
        defer { collector.stop() }

        let endpoint = try TLSEndpoint(host: host, port: Int(port), sniOverride: sni)
        let transport = NWTLSTransport(endpoint: endpoint, handshakeTimeout: .milliseconds(1500))
        // Expected to fail: nothing on the other end speaks TLS. The ClientHello
        // has already been sent by then, which is all this test needs.
        _ = try? await transport.connect()
        transport.cancel()

        for _ in 0..<60 where collector.captured.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let captured = collector.captured
        XCTAssertGreaterThan(captured.count, 40,
                             "no ClientHello was captured — the test observed nothing, "
                             + "so a green result would be meaningless")
        return TLSClientHello.serverName(in: captured)
    }

    func testClientHelloCarriesTheConfiguredServerName() async throws {
        let observed = try await observedServerName(host: "127.0.0.1", sni: "oracle.example.test")
        XCTAssertEqual(observed, "oracle.example.test",
                       "the SNI on the wire must be the configured server name; the endpoint is "
                       + "an IP literal, so Network.framework would have sent none by itself")
    }

    /// Negative control for the whole rig: a different configured name must show
    /// up as a different name on the wire. A hard-coded answer fails this.
    func testADifferentConfiguredNameProducesADifferentSNI() async throws {
        let observed = try await observedServerName(host: "127.0.0.1", sni: "second.example.test")
        XCTAssertEqual(observed, "second.example.test")
        XCTAssertNotEqual(observed, "oracle.example.test")
    }

    /// Control for the parser: bytes with no server_name extension must yield nil,
    /// otherwise the two tests above could pass with a parser that always answers.
    func testParserFindsNothingWhenThereIsNoSNI() {
        // A minimal ClientHello with an empty extensions block.
        var handshake: [UInt8] = [0x03, 0x03]                     // legacy_version
        handshake += [UInt8](repeating: 0xAA, count: 32)          // random
        handshake += [0x00]                                      // session id length
        handshake += [0x00, 0x02, 0x13, 0x01]                    // cipher suites
        handshake += [0x01, 0x00]                                // compression
        handshake += [0x00, 0x00]                                // extensions length 0
        var body: [UInt8] = [0x01,
                             UInt8(handshake.count >> 16 & 0xFF),
                             UInt8(handshake.count >> 8 & 0xFF),
                             UInt8(handshake.count & 0xFF)]
        body += handshake
        let record: [UInt8] = [0x16, 0x03, 0x01,
                               UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
        XCTAssertNil(TLSClientHello.serverName(in: record))
        XCTAssertNil(TLSClientHello.serverName(in: []))
        XCTAssertNil(TLSClientHello.serverName(in: [0x17, 0x03, 0x03, 0x00, 0x01, 0x00]))
    }

    // MARK: - Server-name resolution (pure)

    func testExplicitSNIWinsOverTheHost() throws {
        XCTAssertEqual(try TLSEndpoint.resolveServerName(host: "1.2.3.4", sniOverride: "a.example"),
                       "a.example")
        XCTAssertEqual(try TLSEndpoint.resolveServerName(host: "h.example", sniOverride: "a.example"),
                       "a.example")
    }

    func testHostIsUsedWhenNoOverrideIsGiven() throws {
        XCTAssertEqual(try TLSEndpoint.resolveServerName(host: "vpn.example.net", sniOverride: nil),
                       "vpn.example.net")
        XCTAssertEqual(try TLSEndpoint.resolveServerName(host: "  vpn.example.net  ",
                                                        sniOverride: nil),
                       "vpn.example.net")
    }

    /// Never silently omit SNI. RFC 6066 §3 forbids an IP literal in server_name,
    /// so an IP host with no override must be an error, not an empty SNI.
    func testIPHostWithoutOverrideIsRefused() {
        for host in ["127.0.0.1", "192.168.8.96", "::1", "fe80::1", "1.2.3.4."] {
            XCTAssertThrowsError(try TLSEndpoint.resolveServerName(host: host, sniOverride: nil),
                                 host) { error in
                guard case .serverNameRequired = error as? TLSTransportError else {
                    return XCTFail("expected serverNameRequired for \(host), got \(error)")
                }
            }
        }
    }

    func testEmptyOrIPOverrideIsRefused() {
        for sni in ["", "   ", "127.0.0.1", "::1"] {
            XCTAssertThrowsError(
                try TLSEndpoint.resolveServerName(host: "vpn.example.net", sniOverride: sni), sni)
        }
    }

    /// Accept/reject pair for the IP-literal recogniser: a hostname that merely
    /// looks numeric-ish must still be accepted, or a legitimate server becomes
    /// unreachable.
    func testIPLiteralRecogniserAcceptRejectPair() {
        for literal in ["0.0.0.0", "255.255.255.255", "127.0.0.1", "::1", "2001:db8::1"] {
            XCTAssertTrue(TLSEndpoint.isIPLiteral(literal), literal)
        }
        for name in ["localhost", "vpn624027891.vpnazure.net", "1.2.3", "1.2.3.4.5",
                     "a.b.c.d", "1234.1.1.1", "v4.example.com"] {
            XCTAssertFalse(TLSEndpoint.isIPLiteral(name), name)
        }
    }

    func testPortIsValidated() {
        XCTAssertThrowsError(try TLSEndpoint(host: "h.example", port: 0, sniOverride: nil))
        XCTAssertThrowsError(try TLSEndpoint(host: "h.example", port: 70000, sniOverride: nil))
        XCTAssertEqual(try TLSEndpoint(host: "h.example", port: 443, sniOverride: nil).port, 443)
    }
}
