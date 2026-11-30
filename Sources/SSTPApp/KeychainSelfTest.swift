// Signed Data Protection Keychain probe. Synthetic credentials only.
// PASS proves an in-process round trip and matching access group, not extension
// sharing or cross-user isolation. Those require the separate device gate.
//
// ★ docs/appstore-credential-implementation.md 2026-09-12「重要な訂正」:
//   複数項目が並存している状態での参照解決を、単一 decoy だけの自己検証では
//   検出できなかった（対象と異なる属性が返り usernameMismatch で停止した）。
//   ここでは対象 + decoy 2 件（同一 username・別 password）を常に並置し、
//   でたらめな参照・削除済み参照の拒否もあわせて検証する（V3 WP-6）。

import Foundation
import SSTPCore
import SSTPMacIdentity
@preconcurrency import Security
import SSTPKeychain

enum KeychainSelfTest {

    /// entitlement が無い/profile が無いときに Security が返す OSStatus。
    /// F3（`kSecUseDataProtectionKeychain` で −34018）と同種の「認可されていない」符号。
    private static let unauthorizedStatuses: Set<OSStatus> = [-34018, -25291]

    /// 合成の秘密（実パスワードではない）。往復の期待値でもある。段の側で複製して使う
    /// （`store` は渡された配列をゼロ消去するので、static の本体は変わらない）。
    static let syntheticSecret = Array("synthetic-pw-DO-NOT-LEAK-keychain-selftest".utf8)

    enum Outcome: Equatable {
        case passed
        case skipped(String)
        case failed(stage: String, status: OSStatus)
    }

    /// 認可されていない符号の SKIPPED（署名なし / profile なし）。段をまたいで同じ文言。
    private static let unsignedSkip = Outcome.skipped("unsigned or no profile")

    /// 段の失敗の分類（全段共通）。
    /// - `.status` が `unauthorizedStatuses` → SKIPPED（実失敗ではない）。
    /// - それ以外の `.status` → 段名に operation を足した FAILED と、その OSStatus。
    /// - `.notFound` → `notFoundStatus` を指定した段だけ `errSecItemNotFound`。指定が無ければ他の error と同じ。
    /// - その他 → 段名のまま status -1。
    /// 段ごとの個別の分類（`usernameMismatch` の長さ表示、bogus/deleted-reference の合格扱い）は呼び出し側に残す。
    static func classify(_ error: Error, stage: String, notFoundStatus: OSStatus? = nil) -> Outcome {
        switch error {
        case KeychainCredentialError.status(let status, operation: let op):
            if unauthorizedStatuses.contains(status) { return unsignedSkip }
            return .failed(stage: "\(stage)(\(op))", status: status)
        case KeychainCredentialError.notFound:
            if let notFoundStatus { return .failed(stage: stage, status: notFoundStatus) }
            return .failed(stage: stage, status: -1)
        default:
            return .failed(stage: stage, status: -1)
        }
    }

    /// 段の前提（decoy の永続参照取得）を読むための小さな中間結果。
    private enum RefFetch {
        case ref(Data)
        case outcome(Outcome)
    }

    static func run() -> Never {
        let profileID = UUID()
        // Keychain Access で見分けられるよう、本番の username とは違う形にする。
        let username = "selftest-\(profileID.uuidString)"
        var secret: [UInt8] = syntheticSecret

        // 同一 username・別 password の decoy を 2 件、対象と常に並置する
        // （docs 2026-09-12「重要な訂正」— 単一 decoy では複数項目下の誤りを
        // 検出できなかった）。
        let decoyID1 = UUID()
        let decoyID2 = UUID()
        var decoySecret1 = Array("synthetic-decoy-1-not-the-target".utf8)
        var decoySecret2 = Array("synthetic-decoy-2-not-the-target".utf8)

        // ★ setup 失敗でも**自分自身の decoy を必ず片付ける**（self-audit 指摘）。
        //   `store` は SecItemAdd が成功したあと `persistentReference` の取り直しで
        //   throw しうる（`.noPersistentReference` 等）。そのとき項目は既に本番の
        //   Data Protection Keychain に出来ていて、片付けなければ合成資格情報の
        //   孤児がランダム UUID の account で残り、後から本物と見分けられない。
        do {
            _ = try KeychainCredentialStore.store(profileID: decoyID1, username: username,
                                                   secret: &decoySecret1, scope: .production)
        } catch {
            do { try KeychainCredentialStore.delete(profileID: decoyID1, scope: .production) }
            catch { print("FAILED decoy-cleanup-unverified"); exit(1) }
            print("FAILED decoy1-setup")
            exit(1)
        }
        do {
            _ = try KeychainCredentialStore.store(profileID: decoyID2, username: username,
                                                   secret: &decoySecret2, scope: .production)
        } catch {
            var cleanupFailed = false
            for id in [decoyID1, decoyID2] {
                do { try KeychainCredentialStore.delete(profileID: id, scope: .production) }
                catch { cleanupFailed = true }
            }
            if cleanupFailed { print("FAILED decoy-cleanup-unverified"); exit(1) }
            print("FAILED decoy2-setup")
            exit(1)
        }

        let outcome = performStages(profileID: profileID, username: username, secret: &secret,
                                     decoyID1: decoyID1, decoyID2: decoyID2)

        // decoy1/decoy2 の後始末。performStages 内の deleted-reference 段が
        // decoyID2 を先に削除している場合もあるが、`delete` は
        // errSecItemNotFound を成功として扱うので冪等に呼び直せる。
        do {
            try KeychainCredentialStore.delete(profileID: decoyID1, scope: .production)
        } catch {
            try? KeychainCredentialStore.delete(profileID: decoyID2, scope: .production)
            try? KeychainCredentialStore.delete(profileID: profileID, scope: .production)
            print("FAILED decoy1-cleanup-unverified")
            exit(1)
        }
        do {
            try KeychainCredentialStore.delete(profileID: decoyID2, scope: .production)
        } catch {
            try? KeychainCredentialStore.delete(profileID: profileID, scope: .production)
            print("FAILED decoy2-cleanup-unverified")
            exit(1)
        }

        // ★ ここから先は無条件に実行する（前段の結果に関係なく必ず片付ける）。
        //
        // ★ Codex 第三者監査 round 2 指摘 2: `delete` 自体が throws になった。
        //   削除・残存確認は `KeychainCredentialStore.delete` の内部
        //   （`SecItemDelete` の status 確認 + `persistentReference` での
        //   再確認）へ一本化した。ここでは「delete が何を throw したか」だけを
        //   区別する: `.notDeleted`（削除後も項目が残っていた = 致命的な残存）と、
        //   それ以外（`SecItemDelete` 自体の失敗、または再確認そのものの失敗
        //   = 確認不能）を分ける。`hasCredential` は使わない
        //   （throw を「無い」に読み替える fail-open になるため）。
        do {
            try KeychainCredentialStore.delete(profileID: profileID, scope: .production)
        } catch KeychainCredentialError.notDeleted {
            // 項目が残っていることは outcome が何であれ致命的なので、他の結果より優先する。
            print("FAILED cleanup status=item-remained-after-delete")
            exit(1)
        } catch let KeychainCredentialError.status(status, operation: _) {
            print("FAILED cleanup-unverified status=\(status)")
            exit(1)
        } catch {
            print("FAILED cleanup-unverified status=\(error)")
            exit(1)
        }

        // ★ WP-6 点 6: throwing delete は内部で残存確認するが、対象・decoy 2 件が
        //   そろって片付いたことを別経路（fail-closed な `credentialExists`）でも
        //   再確認する。`hasCredential` は使わない（`try?` で握り潰す fail-open）。
        for (label, id) in [("target", profileID), ("decoy1", decoyID1), ("decoy2", decoyID2)] {
            do {
                let stillExists = try KeychainCredentialStore.credentialExists(profileID: id, scope: .production)
                guard stillExists == false else {
                    print("FAILED cleanup status=\(label)-still-exists-after-delete")
                    exit(1)
                }
            } catch {
                print("FAILED cleanup-unverified status=\(label)-recheck")
                exit(1)
            }
        }
        print("cleanup: status=0")

        switch outcome {
        case .passed:
            print("PASS")
            exit(0)
        case .skipped(let reason):
            print("SKIPPED (\(reason))")
            exit(3)
        case .failed(let stage, let status):
            print("FAILED \(stage) status=\(status)")
            exit(1)
        }
    }

    /// 署名済み Data Protection Keychain 上でも ID だけの変更が同じ秘密を使い、
    /// 元の項目を保持することを確認する。合成の新世代は失敗時も必ず削除する。
    private static func usernameOnlyUpdate(profileID: UUID, username: String) -> Outcome {
        let generation = UUID()
        let editedUsername = "edited-\(generation.uuidString)"
        var outcome: Outcome = .passed
        do {
            let access = KeychainEditorCredentialAccess()
            let restoredUsername = try access.username(generation: profileID)
            var entered: [UInt8] = []
            let newRef = try access.store(generation: generation, username: editedUsername,
                source: .stored(generation: profileID), originalUsername: restoredUsername,
                entered: &entered)
            try access.verify(reference: newRef, username: editedUsername)
            guard let oldRef = try KeychainCredentialStore.persistentReference(
                profileID: profileID, scope: .production) else {
                throw KeychainCredentialError.notFound
            }
            var updated = try KeychainCredentialStore.resolve(
                persistentReference: newRef, expectedUsername: editedUsername, scope: .production)
            defer { zeroize(&updated.secret) }
            var original = try KeychainCredentialStore.resolve(
                persistentReference: oldRef, expectedUsername: username, scope: .production)
            defer { zeroize(&original.secret) }
            guard newRef != oldRef, updated.username == editedUsername,
                  original.username == username,
                  updated.secret == syntheticSecret,
                  updated.secret == original.secret else {
                throw KeychainCredentialError.empty
            }
        } catch let KeychainCredentialError.status(status, operation: operation) {
            outcome = .failed(stage: "username-only-update(\(operation))", status: status)
        } catch KeychainCredentialError.notFound {
            outcome = .failed(stage: "username-only-update(notFound)", status: errSecItemNotFound)
        } catch KeychainCredentialError.usernameMismatch {
            outcome = .failed(stage: "username-only-update(usernameMismatch)", status: -1)
        } catch {
            outcome = .failed(stage: "username-only-update(validation)", status: -1)
        }
        do {
            try KeychainCredentialStore.delete(profileID: generation, scope: .production)
            guard try !KeychainCredentialStore.credentialExists(profileID: generation, scope: .production) else {
                return .failed(stage: "username-only-cleanup", status: -1)
            }
        } catch let KeychainCredentialError.status(status, operation: operation) {
            return .failed(stage: "username-only-cleanup(\(operation))", status: status)
        } catch {
            return .failed(stage: "username-only-cleanup(unverified)", status: -1)
        }
        if case .passed = outcome { print("username-only-update: status=0") }
        return outcome
    }

    /// decoy の永続参照を取り直す。見つからない/読めないのはこの段の失敗として
    /// 分類する（呼び出し側は `switch` で `Outcome` を早期 return するだけにする）。
    private static func fetchRequiredRef(profileID: UUID, stageLabel: String) -> RefFetch {
        do {
            guard let ref = try KeychainCredentialStore.persistentReference(profileID: profileID, scope: .production) else {
                return .outcome(.failed(stage: "\(stageLabel)-ref", status: errSecItemNotFound))
            }
            return .ref(ref)
        } catch {
            return .outcome(classify(error, stage: "\(stageLabel)-ref"))
        }
    }

    /// store → persistentReference → resolve → 三項目照合 → 不正参照 → 削除済み参照
    /// → accessGroup 検査。途中で失敗/SKIPPED になったらそこで止め、後続の段は実行しない
    /// （経路間フォールバックを書かないのと同じ理由: どの段が動いたかを曖昧にしない）。
    private static func performStages(profileID: UUID, username: String, secret: inout [UInt8],
                                       decoyID1: UUID, decoyID2: UUID) -> Outcome {
        // 1. store
        let persistentRef: Data
        do {
            persistentRef = try KeychainEditorCredentialAccess().store(
                generation: profileID, username: username, source: .entered,
                originalUsername: nil, entered: &secret)
        } catch {
            return classify(error, stage: "store")
        }
        print("store: status=0")

        // 2. persistentReference の再取得（store の返り値をそのまま使い回さず、
        //    独立に取り直して「本当に検索できる」ことを確かめる）。
        let refetched: Data?
        do {
            refetched = try KeychainCredentialStore.persistentReference(profileID: profileID, scope: .production)
        } catch {
            return classify(error, stage: "persistentReference")
        }
        guard let refetched, refetched == persistentRef else {
            return .failed(stage: "persistentReference", status: errSecItemNotFound)
        }
        print("persistentReference: status=0")

        // 3. resolve（username 一致）。
        var resolvedSecret: [UInt8]
        do {
            let resolved = try KeychainCredentialStore.resolve(persistentReference: refetched,
                                                                expectedUsername: username,
                                                                scope: .production)
            guard resolved.username == username else {
                return .failed(stage: "resolve", status: -1)
            }
            resolvedSecret = resolved.secret
        } catch KeychainCredentialError.usernameMismatch(let expectedLength, let foundLength) {
            return .failed(stage: "resolve(usernameMismatch expected.len=\(expectedLength) found.len=\(foundLength))", status: -1)
        } catch {
            return classify(error, stage: "resolve", notFoundStatus: errSecItemNotFound)
        }
        let matchesSynthetic = resolvedSecret == syntheticSecret
        zeroize(&resolvedSecret)
        guard matchesSynthetic else { return .failed(stage: "resolve(secretMismatch)", status: -1) }
        print("resolve: status=0")

        // 4. three-items: 対象 + decoy 2 件（同一 username・別 password）が
        //    並存している状態で、各参照が自分の秘密だけを返すことを 2 つの順序
        //    （通常順・逆順）で確認する。単一 decoy の自己検証では、対象と異なる
        //    属性が返っているのに一致と読んでしまう誤りを検出できなかった
        //    （docs 2026-09-12「重要な訂正」）。
        let decoy1RefFetch = fetchRequiredRef(profileID: decoyID1, stageLabel: "three-items(decoy1)")
        let decoy1Ref: Data
        switch decoy1RefFetch {
        case .ref(let r): decoy1Ref = r
        case .outcome(let o): return o
        }
        let decoy2RefFetch = fetchRequiredRef(profileID: decoyID2, stageLabel: "three-items(decoy2)")
        let decoy2Ref: Data
        switch decoy2RefFetch {
        case .ref(let r): decoy2Ref = r
        case .outcome(let o): return o
        }

        let targetExpected = syntheticSecret
        let decoy1Expected = Array("synthetic-decoy-1-not-the-target".utf8)
        let decoy2Expected = Array("synthetic-decoy-2-not-the-target".utf8)
        let orderA: [(label: String, ref: Data, expected: [UInt8])] = [
            (label: "target", ref: refetched, expected: targetExpected),
            (label: "decoy1", ref: decoy1Ref, expected: decoy1Expected),
            (label: "decoy2", ref: decoy2Ref, expected: decoy2Expected),
        ]
        let orderB: [(label: String, ref: Data, expected: [UInt8])] = Array(orderA.reversed())

        for order in [orderA, orderB] {
            for entry in order {
                do {
                    let resolved = try KeychainCredentialStore.resolve(persistentReference: entry.ref,
                                                                        expectedUsername: username,
                                                                        scope: .production)
                    guard resolved.username == username else {
                        return .failed(stage: "three-items(\(entry.label) username)", status: -1)
                    }
                    var got = resolved.secret
                    let matches = got == entry.expected
                    zeroize(&got)
                    guard matches else {
                        return .failed(stage: "three-items(\(entry.label) secret)", status: -1)
                    }
                } catch {
                    return classify(error, stage: "three-items(\(entry.label))",
                                    notFoundStatus: errSecItemNotFound)
                }
            }
        }
        print("three-items: status=0")

        switch usernameOnlyUpdate(profileID: profileID, username: username) {
        case .passed: break
        case let failure: return failure
        }

        // 5. bogus-reference: SecItemAdd/SecItemCopyMatching が一度も発行していない
        //    永続参照（128 バイト、SecItemAdd が発行する形とは無関係な内容）は
        //    `.notFound` か `.status` で失敗し、秘密を一切返さないこと。
        //    ★ `AppWholeTreePinTests.testAppHasNoRNGOrChallengeLiterals`（SDK 側は `MSCHAPv2AuthTests.testNoRNGOrChallengeLiteralsOutsideTests`）が
        //      Sources/ 中の注入不能な RNG（`.random(in:` 等）を禁止しているため、
        //      `UUID()`（この pin の明示的な除外対象）を 8 個連結してバイト列を作る。
        let bogusBytes = (0..<8).flatMap { _ in withUnsafeBytes(of: UUID().uuid) { Array($0) } }
        let bogusRef = Data(bogusBytes)
        do {
            _ = try KeychainCredentialStore.resolve(persistentReference: bogusRef,
                                                     expectedUsername: username,
                                                     scope: .production)
            return .failed(stage: "bogus-reference(unexpectedly resolved)", status: -1)
        } catch KeychainCredentialError.notFound {
            print("bogus-reference: status=0")
        } catch let KeychainCredentialError.status(status, operation: _) {
            if unauthorizedStatuses.contains(status) {
                return unsignedSkip
            }
            // 見出しの通り `.status` も「秘密を返さず失敗した」証拠として合格とする。
            print("bogus-reference: status=0")
        } catch {
            return .failed(stage: "bogus-reference(unexpected error type)", status: -1)
        }

        // 6. deleted-reference: decoy2 を削除した直後、その旧永続参照で resolve すると
        //    `.notFound` になること（削除後の参照が黙って別項目や残骸を指してしまわ
        //    ないことの確認）。
        do {
            try KeychainCredentialStore.delete(profileID: decoyID2, scope: .production)
        } catch {
            return classify(error, stage: "deleted-reference(delete)")
        }
        do {
            _ = try KeychainCredentialStore.resolve(persistentReference: decoy2Ref,
                                                     expectedUsername: username,
                                                     scope: .production)
            return .failed(stage: "deleted-reference(unexpectedly resolved)", status: -1)
        } catch KeychainCredentialError.notFound {
            print("deleted-reference: status=0")
        } catch {
            return classify(error, stage: "deleted-reference(resolve)")
        }

        // 7. kSecReturnAttributes で access group を確認する。
        //    `KeychainCredentialStore.resolve` は production scope（`scope.keychain == nil`）で
        //    access group の一致を照合するが、食い違えば notFound にするだけで、実際に項目へ
        //    付いた値は返さない。付いた値そのものを確かめるために、ここだけ生の
        //    SecItemCopyMatching を使う。
        let attrQuery: [String: Any] = [
            kSecUseDataProtectionKeychain as String: true,
            kSecValuePersistentRef as String: refetched,
            kSecReturnAttributes as String: true,
        ]
        var attrOut: CFTypeRef?
        let attrStatus = SecItemCopyMatching(attrQuery as CFDictionary, &attrOut)
        guard attrStatus == errSecSuccess else {
            if unauthorizedStatuses.contains(attrStatus) {
                return unsignedSkip
            }
            return .failed(stage: "accessGroup", status: attrStatus)
        }
        guard let attrs = attrOut as? [String: Any] else {
            return .failed(stage: "accessGroup", status: -1)
        }
        let foundAccessGroup = attrs[kSecAttrAccessGroup as String] as? String
        guard foundAccessGroup == AppGroup.identifier else {
            // F2 の向き: 署名/entitlement が無いと access group は黙って付かない
            // （status 0 のまま属性が無い/違う）。SecItemAdd 自体は成功しているので
            // ここでしか検出できない。
            return .skipped("no access group entitlement")
        }
        print("accessGroup: status=0")

        return .passed
    }
}
