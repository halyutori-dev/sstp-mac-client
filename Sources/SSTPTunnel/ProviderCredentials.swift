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
import os
import Security
import SSTPCore

private let credLog = Logger(subsystem: "com.ratrun.sstpclient.tunnel", category: "credential")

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
        // ★ 失敗の OSStatus をここで残す。driver 側は credentialUnavailable に丸めるので、
        //   丸められた後では「参照が無い」「グループ外」「キーチェーンが別」の区別がつかない。
        //   併せて**自分がどのユーザで動いているか**も出す（root なら System キーチェーンを
        //   見るので、アプリが login キーチェーンに置いた項目は原理的に見えない）。
        credLog.notice("""
            keychain read status=\(status, privacy: .public) \
            ref.len=\(reference.count, privacy: .public) \
            euid=\(geteuid(), privacy: .public) uid=\(getuid(), privacy: .public)
            """)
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

/// System キーチェーンから service + account で読む。
///
/// ★ なぜこれが本筋か（実測で 2 つの経路が潰れた結果）:
///   1. `passwordReference`（アプリのアクセスグループの項目への永続参照）は**参照としては
///      届く**（ref.len=135）が、拡張は root (euid=0) で動くので解決できない
///      （errSecItemNotFound -25300）。root と利用者はキーチェーン領域が違う。
///   2. `sendProviderMessage` でアプリから渡す経路は、**`connecting` の段では通らない**
///      （20 回試行してすべて nil 応答、拡張には未達）。資格情報が無いと connected に
///      到達できないので、鶏と卵になる。
///   ⇒ root が読める場所に置くしかない。System キーチェーンは root 専用の暗号化された
///     格納庫で、plist に平文で置くより明確に良い。
///
/// ★ 副作用として**アプリが動いていなくても読める**。on-demand と再接続で
///   資格情報が要る（`startTunnel(options:)` が nil であることを実測済み）ので、
///   これは回避策ではなく要件を満たす形。
///
/// ★ 導入は利用者の 1 回の管理者操作が必要（アプリはサンドボックス下の非 root なので
///   System キーチェーンに書けない）。書き方は `docs/gui.md` に記す。
struct SystemKeychainCredentials: CredentialProvider {
    let username: String
    let service: String

    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        var out: CFTypeRef?
        // まず既定の検索リストで引く。root で動くプロセスの既定検索リストには
        // System キーチェーンが含まれる。
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: username,
            kSecReturnData as String: true,
        ]
        var status = SecItemCopyMatching(query as CFDictionary, &out)

        if status != errSecSuccess {
            // 明示的に System キーチェーンを検索対象に指定して再試行する。
            // 「既定で見えなかった」を「存在しない」と読まないため。
            var systemKeychain: SecKeychain?
            let openStatus = SecKeychainOpen("/Library/Keychains/System.keychain", &systemKeychain)
            credLog.notice("既定検索で見つからず (status=\(status, privacy: .public))。System キーチェーンを明示指定して再試行 open=\(openStatus, privacy: .public)")
            if openStatus == errSecSuccess, let kc = systemKeychain {
                query[kSecMatchSearchList as String] = [kc] as CFArray
                out = nil
                status = SecItemCopyMatching(query as CFDictionary, &out)
            }
        }

        credLog.notice("""
            system keychain read status=\(status, privacy: .public) \
            service=\(service, privacy: .public) account.len=\(username.count, privacy: .public) \
            euid=\(geteuid(), privacy: .public)
            """)
        guard status == errSecSuccess else { throw ProviderCredentialError.notFound(status) }
        guard let data = out as? Data else { throw ProviderCredentialError.wrongType }
        guard !data.isEmpty else { throw ProviderCredentialError.empty }
        var bytes = [UInt8](data)
        let secret = SecretBytes(bytes)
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
