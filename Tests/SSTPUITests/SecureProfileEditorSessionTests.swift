import Foundation
import XCTest
@testable import SSTPApp
import SSTPCore
import SSTPKeychain

/// 本番のeditor → journal → coordinator → profile storage → reconcilerを通す。
/// 差し替えるのは保存媒体と資格情報APIだけ。実Keychain/VPNには触れない。
final class EditorTestCredentials: EditorCredentialAccess, CredentialItemProbing, CredentialItemRemoving {
    struct Item { var username: String; var password: [UInt8] }
    struct Failure: Error {}
    var items: [UUID: Item] = [:]
    var failExists = false
    var failUsername = false
    var failStore = false
    var failVerify = false
    var failDelete: Set<UUID> = []
    /// 世代 ID を知らないまま「破棄そのものが失敗する」を注入する
    /// （新世代の UUID は `commit` の中で作られるのでテストからは名指しできない）。
    var failEveryDelete = false
    /// store 失敗の**直後から** `exists` が throw する（保存失敗後の再確認が確認不能になる形）。
    var failExistsAfterStoreFailure = false
    var deleted: [UUID] = []
    var sources: [SecureProfileCommit.PasswordSource] = []

    func username(generation: UUID) throws -> String? {
        if failUsername { throw Failure() }
        return items[generation]?.username
    }
    func exists(generation: UUID) throws -> Bool {
        if failExists { throw Failure() }
        return items[generation] != nil
    }
    func exists(profileID: UUID) throws -> Bool { try exists(generation: profileID) }
    func store(generation: UUID, username: String,
               source: SecureProfileCommit.PasswordSource, originalUsername: String?,
               entered: inout [UInt8]) throws -> Data {
        defer { for i in entered.indices { entered[i] = 0 } }
        sources.append(source)
        if failStore {
            if failExistsAfterStoreFailure { failExists = true }
            throw Failure()
        }
        let secret: [UInt8]
        switch source {
        case .entered:
            // ★ 本番と同じ拒否（`KeychainCredentialStore.store` は空の秘密を
            //   キーチェーンへ触れる前に `.empty` で弾く）。fake を本番より緩く
            //   すると、空を通してしまう実装が緑のままになる。
            guard !entered.isEmpty else { throw KeychainCredentialError.empty }
            secret = entered
        case .stored(let old):
            guard let item = items[old], item.username == originalUsername else { throw Failure() }
            secret = item.password
        }
        // ★ 本番と同じ拒否（空 username も同じく触れる前に `.empty`）。
        //   これが無いと F7-01（空のユーザーID でロックされる）の再現ができない。
        guard !username.isEmpty else { throw KeychainCredentialError.empty }
        items[generation] = Item(username: username, password: secret)
        return Data(generation.uuidString.utf8)
    }
    func verify(reference: Data, username: String) throws {
        if failVerify { throw Failure() }
        guard let id = UUID(uuidString: String(decoding: reference, as: UTF8.self)),
              items[id]?.username == username else { throw Failure() }
    }
    func delete(generation: UUID) throws {
        if failEveryDelete || failDelete.contains(generation) { throw Failure() }
        deleted.append(generation)
        items[generation] = nil
    }
}

@MainActor
private final class EditorFaultStorage: ProfileStorage {
    enum Fault { case none, dropWrite, landedReadOnceFails, landedReadAlwaysFails, landedCorruptRead }
    struct Failure: Error {}
    var data: Data?
    var fault: Fault = .none
    var failingReads = 0
    var corruptReads = false
    var writeCount = 0
    init(_ data: Data) { self.data = data }
    func read() throws -> Data? {
        if failingReads > 0 { failingReads -= 1; throw Failure() }
        if corruptReads { return Data([0xFF]) }
        return data
    }
    func write(_ data: Data) {
        writeCount += 1
        if fault == .dropWrite { return }
        self.data = data
        if fault == .landedReadOnceFails { failingReads = 1 }
        if fault == .landedReadAlwaysFails { failingReads = 100 }
        if fault == .landedCorruptRead { corruptReads = true }
    }
}

/// ジャーナルへ 1 行も書けない口。`JournaledSecureCommit` は `preparing` の記録に
/// 失敗したら**新世代を作らない**（fail-closed）ので、この口では何も残らない。
@MainActor
private final class BlockedJournal: CredentialJournalWriting {
    struct Failure: Error {}
    var noted: [String] = []
    var reconciled = 0
    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws {
        throw Failure()
    }
    func forget(profile: UUID, generation: UUID) throws {}
    func noteJournalFailure(_ message: String) { noted.append(message) }
    func reconcileAfterCommit() { reconciled += 1 }
}

@MainActor
final class SecureProfileEditorSessionTests: XCTestCase {
    @MainActor private struct Harness {
        let old: UUID
        let storage: EditorFaultStorage
        let profiles: ProfileStoreObject
        let credentials: EditorTestCredentials
        let integrity: CredentialIntegrityModel
        let coordinator: SessionCoordinator
        func open() throws -> (SecureProfileEditorSession, ProfileDraft) {
            let editor = SecureProfileEditorSession(credentials: credentials)
            var draft: ProfileDraft? = ProfileDraft(editing: try XCTUnwrap(profiles.selected))
            editor.begin(draft: &draft, packaging: .appex)
            return (editor, try XCTUnwrap(draft))
        }
        func save(_ editor: SecureProfileEditorSession, _ draft: ProfileDraft,
                  _ password: inout String,
                  journal: CredentialJournalWriting? = nil) throws -> Bool {
            editor.commit(profile: try draft.validated(), isNew: draft.isNew,
                          password: &password, journal: journal ?? integrity,
                          publish: { try coordinator.commitProfile($0) })
        }
    }

    private func makeHarness() throws -> Harness {
        let old = UUID()
        let profile = try ConnectionProfile.make(name: "synthetic", host: "vpn.example", port: 443,
                                                  sni: "", username: "original-user", credentialID: old)
        var set = ProfileSet()
        try set.upsert(profile)
        let storage = EditorFaultStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false, packaging: .appex)
        let credentials = EditorTestCredentials()
        credentials.items[old] = .init(username: "original-user", password: Array("synthetic-old-password".utf8))
        let integrity = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: InMemoryProfileStorage()),
            probe: credentials, remover: credentials)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                             credentialRemover: credentials)
        return Harness(old: old, storage: storage, profiles: profiles, credentials: credentials,
                       integrity: integrity, coordinator: coordinator)
    }

    func testEmptyUsernameThenBlankRetryDoesNotAcceptOldPassword() throws {
        let h = try makeHarness()
        let (editor, original) = try h.open()
        var draft = original
        draft.username = ""
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(password.isEmpty)
        XCTAssertFalse(editor.mustReopen)
        XCTAssertEqual(h.storage.writeCount, 0)

        draft.username = original.username
        for _ in 0..<2 {
            XCTAssertFalse(try h.save(editor, draft, &password))
            XCTAssertEqual(h.storage.writeCount, 0)
            XCTAssertTrue(editor.error?.contains("先に入力したパスワードは保存されていません") == true)
        }
        XCTAssertEqual(h.credentials.items[h.old]?.password, Array("synthetic-old-password".utf8))
        password = "synthetic-new-password"
        XCTAssertTrue(try h.save(editor, draft, &password), "再入力すれば同じ画面で保存できる")
        let current = try XCTUnwrap(h.profiles.selected?.credentialID)
        XCTAssertEqual(h.credentials.items[current]?.password, Array("synthetic-new-password".utf8))
        XCTAssertTrue(password.isEmpty)
    }

    func testExistenceFailureThenBlankRetryDoesNotAcceptOldPassword() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.failExists = true
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(password.isEmpty)
        XCTAssertEqual(editor.availability, .unverified)
        h.credentials.failExists = false
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(h.storage.writeCount, 0)
        password = "synthetic-new-password"
        XCTAssertTrue(try h.save(editor, draft, &password))
        let current = try XCTUnwrap(h.profiles.selected?.credentialID)
        XCTAssertEqual(h.credentials.items[current]?.password, Array("synthetic-new-password".utf8))
    }

    func testLandedWriteReadbackFailureThenSameSheetRetryNeverPublishesDeletedOldReference() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.storage.fault = .landedReadOnceFails
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(password.isEmpty)
        XCTAssertTrue(editor.mustReopen)
        let current = try XCTUnwrap(h.profiles.selected?.credentialID)
        XCTAssertNotEqual(current, h.old)
        XCTAssertNil(h.credentials.items[h.old], "実際のreconcilerが旧世代を退役させる条件を通す")
        XCTAssertTrue(h.integrity.entries.isEmpty)

        let writes = h.storage.writeCount
        XCTAssertFalse(try h.save(editor, draft, &password))
        editor.delete(try draft.validated())
        editor.refresh(try draft.validated())
        var sameDraft: ProfileDraft? = draft
        XCTAssertFalse(editor.begin(draft: &sameDraft, packaging: .appex))
        XCTAssertTrue(editor.mustReopen)
        XCTAssertEqual(h.storage.writeCount, writes)
        XCTAssertEqual(try h.profiles.persistedProfiles().first?.credentialID, current)
        XCTAssertNotNil(h.credentials.items[current])

        h.storage.fault = .none
        let (reopened, fresh) = try h.open()
        XCTAssertEqual(fresh.credentialID, current)
        XCTAssertTrue(try h.save(reopened, fresh, &password))
        XCTAssertEqual(h.credentials.items[current]?.password, Array("synthetic-new-password".utf8))
    }

    func testDroppedWriteReloadsOldDiskStateAndOrphanDeletionCannotBreakSelectedProfile() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.storage.fault = .dropWrite
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(h.profiles.selected?.credentialID, h.old)
        XCTAssertEqual(try h.profiles.persistedProfiles().first?.credentialID, h.old)
        let orphan = try XCTUnwrap(h.integrity.entries.first)
        XCTAssertEqual(orphan.state, .orphanSuspected)
        h.integrity.deleteOrphan(orphan)
        XCTAssertNotNil(h.credentials.items[h.old])
        XCTAssertNil(h.credentials.items[orphan.generation])
        let writes = h.storage.writeCount
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(h.storage.writeCount, writes)
        h.storage.fault = .none
        let (reopened, fresh) = try h.open()
        XCTAssertEqual(fresh.credentialID, h.old)
        password = "synthetic-new-password"
        XCTAssertTrue(try h.save(reopened, fresh, &password))
        XCTAssertNotEqual(h.profiles.selected?.credentialID, h.old)
    }

    func testUnreadableOrCorruptResultBlocksStoreMutationsUntilRestartReadsActualDisk() throws {
        for fault in [EditorFaultStorage.Fault.landedReadAlwaysFails, .landedCorruptRead] {
            let h = try makeHarness()
            let (editor, draft) = try h.open()
            h.storage.fault = fault
            var password = "synthetic-new-password"
            XCTAssertFalse(try h.save(editor, draft, &password))
            XCTAssertTrue(h.profiles.hasUnverifiedWrite)
            XCTAssertTrue(h.profiles.isReadOnly)
            XCTAssertNil(h.profiles.selected)
            XCTAssertEqual(h.credentials.items.count, 2, "確認不能なら両世代を保持する")
            XCTAssertTrue(h.credentials.deleted.isEmpty)
            let writes = h.storage.writeCount
            XCTAssertThrowsError(try h.profiles.save(try draft.validated()))
            XCTAssertFalse(h.profiles.remove(id: draft.id))
            XCTAssertFalse(h.profiles.select(id: draft.id))
            XCTAssertEqual(h.storage.writeCount, writes)
            h.coordinator.beginAddingProfile()
            h.coordinator.beginEditingSelectedProfile()
            XCTAssertNil(h.coordinator.editingProfile)
            XCTAssertNotNil(h.coordinator.profileError)
            h.storage.failingReads = 0
            h.storage.corruptReads = false
            h.storage.fault = .none
            let restarted = ProfileStoreObject(storage: h.storage, seedIfEmpty: false, packaging: .appex)
            XCTAssertFalse(restarted.isReadOnly)
            XCTAssertNotEqual(restarted.selected?.credentialID, h.old)
        }
    }

    func testPreparationFailureThenBlankRetryCannotSilentlyKeepTheOldPassword() throws {
        for failsAtStore in [false, true] {
            let h = try makeHarness()
            let (editor, draft) = try h.open()
            h.credentials.failStore = failsAtStore
            h.credentials.failVerify = !failsAtStore
            var password = "synthetic-new-password"
            XCTAssertFalse(try h.save(editor, draft, &password))
            // ★ F7-01(b): 新世代を破棄できた失敗では**何も変更・公開していない**ので
            //   画面を閉じ込めない（V8 WP-1 で `lock` から通常エラーへ変更）。
            //   閉じ込めない代わりに、下の「空欄での押し直し」が旧パスワードを
            //   黙って確定させないことを同じテストで固定し続ける。
            XCTAssertFalse(editor.mustReopen)
            XCTAssertNotNil(editor.error)
            XCTAssertTrue(password.isEmpty)
            XCTAssertFalse(try h.save(editor, draft, &password))
            XCTAssertEqual(h.storage.writeCount, 0)
            XCTAssertEqual(h.profiles.selected?.credentialID, h.old)
        }
    }

    /// F7-01(a): 新形式の項目が消えていると draft のユーザーID は空のまま
    /// （名前はキーチェーン側にしか無い）。そこへパスワードだけ入れて保存したとき、
    /// 「保存・検証できませんでした」でロックせず、**空欄の欄を名指し**する。
    func testAnEmptyUsernameIsNamedBeforeTouchingTheKeychainAndDoesNotLockTheSheet() throws {
        let h = try makeHarness()
        let gone = UUID()
        let editor = SecureProfileEditorSession(credentials: h.credentials)
        var draft: ProfileDraft? = ProfileDraft(editing: try ConnectionProfile.make(
            name: "new-format", host: "second.example", port: 443, sni: "",
            username: "", credentialID: gone))
        editor.begin(draft: &draft, packaging: .appex)
        XCTAssertEqual(draft?.username, "", "項目が無いので復元できる名前が無い")
        XCTAssertEqual(editor.availability, .missing)

        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, XCTUnwrap(draft), &password))
        XCTAssertFalse(editor.mustReopen, "何も変更していないのに閉じ込めている")
        XCTAssertTrue(h.credentials.sources.isEmpty, "空のユーザーID でキーチェーンを触っている")
        XCTAssertEqual(h.storage.writeCount, 0)
        let shown = try XCTUnwrap(editor.error)
        XCTAssertTrue(shown.contains("ユーザーID"), "空欄の欄を名指ししていない: \(shown)")
        XCTAssertFalse(shown.contains("閉じて接続先を開き直してください"),
                       "ロック文が出ている: \(shown)")

        // 「戻る」でユーザーID を入れ直せば、同じ画面のまま保存できる。
        draft?.username = "restored-user"
        password = "synthetic-new-password"
        XCTAssertTrue(try h.save(editor, XCTUnwrap(draft), &password))
        let saved = try XCTUnwrap(h.profiles.profileSet.profiles
            .first(where: { $0.id == draft?.id })?.credentialID)
        XCTAssertEqual(h.credentials.items[saved]?.username, "restored-user")
        XCTAssertEqual(h.credentials.items[saved]?.password,
                       Array("synthetic-new-password".utf8))
    }

    /// F7-01(b): 新世代の作成・検証に失敗し、その新世代を**破棄できた**ときは
    /// 何も変わっていない。画面はそのまま使えるが、空欄で押し直しても
    /// 「入力したはずのパスワード」を旧世代のまま確定させない。
    func testAPreparationFailureKeepsTheSheetUsableAndOnlyAcceptsAReEnteredPassword() throws {
        for failsAtStore in [false, true] {
            let h = try makeHarness()
            let (editor, draft) = try h.open()
            h.credentials.failStore = failsAtStore
            h.credentials.failVerify = !failsAtStore
            var password = "synthetic-new-password"
            XCTAssertFalse(try h.save(editor, draft, &password))
            XCTAssertFalse(editor.mustReopen)
            XCTAssertEqual(editor.error, "資格情報を保存・検証できませんでした。")

            XCTAssertFalse(try h.save(editor, draft, &password),
                           "空欄の押し直しが旧パスワードのまま「保存できた」になっている")
            XCTAssertEqual(h.storage.writeCount, 0)
            XCTAssertEqual(h.profiles.selected?.credentialID, h.old)

            h.credentials.failStore = false
            h.credentials.failVerify = false
            password = "synthetic-new-password"
            XCTAssertTrue(try h.save(editor, draft, &password),
                          "同じ画面で入力し直して復帰できない")
            let current = try XCTUnwrap(h.profiles.selected?.credentialID)
            XCTAssertNotEqual(current, h.old)
            XCTAssertEqual(h.credentials.items[current]?.password,
                           Array("synthetic-new-password".utf8))
        }
    }

    /// self-audit（V8 WP-1）指摘: 破棄成功の失敗後に `refresh` が確認不能になった
    /// ときは、汎用文で上書きせず「確認できる状態で開き直す」案内を残す
    /// （以後の保存は `unverified` で必ず止まるのに、その理由と出口が見えない）。
    func testAnUnverifiableRecheckAfterAPreparationFailureKeepsTheReopenGuidance() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.failStore = true
        h.credentials.failExistsAfterStoreFailure = true
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertFalse(editor.mustReopen, "何も残っていない失敗で閉じ込めている")
        XCTAssertEqual(editor.availability, .unverified)
        let shown = try XCTUnwrap(editor.error)
        XCTAssertTrue(shown.contains("開き直して"), "確認不能の出口を案内していない: \(shown)")
        XCTAssertEqual(h.storage.writeCount, 0)
    }

    /// self-audit（V8 WP-1）指摘: 削除で保存済みが無くなった後の空欄保存は
    /// 「パスワードを再入力」の通常案内になる（「先に入力したパスワードは保存されて
    /// いません」という、もう当てはまらない文言を出し続けない）。
    func testDeletingAfterAnUnsavedEntryResetsTheRetryMessage() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.failStore = true
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        h.credentials.failStore = false
        editor.delete(try draft.validated())
        XCTAssertEqual(editor.availability, .missing)
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(editor.error, SecureCommitPlan.passwordRequiredReason)
        XCTAssertEqual(h.storage.writeCount, 0)
    }

    /// F7-01(b) の対: 破棄そのものを確認できなかったときは**残ったかもしれない項目**が
    /// あるので、従来どおりロックする（既存の規律を固定する）。
    func testAFailedCleanupOfTheNewGenerationStillLocksTheSheet() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.failStore = true
        h.credentials.failEveryDelete = true
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(editor.mustReopen, "破棄を確認できていないのに閉じ込めていない")
        XCTAssertEqual(editor.availability, .unverified)
        let shown = try XCTUnwrap(editor.error)
        XCTAssertTrue(shown.contains("未使用項目の削除を確認できませんでした"), shown)
        XCTAssertTrue(shown.contains("閉じて接続先を開き直してください"), shown)
        XCTAssertEqual(h.storage.writeCount, 0)
        XCTAssertEqual(h.profiles.selected?.credentialID, h.old)
    }

    /// F7-01(b): ジャーナルへ書けないときは新世代を**作る前に**止まる（fail-closed）。
    /// 何も残らないので閉じ込めず、記録できる口へ戻れば同じ画面から復帰できる。
    func testAJournalThatCannotRecordStopsTheWriteWithoutLockingTheSheet() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        let blocked = BlockedJournal()
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password, journal: blocked))
        XCTAssertFalse(editor.mustReopen)
        XCTAssertEqual(editor.error,
                       "資格情報の記録を保存できなかったため、保存を中止しました。")
        XCTAssertTrue(h.credentials.sources.isEmpty, "記録できないのに保存へ進んでいる")
        XCTAssertEqual(h.credentials.items.count, 1, "新世代を作っている")
        XCTAssertEqual(h.storage.writeCount, 0)

        password = "synthetic-new-password"
        XCTAssertTrue(try h.save(editor, draft, &password))
        let current = try XCTUnwrap(h.profiles.selected?.credentialID)
        XCTAssertEqual(h.credentials.items[current]?.password,
                       Array("synthetic-new-password".utf8))
    }

    /// V6-04 残り: 提示中のシートの draft が別の接続先へ差し替わった状態での保存は
    /// **古い画面の状態**なので受け付けない（キーチェーンも保存媒体も触らない）。
    func testCommittingADifferentProfileLocksTheEditorWithoutTouchingStorage() throws {
        let h = try makeHarness()
        let (editor, _) = try h.open()
        let other = try ConnectionProfile.make(name: "other", host: "other.example", port: 443,
                                               sni: "", username: "other-user")
        var password = "synthetic-new-password"
        XCTAssertFalse(editor.commit(profile: other, isNew: false, password: &password,
                                     journal: h.integrity,
                                     publish: { _ in XCTFail("別 id の保存を公開している") }))
        XCTAssertTrue(editor.mustReopen)
        XCTAssertTrue(password.isEmpty, "受け付けない入力を画面に残している")
        XCTAssertTrue(h.credentials.sources.isEmpty)
        XCTAssertEqual(h.storage.writeCount, 0)
        XCTAssertEqual(h.profiles.selected?.credentialID, h.old)
    }

    /// F7-05(c): ロック中の同じ id での `begin` 再呼び出しはロックを保ち、draft も
    /// 書き換えない（設定画面の「パスワードを再入力」が提示中のシートへ来る経路）。
    /// 別 id へ差し替わったときだけ、その接続先の状態から取り直す。
    func testBeginningAgainWithTheSameIdKeepsTheFailureLockAndLeavesTheDraftAlone() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.failStore = true
        h.credentials.failEveryDelete = true
        var password = "synthetic-new-password"
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(editor.mustReopen)
        let locked = try XCTUnwrap(editor.error)

        var same: ProfileDraft? = draft
        same?.username = "typed-but-unsaved"
        XCTAssertFalse(editor.begin(draft: &same, packaging: .appex))
        XCTAssertTrue(editor.mustReopen, "同じ画面の再入場でロックが解けている")
        XCTAssertEqual(editor.availability, .unverified)
        XCTAssertEqual(editor.error, locked)
        XCTAssertEqual(same?.username, "typed-but-unsaved", "begin が draft を書き換えている")

        var other: ProfileDraft? = ProfileDraft(editing: try ConnectionProfile.make(
            name: "second", host: "other.example", port: 443, sni: "",
            username: "", credentialID: h.old))
        XCTAssertTrue(editor.begin(draft: &other, packaging: .appex))
        XCTAssertFalse(editor.mustReopen)
        XCTAssertEqual(other?.username, "original-user")
    }

    func testExistenceFailureIsUnverifiedAndCannotSaveEvenWithStalePresentState() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        XCTAssertEqual(editor.availability, .present)
        h.credentials.failExists = true
        var password = ""
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(editor.availability, .unverified)
        XCTAssertEqual(h.storage.writeCount, 0)
        XCTAssertTrue(h.credentials.sources.isEmpty)
        XCTAssertNotNil(editor.error)
    }

    func testDeletedCredentialIsRecheckedBeforeAnUnchangedSave() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.items[h.old] = nil
        var password = ""
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(editor.availability, .missing)
        XCTAssertEqual(h.storage.writeCount, 0)
    }

    func testUsernameOnlyUpdateAndReopenUseTheNewIdentityWithTheOriginalPassword() throws {
        let h = try makeHarness()
        let (editor, original) = try h.open()
        var draft = original
        draft.username = "edited-user"
        var password = ""
        XCTAssertTrue(try h.save(editor, draft, &password))
        XCTAssertEqual(h.credentials.sources, [.stored(generation: h.old)])
        let current = try XCTUnwrap(h.profiles.selected?.credentialID)
        XCTAssertEqual(h.credentials.items[current]?.username, "edited-user")
        XCTAssertEqual(h.credentials.items[current]?.password, Array("synthetic-old-password".utf8))
        XCTAssertFalse(String(decoding: try XCTUnwrap(h.storage.data), as: UTF8.self).contains("edited-user"))
        let (reopened, fresh) = try h.open()
        XCTAssertEqual(fresh.username, "edited-user")
        XCTAssertEqual(reopened.originalUsername, "edited-user")
        XCTAssertEqual(fresh.credentialID, current)
    }

    func testRetirementFailureLocksStaleDraftAndReopenUsesPublishedGeneration() throws {
        let h = try makeHarness()
        let (editor, original) = try h.open()
        var draft = original
        draft.username = "edited-user"
        h.credentials.failDelete.insert(h.old)
        var password = ""
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(editor.mustReopen)
        XCTAssertEqual(editor.originalUsername, "edited-user")
        let current = try XCTUnwrap(h.profiles.selected?.credentialID)
        XCTAssertNotEqual(current, h.old)
        let writes = h.storage.writeCount
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertEqual(h.storage.writeCount, writes)
        let (_, reopened) = try h.open()
        XCTAssertEqual(reopened.credentialID, current)
        XCTAssertEqual(reopened.username, "edited-user")
    }

    func testChangingTheEditedProfileRestoresItsOwnUsernameAndMissingReferenceIsExplicit() throws {
        let h = try makeHarness()
        let (editor, _) = try h.open()
        let other = UUID()
        h.credentials.items[other] = .init(username: "second-user", password: [1, 2, 3])
        var draft: ProfileDraft? = ProfileDraft(editing: try ConnectionProfile.make(
            name: "second", host: "other.example", port: 443, sni: "", username: "", credentialID: other))
        XCTAssertTrue(editor.begin(draft: &draft, packaging: .appex))
        XCTAssertEqual(draft?.username, "second-user")
        XCTAssertEqual(editor.originalUsername, "second-user")
        var missing: ProfileDraft? = ProfileDraft(editing: try ConnectionProfile.make(
            name: "missing", host: "missing.example", port: 443, sni: "", username: "", credentialID: UUID()))
        XCTAssertTrue(editor.begin(draft: &missing, packaging: .appex))
        XCTAssertEqual(editor.availability, .missing)
        XCTAssertNil(editor.originalUsername)
        XCTAssertNotNil(editor.error)
    }

    func testUnchangedSaveFailureAlsoLocksTheEditor() throws {
        let h = try makeHarness()
        let (editor, original) = try h.open()
        var draft = original
        draft.name = "renamed"
        h.storage.fault = .dropWrite
        var password = ""
        XCTAssertFalse(try h.save(editor, draft, &password))
        XCTAssertTrue(editor.mustReopen)
        XCTAssertEqual(h.profiles.selected?.name, "synthetic")
        XCTAssertTrue(h.credentials.sources.isEmpty)
    }

    func testDeleteVerificationFailureNeverDisplaysMissing() throws {
        let h = try makeHarness()
        let (editor, draft) = try h.open()
        h.credentials.failDelete.insert(h.old)
        h.credentials.failExists = true
        editor.delete(try draft.validated())
        XCTAssertEqual(editor.availability, .unverified)
        XCTAssertNotNil(editor.error)
        XCTAssertNotNil(h.credentials.items[h.old])
    }

    func testUsernameOnlyFailureReopensWithTheActualSavedIdentityInBothWriteOutcomes() throws {
        for lands in [false, true] {
            let h = try makeHarness()
            let (editor, original) = try h.open()
            var draft = original
            draft.username = "edited-user"
            h.storage.fault = lands ? .landedReadOnceFails : .dropWrite
            var password = ""
            XCTAssertFalse(try h.save(editor, draft, &password))
            XCTAssertTrue(editor.mustReopen)
            let writes = h.storage.writeCount
            XCTAssertFalse(try h.save(editor, draft, &password))
            XCTAssertEqual(h.storage.writeCount, writes)
            let (_, reopened) = try h.open()
            XCTAssertEqual(reopened.username, lands ? "edited-user" : "original-user")
            let id = try XCTUnwrap(reopened.credentialID)
            XCTAssertEqual(h.credentials.items[id]?.password, Array("synthetic-old-password".utf8))
        }
    }

    func testNewProfileRequiresEntryThenUsesTheEnteredPasswordAndClearsTheField() throws {
        let h = try makeHarness()
        let editor = SecureProfileEditorSession(credentials: h.credentials)
        var draft: ProfileDraft? = .new()
        draft?.name = "new"
        draft?.host = "new.example"
        draft?.username = "new-user"
        editor.begin(draft: &draft, packaging: .appex)
        var password = ""
        XCTAssertFalse(try h.save(editor, XCTUnwrap(draft), &password))
        XCTAssertFalse(editor.mustReopen)
        XCTAssertEqual(h.storage.writeCount, 0)
        password = "synthetic-new-password"
        XCTAssertTrue(try h.save(editor, XCTUnwrap(draft), &password))
        XCTAssertTrue(password.isEmpty)
        XCTAssertEqual(h.credentials.sources, [.entered])
        XCTAssertNotNil(h.credentials.items[h.old], "別プロファイルを変更しない")
    }

    // MARK: - commit の前段ガード（計画 B WP16）

    /// 前段ガードの表。各ガード → その拒否、通常系 → nil、複数違反は**先に書かれた方**が勝つ
    /// （`commit` が検査する順序の pin）。メッセージは画面に出る文言なので一字一句固定する。
    func testPreflightRejectsEachGuardInOrderAndPassesTheHappyPath() {
        let id = UUID()
        func run(mustReopen: Bool = false, editingID: UUID? = nil, passwordEmpty: Bool = false,
                 isNew: Bool = false, needsMigration: Bool = false, username: String = "alice",
                 original: String? = "alice", unsaved: Bool = false,
                 availability: SecureProfileEditorSession.Availability = .present)
            -> (SecureProfileEditorSession.Rejection?, availabilityReads: Int) {
            var reads = 0
            let result = SecureProfileEditorSession.preflight(
                mustReopen: mustReopen, editingID: editingID ?? id, committingID: id,
                passwordEmpty: passwordEmpty, isNew: isNew, needsCredentialMigration: needsMigration,
                username: username, originalUsername: original, enteredPasswordUnsaved: unsaved,
                availability: { reads += 1; return availability })
            return (result, reads)
        }

        // 通常系。
        XCTAssertNil(run().0)
        XCTAssertNil(run(passwordEmpty: true).0)
        // 空欄でも、新規 / 旧形式（移行が要る）なら「保存済みユーザーID」を要求しない。
        XCTAssertNil(run(passwordEmpty: true, isNew: true, original: nil).0)
        XCTAssertNil(run(passwordEmpty: true, needsMigration: true, original: nil).0)
        // 入力があれば（空欄でないので）保存済みユーザーID が無くても、未保存の印があっても通る。
        XCTAssertNil(run(original: nil, unsaved: true).0)

        // 既にロック済み: 黙って戻る。可用性は読まない（`refresh` を起こさない）。
        let locked = run(mustReopen: true, editingID: UUID(), username: "")
        XCTAssertEqual(locked.0, .locked)
        XCTAssertEqual(locked.availabilityReads, 0)
        // 編集対象が変わった: ロック。可用性は読まない。
        let changed = run(editingID: UUID(), username: "")
        XCTAssertEqual(changed.0, .targetChanged)
        XCTAssertEqual(changed.availabilityReads, 0)
        // 確認不能: 黙って戻る（理由は `refresh` が設定済み）。可用性を読むのは 1 回。
        let unverified = run(passwordEmpty: true, username: "", original: nil, unsaved: true,
                             availability: .unverified)
        XCTAssertEqual(unverified.0, .unverified)
        XCTAssertEqual(unverified.availabilityReads, 1)
        XCTAssertNil(unverified.0?.message)
        // 以降は availability を読んだ後の拒否（読むのは各 1 回）。
        let emptyName = run(passwordEmpty: true, username: "", original: nil, unsaved: true)
        XCTAssertEqual(emptyName.0, .emptyUsername)
        XCTAssertEqual(emptyName.availabilityReads, 1)
        XCTAssertEqual(run(passwordEmpty: true, original: nil, unsaved: true).0, .originalUsernameUnknown)
        XCTAssertEqual(run(passwordEmpty: true, unsaved: true).0, .enteredPasswordUnsaved)
        // 入力があるなら空欄向けのガードは働かない。ただし空のユーザーID は常に拒否。
        XCTAssertEqual(run(username: "").0, .emptyUsername)

        // 画面に出る文言（抽出前と同一）。
        XCTAssertEqual(SecureProfileEditorSession.Rejection.emptyUsername.message,
                       "ユーザーIDが空です。「戻る」で 1 ページ目にユーザーIDを入力してください。")
        XCTAssertEqual(SecureProfileEditorSession.Rejection.originalUsernameUnknown.message,
                       "保存したユーザーIDを確認できません。パスワードを入力するか、編集を開き直してください。")
        XCTAssertEqual(SecureProfileEditorSession.Rejection.enteredPasswordUnsaved.message,
                       "先に入力したパスワードは保存されていません。もう一度パスワードを入力してから保存してください。")
        XCTAssertNil(SecureProfileEditorSession.Rejection.locked.message)
        XCTAssertNil(SecureProfileEditorSession.Rejection.targetChanged.message)
    }

    // MARK: - WP18: lane は編集セッションで 1 回だけ解決する

    /// 解決（ファイル読み。C16 以降 legacy 値の書き戻しは起動時の移行だけが行う）は SwiftUI の `body` で毎回走らせない。
    /// セッションが注入された解決関数を**ちょうど 1 回**呼び、以後は同じ値を返す。
    func testStrategyIsResolvedOncePerSessionFromTheInjectedResolver() {
        for packaging in [AppPackaging.sysex, .appex] {
            var reads = 0
            let editor = SecureProfileEditorSession(credentials: EditorTestCredentials(), strategy: {
                reads += 1
                return CredentialStrategyStore.resolveCurrent(storedRawValue: nil, packaging: packaging)
            })
            XCTAssertEqual(reads, 0, "解決は初めて必要になるまで走らない")
            let expected = CredentialStrategyStore.resolveCurrent(storedRawValue: nil, packaging: packaging)
            XCTAssertEqual(editor.strategy, expected)
            XCTAssertEqual(editor.strategy, expected)
            XCTAssertEqual(editor.strategy, expected)
            XCTAssertEqual(reads, 1, "何度参照しても解決は 1 回")
        }
    }
}
