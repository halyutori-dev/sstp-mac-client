// PacketTunnelProvider.swift — W3-2 の前半。**実サーバへ SSTP セッションを張り、
// サーバが払い出したアドレスと DNS を utun に適用する。**
//
// ★ 経路の広さは構成の `routes`（`RoutePlan.Mode`: none / vpn-subnet / all、または SDK の
//   custom = 宛先 CIDR + Split DNS）で決まる。導出は SSTPCore の `TunnelNetworkPlan` に 1 つだけあり、
//   ここ（`handle(_:…)`）は結果を NE の型へ写すだけ。既定は `vpn-subnet`（VPN 内部レンジだけ）。
//   経路が 1 本も入らないのは `none` のとき（と、払い出しアドレスから範囲を作れないとき）だけ。
//
// ★ 完了条件は「startTunnel が成功した」ではなく:
//     1. 拡張の中で TLS が張れ、SSTP の CALL_CONNECT_ACK を受けた
//     2. 認証が通り、IPCP が**実サーバから**アドレスを払い出した
//     3. そのアドレスが `ifconfig` の utun に実際に付いている
//   3 は外から `ifconfig` で独立に確認できる。拡張の自己申告だけを根拠にしない。
//
// ★ production credential lane は rootFile（sysex）と keychainReference（appex）の
//   2 つだけを受ける。旧 system-keychain/appSupplied 構成は表示用の解決では rootFile 側へ
//   倒れるが、wasExplicit が false のため provider は接続前に拒否する。provider-message の
//   暗号化 lane も runtime から到達不能で、経路間の接続中フォールバックはしない。

import Foundation
import Network
@preconcurrency import NetworkExtension
import os
import SSTPCore
import SSTPKeychain

/// State owned exclusively by one start/stop lifecycle. An old task can keep
/// running briefly after cancellation, so none of its mutable state may live
/// on the provider object shared by a newer lifecycle.
final class ProviderLifecycleContext: @unchecked Sendable {
    let generation: UInt64
    let startedAt: ContinuousClock.Instant
    let outboundIPv4 = IPv4PacketQueue(capacity: 512)
    var heartbeat: DispatchSourceTimer?
    /// 経路と DNS の出所。startTunnel の冒頭で構成から決め、IPCP 後に `TunnelNetworkPlan.make` へ渡す。
    var networkSource: TunnelNetworkPlan.Source = .mode(.vpnSubnet)
    var readBatches = 0
    /// utun の設定を適用できた回数（初回の確立と、自動再接続での確立）。0 なら一度も確立していない。
    /// 読み書きはライフサイクルの lock の下で行う（設定適用の完了と再接続ループが別スレッド）。
    var connectedCount = 0
    /// いま走っている試行の番号。遅れて届いた古い試行の設定完了を数えないための印。
    var attempt: UInt64 = 0
    var sessionTask: Task<Void, Never>?
    var transport: NWTLSTransport?

    init(generation: UInt64, startedAt: ContinuousClock.Instant) {
        self.generation = generation
        self.startedAt = startedAt
    }

    func cancel() {
        heartbeat?.cancel()
        heartbeat = nil
        sessionTask?.cancel()
        sessionTask = nil
        transport?.cancel()
        transport = nil
    }
}

/// Per-provider lifecycle gate. A NetworkExtension provider may receive a new
/// start after an aborted stop; callbacks from the old task must not settle or
/// mutate the new lifecycle. The recursive lock keeps a provider-wide action
/// (settle + cancel, or state publication) atomic against begin/invalidate.
///
/// ★ 判断は `LifecycleMachine`（`ProviderLifecycleMachine.swift`）にある。ここは
///   ロックを取って `machine.apply` に委譲し、`Outcome.allowed` のときだけ
///   context の `cancel()` や body を呼ぶ。
/// ★ `isCurrent` / `withCurrent` / `claimReadLoop` が通らないのは、停止後・差し替え後に
///   加えて、この世代を畳んだ後（teardown / 失敗の settle）も含む（計画 C C12）。
final class ProviderLifecycleState: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var machine = LifecycleMachine()
    private var currentContext: ProviderLifecycleContext?

    func begin(startedAt: ContinuousClock.Instant) -> ProviderLifecycleContext {
        lock.lock(); defer { lock.unlock() }
        currentContext?.cancel()
        _ = machine.apply(.begin, token: machine.generation)
        let context = ProviderLifecycleContext(generation: machine.generation, startedAt: startedAt)
        currentContext = context
        return context
    }

    @discardableResult
    func invalidate() -> ProviderLifecycleContext? {
        lock.lock(); defer { lock.unlock() }
        let previous = currentContext
        previous?.cancel()
        currentContext = nil
        _ = machine.apply(.invalidate, token: machine.generation)
        return previous
    }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return machine.apply(.isCurrent, token: token).allowed
    }

    func currentStartedAt() -> ContinuousClock.Instant? {
        lock.lock(); defer { lock.unlock() }
        return currentContext?.startedAt
    }

    @discardableResult
    func withCurrent<R>(_ token: UInt64, _ body: () -> R) -> R? {
        lock.lock(); defer { lock.unlock() }
        guard machine.apply(.isCurrent, token: token).allowed else { return nil }
        return body()
    }

    /// Claim the one-time teardown of the current generation and run it under
    /// the lifecycle gate. This runs even after startTunnel's completion was
    /// delivered: a session that fails
    /// *after* connecting must cancel the tunnel, otherwise the OS keeps showing
    /// Connected while every routed packet is dropped (measured 2026-10-01).
    /// `completionPending` tells the caller whether startTunnel's completion
    /// is still owed; it is claimed here so it can never be delivered twice.
    @discardableResult
    func withTeardownCurrent<R>(_ token: UInt64, _ body: (_ completionPending: Bool) -> R) -> R? {
        lock.lock(); defer { lock.unlock() }
        let outcome = machine.apply(.teardown, token: token)
        guard outcome.allowed else { return nil }
        return body(outcome.completionPending)
    }

    /// Atomically mark a generation settled and, for an error path, tear down
    /// every resource owned by that generation before its completion runs.
    @discardableResult
    func claimSettlement(_ token: UInt64, cleanup: Bool) -> ProviderLifecycleContext? {
        lock.lock(); defer { lock.unlock() }
        guard machine.apply(cleanup ? .settleErr : .settleOK, token: token).allowed else {
            return nil
        }
        let context = currentContext
        if cleanup {
            // An error completion is this generation's teardown (the machine
            // moved it to `.tornDown`), so its resources go now.
            context?.cancel()
        }
        return context
    }

    func claimReadLoop(_ token: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return machine.apply(.claimReadLoop, token: token).allowed
    }

    /// テスト専用の読み取り。畳んだ世代は `isCurrent` が false なので、表テストの
    /// `probe` は tornDown と stopped をこれで区別する。状態は変えない。
    var phaseForTesting: LifecycleMachine.Phase {
        lock.lock(); defer { lock.unlock() }
        return machine.phase
    }

    /// テスト専用の読み取り。畳んだ世代では `claimReadLoop` が常に false なので、
    /// 読み取りループの印はこれで読む。状態は変えない。
    var readLoopStartedForTesting: Bool {
        lock.lock(); defer { lock.unlock() }
        return machine.readLoopStarted
    }

}

// ★ ObjC 名を `SSTPPacketTunnelProvider` に固定する（計画 A §2.1 / U3）。
//   OS はこの**文字列**で provider を探す:
//     * sysex — `Resources/SSTPTunnel/Info.plist` の `NEProviderClasses`
//     * appex — `Resources/SSTPTunnelAppex/Info.plist` の `NSExtensionPrincipalClass`
//   `@objc` を付けずに `SSTPTunnel.PacketTunnelProvider` と書くと、ターゲットの
//   分割・改名で **両方の plist が黙って古くなる**（例外ではなく「拡張が
//   起動しない」形で壊れるので原因が分かりにくい）。モジュール名に依存させない。
//   3 箇所の一致は `ProviderClassNamePinTests` が、成果物のシンボル実在は
//   `scripts/build-app.sh` の `nm` 検査が固定する。
//
// ★ `public` の理由: 2 つの入口ターゲット（`SSTPTunnelSysex` / `SSTPTunnelAppex`）が
//   別モジュールから `PacketTunnelProvider.self` を参照してリンクの錨にする。
// ★ `final` の理由（SDK 化）: ホストアプリの appex には継承させず、このクラスをそのまま
//   principal class にする。Swift の async 版（`startTunnel(options:) async` など）を override
//   すると ObjC の実装が差し替わり、lifecycle と資格情報の検査を迂回できるため（監査で実測）。
//   識別子は appex の署名済み Info.plist から読む（`ProviderSDKPinTests` が固定）。
@objc(SSTPPacketTunnelProvider)
public final class PacketTunnelProvider: NEPacketTunnelProvider {

    /// keychain-reference lane が `passwordReference` を解決する scope。
    /// appex の Info.plist（`SSTPKeychainAccessGroup` / `SSTPKeychainService`）から読む。
    /// 両キーとも無いとき: macOS の既存配布物だけは従来の値へ倒す。他の OS では nil（接続しない）。
    /// 片方だけ・空・未展開などの誤設定は、どの OS でも nil。
    private var keychainScope: KeychainScope? {
        #if os(macOS)
        let legacy: KeychainScope? = .production
        #else
        let legacy: KeychainScope? = nil
        #endif
        return KeychainScope.forProvider(infoDictionary: Bundle.main.infoDictionary, legacy: legacy)
    }

    private static let log = Logger(subsystem: "com.ratrun.sstpclient.tunnel",
                                    category: "provider")

    private static let heartbeatQueue = DispatchQueue(label: "com.ratrun.sstpclient.tunnel.heartbeat")
    private let lifecycle = ProviderLifecycleState()

    /// keychain-reference lane の失敗をログに残すための短い記述。**値は含まない**
    /// （case 名か OSStatus だけ）。`KeychainCredentialError` 以外は想定しないが、
    /// 未知の error 型が来ても secret を露出しない形で `"unknown"` に落とす。
    private static func keychainFailureDescription(_ error: Error) -> String {
        (error as? KeychainCredentialError)?.caseName ?? "unknown"
    }

    // MARK: - startTunnel

    public override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let mark = ContinuousClock.now
        let context = lifecycle.begin(startedAt: mark)
        let generation = context.generation
        // A provider instance may be reused after a failed or cancelled start;
        // `begin` cancels the prior context and hands this start a fresh one.
        let optionKeys = options?.keys.sorted() ?? []
        Self.log.notice("startTunnel entered options.count=\(options?.count ?? 0, privacy: .public) options.keys=\(optionKeys.joined(separator: ","), privacy: .public)")

        // ── 構成の読み出し ──────────────────────────────────────────────
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol else {
            return settle(completionHandler, generation: generation,
                          ProviderStartError.badConfiguration("NETunnelProviderProtocol ではない"))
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
        // ★ 経路と DNS の構成は**接続前に**検証する（custom の誤りを認証後に知らない）。
        do {
            context.networkSource = try TunnelNetworkPlan.source(for: conf)
        } catch {
            return settle(completionHandler, generation: generation,
                          ProviderStartError.badConfiguration("経路の構成が不正: \(error)"))
        }

        let resolution = CredentialStrategy.resolve(configuration: conf)
        let strategy = resolution.strategy
        Self.log.notice("""
            credential strategy=\(strategy.rawValue, privacy: .public) origin=\(resolution.origin, privacy: .public) closesCrossUser=\(strategy.closesCrossUserBoundary, privacy: .public)
            """)

        guard resolution.wasExplicit, strategy == .rootFile || strategy == .keychainReference else {
            // Do not let resolve's safe display fallback turn a missing,
            // retired, or unknown provider configuration into a live root-file
            // session. The provider accepts only an explicitly persisted lane.
            return settle(completionHandler, generation: generation,
                          ProviderStartError.badConfiguration("資格情報経路は root-file / keychain-reference のみ有効です"))
        }
        if strategy == .keychainReference {
            // keychain-reference は appex（利用者権限）専用。sysex（root）で選ばれたら
            // 名指しで拒否する（F7: root と利用者のキーチェーンは領域が違い、
            // 解決しても −25300 になる。到達させる前に fail-closed で止める）。
            guard geteuid() != 0 else {
                return settle(completionHandler, generation: generation,
                              ProviderStartError.badConfiguration("keychain-reference lane は appex（利用者権限）専用"))
            }
            guard proto.passwordReference != nil else {
                return settle(completionHandler, generation: generation,
                              ProviderStartError.badConfiguration("passwordReference が無い"))
            }
            // scope（appex の Info.plist）が無ければ、サーバへ接続する前に止める。
            guard keychainScope != nil else {
                return settle(completionHandler, generation: generation,
                              ProviderStartError.credentialUnavailable(lane: strategy.rawValue,
                                                                        detail: "noKeychainScope"))
            }
        }

        Self.log.notice("""
            config host=\(host, privacy: .public) port=\(port, privacy: .public) \
            sni=\(sni, privacy: .public) user.len=\(username.count, privacy: .public) \
            auth=\(authRaw, privacy: .public) \
            passwordRef=\(proto.passwordReference == nil ? "absent" : "present", privacy: .public)
            """)

        guard !host.isEmpty else {
            return settle(completionHandler, generation: generation,
                          ProviderStartError.badConfiguration("host が空"))
        }

        // 資格情報が無いときは **ACK までで止める**。認証まで行けないのに
        // 「接続した」と見せないため、そのあと明示的に失敗させる。
        // username が無ければ認証まで行けない。パスワードの在処は lane ごとに runSession が
        // 1 経路だけ解決する（フォールバックは無い）ので、ここでは参照の有無で決めない
        // （keychainReference は username を参照先から得るため、誤って診断モードに落ちる）。
        let ackOnly = username.isEmpty && strategy != .keychainReference
        if ackOnly {
            Self.log.notice("credential 未設定 → ACK までで停止する（診断モード）")
        }

        lifecycle.withCurrent(generation) {
            context.sessionTask = Task { [weak self] in
                guard let self else { return }
                await self.runSession(host: host, sni: sni, port: port,
                                      username: username, auth: auth,
                                      conf: conf,
                                      strategy: strategy,
                                      passwordReference: proto.passwordReference,
                                      ackOnly: ackOnly,
                                      mark: mark,
                                      generation: generation,
                                      context: context,
                                      completionHandler: completionHandler)
            }
        }
    }

    // MARK: - セッション

    /// 1 回のセッション試行の結果。settle / cancel / 張り直しは呼び出し側（`runSession`）が決める。
    private enum SessionOutcome {
        /// 呼び出し側に残る仕事は無い（診断モードの完了、利用者の停止、世代の差し替え）。
        case finished
        /// セッションより前（endpoint・TLS・資格情報）の失敗。
        case failedBeforeSession(ProviderStartError)
        /// セッション中の失敗（相手の切断を含む）。`underlying` は cancelTunnelWithError に渡す元の error。
        case failedInSession(ProviderStartError, underlying: Error?)
    }

    /// セッションを張り、確立後に切れたら構成に従って張り直す（SDK 計画 §9.5）。
    ///
    /// ★ 一度も確立していない（初回の）失敗は従来どおり失敗として返す（張り直さない。初回の失敗は
    ///   資格情報や宛先の誤りが多く、繰り返すとアカウントがロックされうる）。
    /// ★ 確立後の切断だけを `TunnelReconnectPlanner` に渡す。張り直しの間は `reasserting = true`
    ///   （OS は VPN を接続中のまま見せる）。諦めたら従来どおりトンネルを畳む。
    private func runSession(host: String, sni: String, port: Int,
                            username: String, auth: RequestedAuthMethod,
                            conf: [String: Any],
                            strategy: CredentialStrategy,
                            passwordReference: Data?,
                            ackOnly: Bool,
                            mark: ContinuousClock.Instant,
                            generation: UInt64,
                            context: ProviderLifecycleContext,
                            completionHandler: @escaping (Error?) -> Void) async {
        var planner = TunnelReconnectPlanner(enabled: TunnelReconnectPlanner.isEnabled(in: conf))
        var attemptMark = mark
        while true {
            guard let (connectedBefore, attempt) = lifecycle.withCurrent(generation, { () -> (Int, UInt64) in
                context.attempt &+= 1
                return (context.connectedCount, context.attempt)
            }) else { return }
            let outcome = await runOneSession(host: host, sni: sni, port: port, username: username,
                                              auth: auth, strategy: strategy,
                                              passwordReference: passwordReference, ackOnly: ackOnly,
                                              mark: attemptMark, attempt: attempt,
                                              generation: generation, context: context,
                                              completionHandler: completionHandler)
            // 試行が終わったら番号を進める（判断の後・待ちの間に遅れて届いた設定完了を数えない）。
            guard let connectedAfter = lifecycle.withCurrent(generation, { () -> Int in
                context.attempt &+= 1
                return context.connectedCount
            }) else { return }
            let error: ProviderStartError
            let underlying: Error?
            let beforeSession: Bool
            switch outcome {
            case .finished:
                return
            case .failedBeforeSession(let e):
                error = e; underlying = nil; beforeSession = true
            case .failedInSession(let e, let u):
                error = e; underlying = u; beforeSession = false
            }
            let step = planner.nextStep(failedBeforeSession: beforeSession, connectedBefore: connectedBefore,
                                        connectedAfter: connectedAfter, kind: error.reconnectKind,
                                        now: ContinuousClock.now)
            switch step {
            case .settle:
                settle(completionHandler, generation: generation, error)
                return
            case .settleAndCancel:
                if connectedAfter > 0 {
                    Self.log.notice("""
                        reconnect stop enabled=\(planner.enabled, privacy: .public) \
                        kind=\(String(describing: error.reconnectKind), privacy: .public)
                        """)
                }
                lifecycle.withCurrent(generation) { if self.reasserting { self.reasserting = false } }
                settleAndCancel(completionHandler, generation: generation, context: context,
                                error: error, cancellationError: underlying)
                return
            case .reconnect(let delay, let attemptNumber, let of):
                Self.log.notice("""
                    reconnect attempt=\(attemptNumber, privacy: .public)/\(of, privacy: .public) \
                    after=\(String(describing: delay), privacy: .public) \
                    kind=\(String(describing: error.reconnectKind), privacy: .public)
                    """)
                lifecycle.withCurrent(generation) { self.reasserting = true }
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return  // 利用者の停止（Task の取り消し）
                }
                await self.waitForUsableNetwork(timeout: .seconds(60))
                guard lifecycle.withCurrent(generation, {
                    // 回線断の間に溜まった古いパケット（古い送信元を含みうる）を、次の試行の直前に捨てる。
                    context.outboundIPv4.removeAll()
                }) != nil, !Task.isCancelled else { return }
                attemptMark = .now
            }
        }
    }

    /// 物理回線（utun 以外）が使えるまで待つ。`timeout` を過ぎたら待たずに試す（試行が失敗として数えられる）。
    /// ★ utun は `.other` なので除外する（自分のトンネルを「回線あり」と読まない）。
    private func waitForUsableNetwork(timeout: Duration) async {
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other])
        let queue = DispatchQueue(label: "SSTPTunnel.path")
        let gate = OnceGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                monitor.pathUpdateHandler = { path in
                    if path.status == .satisfied, gate.claim() { continuation.resume() }
                }
                monitor.start(queue: queue)
                let seconds = Double(timeout.components.seconds)
                queue.asyncAfter(deadline: .now() + seconds) {
                    if gate.claim() { continuation.resume() }
                }
                gate.onCancel = { if gate.claim() { continuation.resume() } }
            }
        } onCancel: {
            gate.cancel()
        }
        monitor.cancel()
    }

    private func runOneSession(host: String, sni: String, port: Int,
                               username: String, auth: RequestedAuthMethod,
                               strategy: CredentialStrategy,
                               passwordReference: Data?,
                               ackOnly: Bool,
                               mark: ContinuousClock.Instant,
                               attempt: UInt64,
                               generation: UInt64,
                               context: ProviderLifecycleContext,
                               completionHandler: @escaping (Error?) -> Void) async -> SessionOutcome {
        guard lifecycle.isCurrent(generation) else { return .finished }
        let endpoint: TLSEndpoint
        do {
            endpoint = try TLSEndpoint(host: host, port: port, sniOverride: sni)
        } catch {
            return .failedBeforeSession(.badConfiguration("endpoint: \(error)"))
        }

        let tls = NWTLSTransport(endpoint: endpoint,
                                 handshakeTimeout: SSTPTiming.connectAttemptDeadline)
        // ★ この試行が終わったら、どの経路で終わっても transport を畳む（cancel は冪等）。
        //   自動再接続で試行を繰り返すとき、失敗した試行の NWConnection とサーバ側の半開きの
        //   セッションを残さない。
        defer { tls.cancel() }
        guard lifecycle.withCurrent(generation, {
            context.transport = tls
        }) != nil else {
            tls.cancel()
            return .finished
        }

        let handshake: NWTLSTransport.Handshake
        do {
            handshake = try await tls.connect()
        } catch {
            // ★ ここでは log しない。`settle` が `startTunnel 失敗` と失敗理由を
            //   1 回だけ出す（計画 C C14）。
            return .failedBeforeSession(.tls("\(error)"))
        }
        guard lifecycle.isCurrent(generation) else { tls.cancel(); return .finished }
        Self.log.notice("""
            TLS up sni=\(handshake.serverName, privacy: .public) \
            leaf.der.len=\(handshake.leafCertificateDER.count, privacy: .public)
            """)

        // ── 資格情報の解決 ─────────────────────────────────────────────
        // 構成で選ばれた 1 つの lane（rootFile または keychainReference）だけを解決し、
        // 失敗しても別経路へ切り替えない。
        var credentials: (any CredentialProvider)?
        // ★ アプリへ渡す NSError（code=3）の userInfo に載せる分類子。
        //   **case 名だけ**（値・username は入らない）。lane ごとに上書きする。
        var credentialFailureDetail = "unresolved"

        // ── 経路の選択 ───────────────────────────────────────────────────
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
            } else {
                credentialFailureDetail = "rootFileNotFound"
            }

        case .appSupplied:
            // Defensive case; the guard above makes this unreachable.
            return .failedBeforeSession(.badConfiguration("appSupplied は v22 で無効です"))
        case .systemKeychain:
            // Defensive case; the guard above makes this unreachable.
            return .failedBeforeSession(.badConfiguration("System キーチェーン経路は無効です"))
        case .keychainReference:
            // 案 A（計画 §2.7）: appex（利用者権限）がアプリの Data Protection キーチェーン
            // 保存項目を `passwordReference`（永続参照）経由で解決する。
            // sysex（root）はここまで到達しない（startTunnel の guard が拒否する）。
            //
            // ★ ログは lane 名を必ず含める。「経路 X を通った」ことは副作用の
            //   不在ではなく記録に残る経路識別子で確かめる（監査ガイドの教訓）。
            //   秘密・username は 1 バイトも log に出さない。
            if let ref = passwordReference, let keychainScope {
                do {
                    var (foundUsername, secret) = try KeychainCredentialStore.resolve(
                        persistentReference: ref,
                        expectedUsername: nil,
                        scope: keychainScope)
                    // ★ Array は copy-on-write なので、値渡しの配列を呼び出し側の
                    //   defer でゼロ消去しても「複製」を消すだけで本物の秘密は消せない
                    //   （self-audit 指摘）。InMemoryCredential の唯一の初期化子は
                    //   所有権を移す consuming 版で、消去責任は deinit に一本化される。
                    credentials = InMemoryCredential(username: foundUsername, consuming: &secret)
                    Self.log.notice("""
                        credential lane=keychain-reference status=ok user.len=\(foundUsername.count, privacy: .public)
                        """)
                } catch {
                    credentialFailureDetail = Self.keychainFailureDescription(error)
                    Self.log.error("""
                        credential lane=keychain-reference status=\(credentialFailureDetail, privacy: .public)
                        """)
                }
            } else {
                // startTunnel の guard がここへ来る前に拒否しているはずだが、
                // 防御的に同じ lane 識別子でログを残す。
                credentialFailureDetail = passwordReference == nil ? "noPersistentReference" : "noKeychainScope"
                Self.log.error("credential lane=keychain-reference status=\(credentialFailureDetail, privacy: .public)")
            }
        }
        // ★ 経路間のフォールバックはしない（実測に基づく判断）。
        //   ある経路が失敗したときに別の経路へ落ちると、(1) 漏れる経路へ戻りうる、
        //   (2) 「どの経路が動いたか」が曖昧になって比較の記録として使えない。
        //   失敗は失敗として報告する（「資格情報が無い」を「認証不要」に読み替えない）。
        //
        if credentials == nil, !ackOnly {
            Self.log.error("資格情報を取得できなかった lane=\(strategy.rawValue, privacy: .public)")
            return .failedBeforeSession(.credentialUnavailable(lane: strategy.rawValue,
                                                               detail: credentialFailureDetail))
        }

        guard lifecycle.isCurrent(generation) else { tls.cancel(); return .finished }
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
            outboundIPv4: context.outboundIPv4,
            onEvent: { [weak self] event in
                self?.handle(event, completionHandler: completionHandler,
                             mark: mark, attempt: attempt, generation: generation, context: context)
            },
            onIPv4: { [weak self] packet in
                guard let self else { return }
                // packetFlow is provider-global. Keep the generation check and
                // the write in one critical section so a restart cannot make
                // an old session write into the new lifecycle's utun.
                self.lifecycle.withCurrent(generation) {
                    self.packetFlow.writePackets([Data(packet)],
                                                  withProtocols: [NSNumber(value: AF_INET)])
                }
            },
            onNote: { note in
                Self.log.notice("note \(note, privacy: .public)")
            })
        // ★ 秘密の所有者は driver に移った（driver は認証後に自分の参照を捨てる）。ここで局所の
        //   参照を捨てないと、`InMemoryCredential.deinit` のゼロ消去が `driver.run()` が戻るまで走らない。
        credentials = nil

        do {
            let summary = try await driver.run()
            guard lifecycle.isCurrent(generation) else { return .finished }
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
                settle(completionHandler, generation: generation,
                       ProviderStartError.diagnosticOnly(
                        "ACK まで到達した。資格情報を設定すれば認証と IPCP へ進める"))
                return .finished
            }
            // 無期限保持のはずが戻ってきた = 相手が切った。
            return .failedInSession(.sessionEnded, underlying: nil)
        } catch {
            let text = (error as? SSTPSessionFailure).map { SSTPLadder.failureLine($0) }
                ?? String(describing: error)
            // ★ 例外経路（利用者による切断 = CancellationError を含む）でも
            //   データプレーンの件数を残す。正常終了だけで出していると、
            //   実運用でいちばん多い「切断で終わった」場合に**証拠が消える**。
            let q = context.outboundIPv4.stats
            Self.log.notice("""
                dataplane at exit queued=\(q.queued, privacy: .public) \
                accepted=\(q.accepted, privacy: .public) \
                dropOverflow=\(q.droppedOverflow, privacy: .public) \
                dropOversize=\(q.droppedOversize, privacy: .public) \
                readBatches=\(context.readBatches, privacy: .public)
                """)
            // ★ 利用者の停止（CancellationError）は失敗ではないので error にしない。
            //   世代がもう現在でなければ（利用者の停止後、または先に畳んだ後。
            //   後者の理由は settle / settleAndCancel が既に残している）出さない。
            if lifecycle.isCurrent(generation) {
                Self.log.notice("session 失敗: \(text, privacy: .public)")
            }
            // ★ アプリに理由を渡す。これが無いと画面は「未接続」に戻るだけで、
            //   利用者から見ると「押したけど何も起きなかった」になる。
            //   秘密は載せない（text は sanitize 済みの診断文字列）。
            // ★ `handleAppMessage` は ping にしか答えず、失敗理由を運ばない。
            //   共有 App Group の UserDefaults を試したが、拡張は root で動くため
            //   書き込み先が /var/root 配下になり、アプリからは読めなかった（実測）。
            //   ⇒ ここでは理由を unified log に残す。アプリへ渡すのは下の `settleAndCancel`
            //     が作る安定 NSError（domain/code）で、アプリは `fetchLastDisconnectError`
            //     経由でそれを読む（`ProviderFailureNSError.swift`）。診断文字列 `text` は log にだけ残る。
            //   失敗理由の行は `settleAndCancel` が 1 回だけ出す（計画 C C14）。
            return .failedInSession(.session(text, msChapError: (error as? SSTPSessionFailure)?.msChapError,
                                             stage: (error as? SSTPSessionFailure)?.stage),
                                    underlying: error)
        }
    }

    /// ラダーのイベントをログに残し、IPCP でアドレスが出たら utun に適用する。
    private func handle(_ event: SSTPSessionEvent,
                        completionHandler: @escaping (Error?) -> Void,
                        mark: ContinuousClock.Instant,
                        attempt: UInt64,
                        generation: UInt64,
                        context: ProviderLifecycleContext) {
        guard lifecycle.isCurrent(generation) else { return }
        Self.log.notice("ladder \(SSTPLadder.line(for: event), privacy: .public)")
        guard case .ipcpOpened(let address, let dns) = event else { return }

        // ★ サーバが払い出した実アドレスを utun に載せる。
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: address)
        let ipv4 = NEIPv4Settings(addresses: [address], subnetMasks: ["255.255.255.255"])

        // ★ 経路と DNS の導出は `TunnelNetworkPlan`（SSTPCore の純関数）に 1 つだけ置く。
        //   既存 3 モードの規則（all は全ドメインの DNS、vpn-subnet は /16 で DNS を奪わない、
        //   none は何も入れない）と custom（宛先 CIDR + Split DNS）はそちらのテストが固定する。
        //   ここに手書きで書き戻すと、画面・構成と実際の経路が食い違う。
        let plan: TunnelNetworkPlan
        do {
            plan = try TunnelNetworkPlan.make(source: context.networkSource,
                                              assignedAddress: address, offeredDNS: dns)
        } catch {
            settleAndCancel(completionHandler, generation: generation, context: context,
                            error: ProviderStartError.badConfiguration("経路の導出に失敗: \(error)"))
            return
        }
        ipv4.includedRoutes = plan.included.map(Self.neRoute)
        ipv4.excludedRoutes = plan.excluded.map(Self.neRoute)
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: 1400)
        if let planned = plan.dns {
            let resolver = NEDNSSettings(servers: planned.servers)
            resolver.matchDomains = planned.matchDomains
            // custom の Split DNS は検索ドメインに足さない（短い名前を社内 DNS へ送らない）。
            if planned.matchDomains != [""] { resolver.matchDomainsNoSearch = true }
            settings.dnsSettings = resolver
        }

        // Applying settings is provider-global. Serialize initiation with a
        // replacement/stop; the completion below repeats the same atomic gate
        // before publishing context state or settling the provider.
        lifecycle.withCurrent(generation) {
            setTunnelNetworkSettings(settings) { [weak self] error in
                guard let self else { return }
                enum SettingsOutcome {
                    case applied
                    case failed(Error)
                }

                // Publish provider-global state and start the per-lifecycle
                // loops under the gate, but only settle after this outer gate
                // has returned. Otherwise settle's own lock would be released
                // recursively while the outer withCurrent lock remained held,
                // causing completionHandler to run under the lifecycle lock.
                guard let outcome = self.lifecycle.withCurrent(generation, {
                    if let error {
                        Self.log.error("setTunnelNetworkSettings 失敗: \(error.localizedDescription, privacy: .public)")
                        return SettingsOutcome.failed(error)
                    }
                    let routeText = ipv4.includedRoutes?.map {
                        "\($0.destinationAddress)/\($0.destinationSubnetMask)"
                    }.joined(separator: ",") ?? "none"
                    Self.log.notice("""
                        utun settings applied addr=\(address, privacy: .public) \
                        offered_dns=\(dns.joined(separator: ","), privacy: .public) \
                        routes=\(routeText, privacy: .public) mode=\(plan.label, privacy: .public) \
                        dns=\(plan.dns.map { $0.matchDomains == [""] ? "applied-all-domains" : "applied-split(\($0.matchDomains.count))" } ?? "not-applied", privacy: .public)
                        """)
                    // 遅れて届いた古い試行の完了は数えない（その試行のセッションはもう無い）。
                    if context.attempt == attempt {
                        context.connectedCount += 1
                        // 自動再接続で張り直せたら、OS の「再接続中」表示を戻す。
                        if self.reasserting { self.reasserting = false }
                    }
                    // ★ 経路が入ってから読み取りを始める。先に始めても届く先が無い。
                    self.startPacketFlowReadLoop(generation: generation, context: context)
                    self.startHeartbeat(from: mark, generation: generation, context: context)
                    return SettingsOutcome.applied
                }) else {
                    return
                }

                // ★ driver は IPCP の `.opened` ごとに設定を再適用するので、この失敗は
                //   startTunnel の完了を配った後にも起きる。`settle` は完了済みの世代では
                //   何もせず OS に Connected が残るため、失敗は teardown ゲートへ送る
                //   （未完了なら completion + cancel、完了済みなら cancel だけ。計画 C C13）。
                switch outcome {
                case .applied:
                    self.settle(completionHandler, generation: generation, nil)
                case .failed(let error):
                    self.settleAndCancel(completionHandler, generation: generation, context: context,
                                         error: error)
                }
            }
        }
    }

    /// `TunnelNetworkPlan.Route` を NE の型へ写す（既定経路は NE の既定値を使う）。
    private static func neRoute(_ route: TunnelNetworkPlan.Route) -> NEIPv4Route {
        route.isDefault ? NEIPv4Route.default()
            : NEIPv4Route(destinationAddress: route.network, subnetMask: route.mask)
    }

    /// utun から出てくるパケットを読み、トンネルへ送るキューに積む。
    ///
    /// ★ `readPackets` は**1 回ぶんしか読まない**。継続するには完了ハンドラの中で
    ///   もう一度呼ぶ（再帰）。呼び忘れると 1 バッチで読み取りが止まり、症状は
    ///   「最初だけ通って以降沈黙」になる。
    /// ★ IPv6 は今は運べないので **AF_INET だけ**を積む。捨てた数も数える。
    private func startPacketFlowReadLoop(generation: UInt64,
                                         context: ProviderLifecycleContext) {
        guard lifecycle.claimReadLoop(generation) else { return }
        readNextBatch(generation: generation, context: context)
    }

    private func readNextBatch(generation: UInt64,
                               context: ProviderLifecycleContext) {
        // Reading from packetFlow is provider-global. Serialize the call with
        // begin/invalidate so an old generation cannot install a callback after
        // a replacement lifecycle has taken ownership of the provider.
        lifecycle.withCurrent(generation) {
            packetFlow.readPackets { [weak self, context] packets, protocols in
                guard let self else { return }
                guard self.lifecycle.withCurrent(generation, {
                    self.consumePacketBatch(packets, protocols: protocols,
                                            generation: generation, context: context)
                }) != nil else { return }
            }
        }
    }

    private func consumePacketBatch(_ packets: [Data],
                                    protocols: [NSNumber],
                                    generation: UInt64,
                                    context: ProviderLifecycleContext) {
            var accepted = 0
            var skippedNonIPv4 = 0
            var rejected = 0
            for (i, data) in packets.enumerated() {
                let family = i < protocols.count ? protocols[i].int32Value : AF_INET
                guard family == AF_INET else { skippedNonIPv4 += 1; continue }
                if context.outboundIPv4.enqueue([UInt8](data)) { accepted += 1 } else { rejected += 1 }
            }
            context.readBatches += 1
            // 毎バッチ出すと騒がしいので、最初と 200 バッチごとに要約する。
            if context.readBatches == 1 || context.readBatches % 200 == 0 {
                let s = context.outboundIPv4.stats
                Self.log.notice("""
                    packetFlow batch=\(context.readBatches, privacy: .public) \
                    accepted=\(accepted, privacy: .public) \
                    nonIPv4=\(skippedNonIPv4, privacy: .public) \
                    rejected=\(rejected, privacy: .public) \
                    queued=\(s.queued, privacy: .public) \
                    dropOverflow=\(s.droppedOverflow, privacy: .public) \
                    dropOversize=\(s.droppedOversize, privacy: .public)
                    """)
            }
            // ★ 継続。ここを忘れると読み取りが 1 回で止まる。
            readNextBatch(generation: generation, context: context)
    }

    /// N9 の生存確認。外から本数を数えれば「起動直後に殺された」と「生き続けている」を
    /// 区別できる。
    private func startHeartbeat(from mark: ContinuousClock.Instant,
                                generation: UInt64,
                                context: ProviderLifecycleContext) {
        lifecycle.withCurrent(generation) {
            guard context.heartbeat == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: Self.heartbeatQueue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            var n = 0
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lifecycle.withCurrent(generation) {
                    n += 1
                    let age = mark.duration(to: .now).components.seconds
                    Self.log.notice("heartbeat n=\(n, privacy: .public) alive_for=\(age, privacy: .public)s")
                }
            }
            timer.resume()
            context.heartbeat = timer
        }
    }

    /// アプリへ渡す直前に、`ProviderStartError` だけを安定した domain/code の
    /// NSError へ写す（V3 WP-C）。それ以外の `Error`（NE 自身が
    /// `setTunnelNetworkSettings` の completion で返すような、既に NE 側の
    /// 型を持つもの）はそのまま通す — 分類できないものを推測で書き換えない。
    private static func reportableError(_ error: Error?) -> Error? {
        guard let error else { return nil }
        guard let providerError = error as? ProviderStartError else { return error }
        return providerError.asNSError()
    }

    /// completionHandler を多くとも 1 回呼ぶ。世代が差し替えられた場合は 0 回。
    /// 二重呼び出しは NE 側で未定義動作。
    private func settle(_ completionHandler: @escaping (Error?) -> Void,
                        generation: UInt64,
                        _ error: Error?) {
        // ★ `claimSettlement` が返す context は常にこの世代を begin した context
        //   （世代は一意）なので、`=== context` の追加検査は要らない（表テストで同値を確認）。
        guard lifecycle.claimSettlement(generation, cleanup: error != nil) != nil else {
            return
        }
        if let error {
            Self.log.error("startTunnel 失敗: \(String(describing: error), privacy: .public)")
            let reason = String(describing: error)
            Self.log.error("失敗理由: \(reason, privacy: .public)")
        } else {
            Self.log.notice("startTunnel completed")
        }
        // Do not invoke external code while holding the lifecycle lock.
        // ★ ログには元の Swift 値（診断に必要な詳細）を残し、completionHandler
        //   には安定した domain/code の NSError だけを渡す（アプリが
        //   `fetchLastDisconnectError` 経由で読む契約）。
        completionHandler(Self.reportableError(error))
    }

    /// Settle and cancel are one provider-wide lifecycle action. Keeping both
    /// under the lifecycle gate closes the check-then-act window where a new
    /// start could otherwise be cancelled by an old session's failure.
    private func settleAndCancel(_ completionHandler: @escaping (Error?) -> Void,
                                 generation: UInt64,
                                 context: ProviderLifecycleContext,
                                 error: Error,
                                 cancellationError: Error? = nil) {
        // ★ `cancelTunnelWithError` の引数は Apple のドキュメント上
        //   `fetchLastDisconnectError` が返しうる値そのものなので、
        //   completionHandler と**同じ**安定 NSError を渡す。`cancellationError`
        //   （driver の生の Swift error。ユーザー切断時は `CancellationError` 等）
        //   はログにだけ残す — 型ごとに違う domain/code を持ち、アプリの契約には
        //   ならない。
        let reportable = Self.reportableError(error) ?? error
        // ★ 接続後（startTunnel の完了を配った後）の失敗でもトンネルを畳む。
        //   以前は「未完了の世代」だけを対象にするゲートを使っていたため、
        //   接続済みのセッションが落ちても cancel が走らず、OS 上は Connected の
        //   まま全パケットが捨てられ、アプリの自動再接続も起きなかった（実測
        //   2026-10-01: Wi-Fi 断で transport_closed のあと Connected が残った）。
        guard let completionPending = lifecycle.withTeardownCurrent(generation, { pending in
            context.cancel()
            cancelTunnelWithError(reportable)
            return pending
        }) else { return }
        guard completionPending else {
            Self.log.error("接続後にセッションを失った → トンネルを停止: \(String(describing: error), privacy: .public)")
            Self.log.error("失敗理由: \(String(describing: cancellationError ?? error), privacy: .public)")
            return
        }
        Self.log.error("startTunnel 失敗: \(String(describing: error), privacy: .public)")
        Self.log.error("失敗理由: \(String(describing: cancellationError ?? error), privacy: .public)")
        // Cancellation is provider-global and has already happened under the
        // gate. Completion is external code, so invoke it after unlocking.
        completionHandler(reportable)
    }

    // MARK: - stopTunnel

    public override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        // Invalidate before cancelling so an old async callback cannot settle
        // or mutate the lifecycle that is being stopped (or a subsequent one).
        let context = lifecycle.invalidate()
        // 張り直しの途中で止められても「再接続中」を残さない（provider は再利用されうる）。
        if reasserting { reasserting = false }
        let lived = context?.startedAt.duration(to: .now).components.seconds ?? -1
        Self.log.notice("stopTunnel reason=\(reason.rawValue, privacy: .public) lived=\(lived, privacy: .public)s")
        completionHandler()
    }

    public override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        let lived = lifecycle.currentStartedAt()
            .map { $0.duration(to: .now).components.seconds } ?? -1
        Self.log.notice("handleAppMessage bytes=\(messageData.count, privacy: .public)")

        // Non-secret status/ping framing remains supported for diagnostics.
        // The retired credential transport has no production callback path.
        var raw = [UInt8](messageData)
        defer { zeroize(&raw) }
        do {
            let decoded = try ProviderMessage.decode(raw)
            guard decoded.kind == .ping else {
                completionHandler?(Data("rejected".utf8)); return
            }
            completionHandler?(Data("alive lived=\(lived)s".utf8))
        } catch {
            Self.log.error("handleAppMessage 解釈できず")
            completionHandler?(Data("rejected".utf8))
        }
    }

}

enum ProviderStartError: Error, CustomStringConvertible {
    case badConfiguration(String)
    case tls(String)
    /// `msChapError` は `SSTPSessionFailure.msChapError`（691 の判定は文字列でなくこれで行う）。
    /// `stage` は止まった段（固定の列挙値）。アプリへは段の名前だけを渡す。
    case session(String, msChapError: Int?, stage: SSTPSessionStage? = nil)
    case sessionEnded
    case diagnosticOnly(String)
    /// 資格情報を（サーバへ問い合わせる前に）取得できなかった。
    /// `lane` は `CredentialStrategy.rawValue`、`detail` は
    /// `KeychainCredentialError` などの **case 名だけ**（値・username は無い）。
    case credentialUnavailable(lane: String, detail: String)

    var description: String {
        switch self {
        case .badConfiguration(let s): return "構成が不正: \(s)"
        case .tls(let s): return "TLS: \(s)"
        case .session(let s, _, _): return "セッション: \(s)"
        case .sessionEnded: return "セッションが終了した（相手が切断）"
        case .diagnosticOnly(let s): return "診断モード: \(s)"
        case .credentialUnavailable(let lane, let detail):
            return "資格情報を取得できなかった lane=\(lane) detail=\(detail)"
        }
    }
}

/// 継続を 1 度だけ resume するための印（複数のキューから呼ばれる）。
final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var cancelled = false
    private var cancelHandler: (() -> Void)?

    var onCancel: (() -> Void)? {
        get { lock.withLock { cancelHandler } }
        set {
            let runNow = lock.withLock { () -> Bool in
                if !done { cancelHandler = newValue }
                return cancelled
            }
            if runNow { newValue?() }
        }
    }

    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            cancelHandler = nil   // gate ⇄ handler の循環参照を切る
            return true
        }
    }

    func cancel() {
        let handler = lock.withLock { () -> (() -> Void)? in
            cancelled = true
            return cancelHandler
        }
        handler?()
    }
}
