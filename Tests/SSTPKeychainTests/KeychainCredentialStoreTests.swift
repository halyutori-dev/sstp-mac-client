// KeychainCredentialStoreTests.swift — login キーチェーン往復の赤テスト（計画 A WP1）。
//
// ★ 一時キーチェーン（`TemporaryKeychain`）だけを使う。production scope
//   は一切使わない — 使うと login キーチェーンに触れてしまう
//   （`CredentialPathPinTests.testTestsNeverUseTheProductionKeychainScope` が固定）。
// ★ 秘密は合成値（`synthetic-pw-DO-NOT-LEAK-...`）のみ。実パスワードは使わない。

import Foundation
import Security
import XCTest
import SSTPTestSupport
@testable import SSTPKeychain

final class KeychainCredentialStoreTests: XCTestCase {

    private var temporaryKeychains: [TemporaryKeychain] = []

    override func tearDown() {
        for kc in temporaryKeychains { kc.remove() }
        temporaryKeychains = []
        super.tearDown()
    }

    /// 呼び出しごとに新しい一時キーチェーンを作り、tearDown で必ず消す。
    private func makeScope() throws -> KeychainScope {
        let kc = try TemporaryKeychain()
        temporaryKeychains.append(kc)
        return KeychainScope(keychain: kc.keychain, accessGroup: nil)
    }

    func testUsernameIsNotStoredInSearchableAttributes() throws {
        let scope = try makeScope()
        let id = UUID()
        var secret = Array("synthetic-secret".utf8)
        _ = try KeychainCredentialStore.store(profileID: id, username: "synthetic-private-user",
                                               secret: &secret, scope: scope)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainCredentialStore.service,
            kSecAttrAccount as String: id.uuidString,
            kSecMatchSearchList as String: [try XCTUnwrap(scope.keychain)] as CFArray,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrGeneric as String] as? Data, CredentialPayload.marker)
        XCTAssertEqual(attributes[kSecAttrLabel as String] as? String, "SSTP Client credential")
        XCTAssertEqual(attributes[kSecAttrAccount as String] as? String, id.uuidString)
    }

    func testStoreReturnsPersistentReferenceThatResolvesToTheSameSecretAndUsername() throws {
        let scope = try makeScope()
        let profileID = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-1".utf8)
        let original = secret

        let ref = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                                     secret: &secret, scope: scope)
        XCTAssertFalse(ref.isEmpty, "永続参照が空")

        let resolved = try KeychainCredentialStore.resolve(persistentReference: ref,
                                                            expectedUsername: "alice", scope: scope)
        XCTAssertEqual(resolved.username, "alice")
        XCTAssertEqual(resolved.secret, original)
    }

    func testStoreReplacesAnExistingItemForTheSameProfileID() throws {
        let scope = try makeScope()
        let profileID = UUID()

        var first = Array("synthetic-pw-DO-NOT-LEAK-first".utf8)
        _ = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                               secret: &first, scope: scope)

        var second = Array("synthetic-pw-DO-NOT-LEAK-second".utf8)
        let secondCopy = second
        let ref2 = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                                      secret: &second, scope: scope)

        let resolved = try KeychainCredentialStore.resolve(persistentReference: ref2,
                                                            expectedUsername: "alice", scope: scope)
        XCTAssertEqual(resolved.secret, secondCopy, "2 回目の store の値が読めていない")

        XCTAssertEqual(try Self.matchCount(profileID: profileID, scope: scope), 1,
                       "同じ profileID の項目が重複している")
    }

    func testUsernameOnlyUpdateCopiesTheExactPasswordWithoutChangingTheOldItem() throws {
        let scope = try makeScope()
        let old = UUID(), next = UUID(), decoy = UUID()
        let expected = Array("synthetic-original-password".utf8)
        var secret = expected
        var decoySecret = Array("synthetic-unrelated-password".utf8)
        let oldRef = try KeychainCredentialStore.store(profileID: old, username: "original-user",
                                                       secret: &secret, scope: scope)
        let decoyRef = try KeychainCredentialStore.store(profileID: decoy, username: "original-user",
                                               secret: &decoySecret, scope: scope)
        let nextRef = try KeychainCredentialStore.storeReusingPassword(
            from: old, expectedUsername: "original-user", newGeneration: next,
            username: "edited-user", scope: scope)
        var updated = try KeychainCredentialStore.resolve(persistentReference: nextRef,
                                                           expectedUsername: "edited-user", scope: scope)
        var original = try KeychainCredentialStore.resolve(persistentReference: oldRef,
                                                            expectedUsername: "original-user", scope: scope)
        defer {
            for i in updated.secret.indices { updated.secret[i] = 0 }
            for i in original.secret.indices { original.secret[i] = 0 }
        }
        XCTAssertEqual(updated.username, "edited-user")
        XCTAssertEqual(updated.secret, expected)
        XCTAssertEqual(original.username, "original-user")
        XCTAssertEqual(original.secret, expected)
        XCTAssertNotEqual(nextRef, oldRef)
        try KeychainCredentialStore.delete(profileID: old, scope: scope)
        var afterRetirement = try KeychainCredentialStore.resolve(
            persistentReference: nextRef, expectedUsername: "edited-user", scope: scope)
        defer { for i in afterRetirement.secret.indices { afterRetirement.secret[i] = 0 } }
        XCTAssertEqual(afterRetirement.secret, expected)
        var unchangedDecoy = try KeychainCredentialStore.resolve(
            persistentReference: decoyRef, expectedUsername: "original-user", scope: scope)
        defer { for i in unchangedDecoy.secret.indices { unchangedDecoy.secret[i] = 0 } }
        XCTAssertEqual(unchangedDecoy.secret, Array("synthetic-unrelated-password".utf8))
    }

    func testUsernameOnlyUpdateWithMissingOldItemCannotFallBackToAnotherUserMatch() throws {
        let scope = try makeScope()
        let next = UUID()
        var decoySecret = Array("synthetic-decoy-password".utf8)
        _ = try KeychainCredentialStore.store(profileID: UUID(), username: "original-user",
                                               secret: &decoySecret, scope: scope)
        XCTAssertThrowsError(try KeychainCredentialStore.storeReusingPassword(
            from: UUID(), expectedUsername: "original-user", newGeneration: next,
            username: "edited-user", scope: scope)) { error in
            XCTAssertEqual(error as? KeychainCredentialError, .notFound)
        }
        XCTAssertFalse(try KeychainCredentialStore.credentialExists(profileID: next, scope: scope))
    }

    func testUsernameOnlyUpdateRejectsAnUnexpectedOriginalUsername() throws {
        let scope = try makeScope()
        let old = UUID(), next = UUID()
        var secret = Array("synthetic-password".utf8)
        _ = try KeychainCredentialStore.store(profileID: old, username: "original-user",
                                               secret: &secret, scope: scope)
        XCTAssertThrowsError(try KeychainCredentialStore.storeReusingPassword(
            from: old, expectedUsername: "unexpected-user", newGeneration: next,
            username: "edited-user", scope: scope)) { error in
            guard case KeychainCredentialError.usernameMismatch = error else {
                return XCTFail("元のユーザーIDの不一致を拒否しなかった")
            }
        }
        XCTAssertFalse(try KeychainCredentialStore.credentialExists(profileID: next, scope: scope))
        XCTAssertTrue(try KeychainCredentialStore.credentialExists(profileID: old, scope: scope))
    }

    func testUsernameOnlyUpdateRejectsAnExistingDestinationIncludingTheOldGeneration() throws {
        let scope = try makeScope()
        let old = UUID(), occupied = UUID()
        for id in [old, occupied] {
            var secret = Array("synthetic-password".utf8)
            _ = try KeychainCredentialStore.store(profileID: id, username: "original-user",
                                                   secret: &secret, scope: scope)
        }
        for next in [old, occupied] {
            XCTAssertThrowsError(try KeychainCredentialStore.storeReusingPassword(
                from: old, expectedUsername: "original-user", newGeneration: next,
                username: "edited-user", scope: scope)) { error in
                XCTAssertEqual(error as? KeychainCredentialError,
                               .status(next == old ? errSecParam : errSecDuplicateItem,
                                       operation: "reuseGeneration"))
            }
            let ref = try XCTUnwrap(KeychainCredentialStore.persistentReference(profileID: next, scope: scope))
            var unchanged = try KeychainCredentialStore.resolve(persistentReference: ref,
                                                                 expectedUsername: "original-user", scope: scope)
            for i in unchanged.secret.indices { unchanged.secret[i] = 0 }
        }
    }

    /// username 不一致は `usernameMismatch`（長さだけを持つ）で throw し、秘密は返さない。
    /// v2 項目では username が payload の中にあるため、照合は秘密を取って decode した
    /// **後**になる（取る前に弾けるのは pre-v2 項目だけ）。この test はその順序ではなく、
    /// 「不一致なら秘密が戻り値に載らない」ことだけを固定する。
    func testResolveRejectsUsernameMismatchWithoutReturningTheSecret() throws {
        let scope = try makeScope()
        let profileID = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-2".utf8)
        let ref = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                                     secret: &secret, scope: scope)

        do {
            _ = try KeychainCredentialStore.resolve(persistentReference: ref,
                                                     expectedUsername: "bob", scope: scope)
            XCTFail("username 不一致なのに解決できた")
        } catch KeychainCredentialError.usernameMismatch(let expectedLength, let foundLength) {
            XCTAssertEqual(expectedLength, "bob".utf8.count)
            XCTAssertEqual(foundLength, "alice".utf8.count)
        }
    }

    func testResolveOfUnknownReferenceIsNotFound() throws {
        let scope = try makeScope()

        // でたらめな Data。
        do {
            _ = try KeychainCredentialStore.resolve(persistentReference: Data([0x00, 0x01, 0x02, 0x03]),
                                                     expectedUsername: "alice", scope: scope)
            XCTFail("でたらめな永続参照が解決できた")
        } catch KeychainCredentialError.notFound {
            // 期待どおり。
        }

        // 別の一時キーチェーンで作った参照。
        let otherScope = try makeScope()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-3".utf8)
        let otherRef = try KeychainCredentialStore.store(profileID: UUID(), username: "carol",
                                                          secret: &secret, scope: otherScope)
        do {
            _ = try KeychainCredentialStore.resolve(persistentReference: otherRef,
                                                     expectedUsername: "carol", scope: scope)
            XCTFail("別の一時キーチェーンの項目が見えてしまった")
        } catch KeychainCredentialError.notFound {
            // 期待どおり。
        }
    }

    func testEmptySecretIsRejectedBeforeTouchingTheKeychain() throws {
        let scope = try makeScope()
        let profileID = UUID()
        var empty: [UInt8] = []

        XCTAssertThrowsError(
            try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                               secret: &empty, scope: scope)
        ) { error in
            XCTAssertEqual(error as? KeychainCredentialError, .empty)
        }
        XCTAssertFalse(KeychainCredentialStore.hasCredential(profileID: profileID, scope: scope),
                       "空の秘密でキーチェーンに項目が作られた")
    }

    func testStoreRejectsEmptyUsernameBeforeTouchingTheKeychain() throws {
        let scope = try makeScope()
        let profileID = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-6".utf8)

        XCTAssertThrowsError(
            try KeychainCredentialStore.store(profileID: profileID, username: "",
                                               secret: &secret, scope: scope)
        ) { error in
            XCTAssertEqual(error as? KeychainCredentialError, .empty)
        }
        XCTAssertFalse(KeychainCredentialStore.hasCredential(profileID: profileID, scope: scope),
                       "空の username でキーチェーンに項目が作られた")
        XCTAssertEqual(try Self.matchCount(profileID: profileID, scope: scope), 0,
                       "空の username で件数が 0 のままでない")
    }

    func testDeleteThenHasCredentialIsFalseAndReferenceIsNil() throws {
        let scope = try makeScope()
        let profileID = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-4".utf8)
        _ = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                               secret: &secret, scope: scope)
        XCTAssertTrue(KeychainCredentialStore.hasCredential(profileID: profileID, scope: scope))

        try KeychainCredentialStore.delete(profileID: profileID, scope: scope)

        XCTAssertFalse(KeychainCredentialStore.hasCredential(profileID: profileID, scope: scope))
        let ref = try KeychainCredentialStore.persistentReference(profileID: profileID, scope: scope)
        XCTAssertNil(ref)
    }

    // MARK: - Codex 第三者監査 round 2 指摘 2: delete は throws（status を無視しない）

    /// 存在しない項目の delete は throw しない（`errSecItemNotFound` は「既に無い」
    /// という望んだ終状態であり、失敗ではない）。
    func testDeletingANonExistentItemDoesNotThrow() throws {
        let scope = try makeScope()
        XCTAssertNoThrow(try KeychainCredentialStore.delete(profileID: UUID(), scope: scope))
    }

    /// store → delete → `credentialExists` が false（検証用 API は throw を
    /// 「無い」に読み替えない。ここでは delete が正常に消したので false になる）。
    func testStoreThenDeleteThenCredentialExistsIsFalse() throws {
        let scope = try makeScope()
        let profileID = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-exists".utf8)
        _ = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                               secret: &secret, scope: scope)
        XCTAssertTrue(try KeychainCredentialStore.credentialExists(profileID: profileID, scope: scope))

        try KeychainCredentialStore.delete(profileID: profileID, scope: scope)

        XCTAssertFalse(try KeychainCredentialStore.credentialExists(profileID: profileID, scope: scope))
    }

    /// delete 後の残存確認は「消したはずの store 側の実装」に依存しない。別の
    /// 一時キーチェーンで作った、この scope からは端から見えない項目に対する
    /// delete は「元から無い」と同じ `errSecItemNotFound` 扱いになり、throw しない。
    func testDeletingAnItemInvisibleToThisScopeIsTreatedAsNotFound() throws {
        let scope = try makeScope()
        let otherScope = try makeScope()
        let profileID = UUID()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-other".utf8)
        _ = try KeychainCredentialStore.store(profileID: profileID, username: "carol",
                                               secret: &secret, scope: otherScope)

        XCTAssertNoThrow(try KeychainCredentialStore.delete(profileID: profileID, scope: scope),
                         "他スコープの項目に対する delete が throw した（見えないだけで notFound のはず）")
        // 別スコープの項目自体は無事に残っている（この delete が消していないこと）。
        XCTAssertTrue(try KeychainCredentialStore.credentialExists(profileID: profileID, scope: otherScope))
    }

    func testCallerBufferIsZeroedAfterStore() throws {
        let scope = try makeScope()
        var secret = Array("synthetic-pw-DO-NOT-LEAK-5".utf8)

        _ = try KeychainCredentialStore.store(profileID: UUID(), username: "alice",
                                               secret: &secret, scope: scope)

        XCTAssertTrue(secret.allSatisfy { $0 == 0 }, "呼び出し側バッファがゼロ消去されていない")
    }

    func testDifferentProfilesWithTheSameUsernameAreIndependent() throws {
        let scope = try makeScope()
        let profileA = UUID()
        let profileB = UUID()

        var secretA = Array("synthetic-pw-DO-NOT-LEAK-A".utf8)
        let copyA = secretA
        var secretB = Array("synthetic-pw-DO-NOT-LEAK-B".utf8)
        let copyB = secretB

        let refA = try KeychainCredentialStore.store(profileID: profileA, username: "alice",
                                                      secret: &secretA, scope: scope)
        let refB = try KeychainCredentialStore.store(profileID: profileB, username: "alice",
                                                      secret: &secretB, scope: scope)

        let resolvedA = try KeychainCredentialStore.resolve(persistentReference: refA,
                                                             expectedUsername: "alice", scope: scope)
        let resolvedB = try KeychainCredentialStore.resolve(persistentReference: refB,
                                                             expectedUsername: "alice", scope: scope)

        XCTAssertEqual(resolvedA.secret, copyA)
        XCTAssertEqual(resolvedB.secret, copyB)
        XCTAssertNotEqual(resolvedA.secret, resolvedB.secret)

        try KeychainCredentialStore.delete(profileID: profileA, scope: scope)
        XCTAssertFalse(KeychainCredentialStore.hasCredential(profileID: profileA, scope: scope))
        XCTAssertTrue(KeychainCredentialStore.hasCredential(profileID: profileB, scope: scope),
                     "無関係な profileID の削除が別の項目まで消した")
    }

    func testProductionQueriesSelectDataProtectionAndDisableSynchronization() {
        // Inspect a synthetic scope, without reading or writing the real keychain.
        let scope = KeychainScope(keychain: nil, accessGroup: "TEST.shared")
        let query = scope.queryAttributes
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "TEST.shared")
        XCTAssertNil(query[kSecMatchSearchList as String])
    }

    func testTemporaryScopeNeverSelectsProductionStorage() throws {
        let query = try makeScope().queryAttributes
        XCTAssertNotNil(query[kSecMatchSearchList as String])
        XCTAssertNil(query[kSecUseDataProtectionKeychain as String])
        XCTAssertNil(query[kSecAttrAccessGroup as String])
    }

    // MARK: - 問い合わせ辞書の pin（計画 B WP16）
    //
    // ★ 本番 scope（`keychain == nil`）の辞書は一時キーチェーンを使うテストからは通らない。
    //   キーの集合を**完全一致**で固定し、本番だけで効く分岐（Data Protection・access group・
    //   同期フラグ・永続参照だけで引く形）の取りこぼしを検出する。実キーチェーンには触れない。

    private func keys(_ query: [String: Any]) -> Set<String> { Set(query.keys) }

    func testMatchQueryKeySetForProductionScopeIsPinnedExactly() {
        let id = UUID()
        let scope = KeychainScope(keychain: nil, accessGroup: "TEST.shared")
        let query = KeychainCredentialStore.matchQuery(profileID: id, scope: scope)
        XCTAssertEqual(keys(query), [
            kSecClass as String, kSecAttrService as String, kSecAttrAccount as String,
            kSecAttrAccessGroup as String, kSecUseDataProtectionKeychain as String,
            kSecAttrSynchronizable as String,
        ])
        XCTAssertEqual(query[kSecAttrService as String] as? String, KeychainCredentialStore.service)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, id.uuidString)
        XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "TEST.shared")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
    }

    func testMatchQueryKeySetForTemporaryScopeIsPinnedExactly() throws {
        let id = UUID()
        let scope = try makeScope()
        let query = KeychainCredentialStore.matchQuery(profileID: id, scope: scope)
        XCTAssertEqual(keys(query), [
            kSecClass as String, kSecAttrService as String, kSecAttrAccount as String,
            kSecMatchSearchList as String,
        ])
        // access group を持つ一時 scope でも（テストは使わないが）従来どおり access group が付く。
        let grouped = KeychainScope(keychain: scope.keychain, accessGroup: "TEST.shared")
        let groupedQuery = KeychainCredentialStore.matchQuery(profileID: id, scope: grouped)
        XCTAssertEqual(keys(groupedQuery), keys(query).union([kSecAttrAccessGroup as String]))
        XCTAssertEqual(groupedQuery[kSecAttrAccessGroup as String] as? String, "TEST.shared")
    }

    func testResolveQueriesKeySetsForProductionScopeArePinnedExactly() {
        let reference = Data([1, 2, 3, 4])
        let scope = KeychainScope(keychain: nil, accessGroup: "TEST.shared")
        let queries = KeychainCredentialStore.resolveQueries(reference: reference, scope: scope)
        // 1 段目（属性のみ）: 永続参照だけで引く。class / access group / 同期フラグは付けない
        //（永続参照は項目を一意に指す）。取り出すのは属性と、所属照合用の永続参照。
        XCTAssertEqual(keys(queries.attributes), [
            kSecValuePersistentRef as String, kSecReturnAttributes as String,
            kSecReturnPersistentRef as String, kSecUseDataProtectionKeychain as String,
        ])
        // 2 段目（秘密）: 同じく永続参照だけ。属性は要求しない。
        XCTAssertEqual(keys(queries.data), [
            kSecValuePersistentRef as String, kSecReturnData as String,
            kSecUseDataProtectionKeychain as String,
        ])
        XCTAssertEqual(queries.attributes[kSecValuePersistentRef as String] as? Data, reference)
        XCTAssertEqual(queries.data[kSecValuePersistentRef as String] as? Data, reference)
        XCTAssertEqual(queries.attributes[kSecReturnAttributes as String] as? Bool, true)
        XCTAssertEqual(queries.attributes[kSecReturnPersistentRef as String] as? Bool, true)
        XCTAssertEqual(queries.data[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(queries.attributes[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(queries.data[kSecUseDataProtectionKeychain as String] as? Bool, true)
        // 2 段目は秘密を取るが、1 段目は取らない（秘密を実体化するのは照合の後だけ）。
        XCTAssertNil(queries.attributes[kSecReturnData as String])
        XCTAssertNil(queries.data[kSecReturnAttributes as String])
    }

    func testResolveQueriesKeySetsForTemporaryScopeDifferOnlyInTheDocumentedKeys() throws {
        let reference = Data([1, 2, 3, 4])
        let scope = try makeScope()
        let queries = KeychainCredentialStore.resolveQueries(reference: reference, scope: scope)
        XCTAssertEqual(keys(queries.attributes), [
            kSecClass as String, kSecValuePersistentRef as String, kSecReturnAttributes as String,
            kSecReturnRef as String, kSecMatchSearchList as String,
        ])
        XCTAssertEqual(keys(queries.data), [
            kSecClass as String, kSecValuePersistentRef as String, kSecReturnData as String,
            kSecMatchSearchList as String,
        ])
        XCTAssertEqual(queries.attributes[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(queries.data[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(queries.attributes[kSecReturnRef as String] as? Bool, true)
        // access group を持つ一時 scope でも辞書は変わらない（access group は resolve では付けない）。
        let grouped = KeychainScope(keychain: scope.keychain, accessGroup: "TEST.shared")
        let groupedQueries = KeychainCredentialStore.resolveQueries(reference: reference, scope: grouped)
        XCTAssertEqual(keys(groupedQueries.attributes), keys(queries.attributes))
        XCTAssertEqual(keys(groupedQueries.data), keys(queries.data))

        // 本番との差分（文書化されたキーだけ）。
        let production = KeychainCredentialStore.resolveQueries(
            reference: reference, scope: KeychainScope(keychain: nil, accessGroup: "TEST.shared"))
        XCTAssertEqual(keys(queries.attributes).subtracting(keys(production.attributes)),
                       [kSecClass as String, kSecReturnRef as String, kSecMatchSearchList as String])
        XCTAssertEqual(keys(production.attributes).subtracting(keys(queries.attributes)),
                       [kSecReturnPersistentRef as String, kSecUseDataProtectionKeychain as String])
        XCTAssertEqual(keys(queries.data).subtracting(keys(production.data)),
                       [kSecClass as String, kSecMatchSearchList as String])
        XCTAssertEqual(keys(production.data).subtracting(keys(queries.data)),
                       [kSecUseDataProtectionKeychain as String])
    }

    // MARK: - Codex 第三者監査 指摘 2: delete → add ではなく update で置き換える
    //
    // ★ 旧実装は `SecItemDelete` してから `SecItemAdd` していたため、Add が失敗すると
    //   利用者の動いていたパスワードが先に消えていた。既存項目があるときは
    //   `SecItemUpdate` で置き換える（削除の窓を作らない）。

    /// 1 回目の永続参照は `SecItemUpdate` では変わらないはずだが、実装は取り直して
    /// 返す（§計画の決定）。2 回目の store 後もその参照が解決でき、新しい secret /
    /// username を返し、件数は 1 のままであること。
    func testUpdatingThePasswordKeepsTheExistingItemAndItsPersistentReference() throws {
        let scope = try makeScope()
        let profileID = UUID()

        var first = Array("synthetic-pw-DO-NOT-LEAK-update-1".utf8)
        let ref1 = try KeychainCredentialStore.store(profileID: profileID, username: "alice",
                                                      secret: &first, scope: scope)

        var second = Array("synthetic-pw-DO-NOT-LEAK-update-2".utf8)
        let secondCopy = second
        _ = try KeychainCredentialStore.store(profileID: profileID, username: "bob",
                                               secret: &second, scope: scope)

        // 1 回目の永続参照が 2 回目の store 後も解決できる。
        let resolved = try KeychainCredentialStore.resolve(persistentReference: ref1,
                                                            expectedUsername: "bob", scope: scope)
        XCTAssertEqual(resolved.username, "bob",
                       "1 回目の永続参照が新しい username を返していない")
        XCTAssertEqual(resolved.secret, secondCopy,
                       "1 回目の永続参照が新しい secret を返していない")

        XCTAssertEqual(try Self.matchCount(profileID: profileID, scope: scope), 1,
                       "update 後に同じ profileID の項目が重複している")
    }

    /// source-grep pin: `store(` 関数本文に `SecItemDelete` が現れないこと。
    /// 削除は `delete(profileID:)` だけが行う。
    func testStoreNeverDeletesBeforeTheReplacementIsWritten() throws {
        let code = try Self.strippedSource()
        guard let start = code.range(of: "public static func store(") else {
            return XCTFail("store( の実装を読めていない（pin が空振りする）")
        }
        let after = code[start.upperBound...]
        let stops = ["\n    public static func ", "\n    private static func ", "\n}"]
        let end = stops.compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        let body = String(after[..<end])

        XCTAssertFalse(body.isEmpty, "store( の本文が空（pin が空振りする）")
        XCTAssertFalse(body.contains("SecItemDelete"),
                       "store( の本文に SecItemDelete がある（Add 失敗時に既存パスワードが先に消える）")
    }

    /// 観測床のヘルパ: 同じ profileID の項目数を数える。値は読まない。
    private static func matchCount(profileID: UUID, scope: KeychainScope) throws -> Int {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainCredentialStore.service,
            kSecAttrAccount as String: profileID.uuidString,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        if let keychain = scope.keychain {
            query[kSecMatchSearchList as String] = [keychain] as CFArray
        }
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess else {
            throw KeychainCredentialError.status(status, operation: "SecItemCopyMatching(count)")
        }
        guard let array = out as? [[String: Any]] else { return 1 }
        return array.count
    }

    /// `KeychainCredentialStore.swift` を読み、行コメントを落として返す
    /// （source-grep pin 群の共通の走査対象）。
    private static func strippedSource() throws -> String {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPKeychain/KeychainCredentialStore.swift"), encoding: .utf8)
        XCTAssertTrue(src.contains("enum KeychainCredentialStore"),
                      "読み手の実装を読めていない（pin が空振りする）")
        return src.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
    }

    private static var repositoryRoot: URL {
        // Tests/SSTPKeychainTests/KeychainCredentialStoreTests.swift — このファイルは
        // Diagnostics のような 1 段深いサブディレクトリに置かれていない（WP1b で移動）ので
        // repo root までは 3 段（file -> SSTPKeychainTests -> Tests -> root）。
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
