// AppKeychainCredentials.swift — GUI 側の `CredentialProvider`。
//
// `Sources/sstpctl/KeychainCredentials.swift` と同じ規律の app 側等価物。あちらは
// executable target なので import できず、あちらを共有ライブラリへ移すのは凍結面
// (`Package.swift`) の変更になるため、こちらに書いた。**規律は同じ**:
//
//   * 秘密は `SecItemCopyMatching` で自プロセスへ直接渡す。`security
//     find-generic-password -w` をシェル経由で呼ばない（`ps`・`set -x` トレース・
//     セッションのトランスクリプトに平文が乗る）。このファイルにはプロセスを起こす
//     プリミティブが 1 つも無い。
//   * 秘密は `[UInt8]` のまま持ち、`deinit` で 0 埋めする。String に戻さない。
//     文字列補間しない。ログに出さない。
//   * このクラスが外へ出せる診断情報は**長さだけ**。
//
// パスワードの入り口はこのファイルの 2 経路だけ:
//   (1) Keychain の generic-password 項目（service=sstp-live / account=test）
//   (2) 画面の `SecureField` に打たれた値（UTF-8 バイトで受ける）
// argv・ファイル・UserDefaults・環境変数・ソースリテラルからは**読まない**。

import Foundation
import Security
import SSTPCore

enum AppCredentialError: Error, CustomStringConvertible {
    case notFound(service: String, account: String)
    case empty(service: String, account: String)
    case unexpectedStatus(OSStatus)
    case notData
    case noPasswordEntered

    var description: String {
        switch self {
        case .notFound(let service, let account):
            return "keychain_item_not_found(service=\(service),account=\(account))"
        case .empty(let service, let account):
            return "keychain_item_empty(service=\(service),account=\(account))"
        case .unexpectedStatus(let status):
            return "keychain_status(\(status))"
        case .notData:
            return "keychain_item_is_not_data"
        case .noPasswordEntered:
            return "no_password_entered"
        }
    }

    /// 画面に出す一文。**値は絶対に含めない。**
    var localizedJapanese: String {
        switch self {
        case .notFound(let service, let account):
            return "Keychain に項目がありません（service=\(service) / account=\(account)）。"
                + "`security add-generic-password -a \(CredentialSetupInstructions.shellQuote(account))"
                + " -s \(CredentialSetupInstructions.shellQuote(service)) -U -w` で作成してください。"
        case .empty:
            return "Keychain の項目が空です。"
        case .unexpectedStatus(let status):
            return "Keychain の読み取りに失敗しました（status=\(status)）。"
        case .notData:
            return "Keychain の項目がデータではありません。"
        case .noPasswordEntered:
            return "パスワードが入力されていません。"
        }
    }
}

/// 秘密の由来。**actor 境界を越えるので Sendable**。値そのものは UTF-8 バイトで運ぶ
/// （String で運ぶと消去できない複製がどこに残るか制御できない）。
enum CredentialSource: Sendable {
    /// login Keychain の generic-password 項目。読み取りは `SecItemCopyMatching`。
    case keychain(service: String, account: String)
    /// 画面の `SecureField` に打たれた値。
    case typed(username: String, secret: [UInt8])
}

final class AppKeychainCredentialProvider: CredentialProvider {

    let username: String
    private var bytes: [UInt8]

    /// 項目を先に読む。「そんな資格情報は無い」が TCP を開く前に分かる
    /// （認証の途中で分かると、サーバ側の問題と区別できない）。
    ///
    /// NOTE: ad-hoc 署名のバイナリでは `SecItemCopyMatching` が macOS の一回限りの
    /// 承認ダイアログでブロックしうる（sstpctl で実測済み）。GUI ではユーザーが
    /// 目の前にいるので承認できる＝これは想定内の挙動。ただしこの呼び出しは
    /// 協調スレッドを 1 本塞ぐので、呼び出し側（LiveSessionRunner）は
    /// **MainActor ではない**ところから呼ぶこと。
    init(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            throw AppCredentialError.notFound(service: service, account: account)
        default:
            throw AppCredentialError.unexpectedStatus(status)
        }
        guard let data = item as? Data else { throw AppCredentialError.notData }
        guard !data.isEmpty else {
            throw AppCredentialError.empty(service: service, account: account)
        }
        self.username = account
        self.bytes = [UInt8](data)
    }

    /// `SecureField` 経路。呼び出し側は渡し終えたら自分の配列を 0 埋めする。
    init(username: String, entered secret: [UInt8]) throws {
        guard !secret.isEmpty else { throw AppCredentialError.noPasswordEntered }
        self.username = username
        self.bytes = secret
    }

    /// 診断面は長さだけ。これがこの型のデバッグ表面の全部。
    var redactedSummary: String {
        "credential(user.len=\(username.utf8.count), secret.len=\(bytes.count))"
    }

    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        let secret = SecretBytes(bytes)
        return try body(secret)
    }

    deinit {
        // best effort。Swift の配列が複製されていない保証は無いが、プロセスの寿命の
        // 間ずっと平文を生かしておくよりは厳密に良い。
        for i in bytes.indices { bytes[i] = 0 }
    }
}
