// TunnelNetworkPlan.swift — utun に載せる経路と DNS の**唯一の導出**（SDK 計画 §9.3 / §9.4）。
//
// ★ provider（NetworkExtension）はこの結果を `NEIPv4Route` / `NEDNSSettings` へ写すだけ。
//   導出を純関数にしたので、既存 3 モードと custom を単体テストで固定できる
//   （`TunnelNetworkPlanTests`）。provider に手書きの導出が戻らないことは
//   `ProviderSDKPinTests` が固定する。
//
// ★ 既存 3 モードの規則（実測で決まったもの。変えない）:
//   * all        … 既定経路をトンネルへ。DNS はトンネルのものを全ドメインで使う
//                  （matchDomains = [""]。既定経路が utun へ移ると LAN のリゾルバに届かない）。
//   * vpn-subnet … 払い出しアドレスの /16 だけ（SecureNAT の内部 DNS が同じ /16 に載る）。DNS は奪わない。
//   * none       … 経路も DNS も入れない（配線の確認用）。
//   custom       … `CustomRoutePlan`（宛先 CIDR + Split DNS）。

import Foundation

public struct TunnelNetworkPlan: Sendable, Equatable {

    public struct Route: Sendable, Equatable {
        public let network: String
        public let mask: String
        public let prefixLength: Int
        public var cidr: String { "\(network)/\(prefixLength)" }
        public var isDefault: Bool { prefixLength == 0 }

        public static let defaultRoute = Route(network: "0.0.0.0", mask: "0.0.0.0", prefixLength: 0)

        init(network: String, mask: String, prefixLength: Int) {
            self.network = network
            self.mask = mask
            self.prefixLength = prefixLength
        }

        init(_ c: IPv4CIDR) {
            self.init(network: c.networkString, mask: c.maskString, prefixLength: c.prefixLength)
        }
    }

    public struct DNS: Sendable, Equatable {
        public let servers: [String]
        /// `[""]` は全ドメイン（routes=all のときだけ）。
        public let matchDomains: [String]
        public init(servers: [String], matchDomains: [String]) {
            self.servers = servers
            self.matchDomains = matchDomains
        }
    }

    public enum Source: Sendable, Equatable {
        case mode(RoutePlan.Mode)
        case custom(CustomRoutePlan)
    }

    /// ログに出す経路の種別（"all" / "vpn-subnet" / "none" / "custom"）。
    public let label: String
    public let included: [Route]
    public let excluded: [Route]
    /// nil = DNS は設定しない（OS の既定のリゾルバのまま）。
    public let dns: DNS?

    /// 構成から経路の出所を決める。custom の構成の誤りはここで throw する
    /// （サーバへ接続する前に検出するため、provider は startTunnel の冒頭で呼ぶ）。
    public static func source(for configuration: [String: Any]) throws -> Source {
        if CustomRoutePlan.isRequested(configuration) {
            return .custom(try CustomRoutePlan.parse(configuration))
        }
        // custom のキーがあるのに mode が custom でない構成は、黙って別モードで動かさない。
        guard !CustomRoutePlan.hasCustomKeys(configuration) else {
            throw CustomRoutePlan.Failure.customKeysWithoutCustomMode
        }
        return .mode(RoutePlan.Mode.resolve(configuration["routes"] as? String))
    }

    /// IPCP で受け取ったアドレスと DNS から、実際に載せる内容を作る。
    public static func make(source: Source, assignedAddress: String,
                            offeredDNS: [String]) throws -> TunnelNetworkPlan {
        switch source {
        case .mode(.all):
            return TunnelNetworkPlan(label: RoutePlan.Mode.all.rawValue,
                                     included: [.defaultRoute], excluded: [],
                                     dns: offeredDNS.isEmpty ? nil
                                        : DNS(servers: offeredDNS, matchDomains: [""]))
        case .mode(.vpnSubnet):
            let included = RoutePlan.subnet(forAssignedAddress: assignedAddress).map {
                [Route(network: $0.network, mask: $0.mask, prefixLength: $0.prefixLength)]
            } ?? []
            return TunnelNetworkPlan(label: RoutePlan.Mode.vpnSubnet.rawValue,
                                     included: included, excluded: [], dns: nil)
        case .mode(.none):
            return TunnelNetworkPlan(label: RoutePlan.Mode.none.rawValue,
                                     included: [], excluded: [], dns: nil)
        case .custom(let plan):
            let dns = try plan.dnsPlan(offered: offeredDNS).map {
                DNS(servers: $0.servers, matchDomains: $0.matchDomains)
            }
            return TunnelNetworkPlan(label: CustomRoutePlan.modeValue,
                                     included: plan.included.map(Route.init),
                                     excluded: plan.excluded.map(Route.init),
                                     dns: dns)
        }
    }
}
