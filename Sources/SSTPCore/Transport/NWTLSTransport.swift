// NWTLSTransport.swift — W2-1. The one real TLS client in this repo.
//
// ── SNI is set explicitly, always ─────────────────────────────────────────────
// Network.framework derives server_name from `NWEndpoint.hostPort` when the host
// is a name, and sends NOTHING when it is an IP literal. Both behaviours are
// wrong for us:
//   * measured (CONTEXT §4.1): the VPN Azure relay routes by SNI, and a wrong or
//     absent SNI earns a TCP reset before any HTTP is exchanged — a failure that
//     looks like "the server is down";
//   * the local oracle is reached at 127.0.0.1, where the derived value would be
//     empty.
// So the server name comes from `TLSEndpoint.serverName`, which refuses to be
// empty (see its `resolveServerName`), and is set with
// `sec_protocol_options_set_tls_server_name`. TransportSNITests asserts this from
// the actual ClientHello bytes rather than from this comment.
//
// ── Trust evaluation ─────────────────────────────────────────────────────────
// This file installs NO custom verification, so the OS default trust evaluation
// stays in force: a bad certificate fails the handshake. The dev-only override
// for the self-signed local container lives in `Sources/sstpctl/` and reaches
// this type through `securityOptions`, which is nil in every non-harness caller.
// D2's leaf-DER path (metadata → certificate chain) is untouched and is what
// `handshake.leafCertificateDER` comes from.
//
// ── Concurrency ──────────────────────────────────────────────────────────────
// Every piece of mutable state is guarded by `lock`. NWConnection's handlers run
// on `queue`; the driver calls `send`/`takeAvailable` from its own task. That is
// two domains, so `@unchecked Sendable` with one lock is the honest shape — an
// actor would still need the lock-equivalent hop for the callbacks and would make
// `takeAvailable` async for no benefit.

import Foundation
import Network
import Security

/// Hook for a caller that must adjust TLS options. Exists for exactly one
/// consumer: the dev harness's `--insecure-local-anchor`. Production callers pass
/// nil, and then nothing in this file touches trust evaluation.
public typealias TLSSecurityOptionsCustomizer = @Sendable (sec_protocol_options_t) -> Void

public final class NWTLSTransport: SSTPTransportStream, @unchecked Sendable {

    public struct Handshake: Sendable {
        /// D2: the peer's leaf certificate, DER, copied out of the live metadata.
        public let leafCertificateDER: [UInt8]
        /// What we actually put in server_name, for the record.
        public let serverName: String
    }

    private let endpoint: TLSEndpoint
    private let handshakeTimeout: Duration
    private let securityOptions: TLSSecurityOptionsCustomizer?
    private let queue = DispatchQueue(label: "com.example.sstp.tls", qos: .userInitiated)

    private let lock = NSLock()
    private var connection: NWConnection?
    private var inbound: [UInt8] = []
    /// Internal (not private) so TransportLifecycleTests can replay the
    /// two-OS-callback ordering that produced the measured bug in `finishConnect`.
    var terminal: TLSTransportError?
    private var connectContinuation: CheckedContinuation<Handshake, Error>?
    /// True once `finishConnect` has settled the connect, whether it succeeded or
    /// failed. Gates late callbacks; see `finishConnect`.
    var connectSettled = false
    private var receiving = false

    public init(endpoint: TLSEndpoint,
                handshakeTimeout: Duration = .seconds(10),
                securityOptions: TLSSecurityOptionsCustomizer? = nil) {
        self.endpoint = endpoint
        self.handshakeTimeout = handshakeTimeout
        self.securityOptions = securityOptions
    }

    // MARK: - Parameters

    /// Built as a separate function so the SNI test can construct the same
    /// parameters the production path uses (no second, divergent builder).
    static func makeParameters(serverName: String,
                               handshakeTimeoutSeconds: Int,
                               securityOptions: TLSSecurityOptionsCustomizer?) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        // THE line this whole file exists for. Never leave server_name to the
        // endpoint: see the header.
        sec_protocol_options_set_tls_server_name(sec, serverName)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        // Applied last so a harness override sees the finished baseline.
        securityOptions?(sec)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = handshakeTimeoutSeconds

        return NWParameters(tls: tls, tcp: tcp)
    }

    // MARK: - Connect

    public func connect() async throws -> Handshake {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw TLSTransportError.invalidPort(Int(endpoint.port))
        }
        let seconds = Self.seconds(handshakeTimeout)
        let parameters = Self.makeParameters(serverName: endpoint.serverName,
                                            handshakeTimeoutSeconds: Int(seconds.rounded(.up)),
                                            securityOptions: securityOptions)
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(endpoint.host), port: port),
            using: parameters)

        lock.withLock { self.connection = connection }

        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { connectContinuation = continuation }

            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.handshakeSucceeded(connection)
                case .failed(let error):
                    // A real failure kills the stream whether or not the
                    // handshake had completed, so mark it terminal directly as
                    // well as settling the connect.
                    let failure = TLSTransportError.connectionFailed("\(error)")
                    self.markTerminal(failure)
                    self.finishConnect(.failure(failure))
                case .cancelled:
                    let failure = TLSTransportError.closed("cancelled")
                    self.markTerminal(failure)
                    self.finishConnect(.failure(failure))
                case .waiting(let error):
                    // `waiting` is retryable in Network.framework's model, but a
                    // CLI attempt has a 12 s budget (D5) and a waiting connection
                    // has already failed once. Fail with the real reason instead
                    // of burning the budget silently. Only meaningful before the
                    // handshake settles, so no `markTerminal` here.
                    self.finishConnect(.failure(TLSTransportError.connectionFailed("\(error)")))
                case .setup, .preparing:
                    break
                @unknown default:
                    break
                }
            }

            queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                self?.finishConnect(.failure(TLSTransportError.handshakeTimedOut(seconds: seconds)))
            }

            connection.start(queue: queue)
        }
    }

    private func handshakeSucceeded(_ connection: NWConnection) {
        // D2's approved chain, on the live metadata, eagerly. Failure here is a
        // TLS-stage failure, not a CALL_CONNECTED-stage one.
        let der: [UInt8]
        do {
            guard let metadata = connection.metadata(definition: NWProtocolTLS.definition)
                    as? NWProtocolTLS.Metadata else {
                throw TLSTransportError.connectionFailed("TLS metadata unavailable after ready")
            }
            let source = SecProtocolPeerCertificateSource(
                metadata: metadata.securityProtocolMetadata)
            der = try source.leafCertificateDER()
        } catch {
            finishConnect(.failure(error))
            connection.cancel()
            return
        }
        startReceiving()
        finishConnect(.success(Handshake(leafCertificateDER: der,
                                        serverName: endpoint.serverName)))
    }

    /// Resumes the connect continuation exactly once, whichever of the four
    /// racing paths (ready / failed / cancelled / timeout) gets here first.
    ///
    /// MEASURED BUG, fixed here: the handshake-timeout timer still fires after a
    /// successful handshake, and an earlier version marked the stream terminal
    /// from that late callback — killing a live session at exactly `--timeout`
    /// seconds with `handshakeTimedOut`. So the failure is only *recorded* when
    /// this call is the one that settles the connect. Anything that kills an
    /// already-open stream goes through `markTerminal` instead. Pinned by
    /// TransportLifecycleTests.testLateHandshakeTimeoutDoesNotKillAnOpenStream.
    func finishConnect(_ result: Result<Handshake, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Handshake, Error>? in
            guard !connectSettled else { return nil }
            let pending = connectContinuation
            connectContinuation = nil
            connectSettled = true
            if case .failure(let error) = result, terminal == nil {
                terminal = (error as? TLSTransportError) ?? .connectionFailed("\(error)")
            }
            return pending
        }
        guard let continuation else { return }
        continuation.resume(with: result)
    }

    // MARK: - Receive

    private func startReceiving() {
        let alreadyReceiving = lock.withLock { () -> Bool in
            let was = receiving
            receiving = true
            return was
        }
        guard !alreadyReceiving else { return }
        scheduleReceive()
    }

    private func scheduleReceive() {
        let (connection, stopped) = lock.withLock { (self.connection, terminal != nil) }
        guard let connection, !stopped else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.withLock { self.inbound += [UInt8](data) }
            }
            if let error {
                self.markTerminal(.closed("\(error)"))
                return
            }
            if isComplete {
                self.markTerminal(.closed(nil))
                return
            }
            self.scheduleReceive()
        }
    }

    func markTerminal(_ error: TLSTransportError) {
        lock.withLock { if terminal == nil { terminal = error } }
    }

    public func takeAvailable() throws -> [UInt8] {
        try lock.withLock { () throws -> [UInt8] in
            if !inbound.isEmpty {
                // Drain before reporting the end of the stream: the last packet of
                // a session often arrives in the same read as the close.
                let out = inbound
                inbound = []
                return out
            }
            if let terminal { throw terminal }
            return []
        }
    }

    // MARK: - Send

    public func send(_ bytes: [UInt8]) async throws {
        let (connection, terminal) = lock.withLock { (self.connection, self.terminal) }
        if let terminal { throw terminal }
        guard let connection else { throw TLSTransportError.notConnected }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: TLSTransportError.connectionFailed("\(error)"))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    public func cancel() {
        let connection = lock.withLock { () -> NWConnection? in
            let current = self.connection
            self.connection = nil
            if terminal == nil { terminal = .closed("local cancel") }
            return current
        }
        connection?.cancel()
    }

    static func seconds(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
