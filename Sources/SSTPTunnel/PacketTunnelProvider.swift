// PacketTunnelProvider.swift — W0-2 の spike 本体。
//
// ★ この段の目的は「プロトコルを通すこと」ではない。**entitlement / provisioning /
//   プロバイダの生存 / 可観測性**という、`swift test` では一切触れられない 4 つを
//   分離して潰すこと。だから中身は意図的に最小で、SSTPCore を呼ばない。
//
// ★ 完了条件は「ビルドが通る」ではなく:
//     1. システムが拡張をロードした
//     2. `startTunnel` が成功して NEVPNStatus が connected になった
//     3. プロバイダが**生き続ける**（macOS 26 で NE プロバイダが SIGKILL される
//        事例が報告されている = N9。心拍ログでこれを観測する）
//     4. `OSLogStore` から外側で観測できる
//
// ★ 経路は一切張らない。`includedRoutes` を**空**にしてあるので、この Mac の通信は
//   1 バイトもトンネルに入らない。spike が利用者のネットワークを壊さないための設計。
//   本物の provider に差し替えるときに、ここが変更点になる。

import Foundation
// ★ `@preconcurrency`: NetworkExtension SDK は並行性注釈を持たないため、
//   `startTunnel(options:)` の `[String: NSObject]?` が非 Sendable と判定され、
//   language mode v6 では async override が作れない。`@unchecked Sendable` や
//   `nonisolated(unsafe)` で個別に穴を開けるのではなく、**SDK 由来であることを
//   import で明示する**のが正しい表現（自分のコードの不変条件は緩めない）。
@preconcurrency import NetworkExtension
import os

final class PacketTunnelProvider: NEPacketTunnelProvider {

    /// subsystem は bundle ID に合わせる。外から
    /// `log show --predicate 'subsystem == "com.ratrun.sstpclient.tunnel"'` で引ける。
    private static let log = Logger(subsystem: "com.ratrun.sstpclient.tunnel",
                                    category: "provider")

    private var heartbeat: DispatchSourceTimer?
    private var startedAt: ContinuousClock.Instant?
    private static let heartbeatQueue = DispatchQueue(label: "com.ratrun.sstpclient.tunnel.heartbeat")

    // ★ async override ではなく **completion-handler 形**を使う。
    //   SDK の `startTunnel(options:)` の async 版は `[String: NSObject]?` が非 Sendable
    //   なため language mode v6 では override できない（`@preconcurrency import` でも
    //   解決しない — 隔離境界を越える引数そのものが問題）。completion-handler 形は
    //   nonisolated なので境界を越えず、こちらが本来の SDK API でもある。
    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let mark = ContinuousClock.now
        startedAt = mark
        // `options` は「アプリが起動した接続」でしか届かない（on-demand や設定画面から
        // の接続では nil）。spike では中身に依存しないが、どちらで起動されたかは観測する。
        // await の前に読み切るので、非 Sendable な値を境界の向こうへ運ばない。
        let hadOptions = options != nil
        Self.log.notice("startTunnel entered options=\(hadOptions ? "present" : "nil", privacy: .public)")

        // 経路を張らない最小の設定。tunnelRemoteAddress は必須項目。
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.99.0.2"], subnetMasks: ["255.255.255.255"])
        // ★ 空のまま。1 本でも入れるとその宛先が実際にトンネルへ吸われる。
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4
        settings.mtu = 1400

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error {
                Self.log.error("setTunnelNetworkSettings failed: \(error.localizedDescription, privacy: .public)")
                completionHandler(error)
                return
            }
            Self.log.notice("tunnel settings applied (no routes — nothing is carried)")
            self?.startHeartbeat(from: mark)
            Self.log.notice("startTunnel completed")
            completionHandler(nil)
        }
    }

    /// N9 の生存確認。5 秒ごとに心拍を残す。外から本数を数えれば
    /// 「起動直後に殺された」と「生き続けている」が区別できる。
    ///
    /// Swift の Task ではなく `DispatchSourceTimer` を使う。長命デーモンの周期処理には
    /// こちらが素直で、SDK の非注釈クロージャと隔離境界の話に巻き込まれない。
    private func startHeartbeat(from mark: ContinuousClock.Instant) {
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

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        heartbeat?.cancel()
        heartbeat = nil
        let lived = startedAt.map { $0.duration(to: .now).components.seconds } ?? -1
        // 停止理由は N9 の切り分けに直結する。**理由を落とさずに残す。**
        Self.log.notice("stopTunnel reason=\(reason.rawValue, privacy: .public) lived=\(lived, privacy: .public)s")
        completionHandler()
    }

    /// アプリ側からの XPC。spike では生存確認の返事だけ返す。
    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        Self.log.notice("handleAppMessage bytes=\(messageData.count, privacy: .public)")
        let lived = startedAt.map { $0.duration(to: .now).components.seconds } ?? -1
        completionHandler?(Data("alive lived=\(lived)s".utf8))
    }
}
