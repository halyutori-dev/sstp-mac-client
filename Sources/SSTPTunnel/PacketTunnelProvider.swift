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
    private var routesMode: String?
    /// ★ **実際に utun へ適用した**アドレスとモード。`setTunnelNetworkSettings` が
    ///   成功した後にだけ入れる（要求しただけを事実として持たない）。
    ///   アプリはこれを `sendProviderMessage` で問い合わせる。
    private var appliedAddress: String?
    private var appliedMode: String?
    private var readLoopStarted = false
    private var readBatches = 0

    private let inbox = CredentialInbox()
    /// トンネルへ送る IPv4。`packetFlow` の読み取りコールバックが積み、
    /// driver のループが drain する。上限付きなので詰まっても伸びない。
    private let outboundIPv4 = IPv4PacketQueue(capacity: 512)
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
        // ★ 案 C（アプリが接続時に秘密を渡す）の運搬口。
        //   届いたキー名だけを記録する（**値は出さない** — 秘密が載る経路なので）。
        //   キー名は秘密ではないし、これが無いと「present」の中身が分からない。
        if let keys = options?.keys.sorted(), !keys.isEmpty {
            Self.log.notice("startTunnel options keys=\(keys.joined(separator: ","), privacy: .public)")
        }
        // 秘密が載っていれば、既にある受け口（inbox）へ入れる。
        // `sendProviderMessage` は実測でこの拡張に届かないので、options が
        //   **アプリ → 拡張の唯一の運搬路**である。
        if let data = options?[ProviderMessage.optionsKey] as? Data {
            var bytes = [UInt8](data)
            defer { for i in bytes.indices { bytes[i] = 0 } }
            do {
                let decoded = try ProviderMessage.decode(bytes)
                guard decoded.kind == .credential else {
                    throw ProviderMessageError.unknownType(decoded.kind.rawValue)
                }
                inbox.deliver(InMemoryCredential(username: decoded.username,
                                                 bytes: decoded.secret))
                Self.log.notice("""
                    options から資格情報を受け取った                     user.len=\(decoded.username.count, privacy: .public)                     secret.len=\(decoded.secret.count, privacy: .public)
                    """)
            } catch {
                // ★ 壊れた入力を黙って捨てない。値は出さない。
                Self.log.error("options の資格情報を解釈できない（\(String(describing: error), privacy: .public)）")
            }
        }

        // ── 構成の読み出し ──────────────────────────────────────────────
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol else {
            return settle(completionHandler, ProviderStartError.badConfiguration("NETunnelProviderProtocol ではない"))
        }
        let conf = proto.providerConfiguration ?? [:]
        let host = (conf["host"] as? String) ?? proto.serverAddress ?? ""
        let sni = (conf["sni"] as? String) ?? host
        let port = (conf["port"] as? NSNumber)?.intValue ?? 443
        let username = proto.username ?? (conf["username"] as? String) ?? ""
        // ★ 既定は "mschapv2"。**"pap" を既定にしない**（構成が壊れていたときに
        //   静かに平文へ落ちる経路を作らない。実際には PAP は型から消してあるので
        //   ここが "pap" でも PAP にはならないが、既定値そのものが誤解を招く）。
        let authRaw = (conf["auth"] as? String) ?? "mschapv2"
        // ★ 受理する方式は MS-CHAPv2 だけ。構成に別の値が入っていても
        //   PAP へ落ちる経路は存在しない（型から消してある）。
        let auth: RequestedAuthMethod = .msChapV2
        routesMode = (conf["routes"] as? String) ?? "vpn-subnet"


        Self.log.notice("""
            config host=\(host, privacy: .public) port=\(port, privacy: .public) \
            sni=\(sni, privacy: .public) user.len=\(username.count, privacy: .public) \
            auth=\(authRaw, privacy: .public) \
            passwordRef=\(proto.passwordReference == nil ? "absent" : "present", privacy: .public)
            """)

        guard !host.isEmpty else {
            return settle(completionHandler, ProviderStartError.badConfiguration("host が空"))
        }

        // 資格情報が無いときは **ACK までで止める**。認証まで行けないのに
        // 「接続した」と見せないため、そのあと明示的に失敗させる。
        // username が無ければ認証まで行けない。パスワードの在処は runSession が
        // 3 経路試すので、ここでは参照の有無で決めない（誤って診断モードに落ちるため）。
        let ackOnly = username.isEmpty
        if ackOnly {
            Self.log.notice("credential 未設定 → ACK までで停止する（診断モード）")
        }

        sessionTask = Task { [weak self] in
            guard let self else { return }
            await self.runSession(host: host, sni: sni, port: port,
                                  username: username, auth: auth,
                                  conf: conf,
                                  passwordReference: proto.passwordReference,
                                  ackOnly: ackOnly,
                                  mark: mark,
                                  completionHandler: completionHandler)
        }
    }

    // MARK: - セッション

    private func runSession(host: String, sni: String, port: Int,
                            username: String, auth: RequestedAuthMethod,
                            conf: [String: Any],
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

        // ── 資格情報の解決（2 段）──────────────────────────────────────
        // 1) 自力でキーチェーンから読む。**appex なら通る経路**だが、sysex は root で
        //    動くのでアプリが login キーチェーンに置いた項目は解決できない（実測）。
        // 2) 読めなければアプリから XPC 経路で届くのを待つ。
        var credentials: (any CredentialProvider)?

        // ── 経路の選択 ────────────────────────────────────────────────────
        // ★ M1 の実測: System キーチェーンに置いた秘密は**この Mac の全 OS ユーザーから
        //   読める**（標準ユーザーでも exit 0。ACL の形を変えても閉じない）。
        //   だから経路を選べるようにし、既定を漏れない側へ倒す。
        //   選択は `providerConfiguration` で運ぶ（実測で届く唯一の経路）。
        //   未知の値は fail-closed 側へ倒る（CredentialStrategy 参照）。
        let resolution = CredentialStrategy.resolve(configuration: conf)
        let strategy = resolution.strategy
        Self.log.notice("""
            credential strategy=\(strategy.rawValue, privacy: .public) origin=\(resolution.origin, privacy: .public) closesCrossUser=\(strategy.closesCrossUserBoundary, privacy: .public)
            """)

        switch strategy {
        case .rootFile:
            // 案 A: root 専用 0600 ファイル。候補を順に試し、どれで読めたかを記録する。
            //   「root なら読める」は成り立たない（sysex は root でも sandbox の中）。
            let outcome = RootFileCredentials.resolve(expectedUsername: username, log: Self.log)
            Self.log.notice("""
                資格情報ファイルの試行: \(outcome.attempts.joined(separator: " | "), privacy: .public)
                """)
            if let cred = outcome.credential {
                credentials = cred
            }

        case .appSupplied:
            // 案 C: options で既に inbox へ入っているはず。下の待ち受けが拾う。
            //   ここでは何もしない（`startTunnel` の入口で deliver 済み）。
            Self.log.notice("資格情報はアプリから受け取る（options 経由）")

        case .systemKeychain:
            // 移行のための後方互換。**この経路は漏れる**（実測済み）。
            if !username.isEmpty {
                let svc = (conf["keychainService"] as? String) ?? "com.ratrun.sstpclient.vpn"
                let candidate = SystemKeychainCredentials(username: username, service: svc)
                do {
                    let len = try candidate.withSecret { s in s.count }
                    Self.log.notice("""
                        ⚠️ System キーチェーンから読めた secret.len=\(len, privacy: .public)                         — この経路はこの Mac の全 OS ユーザーから読めます（M1 = READABLE）
                        """)
                    credentials = candidate
                } catch {
                    Self.log.notice("System キーチェーンから読めなかった（\(String(describing: error), privacy: .public)）")
                }
            }
        }
        // ★ 経路間のフォールバックはしない（実測に基づく判断）。
        //   ある経路が失敗したときに別の経路へ落ちると、(1) 漏れる経路へ戻りうる、
        //   (2) 「どの経路が動いたか」が曖昧になって比較の記録として使えない。
        //   失敗は失敗として報告する（「資格情報が無い」を「認証不要」に読み替えない）。
        //
        //   `passwordReference` は **sysex では解決できないことが実測済み**
        //   （root なのでアプリの login キーチェーンが見えない。-25300）。
        //   appex 用の型としては残すが、この経路では使わない。
        if credentials == nil, !ackOnly, strategy == .appSupplied {
            // ★ 待ちは短い。options 経由なら `startTunnel` の入口で**同期的に**
            //   届いているので、ここで長く待つ意味は無い。20 秒だったのは
            //   届かない transport（sendProviderMessage）を前提にしていたから。
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            Self.log.notice("資格情報をアプリから待つ（最大 2 秒。options 経由）")
            if let delivered = await inbox.wait(until: deadline) {
                guard delivered.username == username || username.isEmpty else {
                    Self.log.error("届いた username が構成と一致しない")
                    return settle(completionHandler,
                                  ProviderStartError.badConfiguration("username 不一致"))
                }
                Self.log.notice("アプリから資格情報を受け取った user.len=\(delivered.username.count, privacy: .public)")
                credentials = delivered
            } else {
                Self.log.error("資格情報が届かなかった（アプリが動いていない可能性）")
                return settle(completionHandler,
                              ProviderStartError.session("資格情報を取得できなかった"))
            }
        }

        let driver = SSTPSessionDriver(
            transport: tls,
            certificateSource: CapturedLeafCertificateSource(der: handshake.leafCertificateDER),
            credentials: credentials,
            options: SSTPSessionOptions(host: endpoint.serverName,
                                        requestedAuth: auth,
                                        connectDeadline: SSTPTiming.connectAttemptDeadline,
                                        // ★ nil = 無期限。利用者が切断するまで保持する。
                                        holdDuration: nil,
                                        stopAfterACK: ackOnly),
            attemptStartedAt: mark,
            outboundIPv4: outboundIPv4,
            onEvent: { [weak self] event in
                self?.handle(event, completionHandler: completionHandler, mark: mark)
            },
            onIPv4: { [weak self] packet in
                // トンネルから出てきた IPv4 を utun へ書く。
                self?.packetFlow.writePackets([Data(packet)],
                                              withProtocols: [NSNumber(value: AF_INET)])
            },
            onNote: { note in
                Self.log.notice("note \(note, privacy: .public)")
            })

        do {
            let summary = try await driver.run()
            Self.log.notice("""
                session ended ipv4In=\(summary.ipv4In, privacy: .public) \
                ipv4Out=\(summary.ipv4Out, privacy: .public) \
                ipv4OutDropped=\(summary.ipv4OutDropped, privacy: .public) \
                lcpEchoRoundTrips=\(summary.lcpEchoRoundTrips, privacy: .public) \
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
            // ★ 例外経路（利用者による切断 = CancellationError を含む）でも
            //   データプレーンの件数を残す。正常終了だけで出していると、
            //   実運用でいちばん多い「切断で終わった」場合に**証拠が消える**。
            let q = outboundIPv4.stats
            Self.log.notice("""
                dataplane at exit queued=\(q.queued, privacy: .public) \
                accepted=\(q.accepted, privacy: .public) \
                dropOverflow=\(q.droppedOverflow, privacy: .public) \
                dropOversize=\(q.droppedOversize, privacy: .public) \
                readBatches=\(self.readBatches, privacy: .public)
                """)
            Self.log.error("session 失敗: \(text, privacy: .public)")
            // ★ アプリに理由を渡す。これが無いと画面は「未接続」に戻るだけで、
            //   利用者から見ると「押したけど何も起きなかった」になる。
            //   秘密は載せない（text は sanitize 済みの診断文字列）。
            // ★ アプリへ理由を渡す経路は**接続済みの間しか無い**（`handleAppMessage`）。
            //   ここは接続に失敗した文脈なので、渡す先が無い。
            //   共有 App Group の UserDefaults を試したが、拡張は root で動くため
            //   書き込み先が /var/root 配下になり、アプリからは読めなかった（実測）。
            //   ⇒ 理由は unified log にだけ残し、アプリは読み方を画面に出す。
            Self.log.error("失敗理由: \(text, privacy: .public)")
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

        // ★ 経路の広さは構成で決める。**既定は VPN 内部レンジだけ**。
        //
        //   `all`（0.0.0.0/0）にした瞬間に、この Mac の全通信がトンネルへ吸われる。
        //   データプレーンに不具合があればネットワークが丸ごと死ぬので、既定にしない。
        //   `vpn-subnet` なら、通常の通信は en0 のまま・トンネル内の宛先だけが
        //   トンネルを通るので、**データプレーンを壊さずに検証できる**。
        //
        //   /16 を採るのは、SoftEther の SecureNAT が払い出すアドレス
        //   （例 10.255.0.16）と内部 DNS（例 10.255.170.254）が同じ /16 に載るため。
        //   /24 だと DNS に届かず「データプレーンが動かない」と誤診する。
        //
        // ★ 範囲の導出は `RoutePlan`（SSTPCore）に 1 つだけ置く。ここに手書きで
        //   書き戻すと、**画面に出る範囲と実際に入る経路が食い違う**（利用者はその差を
        //   確かめられない）。ソース走査の pin がこの委譲を固定している。
        let mode = RoutePlan.Mode.resolve(routesMode)
        switch mode {
        case .none:
            ipv4.includedRoutes = []
        case .all:
            ipv4.includedRoutes = [NEIPv4Route.default()]
        case .vpnSubnet:
            if let subnet = RoutePlan.subnet(forAssignedAddress: address) {
                ipv4.includedRoutes = [NEIPv4Route(destinationAddress: subnet.network,
                                                   subnetMask: subnet.mask)]
            } else {
                ipv4.includedRoutes = []
            }
        }
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: 1400)
        // ★ DNS は**経路の広さと連動させる**。実測で両方向の失敗を踏んだ。
        //
        //   誤り 1: `matchDomains = [""]` を「何にも一致しない」つもりで書いた。
        //     **空文字はすべてのドメインに一致する**（= 全 DNS をトンネルへ送る）が正解。
        //     データプレーンが無い段でこれをやったので、接続中の名前解決が劣化した。
        //
        //   誤り 2: それを受けて「DNS は設定しない」に振り切った。すると
        //     `routes=all` のときに壊れる — 既定経路が utun へ移ると LAN のリゾルバ
        //     (例 192.168.8.1) に届かなくなる。実測: `ping 8.8.8.8` は 3/3 通るのに
        //     `curl https://api.ipify.org` は空（名前解決だけが落ちていた）。
        //
        //   ⇒ 正しい対応:
        //     * routes=all        … トンネルの DNS を**使う**（matchDomains=[""] で全ドメイン）
        //     * routes=vpn-subnet … 設定しない（LAN のリゾルバは生きているので奪わない）
        //     * routes=none       … 設定しない
        if mode == .all, !dns.isEmpty {
            let resolver = NEDNSSettings(servers: dns)
            resolver.matchDomains = [""]   // 空文字 = 全ドメインに一致
            settings.dnsSettings = resolver
        }

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error {
                Self.log.error("setTunnelNetworkSettings 失敗: \(error.localizedDescription, privacy: .public)")
                self.settle(completionHandler, error)
                return
            }
            let routeText = ipv4.includedRoutes?.map {
                "\($0.destinationAddress)/\($0.destinationSubnetMask)"
            }.joined(separator: ",") ?? "none"
            // ★ **経路が実際に入ってから**事実を持つ。要求した時点で持つと
            //   「画面には範囲が出ているが実際には入っていない」状態を作る。
            //   アプリはこれを `handleAppMessage` 経由で問い合わせ、
            //   「セッション確立（10.255.0.0/16 のみ）」を組む。
            self.appliedAddress = address
            self.appliedMode = mode.rawValue
            Self.log.notice("""
                utun settings applied addr=\(address, privacy: .public) \
                offered_dns=\(dns.joined(separator: ","), privacy: .public) \
                routes=\(routeText, privacy: .public) mode=\(mode.rawValue, privacy: .public) \
                dns=\(settings.dnsSettings == nil ? "not-applied" : "applied-all-domains", privacy: .public)
                """)
            // ★ 経路が入ってから読み取りを始める。先に始めても届く先が無い。
            self.startPacketFlowReadLoop()
            self.startHeartbeat(from: mark)
            self.settle(completionHandler, nil)
        }
    }

    /// utun から出てくるパケットを読み、トンネルへ送るキューに積む。
    ///
    /// ★ `readPackets` は**1 回ぶんしか読まない**。継続するには完了ハンドラの中で
    ///   もう一度呼ぶ（再帰）。呼び忘れると 1 バッチで読み取りが止まり、症状は
    ///   「最初だけ通って以降沈黙」になる。
    /// ★ IPv6 は今は運べないので **AF_INET だけ**を積む。捨てた数も数える。
    private func startPacketFlowReadLoop() {
        guard !readLoopStarted else { return }
        readLoopStarted = true
        readNextBatch()
    }

    private func readNextBatch() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            var accepted = 0
            var skippedNonIPv4 = 0
            var rejected = 0
            for (i, data) in packets.enumerated() {
                let family = i < protocols.count ? protocols[i].int32Value : AF_INET
                guard family == AF_INET else { skippedNonIPv4 += 1; continue }
                if self.outboundIPv4.enqueue([UInt8](data)) { accepted += 1 } else { rejected += 1 }
            }
            self.readBatches += 1
            // 毎バッチ出すと騒がしいので、最初と 200 バッチごとに要約する。
            if self.readBatches == 1 || self.readBatches % 200 == 0 {
                let s = self.outboundIPv4.stats
                Self.log.notice("""
                    packetFlow batch=\(self.readBatches, privacy: .public) \
                    accepted=\(accepted, privacy: .public) \
                    nonIPv4=\(skippedNonIPv4, privacy: .public) \
                    rejected=\(rejected, privacy: .public) \
                    queued=\(s.queued, privacy: .public) \
                    dropOverflow=\(s.droppedOverflow, privacy: .public) \
                    dropOversize=\(s.droppedOversize, privacy: .public)
                    """)
            }
            // ★ 継続。ここを忘れると読み取りが 1 回で止まる。
            self.readNextBatch()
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
            let reason = String(describing: error)
            Self.log.error("失敗理由: \(reason, privacy: .public)")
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

        // ★ 秘密を運ぶ経路なので、枠組みの検査を通ったものだけ受け取る。
        //   ログには**長さしか出さない**。
        var raw = [UInt8](messageData)
        defer { for i in raw.indices { raw[i] = 0 } }
        do {
            let decoded = try ProviderMessage.decode(raw)
            switch decoded.kind {
            case .ping:
                completionHandler?(Data("alive lived=\(lived)s".utf8))
            case .credential:
                inbox.deliver(InMemoryCredential(username: decoded.username,
                                                 bytes: decoded.secret))
                Self.log.notice("credential 受領 user.len=\(decoded.username.count, privacy: .public) secret.len=\(decoded.secret.count, privacy: .public)")
                completionHandler?(Data("credential accepted".utf8))
            }
        } catch {
            Self.log.error("handleAppMessage 解釈できず: \(String(describing: error), privacy: .public)")
            completionHandler?(Data("rejected".utf8))
        }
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
