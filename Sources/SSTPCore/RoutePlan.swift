// RoutePlan.swift — 「どこまでがトンネルを通るか」の**唯一の導出**。
//
// ★ なぜ 1 箇所に集めるか:
//   同じ /16 の計算が、**実際に経路を入れる拡張**と**それを画面で説明する UI**の
//   2 箇所に手書きで存在していた。この形はドリフトする。しかもドリフトの症状が最悪で、
//   「画面には 10.255.0.0/16 と書いてあるのに、実際に入っている経路は別の範囲」に
//   なる。利用者はその差を確かめる手段を持たない。
//
// ★ /16 を採る理由（実測）:
//   SoftEther の SecureNAT は払い出しアドレス（例 10.255.0.16）と内部 DNS
//   （例 10.255.170.254）を**同じ /16 に載せる**。/24 にすると DNS に届かず
//   「データプレーンが動かない」と誤診する。

import Foundation

public enum RoutePlan {

    /// 経路の広さ。**この 3 つ以外は無い。**
    public enum Mode: String, Sendable, Equatable, CaseIterable {
        /// 全通信をトンネルへ（DNS も奪う）。
        case all = "all"
        /// VPN 内部レンジだけ。通常の通信は今までどおり。
        case vpnSubnet = "vpn-subnet"
        /// 経路を張らない（配線の確認用）。
        case none = "none"

        /// 選択 UI に出す語。
        public var pickerLabel: String {
            switch self {
            case .all:       return "すべて"
            case .vpnSubnet: return "VPN 内部のみ"
            case .none:      return "張らない"
            }
        }

        /// 構成（plist）から読んだ文字列を解決する。
        ///
        /// ★ **fail-closed**: 未知の値や欠損は `vpnSubnet` に落ちる。`all` に落とすと
        ///   「構成が壊れた瞬間に全通信がトンネルへ吸われる」ので、壊れ方の向きを選ぶ。
        public static func resolve(_ raw: String?) -> Mode {
            guard let raw, let mode = Mode(rawValue: raw) else { return .vpnSubnet }
            return mode
        }
    }

    /// IPv4 の範囲。表示用の文字列と、`NEIPv4Route` に渡す形の両方を持つ。
    /// 拡張がマスクを手で書かずに済むのが要点（リテラルの二重管理を消す）。
    public struct IPv4Subnet: Sendable, Equatable {
        /// ネットワークアドレス（例 `10.255.0.0`）。
        public let network: String
        /// サブネットマスク（例 `255.255.0.0`）。
        public let mask: String
        public let prefixLength: Int

        /// 画面に出す 1 文字列（例 `10.255.0.0/16`）。
        public var cidr: String { "\(network)/\(prefixLength)" }
    }

    /// 払い出されたアドレスから、トンネルへ通す /16 を導く。
    /// **不正なアドレスからは範囲を捏造せず nil を返す。**
    public static func subnet(forAssignedAddress address: String) -> IPv4Subnet? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber),
                  let value = Int(part), (0...255).contains(value) else { return nil }
            octets.append(value)
        }
        return IPv4Subnet(network: "\(octets[0]).\(octets[1]).0.0",
                          mask: "255.255.0.0",
                          prefixLength: 16)
    }

    /// 表示用の近道。範囲が導けなければ nil。
    public static func subnetCIDR(forAssignedAddress address: String) -> String? {
        subnet(forAssignedAddress: address)?.cidr
    }
}
