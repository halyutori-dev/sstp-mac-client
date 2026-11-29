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
//                       実機で provider-message が sysex に届かないことが再現したため、
//                       v22 の production lane からは除外する。暗号化 transport の
//                       コア型は将来の再検証用に残すが、runtime からは到達できない。
//
// ★ なぜ probe ビルドで測らないのか（実測 2026-08-31）:
//   `SSTP_PROBES=1` は secure timestamp を外すので notarize できず、notarize されて
//   いない拡張は有効化を拒否される（`FAILED CODE_SIGNATURE_INVALID` /
//   `spctl: rejected source=Unnotarized Developer ID`）。
//   `systemextensionsctl developer` は SIP 有効下では使えない。
//   ⇒ **拡張側の挙動は probe ビルドでは一度も測れない。**
//     だから両方を出荷版に実装し、設定 1 つで切り替えて比べる。
//
// ★ production で明示扱いする選択は 2 つ（`availableCases`）: sysex（root）配布では
//   rootFile のみ、appex（利用者権限）配布では keychainReference が既定（計画 A。
//   `AppPackaging.current` で分岐）。sysex では keychainReference を選んでも
//   provider が `geteuid() != 0` の guard で fail-closed にする（root と利用者の
//   キーチェーン領域が違う。F7）。`providerConfiguration` には経路名を載せるが、
//   資格情報本体は選ばれた lane（root 専用ファイル、または Data Protection キーチェーンの
//   保存項目）から拡張が読む。旧 appSupplied/system-keychain 値は resolve で
//   rootFile に正規化し、経路間の暗黙 fallback は行わない。

import Foundation

/// 拡張が資格情報を得る経路。
public enum CredentialStrategy: String, Sendable, Codable, CaseIterable {

    /// 旧構成を読み戻すためだけに残した値。出荷/runtime経路では無効で、
    /// resolve は rootFile へ安全に移行する。
    case systemKeychain = "system-keychain"

    /// 案 A: root 専用 `0600` ファイル。拡張は root なので読める（はず）。
    /// ログイン不在でも成立する。保存時の暗号化は失う（FileVault 依存）。
    case rootFile = "root-file"

    /// 旧案 C: 接続開始後、アプリが ephemeral AEAD provider-message で渡す。
    /// v22 の production lane では無効。暗号化 transport の将来再検証用に型だけ残す。
    case appSupplied = "app-supplied"

    /// 計画 A: appex（利用者権限）がアプリの Data Protection キーチェーン保存項目を
    /// `passwordReference`（永続参照）経由で解決する。sysex（root）では選べない
    /// （root と利用者のキーチェーン領域が違う。旧方式のファイル型 login キーチェーンで
    /// F7 = −25300 実測）。
    case keychainReference = "keychain-reference"

    /// `providerConfiguration` に載せるキー。
    public static let configurationKey = "credentialStrategy"

    /// Production UI/runtime choice. Legacy values remain decodable so old
    /// configurations can be migrated, but only these two are selectable.
    public static let availableCases: [CredentialStrategy] = [.rootFile, .keychainReference]

    /// 画面と診断に出す名前。
    public var displayName: String {
        switch self {
        case .systemKeychain:     return "System キーチェーン（全ユーザーから読める）"
        case .rootFile:           return "root 専用ファイル"
        case .appSupplied:        return "接続時にアプリが渡す（v22では無効）"
        // ★ 現行方式は Data Protection キーチェーン（login キーチェーンではない）。
        //   ピッカーに出る語なので、実装と逆方向に腐らないよう方式名で書く。
        case .keychainReference:  return "Data Protection キーチェーン（appex）"
        }
    }

    /// この経路が cross-user 境界を閉じるか。
    ///
    /// ★ `systemKeychain` が false であることは**実測**（M1 = READABLE）。
    ///   他は設計上閉じる。`keychainReference` は Data Protection キーチェーンの項目が
    ///   OS ユーザー単位の区画にあることに基づく（cross-user 実測は appex 側で別途行う）。
    public var closesCrossUserBoundary: Bool {
        switch self {
        case .systemKeychain: return false
        case .rootFile, .appSupplied, .keychainReference: return true
        }
    }

    /// ログインユーザ不在（on-demand・起動時接続）でも成立するか。
    ///
    /// この製品は on-demand を意図的に切っている（`isOnDemandEnabled = false`、
    /// 再接続もアプリ主導）ので、false であること自体は要件違反にならない。
    public var worksWithoutLoggedInUser: Bool {
        switch self {
        case .systemKeychain, .rootFile: return true
        case .appSupplied, .keychainReference: return false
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
              let parsed = CredentialStrategy(rawValue: raw),
              availableCases.contains(parsed) else {
            return Resolution(strategy: fallbackForUnknownValue, wasExplicit: false)
        }
        return Resolution(strategy: parsed, wasExplicit: true)
    }

    /// 経路だけが要るとき。
    public static func from(configuration: [String: Any]) -> CredentialStrategy {
        resolve(configuration: configuration).strategy
    }
}
