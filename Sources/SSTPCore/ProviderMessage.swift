// ProviderMessage.swift — アプリ ⇄ プロバイダ間の `sendProviderMessage` の枠組み。
//
// ★ なぜ要るか（実測で確定した制約）:
//   システム拡張は **root (euid=0) で動く**。実測ログ:
//       keychain read status=-25300 ref.len=135 euid=0 uid=0
//   つまり `NEVPNProtocol.passwordReference` は**参照としては正しく届く**（ref.len=135）が、
//   root のキーチェーン領域にはアプリが login キーチェーンへ置いた項目が無いので
//   解決できない（-25300 = errSecItemNotFound）。
//   ⇒ 資格情報はアプリ（利用者として動き login キーチェーンを読める）から
//     NE の XPC 経路で渡す。
//
// ★ 既知の限界: この経路は**アプリが動いているときだけ**成立する。on-demand や
//   再接続でアプリ不在のまま起動された場合は資格情報を得られない。それを解くには
//   System キーチェーンへ置く（root 権限が必要）別経路が要る。**限界を隠さない。**
//
// ★ 枠組みを String/JSON にしない。JSON にすると秘密が Swift の String に載り、
//   ゼロ消去できない。バイト列のまま扱えるよう固定長ヘッダの binary framing にする。
//
//   layout: [0] version(1) [1] type [2..3] userLen(BE) [4..5] secretLen(BE)
//           [6..] user utf8 || secret bytes
//
// 上限は意図的に小さい: 外部入力を parse する前に size で拒否する（公開面ではないが、
// 同じ規律を守る）。

import Foundation

public enum ProviderMessageError: Error, Equatable, Sendable {
    case tooShort(Int)
    case badVersion(UInt8)
    case unknownType(UInt8)
    case lengthMismatch(declared: Int, actual: Int)
    case tooLarge(Int)
    case emptyUsername
    case emptySecret
    case invalidUTF8
}

public enum ProviderMessage {

    /// `NETunnelProviderSession.startVPNTunnel(options:)` に載せるときのキー。
    ///
    /// ★ ここが**アプリ → 拡張の唯一の運搬路**である（`sendProviderMessage` は
    ///   実測でこの拡張に届かない。docs/gui.md 潰れた経路 2）。
    ///   キーはアプリ側と拡張側で一致していなければならないので、**ここが単一の正**。
    public static let optionsKey = "sstp.credential.v1"

    public static let version: UInt8 = 1
    /// ヘッダ長。
    public static let headerCount = 6
    /// 全体の上限。資格情報にこれ以上は要らないし、parse 前に弾ける。
    public static let maxTotal = 4096
    public static let maxUsername = 256
    public static let maxSecret = 1024

    public enum Kind: UInt8, Sendable, Equatable {
        case credential = 1
        /// 生存確認。秘密を含まない。
        case ping = 2
    }

    // ★ 「いまの状態を問い合わせる」type を一度足したが**削除した**。
    //   `sendProviderMessage` はこのシステム拡張には届かない（実測: `connecting` でも
    //   `connected` でも completion は nil で返り、拡張側の `handleAppMessage` の
    //   ログ行が一度も出ない）。届かない経路を型として残すと、次に読む人が
    //   「使える経路がある」と誤解する。
    //
    // ★ 訂正（2026-08-31）: ここには「動く経路は `ProviderStatusFile`」と書いてあったが、
    //   **`ProviderStatusFile` という型は存在しない**（定義 0 件。コメント内にのみ登場）。
    //   `docs/gui.md` の実測結論は「拡張 → アプリの報告経路は**存在しない**」で、
    //   この記述はそれと矛盾していた。次に読む人が実在しない型を探すことになる。
    //   拡張の観測は unified log で行い、アプリ側は `TunnelInterfaceWitness`（getifaddrs）と
    //   `NEVPNStatus` のポーリングで独立に観測する。

    /// 資格情報メッセージを組む。`secret` は呼び出し側の所有物で、ここでは複製しない。
    public static func encodeCredential(username: String, secret: [UInt8]) throws -> [UInt8] {
        let user = Array(username.utf8)
        guard !user.isEmpty else { throw ProviderMessageError.emptyUsername }
        guard !secret.isEmpty else { throw ProviderMessageError.emptySecret }
        guard user.count <= maxUsername else { throw ProviderMessageError.tooLarge(user.count) }
        guard secret.count <= maxSecret else { throw ProviderMessageError.tooLarge(secret.count) }
        let total = headerCount + user.count + secret.count
        guard total <= maxTotal else { throw ProviderMessageError.tooLarge(total) }

        var out = [UInt8]()
        out.reserveCapacity(total)
        out.append(version)
        out.append(Kind.credential.rawValue)
        out.append(UInt8(truncatingIfNeeded: user.count >> 8))
        out.append(UInt8(truncatingIfNeeded: user.count))
        out.append(UInt8(truncatingIfNeeded: secret.count >> 8))
        out.append(UInt8(truncatingIfNeeded: secret.count))
        out.append(contentsOf: user)
        out.append(contentsOf: secret)
        return out
    }

    public static func encodePing() -> [UInt8] {
        [version, Kind.ping.rawValue, 0, 0, 0, 0]
    }

    public struct Decoded {
        public let kind: Kind
        public let username: String
        /// 秘密。呼び出し側が使い終わったらゼロで潰す責任を持つ。
        public let secret: [UInt8]
    }

    /// **parse 前に size で拒否する**。長さ宣言と実長の不一致も拒否（切り詰めを黙って通さない）。
    public static func decode(_ bytes: [UInt8]) throws -> Decoded {
        guard bytes.count <= maxTotal else { throw ProviderMessageError.tooLarge(bytes.count) }
        guard bytes.count >= headerCount else { throw ProviderMessageError.tooShort(bytes.count) }
        guard bytes[0] == version else { throw ProviderMessageError.badVersion(bytes[0]) }
        guard let kind = Kind(rawValue: bytes[1]) else {
            throw ProviderMessageError.unknownType(bytes[1])
        }
        let userLen = Int(bytes[2]) << 8 | Int(bytes[3])
        let secretLen = Int(bytes[4]) << 8 | Int(bytes[5])
        let declared = headerCount + userLen + secretLen
        guard declared == bytes.count else {
            throw ProviderMessageError.lengthMismatch(declared: declared, actual: bytes.count)
        }
        // 秘密を含まない type は、ここで確定して返す（下の非空検査に掛けない）。
        if kind == .ping {
            return Decoded(kind: .ping, username: "", secret: [])
        }
        guard userLen > 0 else { throw ProviderMessageError.emptyUsername }
        guard secretLen > 0 else { throw ProviderMessageError.emptySecret }
        guard userLen <= maxUsername, secretLen <= maxSecret else {
            throw ProviderMessageError.tooLarge(declared)
        }
        let userBytes = Array(bytes[headerCount ..< headerCount + userLen])
        guard let username = String(bytes: userBytes, encoding: .utf8) else {
            throw ProviderMessageError.invalidUTF8
        }
        let secret = Array(bytes[headerCount + userLen ..< bytes.count])
        return Decoded(kind: .credential, username: username, secret: secret)
    }
}
