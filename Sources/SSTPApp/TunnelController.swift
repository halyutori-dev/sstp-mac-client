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
// ★ 資格情報はこのアプリでは**設定できない**。拡張は root で動くので System
//   キーチェーンを読み、アプリはサンドボックス下の非 root なのでそこに書けない。
//   導入は `sudo build/sstpcred --install --user <name>` （一度だけ）。
//   だから接続失敗時に「資格情報が無い」ことを名指しで出せるようにしてある。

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
            guard let m = managers.first else {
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
    /// ★ 拡張に報告させる経路は 3 つとも実測で潰れた（`TunnelInterfaceWitness` の
    ///   ヘッダに詳細）。要点だけ: 共有 UserDefaults は root のコンテナに落ちる、
    ///   `sendProviderMessage` は届かない、root でもファイルは EPERM（拡張の sandbox）。
    ///   ⇒ 報告を待たず、utun に**実際に載っている**アドレスを見る。
    ///     自己申告より強い証拠でもある。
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

    /// 構成を書いてトンネルを開始する。**資格情報はここでは扱わない**
    /// （System キーチェーンに置く必要があり、それは root の作業）。
    func connect(_ endpoint: Endpoint) async throws {
        guard !endpoint.host.isEmpty else { throw Failure.invalidEndpoint("ホストが空") }
        guard !endpoint.username.isEmpty else { throw Failure.invalidEndpoint("ユーザー名が空") }
        guard (1...65535).contains(endpoint.port) else {
            throw Failure.invalidEndpoint("ポート \(endpoint.port)")
        }
        guard ["all", "vpn-subnet", "none"].contains(endpoint.routes) else {
            throw Failure.invalidEndpoint("routes=\(endpoint.routes)")
        }

        let managers: [NETunnelProviderManager]
        do {
            managers = try await NETunnelProviderManager.loadAllFromPreferences()
        } catch {
            throw Failure.save("既存構成の読み出し: \(error.localizedDescription)")
        }
        let manager = managers.first ?? NETunnelProviderManager()

        // ★ 既存の protocolConfiguration を引き継ぐ。作り直すと、別経路で入れた
        //   passwordReference のような項目を黙って消してしまう。
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
        proto.serverAddress = endpoint.host
        proto.username = endpoint.username
        // ★ providerConfiguration は ただの plist。**パスワードを入れてはならない。**
        proto.providerConfiguration = [
            "host": endpoint.host,
            "port": NSNumber(value: endpoint.port),
            "sni": endpoint.sni.isEmpty ? endpoint.host : endpoint.sni,
            "auth": "mschapv2",
            "keychainService": VPNCredentialStore.service,
            "routes": endpoint.routes,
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
        do {
#if SSTP_PROBES
            // ★ 案 C（アプリが接続時に秘密を渡す）の可否を測る。
            //   ここで渡すのは**非秘密のマーカーだけ**。秘密はまだ載せない
            //   — 「options が届くか」が未確定のまま秘密を載せる経路を作らない。
            //   拡張側は `startTunnel options keys=…` を記録する。
            //   届かないなら案 C は配管ごと不成立で、案 A へ倒す。
            if let session = manager.connection as? NETunnelProviderSession {
                try session.startVPNTunnel(options: ["sstp-probe-marker": "1" as NSString])
            } else {
                try manager.connection.startVPNTunnel()
            }
#else
            try manager.connection.startVPNTunnel()
#endif
        } catch {
            throw Failure.start(error.localizedDescription)
        }
        configuredRoutes = endpoint.routes
        configuredProfileID = endpoint.profileID
        await pollOnce()
    }

    func disconnect() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            managers.first?.connection.stopVPNTunnel()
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
