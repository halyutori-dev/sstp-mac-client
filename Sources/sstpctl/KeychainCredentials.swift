// KeychainCredentials.swift — sstpctl only. Reads the live credential from the
// macOS Keychain via `SecItemCopyMatching`.
//
// Why not `security find-generic-password -w`: command substitution puts the
// password in the shell's process table, in `ps`, in any `set -x` trace, and in
// this session's transcript. `SecItemCopyMatching` hands the bytes to this
// process only. That is the whole reason this file exists rather than a two-line
// shell helper.
//
// Discipline enforced here:
//   * the secret exists as `[UInt8]` for the lifetime of the provider and is
//     wiped in `deinit`; it is never turned back into a `String`, never logged,
//     never interpolated;
//   * the only things this type will print are lengths;
//   * `kSecUseDataProtectionKeychain` is deliberately NOT set: the item this
//     reads lives in the login keychain (created by the operator with
//     `security add-generic-password`), which is the file-based keychain. W0-3 /
//     W3-6 own the data-protection variant for the shipping extension; a harness
//     that silently looked in a different keychain than the operator wrote to
//     would report "not found" for an item that exists.

import Foundation
import Security
import SSTPCore

enum KeychainCredentialError: Error, CustomStringConvertible {
    case notFound(service: String, account: String)
    case emptySecret(service: String, account: String)
    case unexpectedStatus(OSStatus)
    case notData

    var description: String {
        switch self {
        case .notFound(let service, let account):
            return "keychain_item_not_found(service=\(service),account=\(account))"
        case .emptySecret(let service, let account):
            return "keychain_item_empty(service=\(service),account=\(account))"
        case .unexpectedStatus(let status):
            return "keychain_status(\(status))"
        case .notData:
            return "keychain_item_is_not_data"
        }
    }
}

/// A `CredentialProvider` backed by a generic-password Keychain item.
final class KeychainCredentialProvider: CredentialProvider {

    let username: String
    private var bytes: [UInt8]

    /// Reads the item eagerly, so "no such credential" fails before a TCP
    /// connection is opened rather than in the middle of authentication.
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
            throw KeychainCredentialError.notFound(service: service, account: account)
        default:
            throw KeychainCredentialError.unexpectedStatus(status)
        }
        guard let data = item as? Data else { throw KeychainCredentialError.notData }
        guard !data.isEmpty else {
            throw KeychainCredentialError.emptySecret(service: service, account: account)
        }
        self.username = account
        self.bytes = [UInt8](data)
    }

    /// Test/dev seam for the synthetic path. Kept on the same type so both paths
    /// go through the identical lending code below.
    init(username: String, syntheticSecret: [UInt8]) {
        self.username = username
        self.bytes = syntheticSecret
    }

    /// Lengths only. This is the entire debug surface of a credential.
    var redactedSummary: String {
        "credential(user.len=\(username.utf8.count), secret.len=\(bytes.count))"
    }

    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        let secret = SecretBytes(bytes)
        return try body(secret)
    }

    deinit {
        // Best effort: Swift arrays are not guaranteed not to have been copied,
        // but leaving the plaintext in a live allocation for the process lifetime
        // is strictly worse than zeroing it here.
        for i in bytes.indices { bytes[i] = 0 }
    }
}
