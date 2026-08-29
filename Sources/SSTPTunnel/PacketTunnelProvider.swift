// PacketTunnelProvider.swift — W3-2 の前半。**実サーバへ SSTP セッションを張り、
// サーバが払い出したアドレスと DNS を utun に適用する。**
//
// ★ この段でも経路は張らない。`includedRoutes` は**空のまま**なので、この Mac の通信は
//   1 バイトもトンネルに入らない。utun は生えてアドレスも付くが、誰も使わない。
//   「トンネルが上がった」と「通信がトンネルを通る」を分けて到達させるための設計で、
//   経路を入れるのは双方向データプレーンが動いてから（そこが次の段）。
//
// ★ 完了条件は「startTunnel が成功した」ではなく:
//     1. 拡張の中で TLS が張れ、SSTP の CALL_CONNECT_ACK を受けた
//     2. 認証が通り、IPCP が**実サーバから**アドレスを払い出した
//     3. そのアドレスが `ifconfig` の utun に実際に付いている
//   3 は外から `ifconfig` で独立に確認できる。拡張の自己申告だけを根拠にしない。
//
// ★ 資格情報は拡張が自力で解決する（`startTunnel(options:)` が nil であることを実測済み）。
//   詳細は ProviderCredentials.swift。

import Foundation
@preconcurrency import NetworkExtension
import os
import SSTPCore

final class PacketTunnelProvider: NEPacketTunnelProvider {

    private static let log = Logger(subsystem: "com.ratrun.sstpclient.tunnel",
                                    category: "provider")

    private var heartbeat: DispatchSourceTimer?
    private static let heartbeatQueue = DispatchQueue(label: "com.ratrun.sstpclient.tunnel.heartbeat")
    private var startedAt: ContinuousClock.Instant?

    private var sessionTask: Task<Void, Never>?
    private var transport: NWTLSTransport?
    /// startTunnel の completionHandler をちょうど 1 回だけ呼ぶための門。
    private var settleLock = NSLock()
    private var settled = false

    // MARK: - startTunnel

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let mark = ContinuousClock.now
        startedAt = mark
        let hadOptions = options != nil
        Self.log.notice("startTunnel entered options=\(hadOptions ? "present" : "nil", privacy: .public)")

        // ── 構成の読み出し ──────────────────────────────────────────────
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol else {
            return settle(completionHandler, ProviderStartError.badConfiguration("NETunnelProviderProtocol ではない"))
        }
        let conf = proto.providerConfiguration ?? [:]
        let host = (conf["host"] as? String) ?? proto.serverAddress ?? ""
        let sni = (conf["sni"] as? String) ?? host
        let port = (conf["port"] as? NSNumber)?.intValue ?? 443
        let username = proto.username ?? (conf["username"] as? String) ?? ""
        let authRaw = (conf["auth"] as? String) ?? "pap"
        let consented = (conf["papConsented"] as? NSNumber)?.boolValue ?? false
        let auth: RequestedAuthMethod = (authRaw == "mschapv2") ? .msChapV2 : .pap

        Self.log.notice("""
            config host=\(host, privacy: .public) port=\(port, privacy: .public) \
            sni=\(sni, privacy: .public) user.len=\(username.count, privacy: .public) \
            auth=\(authRaw, privacy: .public) papConsented=\(consented, privacy: .public) \
            passwordRef=\(proto.passwordReference == nil ? "absent" : "present", privacy: .public)
            """)

        guard !host.isEmpty else {
            return settle(completionHandler, ProviderStartError.badConfiguration("host が空"))
        }

        // 資格情報が無いときは **ACK までで止める**。認証まで行けないのに
        // 「接続した」と見せないため、そのあと明示的に失敗させる。
        let ackOnly = (proto.passwordReference == nil || username.isEmpty)
        if ackOnly {
            Self.log.notice("credential 未設定 → ACK までで停止する（診断モード）")
        }

        sessionTask = Task { [weak self] in
            guard let self else { return }
            await self.runSession(host: host, sni: sni, port: port,
                                  username: username, auth: auth,
                                  consented: consented,
                                  passwordReference: proto.passwordReference,
                                  ackOnly: ackOnly,
                                  mark: mark,
                                  completionHandler: completionHandler)
        }
    }

    // MARK: - セッション

    private func runSession(host: String, sni: String, port: Int,
                            username: String, auth: RequestedAuthMethod,
                            consented: Bool,
                            passwordReference: Data?,
                            ackOnly: Bool,
                            mark: ContinuousClock.Instant,
                            completionHandler: @escaping (Error?) -> Void) async {
        let endpoint: TLSEndpoint
        do {
            endpoint = try TLSEndpoint(host: host, port: port, sniOverride: sni)
        } catch {
            return settle(completionHandler, ProviderStartError.badConfiguration("endpoint: \(error)"))
        }

        let tls = NWTLSTransport(endpoint: endpoint,
                                 handshakeTimeout: SSTPTiming.connectAttemptDeadline)
        transport = tls

        let handshake: NWTLSTransport.Handshake
        do {
            handshake = try await tls.connect()
        } catch {
            Self.log.error("TLS 失敗: \(String(describing: error), privacy: .public)")
            return settle(completionHandler, ProviderStartError.tls("\(error)"))
        }
        Self.log.notice("""
            TLS up sni=\(handshake.serverName, privacy: .public) \
            leaf.der.len=\(handshake.leafCertificateDER.count, privacy: .public)
            """)

        let credentials: (any CredentialProvider)? = passwordReference.map {
            PersistentRefCredentials(username: username, reference: $0)
        }

        let driver = SSTPSessionDriver(
            transport: tls,
            certificateSource: CapturedLeafCertificateSource(der: handshake.leafCertificateDER),
            credentials: credentials,
            consentProvider: RecordedPAPConsent(humanConsented: consented),
            options: SSTPSessionOptions(host: endpoint.serverName,
                                        requestedAuth: auth,
                                        connectDeadline: SSTPTiming.connectAttemptDeadline,
                                        // ★ nil = 無期限。利用者が切断するまで保持する。
                                        holdDuration: nil,
                                        stopAfterACK: ackOnly),
            attemptStartedAt: mark,
            onEvent: { [weak self] event in
                self?.handle(event, completionHandler: completionHandler, mark: mark)
            },
            onNote: { note in
                Self.log.notice("note \(note, privacy: .public)")
            })

        do {
            let summary = try await driver.run()
            Self.log.notice("""
                session ended lcpEchoRoundTrips=\(summary.lcpEchoRoundTrips, privacy: .public) \
                heldFor=\(String(describing: summary.heldFor), privacy: .public) \
                liveness=\(summary.livenessVerdict, privacy: .public)
                """)
            // ACK 診断モードなら、ここまで来た事実を残して**明示的に失敗させる**。
            if ackOnly {
                settle(completionHandler,
                       ProviderStartError.diagnosticOnly(
                        "ACK まで到達した。資格情報を設定すれば認証と IPCP へ進める"))
            } else {
                // 無期限保持のはずが戻ってきた = 相手が切った。
                settle(completionHandler, ProviderStartError.sessionEnded)
                cancelTunnelWithError(ProviderStartError.sessionEnded)
            }
        } catch {
            let text = (error as? SSTPSessionFailure).map { SSTPLadder.failureLine($0) }
                ?? String(describing: error)
            Self.log.error("session 失敗: \(text, privacy: .public)")
            settle(completionHandler, ProviderStartError.session(text))
            cancelTunnelWithError(error)
        }
    }

    /// ラダーのイベントをログに残し、IPCP でアドレスが出たら utun に適用する。
    private func handle(_ event: SSTPSessionEvent,
                        completionHandler: @escaping (Error?) -> Void,
                        mark: ContinuousClock.Instant) {
        Self.log.notice("ladder \(SSTPLadder.line(for: event), privacy: .public)")
        guard case .ipcpOpened(let address, let dns) = event else { return }

        // ★ サーバが払い出した実アドレスを utun に載せる。
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: address)
        let ipv4 = NEIPv4Settings(addresses: [address], subnetMasks: ["255.255.255.255"])
        // ★ 経路は**まだ**張らない。ここに 0.0.0.0/0 を入れた瞬間に、この Mac の
        //   全通信がトンネルへ吸われる。双方向データプレーンが動く前にそれをやると
        //   ネットワークが死ぬ。次の段で入れる。
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: 1400)
        if !dns.isEmpty {
            let resolver = NEDNSSettings(servers: dns)
            // 経路を張っていないので DNS も奪わない（matchDomains 空 = 何にも一致しない）。
            resolver.matchDomains = [""]
            settings.dnsSettings = resolver
        }

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error {
                Self.log.error("setTunnelNetworkSettings 失敗: \(error.localizedDescription, privacy: .public)")
                self.settle(completionHandler, error)
                return
            }
            Self.log.notice("""
                utun settings applied addr=\(address, privacy: .public) \
                dns=\(dns.joined(separator: ","), privacy: .public) routes=none
                """)
            self.startHeartbeat(from: mark)
            self.settle(completionHandler, nil)
        }
    }

    /// N9 の生存確認。外から本数を数えれば「起動直後に殺された」と「生き続けている」を
    /// 区別できる。
    private func startHeartbeat(from mark: ContinuousClock.Instant) {
        guard heartbeat == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: Self.heartbeatQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        var n = 0
        timer.setEventHandler {
            n += 1
            let age = mark.duration(to: .now).components.seconds
            Self.log.notice("heartbeat n=\(n, privacy: .public) alive_for=\(age, privacy: .public)s")
        }
        timer.resume()
        heartbeat = timer
    }

    /// completionHandler をちょうど 1 回だけ呼ぶ。二重呼び出しは NE 側で未定義動作。
    private func settle(_ completionHandler: @escaping (Error?) -> Void, _ error: Error?) {
        settleLock.lock()
        let first = !settled
        settled = true
        settleLock.unlock()
        guard first else {
            if let error {
                // OSLogMessage は + で連結できないので 1 リテラルに畳む。
                Self.log.notice("settle は既に済み。後続のエラーはログのみ: \(String(describing: error), privacy: .public)")
            }
            return
        }
        if let error {
            Self.log.error("startTunnel 失敗: \(String(describing: error), privacy: .public)")
        } else {
            Self.log.notice("startTunnel completed")
        }
        completionHandler(error)
    }

    // MARK: - stopTunnel

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        heartbeat?.cancel()
        heartbeat = nil
        sessionTask?.cancel()
        sessionTask = nil
        transport?.cancel()
        transport = nil
        let lived = startedAt.map { $0.duration(to: .now).components.seconds } ?? -1
        Self.log.notice("stopTunnel reason=\(reason.rawValue, privacy: .public) lived=\(lived, privacy: .public)s")
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        let lived = startedAt.map { $0.duration(to: .now).components.seconds } ?? -1
        Self.log.notice("handleAppMessage bytes=\(messageData.count, privacy: .public)")
        completionHandler?(Data("alive lived=\(lived)s".utf8))
    }
}

enum ProviderStartError: Error, CustomStringConvertible {
    case badConfiguration(String)
    case tls(String)
    case session(String)
    case sessionEnded
    case diagnosticOnly(String)

    var description: String {
        switch self {
        case .badConfiguration(let s): return "構成が不正: \(s)"
        case .tls(let s): return "TLS: \(s)"
        case .session(let s): return "セッション: \(s)"
        case .sessionEnded: return "セッションが終了した（相手が切断）"
        case .diagnosticOnly(let s): return "診断モード: \(s)"
        }
    }
}
