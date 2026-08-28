// LiveSessionRunner.swift — driver ↔ MainActor の境界。
//
// ── なぜ actor なのか（Swift 6 language mode v6）─────────────────────────────
// `SSTPSessionDriver` は **非 Sendable な final class**、`TunnelStore` は
// **@MainActor**。この 2 つを直接繋ぐ形は存在しない。取れる形は 1 つだけ:
//
//   driver を「作る・回す・捨てる」を全部この actor の内側で完結させ、
//   外へは **Sendable な観測だけ**を出す。
//
// なので `driver` は actor のプロパティにすら置いていない（`runOnce` のローカル変数）。
// 外に出す気が無いことがコードの形で分かるようにしてある。
// `@unchecked Sendable` も `nonisolated(unsafe)` も 1 つも使っていない。
//
// ── なぜ AsyncStream なのか（`Task { @MainActor in ... }` を撒かない理由）────
// driver の `onEvent` は同期コールバックなので、そこから MainActor へ跳ぶには
// 何かに積む必要がある。イベントごとに `Task { @MainActor in ... }` を作ると
// **MainActor 上での実行順序が保証されない**（別々の unstructured task の順序は
// 言語の保証ではない）。ラダーは順序そのものが意味を持つ観測なので、
// 順序を保つ `AsyncStream` に yield し、MainActor 側の consumer 1 本で順に適用する。
//
// ── driver の `onNote` を UI に流さない理由 ─────────────────────────────────
// note は poll ごとに出るので、per-event で UI に流すと描画嵐になる。
// `Logger` に出して Console.app / `log stream` から読めるようにしてある。

import Foundation
import OSLog
import SSTPCore
import SSTPUI

/// driver から MainActor へ渡す観測。**Sendable のみで構成する。**
enum SessionSignal: Sendable {
    /// 凍結面のラダーイベントそのまま。文言化は `SSTPLadder.line(for:)` の 1 箇所で行う。
    case ladder(SSTPSessionEvent)
    case failed(TunnelUIError)
    /// クリーンに終わった（ユーザーの切断 / hold 満了 / 取り消し）。
    case stopped
    /// UI のログに 1 行出す注記（低頻度のものだけ）。
    case note(String)
}

/// 接続 1 回分の設定。actor 境界を越えるので Sendable。
struct SessionConfig: Sendable {
    var host: String
    var port: Int
    /// 空なら host をそのまま SNI に使う（`TLSEndpoint` が判断する）。
    var sniOverride: String?
    var auth: RequestedAuthMethod
}

actor LiveSessionRunner {

    private static let log = Logger(subsystem: "net.example.sstpclient", category: "session")

    /// GUI は自分から切断しない。driver の hold は「established からの経過」で切れるので、
    /// GUI は**無期限**に保持する（利用者が「切断」を押すまで）。
    /// 以前は 365 日という回避値だったが、リードが `holdDuration` を optional 化して
    /// `nil = 無期限` を表現できるようにしたので回避は撤去した。
    static let guiHoldDuration: Duration? = nil

    private var task: Task<Void, Never>?
    /// 外から止めるとき socket も落とす必要がある（driver は自分の正常終了時にしか
    /// `transport.cancel()` を呼ばない）。`NWTLSTransport` は @unchecked Sendable なので保持できる。
    private var transport: NWTLSTransport?

    // MARK: - 開始 / 停止

    func start(config: SessionConfig,
               credential: CredentialSource,
               consent: PlaintextDisclosureAcceptance?,
               into sink: AsyncStream<SessionSignal>.Continuation) {
        // 単一実行ガード。**最初の await より前に同期的に立てる**
        // （actor 内なのでここは不可分。await を挟むと二重起動が通る）。
        guard task == nil else {
            sink.yield(.note("すでにセッションが動いています"))
            sink.finish()          // consumer を宙吊りにしない
            return
        }
        task = Task { [weak self] in
            await self?.runOnce(config: config, credential: credential,
                                consent: consent, into: sink)
        }
    }

    func stop() {
        // 取り消しは 2 段で効かせる: poll ループは `Task.sleep` / `checkCancellation`
        // で拾い、socket は明示的に落とす。片方だけでは「接続中」のまま固まる余地が残る。
        task?.cancel()
        transport?.cancel()
    }

    // MARK: - 1 回のセッション

    private func runOnce(config: SessionConfig,
                         credential: CredentialSource,
                         consent: PlaintextDisclosureAcceptance?,
                         into sink: AsyncStream<SessionSignal>.Continuation) async {
        var reportedFailure = false
        // 全 exit path で socket と自分の状態を戻す。`.stopped` を必ず 1 回出すのが
        // 「中止したのに connecting のまま固まる」を構造的に消す唯一の方法。
        defer {
            transport?.cancel()
            transport = nil
            task = nil
            if !reportedFailure { sink.yield(.stopped) }
            sink.finish()
        }

        // --- 1. 資格情報。秘密に触るのはこの actor の内側だけ ---------------------
        let credentials: AppKeychainCredentialProvider
        do {
            credentials = try Self.resolve(credential)
        } catch {
            reportedFailure = true
            sink.yield(.failed(SessionErrorMapping.credentialResolutionFailure(error)))
            return
        }
        Self.log.debug("\(credentials.redactedSummary, privacy: .public)")

        // --- 2. 接続先 ---------------------------------------------------------
        let endpoint: TLSEndpoint
        do {
            endpoint = try TLSEndpoint(host: config.host, port: config.port,
                                       sniOverride: config.sniOverride)
        } catch {
            reportedFailure = true
            sink.yield(.failed(SessionErrorMapping.endpointFailure(error)))
            return
        }

        // --- 3. TLS -----------------------------------------------------------
        let attemptStartedAt = ContinuousClock.now
        let deadline = SSTPTiming.connectAttemptDeadline
        let transport = NWTLSTransport(endpoint: endpoint, handshakeTimeout: deadline)
        self.transport = transport

        let handshake: NWTLSTransport.Handshake
        do {
            handshake = try await transport.connect()
        } catch {
            if Task.isCancelled { return }          // defer が `.stopped` を出す
            reportedFailure = true
            sink.yield(.failed(SessionErrorMapping.map(
                SSTPSessionFailure(stage: .tls, reason: "\(error)"))))
            return
        }
        guard !Task.isCancelled else { return }
        sink.yield(.note("TLS 確立 sni=\(handshake.serverName) "
                         + "leaf.der.len=\(handshake.leafCertificateDER.count)"))

        // --- 4. driver。**ここで作り、ここで捨てる** --------------------------
        let consentProvider: (any PAPConsentProviding)? =
            consent.map { DisclosedPAPConsent(acceptance: $0) }

        let driver = SSTPSessionDriver(
            transport: transport,
            certificateSource: CapturedLeafCertificateSource(
                der: handshake.leafCertificateDER),
            credentials: credentials,
            consentProvider: consentProvider,
            options: SSTPSessionOptions(host: endpoint.serverName,
                                        requestedAuth: config.auth,
                                        connectDeadline: deadline,
                                        holdDuration: Self.guiHoldDuration),
            attemptStartedAt: attemptStartedAt,
            onEvent: { event in
                // 順序を保つ唯一の経路。ここで MainActor へ跳ばない（上のヘッダ参照）。
                sink.yield(.ladder(event))
            },
            onNote: { message in
                Self.log.debug("\(message, privacy: .public)")
            })

        // --- 5. 実行 -----------------------------------------------------------
        do {
            let summary = try await driver.run()
            let heldFor = "\(summary.heldFor)"
            Self.log.debug("summary heldFor=\(heldFor, privacy: .public) liveness=\(summary.livenessVerdict, privacy: .public)")
            sink.yield(.note("セッションが終了しました（hold 満了）"))
        } catch is CancellationError {
            // ユーザーの切断。defer が `.stopped` を出す。
        } catch let failure as SSTPSessionFailure {
            if Task.isCancelled {
                // 自分で socket を落とした結果の失敗。**`failed` を出さない** —
                // ここで出すと「中止」が「接続できませんでした」に化ける。
                Self.log.debug("cancelled during \(failure.stage.rawValue, privacy: .public)")
            } else {
                reportedFailure = true
                sink.yield(.failed(SessionErrorMapping.map(failure)))
            }
        } catch {
            if !Task.isCancelled {
                reportedFailure = true
                sink.yield(.failed(.unexpected(
                    detail: SessionErrorMapping.token("\(error)"))))
            }
        }
    }

    /// 秘密の実体化。**`CredentialSource` の 2 経路以外は存在しない。**
    private static func resolve(_ source: CredentialSource) throws
        -> AppKeychainCredentialProvider {
        switch source {
        case .keychain(let service, let account):
            // ブロックしうる（macOS の一回限りの承認ダイアログ）。MainActor では
            // ないのでウインドウは固まらない。
            return try AppKeychainCredentialProvider(service: service, account: account)
        case .typed(let username, let secret):
            // provider が所有権を取り、`deinit` で 0 埋めする。ここで secret を
            // 0 埋めしても COW で新しいバッファが割り当てられるだけで、
            // provider が持つ元バッファには届かない（＝意味の無い安心をしない）。
            return try AppKeychainCredentialProvider(username: username, entered: secret)
        }
    }
}
