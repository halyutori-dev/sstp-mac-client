#if SSTP_PROBES

// UIConnectProbe.swift — `--ui-connect` / `--ui-disconnect` / `--ui-status`。
//
// ★ 存在理由: 私（実装者）は UI のボタンをクリックできない。**UI が通るのと同じ
//   `TunnelController` を CLI から叩く**ことで、配線が実際に動くことを実測できる。
//   別経路を作って検証すると「検証したものと動くものが違う」になるので、
//   ここは必ず UI と同じ型・同じメソッドを呼ぶ。

import Foundation
@preconcurrency import NetworkExtension
import SSTPCore

enum UIConnectProbe {

    private static func say(_ s: String) { print(s); fflush(stdout) }

    private static func arg(_ flag: String, in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    static func run(action: String, arguments: [String]) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        Task { @MainActor in
            // ★ UI が持つのと同じ型。
            let controller = TunnelController()
            switch action {
            case "status":
                await controller.pollOnce()
                say("status=\(controller.statusText) raw=\(controller.status.rawValue) "
                    + "routes=\(controller.configuredRoutes) routed=\(controller.isRouted)")
                // ★ 拡張への問い合わせが**実際に届いているか**を見る。
                //   ここが nil のままだと、画面は「範囲不明」しか出せない。
                say("assignedAddress=\(controller.assignedAddress ?? "nil") "
                    + "appliedRoutes=\(controller.appliedRoutes ?? "nil") "
                    + "scope=\(controller.routeScope.label)")
                if let detail = controller.lastProviderQueryDetail { say("status file: \(detail)") }
                if let r = controller.providerFailureReason { say("failure reason: \(r)") }
                exit(0)

            case "disconnect":
                await controller.disconnect()
                say("stop を要求した status=\(controller.statusText)")
                // 切断の到達まで見る（要求しただけを成功と読まない）。
                for _ in 0 ..< 30 {
                    try? await Task.sleep(for: .seconds(1))
                    await controller.pollOnce()
                    if controller.status == .disconnected { say("DONE disconnected"); exit(0) }
                }
                say("TIMEOUT status=\(controller.statusText)")
                exit(2)

            default:
                let endpoint = TunnelController.Endpoint(
                    host: arg("--host", in: arguments) ?? "vpn624027891.vpnazure.net",
                    port: Int(arg("--port", in: arguments) ?? "443") ?? 443,
                    sni: arg("--sni", in: arguments) ?? "",
                    username: arg("--user", in: arguments) ?? "test",
                    auth: .msChapV2,
                    routes: arg("--routes", in: arguments) ?? RoutePlan.Mode.vpnSubnet.rawValue)
                say("connect host=\(endpoint.host) user=\(endpoint.username) "
                    + "auth=\(endpoint.auth.rawValue) routes=\(endpoint.routes)")
                do {
                    try await controller.connect(endpoint)
                } catch {
                    say("FAILED \(error)")
                    exit(1)
                }
                say("開始を要求した。到達は状態で見る。")
                var seen: [String] = []
                for _ in 0 ..< 60 {
                    try? await Task.sleep(for: .seconds(1))
                    await controller.pollOnce()
                    let t = controller.statusText
                    if seen.last != t { seen.append(t); say("status: \(t)") }
                    if controller.status == .connected {
                        say("REACHED connected routes=\(controller.configuredRoutes) "
                            + "routed=\(controller.isRouted)")
                        say("DONE seen=\(seen.joined(separator: "->"))")
                        exit(0)
                    }
                    if controller.status == .disconnected, seen.count > 1 {
                        say("FAILED 接続に到達せず disconnected へ戻った "
                            + "seen=\(seen.joined(separator: "->"))")
                        exit(1)
                    }
                }
                say("TIMEOUT seen=\(seen.joined(separator: "->"))")
                exit(2)
            }
        }
        dispatchMain()
    }
}

#endif
