// CredentialStrategy.swift — 拡張が資格情報をどこから得るか。
//
// ★ なぜ「戦略」を型にするのか:
//
//   M1 の実測で、System キーチェーンに置いた秘密は**この Mac のどの OS ユーザーからでも
//   読める**ことが確定した（標準ユーザーでも exit 0。ACL の形を変えても閉じない）。
//   対処案は 2 つ残ったが、どちらも未確認の前提を 1 つずつ抱えている:
//
//     A (.rootFile)     root 専用 0600 ファイルを拡張が読む。
//                       未確認: **拡張の sandbox がそのパスを読ませるか。**
//                       root であることと sandbox は別（実測: root でも利用者の
//                       group container へ書くと EPERM）。
//     C (.appSupplied)  接続時にアプリが渡す。秘密は利用者のキーチェーンに置く。
//                       未確認: **startVPNTunnel(options:) が sysex に届くか。**
//                       sendProviderMessage は届かないことが実測済み。
//
// ★ なぜ probe ビルドで測らないのか（実測 2026-08-31）:
//   `SSTP_PROBES=1` は secure timestamp を外すので notarize できず、notarize されて
//   いない拡張は有効化を拒否される（`FAILED CODE_SIGNATURE_INVALID` /
//   `spctl: rejected source=Unnotarized Developer ID`）。
//   `systemextensionsctl developer` は SIP 有効下では使えない。
//   ⇒ **拡張側の挙動は probe ビルドでは一度も測れない。**
//     だから両方を出荷版に実装し、設定 1 つで切り替えて比べる。
//
// ★ 選択は `providerConfiguration` で運ぶ。アプリ ⇄ 拡張の経路のうち、
//   実測で**届くことが分かっているのはこれだけ**である
//   （`sendProviderMessage` は届かない。`docs/gui.md` 潰れた経路 2）。

import Foundation

/// 拡張が資格情報を得る経路。
public enum CredentialStrategy: String, Sendable, Codable, CaseIterable {

    /// 現状の経路。**この Mac の全 OS ユーザーから秘密が読める**（M1 = READABLE）。
    /// 移行のための後方互換としてのみ残す。既定にしてはならない。
    case systemKeychain = "system-keychain"

    /// 案 A: root 専用 `0600` ファイル。拡張は root なので読める（はず）。
    /// ログイン不在でも成立する。保存時の暗号化は失う（FileVault 依存）。
    case rootFile = "root-file"

    /// 案 C: 接続時にアプリが `startVPNTunnel(options:)` で渡す。
    /// 秘密は機械全体で共有される場所に置かない。ログイン中のみ成立する。
    case appSupplied = "app-supplied"

    /// `providerConfiguration` に載せるキー。
    public static let configurationKey = "credentialStrategy"

    /// 画面と診断に出す名前。
    public var displayName: String {
        switch self {
        case .systemKeychain: return "System キーチェーン（全ユーザーから読める）"
        case .rootFile:       return "root 専用ファイル"
        case .appSupplied:    return "接続時にアプリが渡す"
        }
    }

    /// この経路が cross-user 境界を閉じるか。
    ///
    /// ★ `systemKeychain` が false であることは**実測**（M1 = READABLE）。
    ///   他の 2 つは設計上閉じるが、そもそも動くかは実測待ち。
    public var closesCrossUserBoundary: Bool {
        switch self {
        case .systemKeychain: return false
        case .rootFile, .appSupplied: return true
        }
    }

    /// ログインユーザ不在（on-demand・起動時接続）でも成立するか。
    ///
    /// この製品は on-demand を意図的に切っている（`isOnDemandEnabled = false`、
    /// 再接続もアプリ主導）ので、false であること自体は要件違反にならない。
    public var worksWithoutLoggedInUser: Bool {
        switch self {
        case .systemKeychain, .rootFile: return true
        case .appSupplied: return false
        }
    }

    /// 不明な値は**この経路へ倒す**。
    ///
    /// ★ fail-closed の向き: 未知の文字列を「現状の経路（全員が読める）」へ
    ///   倒してはならない。設定の綴り間違いが、静かに漏れる側へ倒れる。
    ///   読めなければ接続が失敗する方が、黙って漏れるより良い。
    public static let fallbackForUnknownValue: CredentialStrategy = .rootFile

    /// 読み取り結果。`wasExplicit == false` は「設定が無い・壊れていて
    /// fail-closed 側へ倒れた」を意味する。
    ///
    /// ★ 区別が必要な理由: ログに `root-file` とだけ出ると、
    ///   「設定が root-file だった」のか「設定が壊れていて倒れた」のかが
    ///   分からない。比較の記録としては別の事実なので、分けて出す。
    public struct Resolution: Sendable, Equatable {
        public let strategy: CredentialStrategy
        public let wasExplicit: Bool
        public var origin: String { wasExplicit ? "explicit" : "fallback" }
    }

    /// `providerConfiguration` から読む。**未知の値は fail-closed 側へ倒す。**
    public static func resolve(configuration: [String: Any]) -> Resolution {
        guard let raw = configuration[configurationKey] as? String,
              let parsed = CredentialStrategy(rawValue: raw) else {
            return Resolution(strategy: fallbackForUnknownValue, wasExplicit: false)
        }
        return Resolution(strategy: parsed, wasExplicit: true)
    }

    /// 経路だけが要るとき。
    public static func from(configuration: [String: Any]) -> CredentialStrategy {
        resolve(configuration: configuration).strategy
    }
}
