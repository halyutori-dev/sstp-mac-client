// VPNCredentialStore.swift — パスワードを**アプリ自身の Keychain アクセスグループ**に
// 置き、その**永続参照**を VPN 構成に載せる経路。
//
// ★ なぜアプリのアクセスグループでなければならないか（実測に基づく）:
//   拡張はサンドボックス下で動き、`keychain-access-groups` で認可されたグループの項目
//   しか読めない。`security add-generic-password` が login keychain に作った項目は
//   アクセスグループを持たないので、**拡張からは読めない**。
//
// ★ VPN 構成に載るのは `passwordReference`（永続参照）だけ。平文は入らない。
//   `providerConfiguration` は ただの plist なので、そこに置いてはならない。
//
// ★ このファイルは秘密を**プロパティに保持しない**。受け取ったバイト列は
//   Keychain へ渡した直後にゼロで潰す。

import Foundation
import SSTPCore
import Security

enum VPNCredentialStoreError: Error, CustomStringConvertible {
    case keychain(String, OSStatus)
    case noPersistentReference

    var description: String {
        switch self {
        case .keychain(let op, let s): return "Keychain \(op) が失敗 (OSStatus \(s))"
        case .noPersistentReference: return "永続参照が得られなかった"
        }
    }
}

enum VPNCredentialStore {

    /// アプリと拡張が共有するアクセスグループ。entitlements の
    /// `keychain-access-groups` と一致していなければならない。
    ///
    /// ★ 値の宣言は `SSTPCore.AppGroup.identifier` が単一の正。
    ///   以前はここがリテラルを持っており、`ProfileStoreObject.appGroup` と
    ///   `CredentialFilePaths` にも同じ文字列が散っていた（pin が検出した）。
    static let accessGroup = AppGroup.identifier
    /// 項目のサービス名。login keychain の `sstp-live` とは**別物**（あちらは
    /// アクセスグループを持たないので拡張から読めない）。
    static let service = "com.ratrun.sstpclient.vpn"

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    /// 保存（無ければ追加、有れば更新）して**永続参照**を返す。
    /// `password` は呼び出し側が用意したバイト列。戻る前にゼロで潰す。
    static func store(account: String, password: inout [UInt8]) throws -> Data {
        defer { for i in password.indices { password[i] = 0 } }
        let data = Data(password)

        // 既存を消してから入れる。更新経路と追加経路を分けると、
        // 「更新したつもりで古い値が残る」事故が起きうる。
        SecItemDelete(baseQuery(account: account) as CFDictionary)

        var add = baseQuery(account: account)
        add[kSecValueData as String] = data
        // アプリと拡張の両方が読む。デバイスがロック解除されていれば読める必要がある
        // （拡張は再起動後やログイン直後にも動く）。
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecReturnPersistentRef as String] = true

        var out: CFTypeRef?
        let status = SecItemAdd(add as CFDictionary, &out)
        guard status == errSecSuccess else {
            throw VPNCredentialStoreError.keychain("SecItemAdd", status)
        }
        guard let ref = out as? Data else {
            throw VPNCredentialStoreError.noPersistentReference
        }
        return ref
    }

    /// 既存項目の永続参照を取り直す（保存済みの構成を作り直すとき用）。
    static func persistentReference(account: String) throws -> Data? {
        var q = baseQuery(account: account)
        q[kSecReturnPersistentRef as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw VPNCredentialStoreError.keychain("SecItemCopyMatching", status)
        }
        return out as? Data
    }

    /// 参照が**実際に読めるか**を確かめる。長さだけ返す。値は返さない。
    /// 「保存できた」と「拡張が読める」は別なので、保存直後にここで確かめる。
    static func verifyReadable(reference: Data) throws -> Int {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecValuePersistentRef as String: reference,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess else {
            throw VPNCredentialStoreError.keychain("参照からの読み出し", status)
        }
        guard let d = out as? Data else {
            throw VPNCredentialStoreError.keychain("参照の型", errSecInternalError)
        }
        return d.count
    }

    /// 秘密のバイト列を読む。**アプリだけが使う**（アプリは項目の作成者なので読める）。
    /// 呼び出し側は使い終わったらゼロで潰す責任を持つ。
    static func readSecret(account: String) throws -> [UInt8] {
        var q = baseQuery(account: account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess else {
            throw VPNCredentialStoreError.keychain("SecItemCopyMatching(data)", status)
        }
        guard let d = out as? Data, !d.isEmpty else {
            throw VPNCredentialStoreError.keychain("空か型違い", errSecInternalError)
        }
        return [UInt8](d)
    }

    static func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
