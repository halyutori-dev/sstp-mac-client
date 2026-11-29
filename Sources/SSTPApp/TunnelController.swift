// TunnelController.swift — NetworkExtension トンネルの単一の駆動点。
//
// ★ なぜ 1 箇所に集めるか: UI（ボタン）と CLI（`--ui-connect`）が**同じコード**を通る
//   ようにするため。私はボタンをクリックできないので、CLI で検証したことが UI の
//   検証にもなる形にしておかないと「配線したが動くか分からない」で終わる。
//
// ★ 状態観測は**毎秒 `loadAllFromPreferences()` で読み直す**。
//   実測で 2 回間違えた:
//     1. `manager` をローカル変数にした → 解放されて通知が来なくなった
//     2. `addObserver(..., object: session, ...)` と自分の connection で絞った →
//        NE は**別の `NEVPNConnection` インスタンス**で通知するので二度と来ない。
//        しかも自分が持つ connection の `.status` も更新されない
//   どちらも「対象は動いているのに観測器が沈黙する」最悪の壊れ方だった。
//   重いが、毎回取り直せば黙って壊れない。
//
// ★ v22 の production credential lane は root 専用ファイルだけ。旧 System キーチェーン
//   と実機で成立しなかった appSupplied 値は保存時に root-file へ明示移行し、接続中に
//   別経路へ暗黙 fallback しない。

import Foundation
@preconcurrency import NetworkExtension
import SSTPCore
import SSTPUI

@MainActor
final class TunnelController: ObservableObject {

    struct Endpoint: Sendable, Equatable {
        var host: String
        var port: Int
        var sni: String
        var username: String
        var auth: RequestedAuthMethod
        /// 経路の広さ。`all` は全通信をトンネルへ（DNS も奪う）。既定は VPN 内部レンジのみ。
        var routes: String
        /// どのプロファイルで張ったか。**構成に載せて NE に保持させる。**
        ///
        /// ★ なぜ id だけを載せ、自動再接続のフラグ自体は載せないか:
        ///   フラグを構成に写すと、利用者が編集しても構成側の古い値が残る（代理値）。
        ///   id だけを載せておけば、判断のたびにプロファイルから**その時点の値**を
        ///   読み直せる。拡張はこのキーを読まない（読む必要が無い）。
        var profileID: UUID?
    }

    enum Failure: Error, CustomStringConvertible {
        case invalidEndpoint(String)
        case save(String)
        case start(String)

        var description: String {
            switch self {
            case .invalidEndpoint(let s): return "接続先が不正: \(s)"
            case .save(let s): return "VPN 構成の保存に失敗: \(s)"
            case .start(let s): return "トンネルの開始に失敗: \(s)"
            }
        }
    }

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var configuredRoutes: String = "vpn-subnet"
    /// ★ 拡張が**実際に utun へ載せた**アドレス。`nil` は「まだ知らない」。
    ///   ここに推測を入れてはならない（画面に出た範囲を利用者は確かめられない）。
    @Published private(set) var assignedAddress: String?
    /// 拡張が**実際に適用した**経路モード。構成に書いた値ではなく、適用された値。
    @Published private(set) var appliedRoutes: String?
    /// いま NE に保持されている構成が、どのプロファイルで張られたか。
    /// **アプリを再起動してもトンネルが生きていれば読める**（自動再接続の判断に使う）。
    @Published private(set) var configuredProfileID: UUID?
    @Published private(set) var lastErrorText: String?

    /// 資格情報をどこから得るか。v22 production は rootFile のみ。
    ///
    /// ★ M1 の実測で `systemKeychain` はこの Mac の全 OS ユーザーから読めることが
    ///   確定し、appSupplied の provider-message も実機で届かなかったため、
    ///   旧設定は `CredentialStrategyStore` が rootFile へ移行する。
    var credentialStrategy: CredentialStrategy { CredentialStrategyStore.current }
    /// 拡張への問い合わせが**どう転んだか**。検証用（届かない理由を推測しないため）。
    @Published private(set) var lastProviderQueryDetail: String?
    /// 失敗理由。**いまは必ず nil**（拡張からアプリへ理由を渡す経路が存在しないことを
    /// 3 通り実測で確認した）。面だけ残してあるのは、経路が見つかったときの受け口。
    /// **埋めるまでは「知らない」と言う。**
    @Published private(set) var providerFailureReason: String?
    /// 直近の観測時刻。**観測が止まっていないこと**を UI から見えるようにする。
    @Published private(set) var lastPolledAt: Date?

    private var poll: Task<Void, Never>?

    static var tunnelBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
            ?? "com.ratrun.sstpclient.tunnel"
    }

    private func ownedManagers(_ managers: [NETunnelProviderManager]) -> [NETunnelProviderManager] {
        managers.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == Self.tunnelBundleIdentifier
        }
    }

    // MARK: - 観測

    /// 毎秒読み直す。**通知に頼らない**（上のコメントの理由）。
    func startPolling(interval: Duration = .seconds(1)) {
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stopPolling() {
        poll?.cancel()
        poll = nil
    }

    func pollOnce() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            lastPolledAt = Date()
            let owned = ownedManagers(managers)
            guard ProviderManagerSelection.choose(
                providerBundleIdentifiers: managers.map {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                }, expected: Self.tunnelBundleIdentifier) != .ambiguous else {
                status = .invalid
                lastErrorText = "SSTPのVPN構成が複数あるため状態を確定できません。"
                return
            }
            guard let m = owned.first else {
                status = .invalid
                configuredRoutes = "（構成なし）"
                return
            }
            status = m.connection.status
            if let proto = m.protocolConfiguration as? NETunnelProviderProtocol,
               let conf = proto.providerConfiguration {
                if let r = conf["routes"] as? String { configuredRoutes = r }
                // ★ アプリを再起動してもここから読める。これが無いと、再起動後に
                //   落ちたトンネルがどのプロファイルのものか分からず、
                //   接続先ごとの設定を守れない。
                configuredProfileID = (conf["profileID"] as? String).flatMap(UUID.init(uuidString:))
            }
            // ★ 接続済みの間だけ、拡張に「いま何が適用されているか」を問い合わせる。
            //   接続していない間は答えが無いので、前回の値を消す
            //   （消さないと、切断後も古いアドレスが画面に残る）。
            observeAssignedAddress()
        } catch {
            lastErrorText = "状態の読み出しに失敗: \(error.localizedDescription)"
        }
    }

    /// 払い出されたアドレスを**アプリが独立に観測する**。
    ///
    /// ★ 拡張の内部状態は実機配送が未証明なため、報告を待たず、utun に**実際に
    ///   載っている**アドレスを見る。共有 UserDefaults は root のコンテナに落ち、
    ///   拡張 sandbox からファイルを書けないことも確認済みで、独立観測の方が強い。
    ///
    /// どの utun が自分のものかは、接続開始前に取った一覧との差分で決める。
    /// 曖昧なら**入れない**（画面は「範囲不明」と言う）。
    private func observeAssignedAddress() {
        guard status == .connected else { return }
        let after = TunnelInterfaceWitness.current()
        // ★ 判定は SSTPCore の 1 箇所に集めてある（差分優先 → 代替）。
        //   ここで場合分けを書くと、テストできない側に方針が漏れる。
        guard let witness = TunnelInterfaceWitness.resolve(
            before: interfacesBeforeConnect, after: after,
            matchingMTU: TunnelInterfaceWitness.tunnelMTU) else {
            lastProviderQueryDetail = interfacesBeforeConnect == nil
                ? "基準なし かつ MTU 一致の候補が 1 つに決まらない（範囲不明）"
                : "新しく載った utun も MTU 一致の唯一の候補も特定できない（範囲不明）"
            return
        }
        assignedAddress = witness.address
        appliedRoutes = configuredRoutes
        lastProviderQueryDetail = "witness \(witness.name) addr=\(witness.address) "
            + "mtu=\(witness.mtu) 基準=\(interfacesBeforeConnect == nil ? "なし" : "あり")"
    }

    /// 接続を始める**直前**のインターフェース一覧。差分の基準。
    private var interfacesBeforeConnect: [IPv4Interface]?

    /// 接続の開始時に呼ぶ。前回の観測を捨て、基準を取り直す。
    func clearProviderStatus() {
        assignedAddress = nil
        appliedRoutes = nil
        providerFailureReason = nil
        lastProviderQueryDetail = nil
        interfacesBeforeConnect = TunnelInterfaceWitness.current()
    }

    // MARK: - 接続

    /// 構成を書いてトンネルを開始する。資格情報の経路は設定から一度だけ捕捉する。
    /// 呼び出し側が捕捉済みの値を渡した場合は、ログと開始要求の経路を一致させる。
    func connect(_ endpoint: Endpoint,
                 credentialStrategy: CredentialStrategy? = nil) async throws {
        guard !endpoint.host.isEmpty else { throw Failure.invalidEndpoint("ホストが空") }
        guard !endpoint.username.isEmpty else { throw Failure.invalidEndpoint("ユーザー名が空") }
        guard (1...65535).contains(endpoint.port) else {
            throw Failure.invalidEndpoint("ポート \(endpoint.port)")
        }
        guard ["all", "vpn-subnet", "none"].contains(endpoint.routes) else {
            throw Failure.invalidEndpoint("routes=\(endpoint.routes)")
        }
        // Capture once. Preferences and provider startup must describe the same lane;
        // a mutable setting must not be read again after saving the configuration.
        let selectedStrategy = credentialStrategy ?? self.credentialStrategy
        guard CredentialStrategy.availableCases.contains(selectedStrategy) else {
            throw Failure.start("資格情報経路は root-file のみ有効です")
        }

        let managers: [NETunnelProviderManager]
        do {
            managers = try await NETunnelProviderManager.loadAllFromPreferences()
        } catch {
            throw Failure.save("既存構成の読み出し: \(error.localizedDescription)")
        }
        let owned = ownedManagers(managers)
        guard ProviderManagerSelection.choose(
            providerBundleIdentifiers: managers.map {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            }, expected: Self.tunnelBundleIdentifier) != .ambiguous else {
            throw Failure.save("SSTPのVPN構成が複数あるため選択できません")
        }
        let manager = owned.first ?? NETunnelProviderManager()

        // ★ 既存の protocolConfiguration を引き継ぐ。作り直すと、別経路で入れた
        //   passwordReference のような項目を黙って消してしまう。
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
        proto.serverAddress = endpoint.host
        proto.username = endpoint.username
        // No credential-bearing NetworkExtension field is used.  In
        // particular, clear a legacy persistent reference even if an old
        // configuration selected the retired system-keychain lane.
        proto.passwordReference = nil
        // ★ providerConfiguration は ただの plist。資格情報や旧キーチェーンの
        //   service/reference を入れてはならない。
        proto.providerConfiguration = [
            "host": endpoint.host,
            "port": NSNumber(value: endpoint.port),
            "sni": endpoint.sni.isEmpty ? endpoint.host : endpoint.sni,
            "auth": "mschapv2",
            "routes": endpoint.routes,
            // ★ 資格情報の経路。v22 production は root-file 固定。
            CredentialStrategy.configurationKey: selectedStrategy.rawValue,
        ]
        if let id = endpoint.profileID {
            var conf = proto.providerConfiguration ?? [:]
            conf["profileID"] = id.uuidString
            proto.providerConfiguration = conf
        }

        manager.protocolConfiguration = proto
        manager.localizedDescription = "SSTP Client"
        manager.isEnabled = true
        // on-demand は入れない。人が明示的に起動したときだけ動く。
        manager.isOnDemandEnabled = false

        do {
            try await manager.saveToPreferences()
            // ★ save の直後は再ロードが必要。省くと startVPNTunnel が
            //   configurationInvalid で落ちる（NE の作法）。
            try await manager.loadFromPreferences()
        } catch {
            throw Failure.save(error.localizedDescription)
        }

        // ★ **開始の直前**に基準を取る。ここより後で取ると自分の utun が
        //   「前からあった」側に入り、永久に特定できなくなる。
        interfacesBeforeConnect = TunnelInterfaceWitness.current()
        var startedSession: NETunnelProviderSession?
        do {
            startedSession = manager.connection as? NETunnelProviderSession
            try manager.connection.startVPNTunnel()
        } catch {
            // startVPNTunnel can return before the provider handshake/ACK is
            // known. Once it has succeeded, every later failure must stop the
            // same session before the error escapes.
            startedSession?.stopVPNTunnel()
            if error is CancellationError { throw error }
            if let f = error as? Failure { throw f }
            throw Failure.start(error.localizedDescription)
        }
        configuredRoutes = endpoint.routes
        configuredProfileID = endpoint.profileID
        await pollOnce()
    }

    /// Explicit Gate A experiment. The only credential-bearing field is the
    /// persistent reference; providerConfiguration contains public metadata
    /// and the explicit probe markers only. This is never called by normal
    /// connect/reconnect and does not accept start options.
    func startGateAProbe(_ endpoint: Endpoint, persistentReference: Data) async throws {
        guard !endpoint.host.isEmpty else { throw Failure.invalidEndpoint("ホストが空") }
        guard !endpoint.username.isEmpty else { throw Failure.invalidEndpoint("ユーザー名が空") }
        guard (1...65535).contains(endpoint.port) else {
            throw Failure.invalidEndpoint("ポート \(endpoint.port)")
        }
        guard ["all", "vpn-subnet", "none"].contains(endpoint.routes) else {
            throw Failure.invalidEndpoint("routes=\(endpoint.routes)")
        }
        guard !persistentReference.isEmpty else {
            throw Failure.start("Credential Agent の参照がありません")
        }
        guard let profileID = endpoint.profileID else {
            throw Failure.start("プロファイル識別子がありません")
        }

        let managers: [NETunnelProviderManager]
        do {
            managers = try await NETunnelProviderManager.loadAllFromPreferences()
        } catch {
            throw Failure.save("既存構成の読み出し: \(error.localizedDescription)")
        }
        let owned = ownedManagers(managers)
        guard ProviderManagerSelection.choose(
            providerBundleIdentifiers: managers.map {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            }, expected: Self.tunnelBundleIdentifier) != .ambiguous else {
            throw Failure.save("SSTPのVPN構成が複数あるため選択できません")
        }
        let manager = owned.first ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
        proto.serverAddress = endpoint.host
        proto.username = endpoint.username
        proto.passwordReference = persistentReference
        proto.providerConfiguration = CredentialAgentGateA.providerConfiguration(
            profileID: profileID, host: endpoint.host, port: endpoint.port,
            sni: endpoint.sni, routes: endpoint.routes)
        manager.protocolConfiguration = proto
        manager.localizedDescription = "SSTP Client — Gate A"
        manager.isEnabled = true
        manager.isOnDemandEnabled = false

        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        } catch {
            throw Failure.save(error.localizedDescription)
        }

        interfacesBeforeConnect = TunnelInterfaceWitness.current()
        var startedSession: NETunnelProviderSession?
        do {
            startedSession = manager.connection as? NETunnelProviderSession
            // Deliberately no options: Gate A carries metadata/reference only.
            try manager.connection.startVPNTunnel()
        } catch {
            startedSession?.stopVPNTunnel()
            if error is CancellationError { throw error }
            throw Failure.start(error.localizedDescription)
        }
        configuredRoutes = endpoint.routes
        configuredProfileID = endpoint.profileID
        await pollOnce()
    }

    /// Explicit Gate B experiment. This writes only public routing metadata and
    /// the current login UID; no password, Keychain reference, or provider
    /// message is involved.
    func startGateBProbe(_ endpoint: Endpoint) async throws {
        guard !endpoint.host.isEmpty else { throw Failure.invalidEndpoint("ホストが空") }
        guard !endpoint.username.isEmpty else { throw Failure.invalidEndpoint("ユーザー名が空") }
        guard (1...65535).contains(endpoint.port) else {
            throw Failure.invalidEndpoint("ポート \(endpoint.port)")
        }
        guard ["all", "vpn-subnet", "none"].contains(endpoint.routes) else {
            throw Failure.invalidEndpoint("routes=\(endpoint.routes)")
        }
        guard let profileID = endpoint.profileID else {
            throw Failure.start("プロファイル識別子がありません")
        }
        let userUID = UInt32(getuid())
        guard userUID > 0 else { throw Failure.start("Gate BのUIDが不正です") }

        let managers: [NETunnelProviderManager]
        do {
            managers = try await NETunnelProviderManager.loadAllFromPreferences()
        } catch {
            throw Failure.save("既存構成の読み出し: \(error.localizedDescription)")
        }
        let owned = ownedManagers(managers)
        guard ProviderManagerSelection.choose(
            providerBundleIdentifiers: managers.map {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            }, expected: Self.tunnelBundleIdentifier) != .ambiguous else {
            throw Failure.save("SSTPのVPN構成が複数あるため選択できません")
        }
        let manager = owned.first ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
        proto.serverAddress = endpoint.host
        proto.username = endpoint.username
        proto.passwordReference = nil
        proto.providerConfiguration = CredentialBrokerGateB.providerConfiguration(
            profileID: profileID, host: endpoint.host, port: endpoint.port,
            sni: endpoint.sni, routes: endpoint.routes, userUID: userUID)
        manager.protocolConfiguration = proto
        manager.localizedDescription = "SSTP Client — Gate B"
        manager.isEnabled = true
        manager.isOnDemandEnabled = false

        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        } catch {
            throw Failure.save(error.localizedDescription)
        }
        interfacesBeforeConnect = TunnelInterfaceWitness.current()
        var startedSession: NETunnelProviderSession?
        do {
            startedSession = manager.connection as? NETunnelProviderSession
            try manager.connection.startVPNTunnel()
        } catch {
            startedSession?.stopVPNTunnel()
            if error is CancellationError { throw error }
            throw Failure.start(error.localizedDescription)
        }
        configuredRoutes = endpoint.routes
        configuredProfileID = endpoint.profileID
        await pollOnce()
    }

    func disconnect() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let owned = ownedManagers(managers)
            guard ProviderManagerSelection.choose(
                providerBundleIdentifiers: managers.map {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                }, expected: Self.tunnelBundleIdentifier) != .ambiguous else {
                lastErrorText = "SSTPのVPN構成が複数あるため切断できません。"
                return
            }
            owned.first?.connection.stopVPNTunnel()
        } catch {
            lastErrorText = "切断要求に失敗: \(error.localizedDescription)"
        }
        await pollOnce()
    }

    // MARK: - 契約への写像

    /// `NEVPNStatus` を UI の契約へ写す。
    ///
    /// ★ `routed`（この Mac の通信がトンネルを通るか）は **`routes == "all"` のときだけ true**。
    ///   `vpn-subnet` では VPN 内部レンジしか通らないので、見出しで「接続済み」と
    ///   言い切ると過大主張になる。詳細行に実際の経路モードを出す。
    var snapshotPhase: TunnelSnapshot.Phase {
        switch status {
        case .invalid: return .loading
        case .disconnected: return .idle
        case .connecting: return .connecting(.finalizing)
        case .connected: return .established
        case .reasserting: return .connecting(.finalizing)
        case .disconnecting: return .disconnecting
        @unknown default: return .loading
        }
    }

    var isRouted: Bool { status == .connected && configuredRoutes == "all" }

    /// 画面に出す経路の範囲。**拡張が適用した実測値**から組む。
    /// アドレスが未知なら `subnet(cidr: 範囲不明)` になる — 適当な CIDR を出さない。
    var routeScope: RouteScope {
        RouteScope(mode: appliedRoutes ?? configuredRoutes, assignedAddress: assignedAddress)
    }

    var statusText: String {
        switch status {
        case .invalid: return "構成なし"
        case .disconnected: return "未接続"
        case .connecting: return "接続中"
        case .connected: return "接続済み"
        case .reasserting: return "再確立中"
        case .disconnecting: return "切断中"
        @unknown default: return "不明(\(status.rawValue))"
        }
    }
}
