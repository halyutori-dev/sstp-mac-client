// KeychainScopeInjectionTests.swift — SDK 化（計画 §6.1 / §9.2）: service と access group を
// ホストアプリから注入できること。
//
// ★ iOS には一時キーチェーン（`SecKeychain`）が無い。iOS でも使える初期化子は
//   `KeychainScope(accessGroup:service:)`（Data Protection Keychain 専用）だけにする。
// ★ 実キーチェーンには触れない。保存の往復は一時キーチェーン（macOS）で確かめる。
//   production scope の字面はこのファイルに書かない（CredentialPathPinTests が固定）。

import Foundation
import Security
import XCTest
import SSTPTestSupport
@testable import SSTPKeychain

final class KeychainScopeInjectionTests: XCTestCase {

    private var temporaryKeychains: [TemporaryKeychain] = []

    override func tearDown() {
        for kc in temporaryKeychains { kc.remove() }
        temporaryKeychains = []
        super.tearDown()
    }

    func testDataProtectionInitializerCarriesTheInjectedServiceAndGroup() {
        let scope = KeychainScope(accessGroup: "TEST.sdk.group", service: "test.sdk.credential")
        XCTAssertEqual(scope.service, "test.sdk.credential")
        let query = KeychainCredentialStore.matchQuery(profileID: UUID(), scope: scope)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "test.sdk.credential")
        XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "TEST.sdk.group")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertNil(query[kSecMatchSearchList as String])
    }

    /// 既存の macOS アプリが作った項目を読み続けるため、従来の初期化子の service は変えない。
    func testLegacyInitializerKeepsTheHistoricalService() {
        let scope = KeychainScope(keychain: nil, accessGroup: "TEST.shared")
        XCTAssertEqual(scope.service, KeychainCredentialStore.service)
        XCTAssertEqual(KeychainCredentialStore.matchQuery(profileID: UUID(), scope: scope)[kSecAttrService as String] as? String,
                       KeychainCredentialStore.service)
    }

    /// 空の service / access group は「既定の検索」へ広がるので、Data Protection 用の
    /// 初期化子では受け付けない（fail-closed: 失敗可能初期化子が nil を返す）。
    func testEmptyIdentifiersAreRefused() {
        XCTAssertNil(KeychainScope(validatingAccessGroup: "", service: "test.sdk.credential"))
        XCTAssertNil(KeychainScope(validatingAccessGroup: "TEST.sdk.group", service: ""))
        XCTAssertNil(KeychainScope(validatingAccessGroup: "  ", service: "x"))
        XCTAssertNotNil(KeychainScope(validatingAccessGroup: "TEST.sdk.group", service: "x"))
    }

    func testStoreAndResolveUseTheScopeServiceAndNeverTheHistoricalOne() throws {
        let kc = try TemporaryKeychain()
        temporaryKeychains.append(kc)
        let scope = KeychainScope(keychain: kc.keychain, accessGroup: nil, service: "test.sdk.credential")
        let id = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-sdk".utf8)
        let ref = try KeychainCredentialStore.store(profileID: id, username: "synthetic-user",
                                                   secret: &secret, scope: scope)

        func count(service: String) -> OSStatus {
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: id.uuidString,
                kSecMatchSearchList as String: [kc.keychain] as CFArray,
            ]
            return SecItemCopyMatching(q as CFDictionary, nil)
        }
        XCTAssertEqual(count(service: "test.sdk.credential"), errSecSuccess)
        XCTAssertEqual(count(service: KeychainCredentialStore.service), errSecItemNotFound,
                       "注入した service ではなく従来の service で保存している")

        let resolved = try KeychainCredentialStore.resolve(persistentReference: ref,
                                                           expectedUsername: "synthetic-user",
                                                           scope: scope)
        XCTAssertEqual(resolved.username, "synthetic-user")
        XCTAssertEqual(resolved.secret, Array("synthetic-pw-DO-NOT-LEAK-sdk".utf8))

        // 別の service の scope からは同じ参照でも解決させない（混線の検出）。
        let other = KeychainScope(keychain: kc.keychain, accessGroup: nil, service: "test.sdk.other")
        XCTAssertThrowsError(try KeychainCredentialStore.resolve(persistentReference: ref,
                                                                 expectedUsername: nil, scope: other)) {
            XCTAssertEqual($0 as? KeychainCredentialError, .notFound)
        }
        XCTAssertTrue(try KeychainCredentialStore.credentialExists(profileID: id, scope: scope))
        XCTAssertFalse(try KeychainCredentialStore.credentialExists(profileID: id, scope: other))
        try KeychainCredentialStore.delete(profileID: id, scope: scope)
        XCTAssertFalse(try KeychainCredentialStore.credentialExists(profileID: id, scope: scope))
    }
}
