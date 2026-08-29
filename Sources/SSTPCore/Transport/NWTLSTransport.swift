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
    /// leaf DER の取り方。既定は本番の 3 段（D2）。**テストは数える偽物を渡す**
    /// （TLS なしで「2 回失敗して 3 回目に出る」経路を固定するため）。
    private let leafReader: LeafDERReader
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
    /// 証明書チェーンを読み直した回数。
    ///
    /// ★ なぜ数えるか: 対処を入れたあと「失敗が 0 件」だけを見ても、
    ///   **対処が効いたのか、そもそも起きなかったのか区別できない**。
    ///   読み直しが実際に発生した回数が見えて初めて「効いた」と言える。
    private var chainRereads = 0

    /// 直近の接続で証明書チェーンを読み直した回数（0 なら一発で取れた）。
    public var chainRereadCount: Int { lock.withLock { chainRereads } }

    /// 連続で何回まで metadata を読み直すか。50ms 間隔。
    /// 実測（macOS 26.5、fresh process 370 回）では 1 回の読み直しで 11/11 回復した。
    /// 4 回まで（= 最大 +200ms）試して、それでも出なければ**元のエラーで失敗する**。
    static let maxChainReads = 4
    static let chainRereadDelay: Duration = .milliseconds(50)

    public convenience init(endpoint: TLSEndpoint,
                            handshakeTimeout: Duration = .seconds(10),
                            securityOptions: TLSSecurityOptionsCustomizer? = nil) {
        self.init(endpoint: endpoint, handshakeTimeout: handshakeTimeout,
                  securityOptions: securityOptions,
                  leafReader: Self.productionLeafReader)
    }

    init(endpoint: TLSEndpoint,
         handshakeTimeout: Duration = .seconds(10),
         securityOptions: TLSSecurityOptionsCustomizer? = nil,
         leafReader: @escaping LeafDERReader) {
        self.endpoint = endpoint
        self.handshakeTimeout = handshakeTimeout
        self.securityOptions = securityOptions
        self.leafReader = leafReader
    }

    /// 本番の取り方（D2 の承認された 3 段）。
    static let productionLeafReader: LeafDERReader = { connection in
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition)
                as? NWProtocolTLS.Metadata else {
            throw TLSTransportError.connectionFailed("TLS metadata unavailable after ready")
        }
        return try SecProtocolPeerCertificateSource(
            metadata: metadata.securityProtocolMetadata).leafCertificateDER()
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
        // ★ 1 回だけ（Fable の指摘）。`connectSettled` は戻らないので、2 回目は
        //   continuation を保存したあと `finishConnect` が nil を返して**永久に待つ**。
        //   無応答は最悪の壊れ方なので、明示的に落とす。
        //   再接続は毎回新しい transport を作る（`SSTPSessionDriver` がそうしている）。
        let alreadyUsed = lock.withLock { connectSettled || connectContinuation != nil }
        guard !alreadyUsed else {
            throw TLSTransportError.closed("connect() は 1 度しか呼べない")
        }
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

    /// ★ 実測した OS 側の競合と、その対処（2026-08-30）
    ///
    ///   症状: `FAILED at=tls reason=emptyCertificateChain` が**間欠的に**出る。
    ///
    ///   当初の仮説は「TLS セッション再開でサーバが証明書を再送しない」だった。
    ///   **これは誤り**だった。実測（fresh process 370 回、SPI で読み出し）では
    ///   このクライアントはこの OS で**一度も再開しない**
    ///   （失敗した握手はすべて `resumed=false ticketOffered=false` の完全な握手）。
    ///
    ///   本当の機構: boringssl shim が `peer_certificate_chain` を接続の metadata へ
    ///   **`.ready` の後に非同期で публиш することがある**。fresh process の握手の
    ///   2〜3% で起き、**検証経路は同じ接続で証明書を既に見ている**。
    ///   50ms 後に metadata をもう一度読むと 11/11 で出た。
    ///   （プロセス内で連続 120 回握手した場合は 0 件 — 窓はプロセス最初の TLS に偏る。
    ///    だから 1 接続 1 プロセスの `sstpctl` で踏み、長命な拡張では踏みにくかった。）
    ///
    ///   対処: **有界の読み直し**。最大 4 回 × 50ms（= +200ms、握手予算 10 秒の内側）。
    ///   出なければ**元のエラーでそのまま失敗する** — 空やゼロ埋めを成功にしない
    ///   （fail-closed は D2 の不変条件）。
    private func handshakeSucceeded(_ connection: NWConnection,
                                    chainReadsLeft: Int = NWTLSTransport.maxChainReads) {
        // ★ 既に決着しているなら何もしない（Fable の指摘、2026-08-30）。
        //   握手のタイムアウトや `.waiting` が先に失敗で決着したあとに `.ready` が
        //   届くと、以前はここが受信ループを始めていた。誰も読まない `inbound` へ
        //   延々と積む接続が残る（CLI は直後に終わるので無害だったが、
        //   長命なプロセス = GUI と拡張では接続とメモリの漏れになる）。
        guard !(lock.withLock { connectSettled }) else {
            connection.cancel()
            return
        }
        let der: [UInt8]
        do {
            der = try leafReader(connection)
        } catch let error as PeerCertificateSourceError where chainReadsLeft > 0 {
            // 上のコメントの競合。少し待ってもう一度読む。
            lock.withLock { chainRereads += 1 }
            queue.asyncAfter(deadline: .now() + Self.seconds(Self.chainRereadDelay)) {
                [weak self] in
                guard let self else { return }
                // 既に決着していれば何もしない（timeout / cancel と競合しないため）。
                guard !(self.lock.withLock { self.connectSettled }) else { return }
                self.handshakeSucceeded(connection, chainReadsLeft: chainReadsLeft - 1)
            }
            _ = error
            return
        } catch {
            finishConnect(.failure(error))
            connection.cancel()
            return
        }
        startReceiving()
        finishConnect(.success(Handshake(leafCertificateDER: der,
                                        serverName: endpoint.serverName)))
    }

    /// テスト専用の入口。**実接続をしない**で `.ready` が来たのと同じ経路だけを踏む。
    ///
    /// ★ なぜ必要か: 証明書チェーンの読み直しは OS 側の競合への対処なので、
    ///   本物の TLS 握手では**再現が確率的**（fresh process の 2〜3%）で、
    ///   「2 回失敗して 3 回目に出る」「何度読んでも出ない」を狙って踏めない。
    ///   注入した reader と組み合わせて、その分岐だけを決定的に測る。
    ///   `leafReader` は connection を使わないので、接続は開始しない。
    func awaitHandshakeAfterSimulatedReady() async throws -> Handshake {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw TLSTransportError.invalidPort(Int(endpoint.port))
        }
        let parameters = Self.makeParameters(serverName: endpoint.serverName,
                                            handshakeTimeoutSeconds: 10,
                                            securityOptions: securityOptions)
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(endpoint.host), port: port),
            using: parameters)
        lock.withLock { self.connection = connection }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { connectContinuation = continuation }
            queue.async { [weak self] in self?.handshakeSucceeded(connection) }
        }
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
        // ★ 失敗で決着したなら接続を畳む。**決着した呼び出しだけ**が来るので、
        //   「遅れて来たタイムアウトが生きたストリームを殺す」ことにはならない
        //   （その経路は上の guard で continuation が nil になり、ここへ来ない。
        //    TransportLifecycleTests がそれを pin している）。
        if case .failure = result {
            let (connection, started) = lock.withLock { (self.connection, self.receiving) }
            if !started { connection?.cancel() }
        }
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
