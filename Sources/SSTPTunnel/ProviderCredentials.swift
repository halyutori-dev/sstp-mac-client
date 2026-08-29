// ProviderCredentials.swift — 拡張が**自力で**資格情報を解決する経路。
//
// ★ なぜ自力でなければならないか（実測で裏取り済み）:
//   `startTunnel(options:)` の options は **nil** だった。アプリが起動していない接続
//   （on-demand、System Settings からの接続、再接続）では options は必ず nil なので、
//   「アプリが渡してくれる」設計にすると、その全ケースで資格情報が解決できない。
//
// ★ 使うのは Apple 公認の `NEVPNProtocol.passwordReference` — Keychain 項目への
//   **永続参照 (persistent reference)**。VPN 構成に入るのは参照だけで、平文は入らない。
//   `providerConfiguration`（ただの plist）にパスワードを入れてはならない。
//
// ★ 拡張はサンドボックス下で動く。読めるのは keychain-access-groups で認可された
//   グループの項目だけ。だからアプリ側が**自分のアクセスグループに**項目を作り、
//   その永続参照を構成に載せる。`security` コマンドが login keychain に作った項目は
//   アクセスグループを持たないので、この経路では読めない（設計上の分岐点）。

import Foundation
import Security
import SSTPCore

enum ProviderCredentialError: Error, CustomStringConvertible {
    case noReference
    case notFound(OSStatus)
    case wrongType
    case empty

    var description: String {
        switch self {
        case .noReference: return "passwordReference が構成に無い"
        case .notFound(let s): return "Keychain 項目が見つからない (OSStatus \(s))"
        case .wrongType: return "Keychain 項目が想定の型でない"
        case .empty: return "Keychain 項目が空"
        }
    }
}

/// 永続参照から都度読み出す `CredentialProvider`。
/// **秘密をプロパティに保持しない** — 呼ばれたときに読み、`SecretBytes` の deinit で消す。
struct PersistentRefCredentials: CredentialProvider {
    let username: String
    let reference: Data

    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        var out: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecValuePersistentRef as String: reference,
            kSecReturnData as String: true,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess else { throw ProviderCredentialError.notFound(status) }
        guard let data = out as? Data else { throw ProviderCredentialError.wrongType }
        guard !data.isEmpty else { throw ProviderCredentialError.empty }
        // Data → [UInt8] を経るが、SecretBytes が握った時点で deinit が消去を保証する。
        var bytes = [UInt8](data)
        let secret = SecretBytes(bytes)
        // 中間バッファも自分で潰す（Data 側は ARC 任せで残りうる）。
        for i in bytes.indices { bytes[i] = 0 }
        return try body(secret)
    }
}

/// PAP の同意。**判断は人がアプリの開示シートで行い、その結果が構成に記録されている。**
/// 拡張はその記録に従うだけで、自分で同意を捏造しない。記録が無ければ拒否する
/// （fail-closed。「記録が無い」を「同意あり」に読み替えてはいけない）。
struct RecordedPAPConsent: PAPConsentProviding {
    /// アプリの開示シートで人がトグルを入れて「PAP で接続」を押したか。
    let humanConsented: Bool

    func withConsent<R>(forServer server: String,
                        _ body: (borrowing PlaintextPasswordUse) throws -> R) throws -> R {
        guard humanConsented else { throw ProviderCredentialError.noReference }
        guard let grant = PAPConsent.grant(server: server,
                                           typedPhrase: PAPConsent.requiredPhrase) else {
            throw ProviderCredentialError.noReference
        }
        return try body(grant)
    }
}
