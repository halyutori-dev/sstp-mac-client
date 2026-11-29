// CredentialAgentKeychain.swift — Phase 1 / Gate A の最小 Keychain spike。
//
// Security.framework は凍結された SSTPCore へ入れず、Agent と system
// extension が共有する専用 support target に閉じ込める。Data Protection
// Keychain の属性、atomic update、失敗分類、buffer cleanup をここで行い、
// UI/Provider が raw OSStatus や秘密本文を扱わないようにする。

import Foundation
import Security
import SSTPCore

public enum CredentialAgentError: Error, Equatable, Sendable {
    case invalidProfile
    case emptySecret
    case secretTooLarge
    case missing
    case locked
    case permissionDenied
    /// Security.framework could not reach a keychain in this process context.
    /// Gate A keeps this separate from item-level permission failures.
    case securityServiceUnavailable
    case conflict
    case unsupportedConfiguration
    case internalFailure
}

public enum CredentialAgentProbeResult: String, Equatable, Sendable {
    case available
    case missing
    case locked
    case permissionDenied
    case securityServiceUnavailable
    case unsupportedConfiguration
    case internalFailure
}

public enum CredentialAgentKeychain {

    public static let service = "com.ratrun.sstpclient.credential.v1"
    public static let usesDataProtectionKeychain = true
    public static let synchronizes = false

    /// Existing, provisioned App Group shared by the app and tunnel.  This is
    /// deliberately sourced from SSTPCore's single authority so a future
    /// profile cannot silently drift from the VPN configuration.
    public static let dedicatedAccessGroup: String = AppGroup.identifier

    public static func itemQuery(profileID: UUID) -> [String: Any]? {
        guard !profileID.uuidString.isEmpty else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessGroup as String: dedicatedAccessGroup,
        ]
    }

    public static func save(profileID: UUID, secret: inout [UInt8]) throws -> Data {
        defer { secret.zeroize() }
        guard !secret.isEmpty else { throw CredentialAgentError.emptySecret }
        guard secret.count <= CredentialAgentXPC.maxSecret else {
            throw CredentialAgentError.secretTooLarge
        }
        guard var query = itemQuery(profileID: profileID) else {
            throw CredentialAgentError.invalidProfile
        }
        var value = Data(secret)
        defer { value.zeroize() }
        let update: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updated == errSecSuccess {
            return try persistentReference(profileID: profileID)
        }
        guard updated == errSecItemNotFound else { throw classify(updated) }

        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecValueData as String] = value
        query[kSecReturnPersistentRef as String] = true
        var result: CFTypeRef?
        let added = SecItemAdd(query as CFDictionary, &result)
        if added == errSecDuplicateItem {
            let retried = SecItemUpdate(itemQuery(profileID: profileID)! as CFDictionary,
                                        update as CFDictionary)
            guard retried == errSecSuccess else { throw classify(retried) }
            return try persistentReference(profileID: profileID)
        }
        guard added == errSecSuccess else { throw classify(added) }
        guard let reference = result as? Data, !reference.isEmpty else {
            throw CredentialAgentError.internalFailure
        }
        return reference
    }

    public static func persistentReference(profileID: UUID) throws -> Data {
        guard let query = itemQuery(profileID: profileID) else {
            throw CredentialAgentError.invalidProfile
        }
        var matching = query
        matching[kSecReturnPersistentRef as String] = true
        matching[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(matching as CFDictionary, &result)
        guard status == errSecSuccess else { throw classify(status) }
        guard let reference = result as? Data, !reference.isEmpty else {
            throw CredentialAgentError.internalFailure
        }
        return reference
    }

    /// Query a generic-password item by its persistent reference.
    ///
    /// A persistent reference already identifies the item. Do not add the
    /// class, access-group, or synchronizable filters used by
    /// the profile-ID lookup: on macOS Data Protection Keychain those extra
    /// constraints can make the reference query return `errSecParam` after
    /// an application restart. Keep the DP selector so the query is routed
    /// to the same keychain implementation as `save`.
    /// The query asks only for data so the caller can classify readability;
    /// the returned bytes are cleared immediately by `probe`.
    static func persistentReferenceLookupQuery(reference: Data) -> [String: Any]? {
        guard !reference.isEmpty else { return nil }
        return [
            kSecValuePersistentRef as String: reference,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    public static func delete(profileID: UUID) throws {
        guard let query = itemQuery(profileID: profileID) else {
            throw CredentialAgentError.invalidProfile
        }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw classify(status)
        }
    }

    /// Read only long enough to classify accessibility; never return the value.
    public static func probe(reference: Data) -> CredentialAgentProbeResult {
        guard var query = persistentReferenceLookupQuery(reference: reference) else {
            return .internalFailure
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        query.removeAll(keepingCapacity: false)
        let returnedData = result is Data
        if var data = result as? Data {
            data.zeroize()
            result = nil
        }
        return probeOutcome(status: status, returnedData: returnedData)
    }

    /// Keeps the successful-data decision ahead of buffer cleanup.  It is
    /// internal so tests can exercise the Gate A success classification
    /// without creating a real Keychain item or exposing OSStatus publicly.
    static func probeOutcome(status: OSStatus, returnedData: Bool) -> CredentialAgentProbeResult {
        guard status == errSecSuccess else { return probeClassification(status) }
        return returnedData ? .available : .internalFailure
    }

    private static func classify(_ status: OSStatus) -> CredentialAgentError {
        switch status {
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed: return .locked
        case errSecAuthFailed, errSecMissingEntitlement, errSecNoAccessForItem:
            return .permissionDenied
        case errSecNotAvailable:
            return .securityServiceUnavailable
        case errSecDuplicateItem: return .conflict
        case errSecParam, errSecUnimplemented: return .unsupportedConfiguration
        default: return .internalFailure
        }
    }

    private static func probeClassification(_ status: OSStatus) -> CredentialAgentProbeResult {
        switch classify(status) {
        case .missing: return .missing
        case .locked: return .locked
        case .permissionDenied: return .permissionDenied
        case .securityServiceUnavailable: return .securityServiceUnavailable
        case .unsupportedConfiguration: return .unsupportedConfiguration
        default: return .internalFailure
        }
    }
}

private extension Array where Element == UInt8 {
    mutating func zeroize() {
        for index in indices { self[index] = 0 }
    }
}

private extension Data {
    mutating func zeroize() {
        _ = withUnsafeMutableBytes { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
        }
    }
}
