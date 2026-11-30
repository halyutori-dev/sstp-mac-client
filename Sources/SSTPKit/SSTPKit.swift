// SSTPKit — アプリ開発者向けの接続管理 API（SDK 計画 §6.1）。
//
// ★ SDK は識別子を持たない。provider の bundle ID、keychain access group、keychain service は
//   ホストアプリが `SSTPEnvironment` で渡す。
// ★ providerConfiguration（平文の plist）には秘密も username も入れない。username と
//   パスワードは Data Protection Keychain の項目にあり、provider は `passwordReference`
//   （永続参照）から解決する（keychain-reference lane）。
// ★ 構成の検証は provider と同じ SSTPCore の規則（`CustomRoutePlan` / `TunnelNetworkPlan`）で
//   行う。アプリ側と provider 側で別の検証を持たない（ドリフトさせない）。

import Foundation
import SSTPCore
import SSTPKeychain

// MARK: - 環境

/// ホストアプリが SDK に渡す識別子。SDK に既定値は無い。
public struct SSTPEnvironment: Sendable, Equatable {
    public enum Failure: Error, Equatable, Sendable {
        case empty(field: String)
    }

    /// ホストアプリの Packet Tunnel 拡張の bundle ID。
    public let providerBundleIdentifier: String
    /// アプリと拡張が共有する keychain access group（`<TeamID>.<group>`）。
    public let keychainAccessGroup: String
    /// 資格情報項目の `kSecAttrService`。
    public let keychainService: String
    /// VPN 構成の表示名（設定アプリの VPN 一覧に出る）。
    public let localizedDescription: String

    public init(providerBundleIdentifier: String, keychainAccessGroup: String,
                keychainService: String, localizedDescription: String = "SSTP") throws {
        for (field, value) in [("providerBundleIdentifier", providerBundleIdentifier),
                               ("keychainAccessGroup", keychainAccessGroup),
                               ("keychainService", keychainService)]
        where value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Failure.empty(field: field)
        }
        self.providerBundleIdentifier = providerBundleIdentifier
        self.keychainAccessGroup = keychainAccessGroup
        self.keychainService = keychainService
        self.localizedDescription = localizedDescription
    }

    /// Info.plist のキー。access group と service は appex と**同じキー名**（`KeychainScope.info*Key`）。
    public static let infoProviderBundleIdentifierKey = "SSTPTunnelBundleIdentifier"

    /// ホストアプリの Info.plist から作る（appex の provider も同じキーから scope を読む）。
    public init(infoDictionary: [String: Any]?, localizedDescription: String = "SSTP") throws {
        let info = infoDictionary ?? [:]
        func value(_ key: String) -> String {
            let v = info[key] as? String ?? ""
            return v.contains("$(") ? "" : v       // 未展開のビルド設定は空として拒否する
        }
        try self.init(providerBundleIdentifier: value(Self.infoProviderBundleIdentifierKey),
                      keychainAccessGroup: value(KeychainScope.infoAccessGroupKey),
                      keychainService: value(KeychainScope.infoServiceKey),
                      localizedDescription: localizedDescription)
    }

    /// アプリと provider が同じ値を使う keychain の scope。
    public var keychainScope: KeychainScope {
        KeychainScope(accessGroup: keychainAccessGroup, service: keychainService)
    }
}

// MARK: - 構成

public struct SSTPConfiguration: Codable, Sendable, Equatable, Identifiable {

    public enum Routing: Codable, Sendable, Equatable {
        /// サーバが払い出したアドレスの /16（既存 vpn-subnet。SoftEther SecureNAT 向け）。
        case assignedSubnet
        /// 全通信（0.0.0.0/0）。DNS もトンネルのものを全ドメインで使う。
        case full
        /// 宛先 CIDR 指定の Split Tunnel。
        /// ★ IPv4 全体を覆う組（0.0.0.0/1 + 128.0.0.0/1 など）は拒否するが、ほぼ全体（例 7/8）は通る。
        ///   その場合 LAN のリゾルバ（例 192.168.8.1）までトンネルに吸われ、名前解決だけが落ちうる。
        ///   広い範囲を通すなら `.full`（DNS もトンネル）を使うか、Split DNS を設定すること。
        case custom(included: [String], excluded: [String])
    }

    /// Split DNS（`routing == .custom` のときだけ）。servers が空なら IPCP で受け取った DNS を使う。
    public struct SplitDNS: Codable, Sendable, Equatable {
        public var matchDomains: [String]
        public var servers: [String]
        public init(matchDomains: [String], servers: [String] = []) {
            self.matchDomains = matchDomains
            self.servers = servers
        }
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case emptyHost
        case portOutOfRange(Int)
        case emptyUsername
        case splitDNSRequiresCustomRouting
        case routing(CustomRoutePlan.Failure)
    }

    public let id: UUID
    public var displayName: String
    public var host: String
    public var port: Int
    /// TLS の SNI。nil なら host。
    public var serverName: String?
    /// 認証のユーザー名。Keychain の項目と照合する（providerConfiguration には載せない）。
    public var username: String
    public var routing: Routing
    public var dns: SplitDNS?
    /// 確立後に切れたセッションを provider が張り直す（iOS ではアプリが止まるため provider で行う）。
    public var autoReconnect: Bool

    public init(id: UUID = UUID(), displayName: String, host: String, port: Int = 443,
                serverName: String? = nil, username: String,
                routing: Routing = .assignedSubnet, dns: SplitDNS? = nil,
                autoReconnect: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.host = host
        self.port = port
        self.serverName = serverName
        self.username = username
        self.routing = routing
        self.dns = dns
        self.autoReconnect = autoReconnect
    }

    enum CodingKeys: String, CodingKey {
        case id, displayName, host, port, serverName, username, routing, dns, autoReconnect
    }

    /// 後から足した項目（autoReconnect）が無い JSON も読む（既定値で補う）。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        serverName = try c.decodeIfPresent(String.self, forKey: .serverName)
        username = try c.decode(String.self, forKey: .username)
        routing = try c.decode(Routing.self, forKey: .routing)
        dns = try c.decodeIfPresent(SplitDNS.self, forKey: .dns)
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
    }

    var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    public func validate() throws {
        guard !trimmedHost.isEmpty else { throw ValidationError.emptyHost }
        guard (1...65535).contains(port) else { throw ValidationError.portOutOfRange(port) }
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyUsername
        }
        if dns != nil {
            guard case .custom = routing else { throw ValidationError.splitDNSRequiresCustomRouting }
        }
        do {
            _ = try TunnelNetworkPlan.source(for: routingConfiguration())
        } catch let failure as CustomRoutePlan.Failure {
            throw ValidationError.routing(failure)
        }
    }

    /// provider が読む経路と DNS のキー。
    func routingConfiguration() -> [String: Any] {
        switch routing {
        case .assignedSubnet:
            return ["routes": RoutePlan.Mode.vpnSubnet.rawValue]
        case .full:
            return ["routes": RoutePlan.Mode.all.rawValue]
        case .custom(let included, let excluded):
            var conf: [String: Any] = ["routes": CustomRoutePlan.modeValue,
                                       CustomRoutePlan.includedRoutesKey: included]
            if !excluded.isEmpty { conf[CustomRoutePlan.excludedRoutesKey] = excluded }
            if let dns {
                conf[CustomRoutePlan.dnsMatchDomainsKey] = dns.matchDomains
                if !dns.servers.isEmpty { conf[CustomRoutePlan.dnsServersKey] = dns.servers }
            }
            return conf
        }
    }

    /// `NETunnelProviderProtocol.providerConfiguration` に入れる辞書。検証に通らなければ throw。
    public func providerConfiguration() throws -> [String: Any] {
        try validate()
        var conf = routingConfiguration()
        conf["host"] = trimmedHost
        conf["port"] = NSNumber(value: port)
        let sni = serverName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        conf["sni"] = sni.isEmpty ? trimmedHost : sni
        conf["auth"] = RequestedAuthMethod.msChapV2.rawValue
        conf[CredentialStrategy.configurationKey] = CredentialStrategy.keychainReference.rawValue
        conf["profileID"] = id.uuidString
        conf[TunnelReconnectPlanner.configurationKey] = autoReconnect
        return conf
    }
}

// MARK: - 状態

public enum SSTPStatus: Sendable, Equatable {
    case invalid, disconnected, connecting, connected, reasserting, disconnecting

    /// トンネルが動いている（または動こうとしている）か。
    public var isActive: Bool {
        switch self {
        case .connecting, .connected, .reasserting: return true
        case .invalid, .disconnected, .disconnecting: return false
        }
    }
}
