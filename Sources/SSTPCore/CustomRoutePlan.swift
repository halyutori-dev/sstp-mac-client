// CustomRoutePlan.swift — 宛先 CIDR 指定の Split Tunnel と Split DNS の**唯一の導出**。
//
// ★ なぜ `RoutePlan.Mode` に case を足さないか:
//   macOS の画面は `RoutePlan.Mode.allCases`（3 つ）を列挙して説明文を出しており、
//   UI の pin がその数を固定している。CIDR 指定は SDK の利用者（ホストアプリ）が
//   構成で渡すもので、画面の 3 択とは別物。`routes = "custom"` のときだけ有効にする。
//   旧 provider は "custom" を知らないので `Mode.resolve` で vpn-subnet に倒れる
//   （全経路には倒れない = fail-closed）。
//
// ★ 入力は providerConfiguration（ただの plist）。型違い・空・巨大・不正な要素は
//   **計画ごと拒否**する。一部だけ使うと「アプリが渡した範囲」と「実際の経路」がずれ、
//   利用者はその差を確かめられない。
//
// ★ DNS サーバは必ずトンネルの経路の内側に要求する。外側だと問い合わせが
//   物理インターフェースから出ていき、社内名が引けない上に、社内名の問い合わせが外へ漏れる。

import Foundation

/// IPv4 の CIDR。ホスト部は常に 0 に正規化して持つ。
public struct IPv4CIDR: Sendable, Hashable, Comparable {
    public let network: UInt32
    public let prefixLength: Int

    public init?(_ text: String) {
        let trimmed = IPv4CIDR.trimSpaces(text)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        guard let address = IPv4CIDR.parseAddress(parts[0]) else { return nil }
        let prefix: Int
        if parts.count == 2 {
            let p = parts[1]
            guard !p.isEmpty, p.count <= 2, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(p.count > 1 && p.first == "0"),
                  let value = Int(p), (0...32).contains(value) else { return nil }
            prefix = value
        } else {
            prefix = 32
        }
        self.prefixLength = prefix
        self.network = address & IPv4CIDR.mask(prefix)
    }

    /// `a.b.c.d` を厳密に読む（各オクテット 1〜3 桁の 10 進、0〜255）。
    /// ★ 先頭ゼロ（`010`）は拒否する。8 進として読む実装（inet_aton）があり、
    ///   同じ文字列が別の網を指しうる（CVE-2021-29921 と同類）。
    public static func parseAddress<S: StringProtocol>(_ text: S) -> UInt32? {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var value: UInt32 = 0
        for octet in octets {
            guard !octet.isEmpty, octet.count <= 3,
                  octet.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(octet.count > 1 && octet.first == "0"),
                  let n = UInt32(octet), n <= 255 else { return nil }
            value = (value << 8) | n
        }
        return value
    }

    /// 前後の ASCII 空白（スペースとタブ）だけを落とす。NBSP や改行は落とさない（= 不正として拒否）。
    static func trimSpaces(_ text: String) -> String {
        var scalars = Substring(text)
        while let f = scalars.first, f == " " || f == "\t" { scalars.removeFirst() }
        while let l = scalars.last, l == " " || l == "\t" { scalars.removeLast() }
        return String(scalars)
    }

    /// この CIDR が表すアドレスの個数。
    var size: UInt64 { UInt64(1) << UInt64(32 - prefixLength) }

    /// `other` を丸ごと含むか。
    func covers(_ other: IPv4CIDR) -> Bool {
        prefixLength <= other.prefixLength && other.network & Self.mask(prefixLength) == network
    }

    static func mask(_ prefix: Int) -> UInt32 {
        prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
    }

    static func dotted(_ value: UInt32) -> String {
        "\(value >> 24 & 0xff).\(value >> 16 & 0xff).\(value >> 8 & 0xff).\(value & 0xff)"
    }

    public var networkString: String { Self.dotted(network) }
    public var maskString: String { Self.dotted(Self.mask(prefixLength)) }
    public var cidr: String { "\(networkString)/\(prefixLength)" }

    public func contains(_ address: String) -> Bool {
        guard let a = Self.parseAddress(address) else { return false }
        return a & Self.mask(prefixLength) == network
    }

    public static func < (l: IPv4CIDR, r: IPv4CIDR) -> Bool {
        (l.network, l.prefixLength) < (r.network, r.prefixLength)
    }
}

public struct CustomRoutePlan: Sendable, Equatable {

    /// `routes` キーにこの値が入っているときだけ、この計画を使う。
    public static let modeValue = "custom"
    public static let includedRoutesKey = "includedRoutes"
    public static let excludedRoutesKey = "excludedRoutes"
    public static let dnsServersKey = "dnsServers"
    public static let dnsMatchDomainsKey = "dnsMatchDomains"
    /// 各リストの上限。plist から来る入力を要素の解析前に打ち切る。
    public static let maxEntries = 64

    public enum Failure: Error, Equatable, Sendable {
        case emptyIncludedRoutes
        case wrongType(key: String)
        case tooMany(key: String, limit: Int)
        case invalidCIDR(key: String, index: Int)
        case defaultRouteNotAllowed
        case invalidDomain(index: Int)
        case invalidDNSServer(index: Int)
        case dnsServerNotRouted(String)
        case noDNSServer
        /// 除外経路が含めた経路を丸ごと覆っている（その経路はトンネルを通らない）。
        case excludedCoversIncluded(String)
        /// DNS サーバだけ指定され matchDomains が無い（黙って無視しない）。
        case dnsServersWithoutMatchDomains
        /// custom 用のキーがあるのに `routes` が "custom" でない（綴り違いを黙って vpn-subnet にしない）。
        case customKeysWithoutCustomMode
    }

    public let included: [IPv4CIDR]
    public let excluded: [IPv4CIDR]
    /// 構成で明示した DNS サーバ。空なら IPCP で受け取ったものを使う。
    public let dnsServers: [String]
    /// 小文字化・末尾ドット除去済み。空なら DNS は奪わない。
    public let matchDomains: [String]

    public static func isRequested(_ configuration: [String: Any]) -> Bool {
        configuration["routes"] as? String == modeValue
    }

    /// custom 用のキーのどれかが構成にあるか。
    public static func hasCustomKeys(_ configuration: [String: Any]) -> Bool {
        [includedRoutesKey, excludedRoutesKey, dnsServersKey, dnsMatchDomainsKey]
            .contains { configuration[$0] != nil }
    }

    public static func parse(_ configuration: [String: Any]) throws -> CustomRoutePlan {
        let included = try cidrs(configuration, key: includedRoutesKey)
        guard !included.isEmpty else { throw Failure.emptyIncludedRoutes }
        // ★ /0 の字面だけでなく、和集合が IPv4 全体を覆う組（0.0.0.0/1 + 128.0.0.0/1 など）も
        //   拒否する。全経路は routes=all で明示し、その場合の DNS 規則（全ドメイン）を通す。
        guard coveredAddressCount(included) < (UInt64(1) << 32) else {
            throw Failure.defaultRouteNotAllowed
        }
        let excluded = try cidrs(configuration, key: excludedRoutesKey)
        // ★ 含めた範囲を丸ごと覆う除外は、渡した範囲と実際の経路をずらすので拒否する。
        //   1 本ずつではなく**和集合**で判定する（/17 + /17 で /16 を覆う組を漏らさない）。
        for inc in included {
            let inside = excluded.compactMap { exc -> IPv4CIDR? in
                if exc.covers(inc) { return inc }      // 除外の方が広い → 含めた範囲そのもの
                if inc.covers(exc) { return exc }      // 除外が内側 → その除外
                return nil                             // 互いに素
            }.sorted()
            if coveredAddressCount(inside) >= inc.size {
                throw Failure.excludedCoversIncluded(inc.cidr)
            }
        }

        let serverTexts = try strings(configuration, key: dnsServersKey)
        var servers: [String] = []
        for (i, s) in serverTexts.enumerated() {
            guard let v = IPv4CIDR.parseAddress(IPv4CIDR.trimSpaces(s)) else {
                throw Failure.invalidDNSServer(index: i)
            }
            let dotted = IPv4CIDR.dotted(v)
            if !servers.contains(dotted) { servers.append(dotted) }
        }

        let domainTexts = try strings(configuration, key: dnsMatchDomainsKey)
        var domains: [String] = []
        for (i, d) in domainTexts.enumerated() {
            guard let normalized = normalizeDomain(d) else { throw Failure.invalidDomain(index: i) }
            if !domains.contains(normalized) { domains.append(normalized) }
        }

        // DNS サーバだけ指定して matchDomains が無い構成は、黙って無視せず拒否する。
        guard servers.isEmpty || !domains.isEmpty else { throw Failure.dnsServersWithoutMatchDomains }
        let plan = CustomRoutePlan(included: included, excluded: excluded,
                                   dnsServers: servers, matchDomains: domains)
        for server in servers { try plan.requireRouted(server) }
        return plan
    }

    /// Split DNS の適用内容。`matchDomains` が空なら nil（DNS は奪わない）。
    /// サーバは構成の明示値、無ければ IPCP で受け取った値。どれもトンネル内でなければ throw。
    public func dnsPlan(offered: [String]) throws -> (servers: [String], matchDomains: [String])? {
        guard !matchDomains.isEmpty else { return nil }
        var chosen: [String] = []
        if dnsServers.isEmpty {
            // IPCP で受け取った値も同じ規則で読み、検証した**正規形**を返す。
            for (i, raw) in offered.enumerated() {
                guard let v = IPv4CIDR.parseAddress(raw) else { throw Failure.invalidDNSServer(index: i) }
                let dotted = IPv4CIDR.dotted(v)
                if !chosen.contains(dotted) { chosen.append(dotted) }
            }
        } else {
            chosen = dnsServers
        }
        guard !chosen.isEmpty else { throw Failure.noDNSServer }
        for server in chosen { try requireRouted(server) }
        return (servers: chosen, matchDomains: matchDomains)
    }

    func requireRouted(_ server: String) throws {
        let inside = included.contains { $0.contains(server) }
            && !excluded.contains { $0.contains(server) }
        guard inside else { throw Failure.dnsServerNotRouted(server) }
    }

    // MARK: - 解析の部品

    private static func strings(_ configuration: [String: Any], key: String) throws -> [String] {
        guard let raw = configuration[key] else { return [] }
        guard let array = raw as? [Any] else { throw Failure.wrongType(key: key) }
        guard array.count <= maxEntries else { throw Failure.tooMany(key: key, limit: maxEntries) }
        var out: [String] = []
        for element in array {
            guard let s = element as? String else { throw Failure.wrongType(key: key) }
            out.append(s)
        }
        return out
    }

    private static func cidrs(_ configuration: [String: Any], key: String) throws -> [IPv4CIDR] {
        let texts = try strings(configuration, key: key)
        var set = Set<IPv4CIDR>()
        for (i, t) in texts.enumerated() {
            guard let c = IPv4CIDR(t) else { throw Failure.invalidCIDR(key: key, index: i) }
            set.insert(c)
        }
        return set.sorted()
    }

    /// 和集合が覆うアドレスの個数（入れ子の CIDR は外側だけ数える）。
    static func coveredAddressCount(_ sorted: [IPv4CIDR]) -> UInt64 {
        // `sorted` は (network, prefix) 昇順。CIDR は入れ子か互いに素なので、
        // 直前に採った外側に含まれるものを飛ばせば残りは互いに素になる。
        var total: UInt64 = 0
        var outer: IPv4CIDR?
        for c in sorted {
            if let o = outer, o.covers(c) { continue }
            outer = c
            total += c.size
        }
        return total
    }

    /// RFC 1123 のホスト名ラベル規則（英数字とハイフン、先頭末尾はハイフン不可、63 文字以内、
    /// 全体 253 以内）。非 ASCII は**小文字化の前に**拒否する（U+212A は小文字化で ASCII の k になる）。
    static func normalizeDomain(_ text: String) -> String? {
        let trimmed = IPv4CIDR.trimSpaces(text)
        guard trimmed.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        var d = trimmed.lowercased()
        if d.hasSuffix(".") { d.removeLast() }
        guard !d.isEmpty, d.utf8.count <= 253 else { return nil }
        for label in d.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.count <= 63,
                  label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return nil
            }
        }
        return d
    }
}
