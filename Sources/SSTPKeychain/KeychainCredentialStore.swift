// Production uses the Data Protection Keychain with an explicit shared access group.
// Legacy file keychains are used only by isolated unit tests, never as a fallback.
// Stage 1: signed storage validation; see docs/appstore-credential-implementation.md.

import Foundation
import SSTPCore
// SecKeychain (Security framework) は Sendable に準拠していない。SSTPCore は
// swiftLanguageMode v6 なので、そのままでは「Sendable 構造体が非 Sendable 型を
// 持つ」がエラーになる（実測）。KeychainScope.keychain は一時キーチェーンの
// テストからしか渡されない不透明参照で、複数スレッドから同時に書き換えない
// （読むだけで、値を受け取ったスコープを渡した先が同期的に使い切る）ので
// @preconcurrency で警告へ落とす。
@preconcurrency import Security

/// キーチェーン項目の scope。Data Protection Keychain（本番）か、テスト専用の一時キーチェーンか。
///
/// ★ SDK 化（iOS 対応）: 一時キーチェーン（`SecKeychain`）は macOS にしか無いので、
///   `keychain` と、それを受ける初期化子は `#if os(macOS)` の内側に置く。
///   iOS で使える初期化子は Data Protection Keychain 専用の `init(accessGroup:service:)` だけ。
/// ★ `service` はホストアプリから注入する（SDK に識別子を埋め込まない）。従来の
///   macOS 用初期化子と `.production` は既存項目を読み続けるため従来の service のまま。
public struct KeychainScope: Sendable {
    #if os(macOS)
    /// nil = 既定の検索リスト（production）。テストは一時キーチェーンを渡す。
    public var keychain: SecKeychain?
    #endif
    /// production は AppGroup.identifier。一時キーチェーンでは nil（F2）。
    public var accessGroup: String?
    /// 項目の `kSecAttrService`。
    public var service: String

    #if os(macOS)
    public init(keychain: SecKeychain?, accessGroup: String?,
                service: String = KeychainCredentialStore.service) {
        self.keychain = keychain
        self.accessGroup = accessGroup
        self.service = service
    }
    #endif

    /// Data Protection Keychain の scope（全プラットフォーム）。値の検証は呼び出し側の責任で、
    /// 外部入力から作るときは `init?(validatingAccessGroup:service:)` を使う。
    public init(accessGroup: String, service: String) {
        #if os(macOS)
        self.keychain = nil
        #endif
        self.accessGroup = accessGroup
        self.service = service
    }

    /// 空・空白だけの識別子を拒否する。空の access group は「既定の検索」へ広がるため。
    public init?(validatingAccessGroup accessGroup: String, service: String) {
        guard !accessGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !service.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.init(accessGroup: accessGroup, service: service)
    }

    /// Info.plist のキー（アプリと appex が同じ名前を使う）。値はビルド設定から展開する。
    public static let infoAccessGroupKey = "SSTPKeychainAccessGroup"
    public static let infoServiceKey = "SSTPKeychainService"

    /// 署名済みバンドルの Info.plist から作る。欠損・空・型違い・未展開の `$(…)` は nil（fail-closed）。
    /// ★ provider を継承させずに識別子を渡すための経路（継承は async 版の override で
    ///   lifecycle を迂回できるため採らない。監査 round 2）。
    public init?(infoDictionary: [String: Any]?) {
        guard let group = infoDictionary?[Self.infoAccessGroupKey] as? String,
              let service = infoDictionary?[Self.infoServiceKey] as? String,
              !group.contains("$("), !service.contains("$(") else { return nil }
        self.init(validatingAccessGroup: group, service: service)
    }

    /// provider の scope の決め方。両キーとも**無い**ときだけ `legacy`（macOS の既存配布物の値）へ倒す。
    /// 片方だけ・空・型違い・未展開の値は誤設定なので nil（接続しない）。
    public static func forProvider(infoDictionary: [String: Any]?, legacy: KeychainScope?) -> KeychainScope? {
        let info = infoDictionary ?? [:]
        if info[infoAccessGroupKey] == nil, info[infoServiceKey] == nil { return legacy }
        return KeychainScope(infoDictionary: info)
    }

    /// 既存の macOS アプリと appex が実際に使う scope。テストはこれを**一切使わない**。
    public static let production = KeychainScope(accessGroup: AppGroup.identifier,
                                                 service: KeychainCredentialStore.service)

    /// 一時キーチェーン（macOS のテスト専用）を指しているか。iOS では常に false。
    var usesTemporaryKeychain: Bool {
        #if os(macOS)
        return keychain != nil
        #else
        return false
        #endif
    }

    /// Production never falls back to the legacy file keychain. Explicit temporary
    /// keychains remain available solely for isolated, unsigned unit tests.
    var queryAttributes: [String: Any] {
        #if os(macOS)
        if let keychain {
            return [kSecMatchSearchList as String: [keychain] as CFArray]
        }
        #endif
        var attributes: [String: Any] = [
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup { attributes[kSecAttrAccessGroup as String] = accessGroup }
        return attributes
    }
}

public enum KeychainCredentialError: Error, Equatable {
    case notFound
    case empty
    case usernameMismatch(expectedLength: Int, foundLength: Int)
    case status(OSStatus, operation: String)
    case noPersistentReference
    /// `delete` が `SecItemDelete` を呼んだ後、再確認したら項目がまだ残っていた
    /// （Codex 第三者監査 round 2 指摘 2）。
    case notDeleted
}

extension KeychainCredentialError {
    /// ログ・画面に出してよい短い記述。**値（username・秘密・パス）は含まない**（case 名か OSStatus だけ）。
    public var caseName: String {
        switch self {
        case .notFound: return "notFound"
        case .empty: return "empty"
        case .usernameMismatch: return "usernameMismatch"
        case .status(let status, let operation): return "status(\(status),\(operation))"
        case .noPersistentReference: return "noPersistentReference"
        case .notDeleted: return "notDeleted"
        }
    }
}

public enum KeychainCredentialStore {

    /// 旧経路と同じサービス文字列。定義はここへ一本化する。
    public static let service = "com.ratrun.sstpclient.vpn"

    /// 同じプロファイルの旧世代からパスワードだけを再利用し、未使用の新世代へ保存する。
    /// 旧項目は変更・削除しない。呼び出し側が読み戻しと参照切替を確認してから退役させる。
    /// ユーザー名で検索せず UUID の正確な参照を使い、編集中の元のユーザーIDも照合する。
    public static func storeReusingPassword(from previousGeneration: UUID,
                                            expectedUsername: String,
                                            newGeneration: UUID, username: String,
                                            scope: KeychainScope) throws -> Data {
        guard previousGeneration != newGeneration else {
            throw KeychainCredentialError.status(errSecParam, operation: "reuseGeneration")
        }
        guard try !credentialExists(profileID: newGeneration, scope: scope) else {
            throw KeychainCredentialError.status(errSecDuplicateItem, operation: "reuseGeneration")
        }
        guard let reference = try persistentReference(profileID: previousGeneration, scope: scope) else {
            throw KeychainCredentialError.notFound
        }
        var resolved = try resolve(persistentReference: reference,
                                   expectedUsername: expectedUsername, scope: scope)
        defer { zeroize(&resolved.secret) }
        return try store(profileID: newGeneration, username: username,
                         secret: &resolved.secret, scope: scope)
    }

    /// profileID による検索クエリ。追加専用のキー（kSecValueData 等）は含まない。
    static func matchQuery(profileID: UUID, scope: KeychainScope) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: scope.service,
            kSecAttrAccount as String: profileID.uuidString,
        ]
        // 検索リスト（一時キーチェーン）と本番の Data Protection / 同期フラグ / access group は
        // `queryAttributes` が持つ。ここで二重に設定しない。
        query.merge(scope.queryAttributes) { _, scoped in scoped }
        // 一時キーチェーンの scope は access group を `queryAttributes` に載せない。
        // 従来どおり指定があれば付ける（本番では `queryAttributes` と同じ値）。
        if let accessGroup = scope.accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// 保存（無ければ追加、有れば**その場で更新**）して**永続参照**を返す。
    /// `secret` は呼び出し側が用意したバイト列。戻る前にゼロで潰す。
    ///
    /// ★ 既存項目は `SecItemDelete` → `SecItemAdd` ではなく `SecItemUpdate` で
    ///   置き換える（Codex 第三者監査 指摘 2）。delete → add だと、Add が
    ///   （容量・権限・一時的な OS 都合などで）失敗した瞬間に利用者の動いていた
    ///   パスワードが**先に**消えている。update は失敗しても既存項目が残る。
    public static func store(profileID: UUID, username: String, secret: inout [UInt8],
                              scope: KeychainScope) throws -> Data {
        // ★ 空の秘密はキーチェーンへ触れる前に拒否する
        //   （`testEmptySecretIsRejectedBeforeTouchingTheKeychain`）。
        guard !secret.isEmpty else {
            throw KeychainCredentialError.empty
        }
        defer { zeroize(&secret) }

        // ★ 空の username もキーチェーンへ触れる前に拒否する
        //   （`testStoreRejectsEmptyUsernameBeforeTouchingTheKeychain`）。
        guard !username.isEmpty else {
            throw KeychainCredentialError.empty
        }

        let payload = try CredentialPayload.encode(username: username, secret: secret)
        let query = matchQuery(profileID: profileID, scope: scope) as CFDictionary
        let existsStatus = SecItemCopyMatching(query, nil)
        switch existsStatus {
        case errSecSuccess:
            let update: [String: Any] = [
                kSecAttrGeneric as String: CredentialPayload.marker,
                kSecAttrLabel as String: "SSTP Client credential",
                kSecValueData as String: payload,
            ]
            let status = SecItemUpdate(query, update as CFDictionary)
            guard status == errSecSuccess else {
                throw KeychainCredentialError.status(status, operation: "SecItemUpdate")
            }
        case errSecItemNotFound:
            var add: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: scope.service,
                kSecAttrAccount as String: profileID.uuidString,
                kSecAttrGeneric as String: CredentialPayload.marker,
                kSecAttrLabel as String: "SSTP Client credential",
                kSecValueData as String: payload,
            ]
            if let accessGroup = scope.accessGroup {
                add[kSecAttrAccessGroup as String] = accessGroup
            }
            #if os(macOS)
            if let keychain = scope.keychain {
                add[kSecUseKeychain as String] = keychain
            } else {
                add.merge(scope.queryAttributes) { _, scoped in scoped }
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            #else
            add.merge(scope.queryAttributes) { _, scoped in scoped }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw KeychainCredentialError.status(status, operation: "SecItemAdd")
            }
        default:
            throw KeychainCredentialError.status(existsStatus, operation: "SecItemCopyMatching(exists)")
        }

        // ★ 参照は取り直す（Update は永続参照を変えないはずだが、取り直す方が確実 — 計画の決定）。
        guard let ref = try persistentReference(profileID: profileID, scope: scope) else {
            throw KeychainCredentialError.noPersistentReference
        }
        return ref
    }

    /// 既存項目の永続参照を取り直す。無ければ nil。
    public static func persistentReference(profileID: UUID, scope: KeychainScope) throws -> Data? {
        var query = matchQuery(profileID: profileID, scope: scope)
        query[kSecReturnPersistentRef as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw KeychainCredentialError.status(status, operation: "SecItemCopyMatching")
        }
        return out as? Data
    }

    /// 互換用。全エラーを不在へ潰すため、本番UIの表示・保存・削除判断には使わない。
    /// 現行の編集セッションは throwing な `credentialExists` で3状態を区別する。
    public static func hasCredential(profileID: UUID, scope: KeychainScope) -> Bool {
        (try? persistentReference(profileID: profileID, scope: scope))?.map { _ in true } ?? false
    }

    /// 検証用。`hasCredential` と違い、確認そのものが失敗したら throw する
    /// （fail-closed。エラーを「無い」に読み替えない）。
    public static func credentialExists(profileID: UUID, scope: KeychainScope) throws -> Bool {
        try persistentReference(profileID: profileID, scope: scope) != nil
    }

    /// 削除して、削除できたことを再確認する（Codex 第三者監査 round 2 指摘 2）。
    ///
    /// ★ 旧実装は `SecItemDelete` の戻り値をまるごと無視していた。呼び出し側
    ///   （`ProfileEditorSheet.deleteStoredPassword` / `SessionCoordinator
    ///   .removeSelectedProfile`）はそれを確認する手段が無く、削除失敗・確認不能を
    ///   「削除しました」と報告しうる形になっていた。
    /// - `SecItemDelete` の status が `errSecSuccess` / `errSecItemNotFound`
    ///   （どちらも「望んだ終状態: もう無い」）以外なら `.status` を throw する。
    /// - 削除後に `persistentReference` で再確認し、まだ見つかれば `.notDeleted`
    ///   を throw する。確認自体が throw したら、その throw をそのまま伝播する
    ///   （確認不能 = 失敗、fail-closed。「無い」と誤読しない）。
    public static func delete(profileID: UUID, scope: KeychainScope) throws {
        let status = SecItemDelete(matchQuery(profileID: profileID, scope: scope) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainCredentialError.status(status, operation: "SecItemDelete")
        }
        if try persistentReference(profileID: profileID, scope: scope) != nil {
            throw KeychainCredentialError.notDeleted
        }
    }

    /// `resolve` の 2 本の問い合わせ（1 段目 = 属性のみ、2 段目 = 秘密）を組み立てる**純粋関数**。
    /// キーチェーンには触れない。本番 scope の辞書は一時キーチェーンのテストからは通らないので、
    /// キーの集合を `KeychainCredentialStoreTests` が完全一致で固定する。
    ///
    /// ★ `kSecValuePersistentRef` は項目とその所属キーチェーンを一意に指すので、
    ///   `kSecMatchSearchList` はこのクエリ形では**効かない**（実測: 別キーチェーンの
    ///   search list を渡しても解決できてしまう）。だから scope が一時キーチェーンを
    ///   指すときは、解決できた項目の**実際の所属キーチェーン**を
    ///   `kSecReturnRef` + `SecKeychainItemCopyKeychain` で取り直し、
    ///   `scope.keychain` と一致するかを `resolve` が別途確かめる。
    static func resolveQueries(reference: Data, scope: KeychainScope)
        -> (attributes: [String: Any], data: [String: Any]) {
        var attributeQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecValuePersistentRef as String: reference,
            kSecReturnAttributes as String: true,
        ]
        if scope.usesTemporaryKeychain {
            attributeQuery[kSecReturnRef as String] = true
        }
        attributeQuery.merge(scope.queryAttributes) { _, scoped in scoped }
        // Persistent-reference queries must not carry a synchronizable filter.
        // The item is created non-synchronizable; its reference identifies it.
        attributeQuery.removeValue(forKey: kSecAttrSynchronizable as String)
        if !scope.usesTemporaryKeychain {
            attributeQuery.removeValue(forKey: kSecClass as String)
            attributeQuery.removeValue(forKey: kSecAttrAccessGroup as String)
            attributeQuery[kSecReturnPersistentRef as String] = true
        }

        var dataQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecValuePersistentRef as String: reference,
            kSecReturnData as String: true,
        ]
        dataQuery.merge(scope.queryAttributes) { _, scoped in scoped }
        dataQuery.removeValue(forKey: kSecAttrSynchronizable as String)
        if !scope.usesTemporaryKeychain {
            dataQuery.removeValue(forKey: kSecClass as String)
            dataQuery.removeValue(forKey: kSecAttrAccessGroup as String)
        }
        return (attributes: attributeQuery, data: dataQuery)
    }

    /// provider 用。username 不一致・不在・空は名指しの error。値はログに出さない。
    ///
    /// ★ 2 段クエリにする（audit 対応）: 1 段目は属性のみを取り、所属キーチェーンと
    ///   （pre-v2 項目なら）`kSecAttrGeneric` に入った username を照合する。所属違い・
    ///   pre-v2 項目の不一致はこの時点で throw する — 秘密は**一度もメモリに実体化しない**
    ///   （旧実装は取得した `Data` からコピーした `[UInt8]` だけをゼロ消去し、
    ///   `secretData` / `kSecValueData` 側の実体は残る見かけ倒しだった）。
    ///   v2 項目（`kSecAttrGeneric` が `CredentialPayload.marker`）は username が
    ///   payload の中にあるので、2 段目で `kSecReturnData` を取って decode した**後**に
    ///   照合する。不一致なら throw し秘密は呼び出し側へ返さないが、その `Data` はこの
    ///   関数の中で一度実体化している。`[UInt8](data)` に写した直後にその `Data` 変数を捨てる
    ///   （Security が返す `Data`（bridged NSData）は不変バッファでゼロ消去できないので、
    ///   寿命を最短にすることで露出面を減らす）。
    public static func resolve(persistentReference: Data, expectedUsername: String?,
                                scope: KeychainScope) throws -> (username: String, secret: [UInt8]) {
        // 1 段目: 属性のみ。kSecReturnData は要求しない（問い合わせの組み立ては
        // `resolveQueries`。`kSecMatchSearchList` が効かない理由もそこに書いてある）。
        let queries = resolveQueries(reference: persistentReference, scope: scope)
        let attributeQuery = queries.attributes

        var attributeOut: CFTypeRef?
        let attributeStatus = SecItemCopyMatching(attributeQuery as CFDictionary, &attributeOut)
        if attributeStatus == errSecItemNotFound {
            throw KeychainCredentialError.notFound
        }
        guard attributeStatus == errSecSuccess else {
            throw KeychainCredentialError.status(attributeStatus, operation: "SecItemCopyMatching(attributes)")
        }
        guard let attrs = attributeOut as? [String: Any] else {
            throw KeychainCredentialError.notFound
        }
        guard attrs[kSecAttrService as String] as? String == scope.service,
              let account = attrs[kSecAttrAccount as String] as? String,
              UUID(uuidString: account) != nil else {
            throw KeychainCredentialError.notFound
        }
        if !scope.usesTemporaryKeychain {
            guard attrs[kSecValuePersistentRef as String] as? Data == persistentReference else {
                throw KeychainCredentialError.status(errSecDecode, operation: "referenceIdentity")
            }
            guard attrs[kSecAttrAccessGroup as String] as? String == scope.accessGroup else {
                throw KeychainCredentialError.notFound
            }
        }

        #if os(macOS)
        if let expectedKeychain = scope.keychain {
            // `as? SecKeychainItem` は CoreFoundation ブリッジ型では「常に成功する」
            // 判定になり Swift コンパイラがエラーにする。だから実行時の CFTypeID を
            // 先に確かめてから確定させる（`kSecValueRef` に別の CF 型が入っていた
            // 場合でも force cast が絶対に落ちないことをここで保証する）。
            guard let itemAny = attrs[kSecValueRef as String] else {
                throw KeychainCredentialError.notFound
            }
            let itemRef = itemAny as CFTypeRef
            guard CFGetTypeID(itemRef) == SecKeychainItemGetTypeID() else {
                throw KeychainCredentialError.notFound
            }
            let item = itemAny as! SecKeychainItem
            var itemKeychain: SecKeychain?
            let keychainStatus = SecKeychainItemCopyKeychain(item, &itemKeychain)
            guard keychainStatus == errSecSuccess, let itemKeychain,
                  CFEqual(itemKeychain, expectedKeychain) else {
                // 別のキーチェーンにある項目。値には一度も触れず「無い」扱いにする
                // （scope をまたいだ資格情報の混線を検出可能にする）。
                throw KeychainCredentialError.notFound
            }
        }
        #endif

        let foundGeneric = attrs[kSecAttrGeneric as String] as? Data ?? Data()
        let expected = Data((expectedUsername ?? "").utf8)
        guard expectedUsername == nil || foundGeneric == CredentialPayload.marker || foundGeneric == expected else {
            // 不一致: 秘密はまだ一度もメモリに実体化していない（kSecReturnData を
            // 要求していない）ので、消去すべき実体が無い。
            throw KeychainCredentialError.usernameMismatch(expectedLength: expected.count,
                                                            foundLength: foundGeneric.count)
        }

        // 2 段目: username・所属キーチェーンの照合が済んだ項目についてだけ秘密を取る。
        let dataQuery = queries.data
        var dataOut: CFTypeRef?
        let dataStatus = SecItemCopyMatching(dataQuery as CFDictionary, &dataOut)
        if dataStatus == errSecItemNotFound {
            throw KeychainCredentialError.notFound
        }
        guard dataStatus == errSecSuccess else {
            throw KeychainCredentialError.status(dataStatus, operation: "SecItemCopyMatching(data)")
        }
        guard let secretData = dataOut as? Data else {
            throw KeychainCredentialError.notFound
        }
        // secretData は Security が返した bridged NSData で、ゼロ消去できない。
        // [UInt8] へ写した直後にこの関数を抜け、Data の寿命をここで終わらせる。
        if foundGeneric == CredentialPayload.marker {
            let payload = try CredentialPayload.decode(secretData)
            guard expectedUsername == nil || payload.username == expectedUsername else {
                throw KeychainCredentialError.usernameMismatch(expectedLength: expected.count,
                                                                foundLength: payload.username.utf8.count)
            }
            return (username: payload.username, secret: [UInt8](payload.password))
        }
        // Read-only compatibility with pre-v2 items. A subsequent explicit save
        // replaces the old username-bearing attributes; no automatic secret migration.
        return (username: String(decoding: foundGeneric, as: UTF8.self), secret: [UInt8](secretData))
    }
}
