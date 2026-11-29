#if SSTP_PROBES

// VPNTunnelProbe.swift — `--start-tunnel`。GUI を立てずに VPN 構成を作り、
// トンネルを開始して**状態遷移と拡張の生存**を観測して終わる診断。
//
// なぜ CLI 経路を先に作るか: W0-2 の残る問いは「プロバイダがロードされ、**生き続ける**か」
// （N9: macOS 26 で NE プロバイダが SIGKILL される事例の報告）。これは UI の出来とは
// 無関係な OS 側の性質なので、UI を通さずに測るほうが原因が曖昧にならない。
//
// ★ この spike のプロバイダは `includedRoutes` を空に保つので、トンネルが上がっても
//   この Mac の通信は 1 バイトも入らない。実ルーティングは別の段。
//
// ── 状態観測の作り方について（実測で 2 回間違えたので明文化する）──────────────
//
// 誤り 1: `manager` をローカル変数にした。関数を抜けた時点で解放され、通知が届かなく
//   なった。ログ側では接続もハートビートも観測できていたのに、プローブは
//   「startVPNTunnel returned」で沈黙した。
//
// 誤り 2: `NotificationCenter.addObserver(forName: .NEVPNStatusDidChange, object: session, ...)`
//   と、**自分が保持している connection を object に指定して絞った**。NE は別の
//   `NEVPNConnection` インスタンスで通知を投げるので、この絞り込みでは二度と来ない。
//   さらに自分が保持している connection の `.status` も更新されない。
//
// どちらも「対象は正常に動いているのに観測器が沈黙する」という、**いちばん誤読しやすい
// 壊れ方**だった。実際 OS 側は Connected、拡張は 17 回心拍を出していた。
//
// ⇒ 採用する形: **毎秒 `loadAllFromPreferences()` で読み直して status を読む。**
//   通知には頼らない（頼るなら object: nil で受けて note.object から読むこと）。
//   重いが、観測器が黙って壊れない。UI 側も同じ方針にする。

import Foundation
@preconcurrency import NetworkExtension
import SSTPCore

enum VPNTunnelProbe {

    private enum ProbeError: Error { case ambiguousConfiguration }
    private static var tunnelBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
            ?? "com.ratrun.sstpclient.tunnel"
    }

    private static func say(_ text: String) {
        print(text)
        fflush(stdout)
    }

    /// 保持しないと解放されて観測が死ぬ。
    /// nonisolated(unsafe) の根拠: 代入は起動時の 1 回のみ、読み出しは main queue 上の
    /// タイマハンドラからのみで、両者は時間的に重ならない。
    nonisolated(unsafe) private static var poll: DispatchSourceTimer?
    nonisolated(unsafe) private static var seen: [String] = []
    nonisolated(unsafe) private static var connectedAt: ContinuousClock.Instant?
    nonisolated(unsafe) private static var stopRequested = false

    /// N9 の生存判定に使う保持時間。
    private static let survivalHold: Duration = .seconds(30)

    static func run() -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        Task {
            do { try await start() } catch {
                say("FAILED \(error.localizedDescription)")
                exit(1)
            }
        }
        // 応答が無いまま黙って待つのを防ぐ上限。人の承認待ちもここに含まれる。
        DispatchQueue.main.asyncAfter(deadline: .now() + 150) {
            say("TIMEOUT 150 秒。seen=\(seen.joined(separator: "->"))")
            say("（承認ダイアログの放置、または観測経路の故障。OS 側の実際の状態は "
                + "`scutil --nc list` で独立に確認できる）")
            exit(2)
        }
        dispatchMain()
    }

    private static func start() async throws {
        let tunnelID = Self.tunnelBundleIdentifier
        say("probe: provider=\(tunnelID)")

        let existing = try await NETunnelProviderManager.loadAllFromPreferences()
        say("existing configurations: \(existing.count)")
        let owned = existing.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelID
        }
        guard ProviderManagerSelection.choose(
            providerBundleIdentifiers: existing.map {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            }, expected: tunnelID) != .ambiguous else { throw ProbeError.ambiguousConfiguration }
        let manager = owned.first ?? NETunnelProviderManager()

        // ★ 既存の protocolConfiguration を**引き継ぐ**。新しく作ると
        //   `--set-credential` が載せた passwordReference と username を消してしまい、
        //   「資格情報を設定したのに未設定と言われる」という誤解を生む（配管を壊す）。
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = tunnelID
        if (proto.serverAddress ?? "").isEmpty {
            proto.serverAddress = "vpn624027891.vpnazure.net"
        }
        // ★ 拡張が読む構成。パスワードは**入れない**（plist に平文を置かない）。
        //   資格情報は passwordReference（Keychain 永続参照）で渡す設計で、
        //   それはアプリの UI 側が設定する。ここは診断なので未設定のまま = ACK 診断モード。
        if proto.providerConfiguration == nil {
            proto.providerConfiguration = [
                "host": "vpn624027891.vpnazure.net",
                "port": NSNumber(value: 443),
                "sni": "vpn624027891.vpnazure.net",
                "auth": "mschapv2",
                    ]
        }
        manager.protocolConfiguration = proto
        if (manager.localizedDescription ?? "").isEmpty {
            manager.localizedDescription = "SSTP Client"
        }
        manager.isEnabled = true
        manager.isOnDemandEnabled = false

        say("saving configuration — 初回は macOS の「VPN 構成の追加を許可」ダイアログが出る")
        try await manager.saveToPreferences()
        say("saved")
        // ★ save の直後は再ロードが必要。省くと startVPNTunnel が
        //   configurationInvalid で落ちる（NE の作法）。
        try await manager.loadFromPreferences()
        say("reloaded")

        say("starting tunnel")
        try manager.connection.startVPNTunnel()
        say("startVPNTunnel returned（「開始を要求した」だけ。到達は状態で見る）")

        // Probe builds stay credential-free. Production v22 reads the root-only
        // file through the normal controller/provider lane; this probe must not
        // recreate a retired provider-message transport.
        say("probe は資格情報を渡さない（v22 production は root-file 経路のみ）")

        // 毎秒読み直す。自分が保持している connection の status は更新されないので、
        // **毎回 loadAllFromPreferences から取り直す**のが要点。
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { Task { await tick() } }
        timer.resume()
        poll = timer
    }

    private static func name(_ s: NEVPNStatus) -> String {
        switch s {
        case .invalid: return "invalid"
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .reasserting: return "reasserting"
        case .disconnecting: return "disconnecting"
        @unknown default: return "unknown(\(s.rawValue))"
        }
    }

    private static func tick() async {
        let status: NEVPNStatus
        do {
            let ms = try await NETunnelProviderManager.loadAllFromPreferences()
            let owned = ms.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.tunnelBundleIdentifier
            }
            guard ProviderManagerSelection.choose(
                providerBundleIdentifiers: ms.map {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                }, expected: Self.tunnelBundleIdentifier) != .ambiguous,
                let m = owned.first else {
                say("FAILED 構成が消えた"); exit(1)
            }
            status = m.connection.status
        } catch {
            say("FAILED loadAllFromPreferences: \(error.localizedDescription)"); exit(1)
        }

        let n = name(status)
        if seen.last != n {
            seen.append(n)
            say("status: \(n)")
        }

        switch status {
        case .connected:
            if connectedAt == nil {
                connectedAt = .now
                say("REACHED connected — プロバイダはロードされ startTunnel が成功した")
                say("holding \(survivalHold) to test survival (N9)")
            } else if let at = connectedAt, at.duration(to: .now) >= survivalHold, !stopRequested {
                stopRequested = true
                say("SURVIVED \(survivalHold) status=connected")
                say("stopping")
                do {
                    let ms = try await NETunnelProviderManager.loadAllFromPreferences()
                    let owned = ms.filter {
                        ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.tunnelBundleIdentifier
                    }
                    if owned.count == 1 { owned[0].connection.stopVPNTunnel() }
                } catch { say("stop 要求に失敗: \(error.localizedDescription)") }
            }
        case .disconnected:
            if stopRequested {
                say("DONE seen=\(seen.joined(separator: "->"))")
                exit(0)
            }
            // connected に一度も到達せず disconnected へ戻ったら失敗。
            if connectedAt == nil, seen.count > 1 {
                say("FAILED 接続に到達せず disconnected へ戻った seen=\(seen.joined(separator: "->"))")
                exit(1)
            }
        default:
            // connected に到達済みなのに落ちたら N9 の再現。
            if connectedAt != nil, !stopRequested, status == .invalid {
                say("DIED status=\(n) seen=\(seen.joined(separator: "->"))")
                exit(1)
            }
        }
    }
}

#endif
