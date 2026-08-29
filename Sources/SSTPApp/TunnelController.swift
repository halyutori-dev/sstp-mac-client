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
    @Published private(set) var lastErrorText: String?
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
               let conf = proto.providerConfiguration,
               let r = conf["routes"] as? String {
                configuredRoutes = r
            }
        } catch {
            lastErrorText = "状態の読み出しに失敗: \(error.localizedDescription)"
        }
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
            "auth": endpoint.auth == .msChapV2 ? "mschapv2" : "pap",
            "papConsented": NSNumber(value: endpoint.auth == .pap),
            "keychainService": VPNCredentialStore.service,
            "routes": endpoint.routes,
        ]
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

        do {
            try manager.connection.startVPNTunnel()
        } catch {
            throw Failure.start(error.localizedDescription)
        }
        configuredRoutes = endpoint.routes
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
