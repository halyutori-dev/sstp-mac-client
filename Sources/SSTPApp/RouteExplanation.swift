// RouteExplanation.swift — 主画面「経路」の説明文と警告色（計画 B WP19 段 5）。
//
// ★ WP19 前は文言を `resolve` 後の値で、色を生の文字列（`== RoutePlan.Mode.all.rawValue`）で
//   決めていた。`RoutePlan.Mode.resolve` は `.all` の rawValue と完全一致する文字列だけを `.all`
//   にする（未知・欠損は `vpnSubnet`）ので、
//   resolve 後の値 1 つから両方を決めても答えは同じ。表は `PresentationRouteExplanationTests`。

import SSTPCore

struct RouteExplanation: Equatable {
    let text: String
    /// 警告色で描くか（全通信をトンネルへ通すときだけ）。
    let warns: Bool
}

extension RouteExplanation {

    init(mode: RoutePlan.Mode) {
        switch mode {
        case .all:
            text = "⚠️ この Mac の通信すべてがトンネルを通り、DNS もトンネル側になります。"
        case .none:
            text = "経路を張りません。トンネルは上がりますが通信は通りません（配線の確認用）。"
        case .vpnSubnet:
            text = "VPN 内部レンジ（払い出しアドレスの /16）だけがトンネルを通ります。"
        }
        warns = mode == .all
    }
}
