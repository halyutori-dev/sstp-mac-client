// SessionCoordinatorRemovalTests.swift — round-2 self-audit 指摘 1・3 の赤テスト。
//
// 指摘 1: `SessionCoordinator.startSession` の catch で `notStored` のとき
//   `beginEditingSelectedProfile(startingAt: .credential)` を呼ぶが、自動再接続の試行
//   （`retryAttempt != nil`）でも呼ばれてしまう。判定を純粋関数 `shouldOpenCredentialSheet`
//   へ切り出し、4 ケースを pin する。
//
// 指摘 3: `SessionCoordinator` の新しい経路（`commitProfile` の read-back
//   不一致 throw、`removeSelectedProfile` の `.notDeleted` / `.status` /
//   他の catch 分岐）に直接テストが
//   無かった。かつ `removeSelectedProfile` が本番の Keychain 削除を直接呼ぶため、
//   `ReadOnlyReportingTests.testAWritableStoreStillReportsSuccess` が実行時に
//   利用者の本物の login キーチェーンへ削除要求を投げていた
//   （無害だが「テストは本番の Keychain scope に触れない」意図に反する）。
//   `CredentialItemRemoving` という注入点を作り、テストは fake を注入する。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
import SSTPKeychain

private final class RemovalTestCredentials: CredentialItemProbing, CredentialItemRemoving {
    var present = true
    var failDelete = false
    private(set) var deleted: [UUID] = []
    func exists(profileID: UUID) throws -> Bool { present }
    func delete(generation: UUID) throws {
        deleted.append(generation)
        if failDelete { throw KeychainCredentialError.notDeleted }
        present = false
    }
}

/// `CredentialItemRemoving` の fake。**production の Keychain には一切触れない**。
struct FakeCredentialItemRemover: CredentialItemRemoving {
    enum Behavior {
        case succeeds
        case throwsNotDeleted
        case throwsStatus
        case throwsGeneric
    }

    /// `delete` が実際に呼ばれたかを記録する（値型の `FakeCredentialItemRemover` は
    /// 呼び出しごとにコピーされるので、参照型で共有する）。
    /// Codex 第三者監査 round 1 指摘 1 の赤テストで、「呼ばれていないこと」と
    /// 「（対象を変えて）ちゃんと呼ばれること」の両方を確かめるために要る——
    /// ladder のテキストだけでは、削除を丸ごとスキップしても偽陰性で緑になる。
    final class CallLog {
        private(set) var profileIDs: [UUID] = []
        func record(_ id: UUID) { profileIDs.append(id) }
    }

    var behavior: Behavior = .succeeds
    var callLog: CallLog? = nil

    private struct GenericFailure: Error, CustomStringConvertible {
        var description: String { "不明な削除エラー" }
    }

    func delete(generation: UUID) throws {
        callLog?.record(generation)
        switch behavior {
        case .succeeds:
            return
        case .throwsNotDeleted:
            throw KeychainCredentialError.notDeleted
        case .throwsStatus:
            throw KeychainCredentialError.status(-1, operation: "SecItemDelete")
        case .throwsGeneric:
            throw GenericFailure()
        }
    }
}

/// F7-02 の赤テスト用 fake。「書き込みは届くが読み戻しが 1 回失敗する」
/// `ProfileStorage`（`SecureProfileEditorSessionTests.EditorFaultStorage
/// .landedReadOnceFails` と同等のものをこのファイル内に作る、と brief 3 が
/// 指示する構成）。`write` 直後の `read` だけを故障させ、以降は成功に戻す。
private final class LandedWriteReadOnceFailsStorage: ProfileStorage {
    private var data: Data?
    private var failingReads = 0
    private(set) var writeCount = 0

    struct Failure: Error, CustomStringConvertible {
        var description: String { "書き込み直後の読み戻し失敗（検証用）" }
    }

    init(_ data: Data) { self.data = data }

    func read() throws -> Data? {
        if failingReads > 0 { failingReads -= 1; throw Failure() }
        return data
    }

    func write(_ newData: Data) {
        writeCount += 1
        data = newData
        failingReads = 1
    }
}

/// F7-02 の回帰 pin 用 fake。書き込みが**届かない**（ディスクは旧のまま）。
/// 読み取りは常に成功するが、書いた値と食い違うので `persist()` は不一致で
/// 失敗する — 「対象 id がまだディスクにある」分岐の再現に使う。
private final class DroppedWriteStorage: ProfileStorage {
    private var data: Data?
    private(set) var writeCount = 0
    var dropsWrites = true

    init(_ data: Data) { self.data = data }

    func read() -> Data? { data }

    func write(_ newData: Data) {
        writeCount += 1
        if !dropsWrites { data = newData }
    }
}

/// F7-02 の「読めない」分岐用 fake。呼び出し順を数え、`remove(id:)` 自身の内部
/// 読み戻し（2 回目）だけを落として `persist()` を失敗させ、直後の復旧読み取り
/// （3 回目）は成功させて `hasUnverifiedWrite`/`isReadOnly` に落ちないようにする
/// （＝書き込みは届いている）。その後の `persistedProfiles()`（4 回目以降）は
/// 恒久的に失敗させる — 「削除は届いたかもしれないが、その後の独立した確認が
/// できない」を再現する。1 回目は `ProfileStoreObject.init` の初回ロード。
private final class LandedWriteThenUnreadableStorage: ProfileStorage {
    private var data: Data?
    private var readCount = 0

    struct Failure: Error, CustomStringConvertible {
        var description: String { "着地後の確認読み取り失敗（検証用）" }
    }

    init(_ data: Data) { self.data = data }

    func read() throws -> Data? {
        readCount += 1
        switch readCount {
        case 1, 3: return data
        default: throw Failure()
        }
    }

    func write(_ newData: Data) {
        data = newData
    }
}

/// F7-02 の赤テストで注入する `CredentialJournalWriting` の fake。
/// production の `CredentialIntegrityModel`/ジャーナルファイルには一切触れない。
@MainActor
private final class FakeCredentialJournalWriting: CredentialJournalWriting {
    struct RecordCall: Equatable {
        var profile: UUID
        var generation: UUID
        var previousGeneration: UUID?
        var state: CredentialJournalState
    }

    private(set) var records: [RecordCall] = []
    private(set) var forgetCount = 0
    private(set) var reconcileCount = 0
    private(set) var notedFailures: [String] = []

    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws {
        records.append(RecordCall(profile: profile, generation: generation,
                                  previousGeneration: previousGeneration, state: state))
    }

    func forget(profile: UUID, generation: UUID) throws { forgetCount += 1 }

    func noteJournalFailure(_ message: String) { notedFailures.append(message) }

    func reconcileAfterCommit() { reconcileCount += 1 }
}

/// `removeSelectedProfile` の delete 直前の再確認（`persistedProfiles()`）だけを
/// 失敗させる `ProfileStorage` の fake。**最初の 2 回の `read()`（初期ロードと、
/// `remove(id:)` 内の `persist()` の読み戻し確認）は成功させ、3 回目（delete 直前の
/// 独立した再確認）だけ throw する** — `persist()` 自身の確認と、削除ゲートの
/// 再確認を取り違えていないかを区別するため。
private final class ReadFailsFromThirdCallStorage: ProfileStorage {
    private var stored: Data?
    private(set) var readCount = 0

    struct InjectedFailure: Error, CustomStringConvertible {
        var description: String { "3 回目以降の読み取り失敗（検証用）" }
    }

    init(_ data: Data) { self.stored = data }

    func read() throws -> Data? {
        readCount += 1
        if readCount >= 3 { throw InjectedFailure() }
        return stored
    }

    func write(_ data: Data) { stored = data }
}

/// `commitProfile` の read-back 不一致を再現する `ProfileStorage` の fake。
/// 書いた値をそのまま返さず、末尾に 1 バイト加えて返す — `persist()` の
/// `readBack == encoded` ガードが必ず不一致で落ちる。
private final class MismatchingProfileStorage: ProfileStorage {
    private var stored: Data?
    var mismatchesReads = true

    func read() -> Data? {
        guard let stored else { return nil }
        return mismatchesReads ? stored + [0x00] : stored
    }

    func write(_ data: Data) { stored = data }
}

final class SessionCoordinatorRemovalTests: XCTestCase {

    @MainActor
    func testRecoveryJournalFailureStopsBeforeDeletionAndAllowsRetry() throws {
        let target = try ConnectionProfile.make(name: "synthetic", host: "vpn.example",
            port: 443, sni: "", username: "synthetic-user", credentialID: UUID())
        var set = ProfileSet()
        try set.upsert(target)
        let storage = LandedWriteReadOnceFailsStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false, packaging: .appex)
        let backing = DroppedWriteStorage(try CredentialJournal().encoded())
        let credentials = RemovalTestCredentials()
        let integrity = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: backing), probe: credentials, remover: credentials)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
            credentialRemover: credentials, journal: integrity)

        coordinator.removeSelectedProfile()
        XCTAssertEqual(storage.writeCount, 0)
        XCTAssertEqual(try profiles.persistedProfiles().map(\.id), [target.id])
        XCTAssertTrue(credentials.deleted.isEmpty)
        XCTAssertTrue(credentials.present)
        XCTAssertNotNil(integrity.lastError)
        XCTAssertNotNil(coordinator.profileError)
        XCTAssertTrue(integrity.entries.isEmpty)
        XCTAssertFalse(Self.ladderText(coordinator).contains("資格情報の整合性"))

        // 一時故障から復旧すると再試行でき、着地後の読み戻し失敗でも追跡を失わない。
        backing.dropsWrites = false
        coordinator.removeSelectedProfile()
        XCTAssertTrue(try profiles.persistedProfiles().isEmpty)
        XCTAssertTrue(credentials.deleted.isEmpty)
        XCTAssertEqual(integrity.entries.map(\.generation), [target.credentialID!])
        XCTAssertNil(integrity.lastError)
        let restarted = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: backing), probe: credentials, remover: credentials)
        restarted.reconcile()
        XCTAssertEqual(restarted.entries.map(\.generation), [target.credentialID!])
        XCTAssertEqual(restarted.entries.first?.state, .orphanSuspected)
    }

    @MainActor
    func testRecoveryJournalReadbackFailureAlsoStopsBeforeDeletion() throws {
        var set = ProfileSet()
        let target = try ConnectionProfile.make(name: "synthetic", host: "vpn.example",
            port: 443, sni: "", username: "u", credentialID: UUID())
        try set.upsert(target)
        let storage = LandedWriteReadOnceFailsStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false, packaging: .appex)
        let backing = LandedWriteReadOnceFailsStorage(try CredentialJournal().encoded())
        let credentials = RemovalTestCredentials()
        let integrity = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: backing), probe: credentials, remover: credentials)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
            credentialRemover: credentials, journal: integrity)
        coordinator.removeSelectedProfile()
        XCTAssertEqual(storage.writeCount, 0)
        XCTAssertTrue(credentials.deleted.isEmpty)
        XCTAssertNotNil(coordinator.profileError)
        XCTAssertNotNil(integrity.lastError)
        // 記録だけが着地しても、接続先から参照されている資格情報を消してはならない。
        // 媒体故障が解消した再起動を、着地済みのバイト列を使って再現する。
        let recoveredBacking = InMemoryProfileStorage(try XCTUnwrap(backing.read()))
        let restarted = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: recoveredBacking), probe: credentials, remover: credentials)
        restarted.reconcile()
        XCTAssertTrue(restarted.entries.isEmpty)
        XCTAssertTrue(credentials.present)
        XCTAssertTrue(credentials.deleted.isEmpty)
    }

    @MainActor
    func testDroppedProfileDeletionReconcilesIntentWithoutAnOrphanOrCredentialDeletion() throws {
        var set = ProfileSet()
        let target = try ConnectionProfile.make(name: "synthetic", host: "vpn.example",
            port: 443, sni: "", username: "u", credentialID: UUID())
        try set.upsert(target)
        let profiles = ProfileStoreObject(storage: DroppedWriteStorage(try set.encoded()),
            seedIfEmpty: false, packaging: .appex)
        let backing = InMemoryProfileStorage(try CredentialJournal().encoded())
        let credentials = RemovalTestCredentials()
        let integrity = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: backing), probe: credentials, remover: credentials)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
            credentialRemover: credentials, journal: integrity)
        coordinator.removeSelectedProfile()
        XCTAssertEqual(try profiles.persistedProfiles().map(\.id), [target.id])
        XCTAssertTrue(credentials.deleted.isEmpty)
        XCTAssertTrue(integrity.entries.isEmpty)
        XCTAssertNotNil(coordinator.profileError)
        XCTAssertTrue(CredentialJournalStore(storage: backing).journal.entries.isEmpty)
    }

    /// §5 S1 で修正済み（計画 C C1）: 旧形式プロファイル（保存キーは `id`）の削除が途中で
    /// 失敗（書込みが届かない）しても、まだ使っている項目は整合性画面の孤児候補にならない。
    @MainActor
    func testDroppedDeletionOfALegacyProfileDoesNotMakeItsItemAnOrphanCandidate() throws {
        var set = ProfileSet()
        let target = try ConnectionProfile.make(name: "synthetic", host: "vpn.example",
            port: 443, sni: "", username: "u", credentialID: nil)
        try set.upsert(target)
        let profiles = ProfileStoreObject(storage: DroppedWriteStorage(try set.encoded()),
            seedIfEmpty: false, packaging: .appex)
        let backing = InMemoryProfileStorage(try CredentialJournal().encoded())
        let credentials = RemovalTestCredentials()
        let integrity = CredentialIntegrityModel(profiles: profiles,
            journalStore: CredentialJournalStore(storage: backing), probe: credentials, remover: credentials)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
            credentialRemover: credentials, journal: integrity)
        coordinator.removeSelectedProfile()
        XCTAssertNotNil(coordinator.profileError, "削除が確定しなかった経路に到達していない")
        XCTAssertEqual(try profiles.persistedProfiles().map(\.id), [target.id])
        XCTAssertTrue(credentials.deleted.isEmpty)
        XCTAssertFalse(integrity.entries.contains { $0.state == .orphanSuspected })
        XCTAssertTrue(integrity.entries.isEmpty)
        XCTAssertTrue(CredentialJournalStore(storage: backing).journal.entries.isEmpty)
    }

    @MainActor
    func testConfirmedProfileDeletionRetainsRecoveryOnlyWhenCredentialDeletionFails() throws {
        for failDelete in [false, true] {
            var set = ProfileSet()
            let target = try ConnectionProfile.make(name: "synthetic", host: "vpn.example",
                port: 443, sni: "", username: "u", credentialID: UUID())
            try set.upsert(target)
            let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try set.encoded()),
                seedIfEmpty: false, packaging: .appex)
            let backing = InMemoryProfileStorage(try CredentialJournal().encoded())
            let credentials = RemovalTestCredentials()
            credentials.failDelete = failDelete
            let integrity = CredentialIntegrityModel(profiles: profiles,
                journalStore: CredentialJournalStore(storage: backing), probe: credentials, remover: credentials)
            let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                credentialRemover: credentials, journal: integrity)
            coordinator.removeSelectedProfile()
            XCTAssertTrue(try profiles.persistedProfiles().isEmpty)
            XCTAssertEqual(credentials.deleted, [target.credentialID!])
            XCTAssertEqual(integrity.entries.count, failDelete ? 1 : 0)
            XCTAssertEqual(CredentialJournalStore(storage: backing).journal.entries.count, failDelete ? 1 : 0)
            XCTAssertEqual(credentials.present, failDelete)
        }
    }

    // MARK: - 指摘 1: shouldOpenCredentialSheet の 4 ケース

    func testShouldOpenCredentialSheetOnManualFailureWhenNotEditing() {
        XCTAssertTrue(SessionCoordinator.shouldOpenCredentialSheet(isRetry: false, isEditing: false))
    }

    func testShouldNotOpenCredentialSheetOnManualFailureWhileEditing() {
        XCTAssertFalse(SessionCoordinator.shouldOpenCredentialSheet(isRetry: false, isEditing: true),
                       "編集中の draft を黙って作り直してはならない")
    }

    func testShouldNotOpenCredentialSheetOnAutoRetryFailureWhenNotEditing() {
        XCTAssertFalse(SessionCoordinator.shouldOpenCredentialSheet(isRetry: true, isEditing: false),
                       "自動再接続の失敗で利用者が見ていない画面へ割り込んではならない")
    }

    func testShouldNotOpenCredentialSheetOnAutoRetryFailureWhileEditing() {
        XCTAssertFalse(SessionCoordinator.shouldOpenCredentialSheet(isRetry: true, isEditing: true))
    }

    // MARK: - 指摘 3: removeSelectedProfile の catch 分岐（credentialRemover を fake に置き換え、production には触れない）

    @MainActor
    private static func ladderText(_ coordinator: SessionCoordinator) -> String {
        coordinator.ladder.map(\.text).joined(separator: "\n")
    }

    @MainActor
    private static func makeCoordinator(
        remover: FakeCredentialItemRemover
    ) throws -> (coordinator: SessionCoordinator, target: ConnectionProfile) {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = InMemoryProfileStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        XCTAssertFalse(profiles.isReadOnly, "前提: 書ける状態")
        let target = try XCTUnwrap(profiles.selected)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                              credentialRemover: remover)
        return (coordinator, target)
    }

    @MainActor
    func testRemoveSelectedProfileReportsNotDeletedDistinctly() throws {
        let (coordinator, _) = try Self.makeCoordinator(
            remover: FakeCredentialItemRemover(behavior: .throwsNotDeleted))

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("接続先を削除しました"), "プロファイル自体の削除は成功しているはず")
        XCTAssertTrue(text.contains("削除できませんでした")
                      && text.contains("項目が残っています"),
                      ".notDeleted の文言が出ていない: \(text)")
    }

    /// ★ V3 WP-A: `.notDeleted` の案内に出す `account` は、**実際に削除を試した
    ///   キーと同じ値**でなければならない。削除は `credentialID ?? id` で行うのに
    ///   案内が `id` を指していると、利用者は Keychain Access に存在しない
    ///   account を探すことになる（直せない案内は案内ではない）。
    @MainActor
    func testTheNotDeletedGuidanceNamesTheKeyThatDeletionActuallyUsed() throws {
        let credentialID = UUID()
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "世代付き", host: "h.example",
                                                  port: 443, sni: "", username: "u",
                                                  credentialID: credentialID))
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try set.encoded()),
                                          seedIfEmpty: false)
        let target = try XCTUnwrap(profiles.selected)
        XCTAssertNotEqual(target.id, credentialID, "観測床: 2 つの id が違うこと")
        let coordinator = SessionCoordinator(
            store: AppTunnelStore(), profiles: profiles,
            credentialRemover: FakeCredentialItemRemover(behavior: .throwsNotDeleted))

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("account=\(credentialID.uuidString)"),
                      "案内の account が削除キー（credentialID）と違う: \(text)")
        XCTAssertFalse(text.contains("account=\(target.id.uuidString)"),
                       "案内が削除に使っていない profile.id を指している: \(text)")
    }

    @MainActor
    func testRemoveSelectedProfileReportsStatusFailureDistinctly() throws {
        let (coordinator, _) = try Self.makeCoordinator(
            remover: FakeCredentialItemRemover(behavior: .throwsStatus))

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("削除できませんでした") && text.contains("status=-1"),
                      ".status の文言が出ていない: \(text)")
    }

    @MainActor
    func testRemoveSelectedProfileReportsGenericFailureAsUnconfirmed() throws {
        let (coordinator, _) = try Self.makeCoordinator(
            remover: FakeCredentialItemRemover(behavior: .throwsGeneric))

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("確認できませんでした"),
                      "汎用エラーが「確認できませんでした」に分類されていない（.notDeleted/.status と混同している）: \(text)")
    }

    @MainActor
    func testRemoveSelectedProfileWithSucceedingRemoverReportsNoFailure() throws {
        let (coordinator, _) = try Self.makeCoordinator(
            remover: FakeCredentialItemRemover(behavior: .succeeds))

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("接続先を削除しました"))
        XCTAssertFalse(text.contains("削除できませんでした"))
        XCTAssertFalse(text.contains("確認できませんでした"))
    }

    // MARK: - read-only の保存で削除が起きないこと

    @MainActor
    private static func makeReadOnlyCoordinator() throws -> SessionCoordinator {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: set.encoded())
            as? [String: Any])
        var raw = try XCTUnwrap(root["profiles"] as? [Any])
        raw[1] = ["name": "壊れた接続先"]
        root["profiles"] = raw
        let bytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(bytes),
                                          seedIfEmpty: false)
        XCTAssertTrue(profiles.isReadOnly, "前提: read-only になっている")
        return SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                  credentialRemover: FakeCredentialItemRemover())
    }

    /// ★ V3 WP-D: 旧 `removeProfile(id:)` の read-only テストをここへ寄せ直した。
    ///   あの関数は `ProfileCommitTransaction` の巻き戻し専用で、現行の保存経路
    ///   （`SecureProfileCommit`）からは到達不能だった（呼び出し元は
    ///   `ProfileEditorSheet.onRemove` だけ）。削除したので、read-only で
    ///   「起きていない成功を報告しない」ことは**利用者が押す削除**
    ///   （`removeSelectedProfile`）で固定する。
    @MainActor
    func testRemoveSelectedProfileReportsFailureWhenStorageIsReadOnly() throws {
        let coordinator = try Self.makeReadOnlyCoordinator()
        let existing = try XCTUnwrap(coordinator.profiles.selected)

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("FAILED 接続先を削除できませんでした"),
                      "read-only なのに失敗を報告していない: \(text)")
        XCTAssertFalse(text.contains("接続先を削除しました: "),
                       "起きていない削除を成功として報告している: \(text)")
        XCTAssertNotNil(coordinator.profileError, "失敗の理由が profileError に残っていない")
        XCTAssertTrue(coordinator.profiles.profileSet.profiles.contains { $0.id == existing.id },
                      "read-only なのに対象が一覧から消えた")
    }

    // MARK: - commitProfile の read-back 不一致（ProfileStorage の fake で write/read を食い違わせる）

    @MainActor
    func testCommitProfileThrowsWhenReadBackMismatches() throws {
        let storage = MismatchingProfileStorage()
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                              credentialRemover: FakeCredentialItemRemover())
        let profile = try ConnectionProfile.make(name: "P", host: "h.example",
                                                  port: 443, sni: "", username: "u")

        XCTAssertThrowsError(try coordinator.commitProfile(profile)) { error in
            guard case ProfileCommitFailure.persistedButUnreadable = error else {
                return XCTFail("read-back 不一致が ProfileCommitFailure.persistedButUnreadable として"
                               + " throw されていない: \(error)")
            }
        }
        XCTAssertNotNil(coordinator.profileError, "read-back 不一致の理由が profileError に残っていない")
    }

    /// F7-03: 保存の確認不能を「保存できませんでした」と断定しない。書き込みは
    /// 実際には届いていることがある（S1 と同型の一過性故障）。事実として言えるのは
    /// 「確認できなかった」だけで、反映の可能性と開き直す案内を残す（V6-09 の残り）。
    @MainActor
    func testCommitProfileReadBackMismatchDoesNotAssertSaveFailedAndOffersReopening() throws {
        let storage = MismatchingProfileStorage()
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                              credentialRemover: FakeCredentialItemRemover())
        let profile = try ConnectionProfile.make(name: "P", host: "h.example",
                                                  port: 443, sni: "", username: "u")

        XCTAssertThrowsError(try coordinator.commitProfile(profile))

        let text = Self.ladderText(coordinator)
        XCTAssertFalse(text.contains("接続先を保存できませんでした"),
                       "保存が実際には反映されているかもしれないのに断定してはならない（F7-03）: \(text)")
        XCTAssertTrue(text.contains("保存を確認できませんでした"), "確認不能の文言になっていない: \(text)")
        XCTAssertTrue(text.contains("反映されている可能性があります"), "反映の可能性を残していない: \(text)")
        XCTAssertTrue(text.contains("編集を開き直して"), "開き直す案内が無い: \(text)")
        let profileError = try XCTUnwrap(coordinator.profileError)
        XCTAssertFalse(profileError.contains("接続先を保存できませんでした"))
        XCTAssertTrue(profileError.contains("保存を確認できませんでした"))
    }

    /// F7-03 の境界: `save` 自体が throw した（read-only など、**何も書いていない**）
    /// 経路では「反映されている可能性があります」と言ってはならない — 書いていない
    /// ものが反映されていることは無い。「確認できなかった」文言は読み戻し不一致
    /// （書き込みは届いたかもしれない）経路だけに限る。
    @MainActor
    func testCommitProfileSaveThrowDoesNotClaimTheWriteMayHaveLanded() throws {
        let coordinator = try Self.makeReadOnlyCoordinator()
        let profile = try ConnectionProfile.make(name: "P", host: "h.example",
                                                  port: 443, sni: "", username: "u")

        XCTAssertThrowsError(try coordinator.commitProfile(profile))

        let text = Self.ladderText(coordinator)
        XCTAssertFalse(text.contains("反映されている可能性があります"),
                       "何も書いていない失敗で反映の可能性を示している: \(text)")
        XCTAssertTrue(text.contains("接続先を保存できませんでした"),
                      "書けなかった事実を名指ししていない: \(text)")
        let profileError = try XCTUnwrap(coordinator.profileError)
        XCTAssertFalse(profileError.contains("反映されている可能性があります"))
    }

    // MARK: - Codex 第三者監査 round 1 指摘 1: 確認できていない削除でキーチェーンを消さない

    /// `profiles.remove(id:)` の内部 `persist()` が読み戻し不一致を検出したら
    /// `false` を返す（`ProfileStoreObject.remove` 参照）。`removeSelectedProfile`
    /// はその `false` を見て**キーチェーンの削除を呼んではならない**
    /// （呼ぶと、ディスク上にまだ残っているかもしれないプロファイルの資格情報を
    /// 消しうる——これがこの指摘の事故そのもの）。
    @MainActor
    func testRemoveSelectedProfileDoesNotCallRemoverWhenPersistReadBackMismatches() throws {
        let storage = MismatchingProfileStorage()
        storage.mismatchesReads = false
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let profile = try ConnectionProfile.make(name: "P", host: "h.example",
                                                  port: 443, sni: "", username: "u")
        try profiles.save(profile)
        XCTAssertFalse(profiles.isReadOnly, "前提: read-only ではない（通常の書込み経路であること）")
        XCTAssertEqual(profiles.selected?.id, profile.id, "前提: 追加した接続先が選ばれている")
        storage.mismatchesReads = true

        let callLog = FakeCredentialItemRemover.CallLog()
        let coordinator = SessionCoordinator(
            store: AppTunnelStore(), profiles: profiles,
            credentialRemover: FakeCredentialItemRemover(callLog: callLog))

        coordinator.removeSelectedProfile()

        XCTAssertTrue(callLog.profileIDs.isEmpty,
                      "persist() の読み戻し不一致で remove(id:) は false のはずなのに、"
                      + "資格情報の削除が呼ばれた")
        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("FAILED 接続先を削除できませんでした"),
                      "read-back 不一致による削除失敗を報告していない: \(text)")
    }

    /// `remove(id:)` 自体は persist() を確認できて `true` を返しても、削除の
    /// **直前**に行う独立した再確認（`persistedProfiles()`）が読めなければ、
    /// 「確認できない」を「参照が無い」に読み替えず削除しない（fail-closed）。
    @MainActor
    func testRemoveSelectedProfileDoesNotCallRemoverWhenPersistedProfilesIsUnreadable() throws {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = ReadFailsFromThirdCallStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        XCTAssertFalse(profiles.isReadOnly, "前提: 書ける状態（remove() 自身の persist() は成功する）")

        let callLog = FakeCredentialItemRemover.CallLog()
        let coordinator = SessionCoordinator(
            store: AppTunnelStore(), profiles: profiles,
            credentialRemover: FakeCredentialItemRemover(callLog: callLog))

        coordinator.removeSelectedProfile()

        XCTAssertTrue(callLog.profileIDs.isEmpty,
                      "delete 直前の persistedProfiles() が読めないのに資格情報の削除を呼んでいる")
        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("接続先を削除しました"),
                      "プロファイル自体の削除（remove(id:)）は成功しているはず: \(text)")
        XCTAssertTrue(text.contains("確認できなかったため保存したパスワードは残しています"),
                      "確認不能を fail-closed で案内していない: \(text)")
    }

    /// 逆方向の観測床: `remove(id:)` の persist() も delete 直前の
    /// `persistedProfiles()` も両方成功する通常経路では、資格情報の削除が
    /// **実際に**（正しい対象で）呼ばれること。ladder のテキストだけでは
    /// 「削除を丸ごとスキップした」場合も同じ緑になるので、呼び出しそのものを見る。
    @MainActor
    func testRemoveSelectedProfileCallsRemoverExactlyOnceWhenBothChecksSucceed() throws {
        let callLog = FakeCredentialItemRemover.CallLog()
        let (coordinator, target) = try Self.makeCoordinator(
            remover: FakeCredentialItemRemover(behavior: .succeeds, callLog: callLog))

        coordinator.removeSelectedProfile()

        XCTAssertEqual(callLog.profileIDs, [target.credentialID ?? target.id],
                       "正常経路で資格情報の削除が呼ばれていない（または対象が違う）")
    }

    // MARK: - F7-02: 書き込みは届いたが読み戻しが失敗した削除 → 資格情報の孤児検知

    /// ディスクからは実際に消えている（書き込みは届いている）のに `remove(id:)` が
    /// 読み戻し失敗で false を返すケース。Keychain には触れず、消えたプロファイルの
    /// 資格情報を `orphanSuspected` としてジャーナルへ記録し、整合性画面へ案内する。
    @MainActor
    func testRemoveSelectedProfileWithLandedWriteReadbackFailureRecordsOrphanSuspectedWithoutCallingRemover() throws {
        let credentialID = UUID()
        var set = ProfileSet()
        let target = try ConnectionProfile.make(name: "世代付き", host: "h.example", port: 443,
                                                 sni: "", username: "u", credentialID: credentialID)
        try set.upsert(target)
        let storage = LandedWriteReadOnceFailsStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        XCTAssertEqual(profiles.selected?.id, target.id, "前提: 削除対象が選択されている")

        let journal = FakeCredentialJournalWriting()
        let callLog = FakeCredentialItemRemover.CallLog()
        let coordinator = SessionCoordinator(
            store: AppTunnelStore(), profiles: profiles,
            credentialRemover: FakeCredentialItemRemover(callLog: callLog),
            journal: journal)

        coordinator.removeSelectedProfile()

        XCTAssertFalse(try profiles.persistedProfiles().contains { $0.id == target.id },
                       "前提の再確認: ディスクからは実際に消えている（書き込みは着地している）")
        XCTAssertTrue(callLog.profileIDs.isEmpty,
                      "読み戻し失敗による孤児疑いでは Keychain 削除を呼んではならない")
        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("資格情報の整合性"),
                      "整合性画面への案内が出ていない: \(text)")
        XCTAssertEqual(journal.records, [
            FakeCredentialJournalWriting.RecordCall(profile: target.id, generation: credentialID,
                                                    previousGeneration: nil, state: .orphanSuspected)
        ], "孤児として (profile.id, deletionKey, .orphanSuspected) が記録されていない")
        XCTAssertEqual(journal.reconcileCount, 1, "reconcileAfterCommit が 1 回呼ばれていない")
    }

    /// 回帰 pin: 書き込みが届いていない（ディスクに対象が残っている）場合は、
    /// 従来の FAILED のままで、事前の復旧記録は照合へ渡す。
    @MainActor
    func testRemoveSelectedProfileWithDroppedWriteKeepsTheFailedMessageAndReconcilesIntent() throws {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = DroppedWriteStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let target = try XCTUnwrap(profiles.selected)

        let journal = FakeCredentialJournalWriting()
        let callLog = FakeCredentialItemRemover.CallLog()
        let coordinator = SessionCoordinator(
            store: AppTunnelStore(), profiles: profiles,
            credentialRemover: FakeCredentialItemRemover(callLog: callLog),
            journal: journal)

        coordinator.removeSelectedProfile()

        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("FAILED 接続先を削除できませんでした"),
                      "ディスクに残っている場合は従来の FAILED 文言のままのはず（回帰 pin）: \(text)")
        XCTAssertTrue(profiles.profileSet.profiles.contains { $0.id == target.id },
                      "ディスクに残っているので対象は一覧からも消えていないはず")
        XCTAssertTrue(callLog.profileIDs.isEmpty)
        XCTAssertEqual(journal.records.count, 1, "削除前に復旧記録を保存する")
        XCTAssertEqual(journal.records.first?.generation, target.credentialID ?? target.id)
        XCTAssertEqual(journal.reconcileCount, 1)
    }

    /// 着地後の独立した確認（`persistedProfiles()`）自体が読めない場合は、
    /// 「確認できない」を「無い（＝削除できた）」に読み替えず fail-closed で
    /// 案内する。Keychain に触れず、削除前の復旧記録を残して後の確認へ回す。
    @MainActor
    func testRemoveSelectedProfileWhenIndependentVerificationIsUnreadableKeepsRecoveryWithoutTouchingKeychain() throws {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = LandedWriteThenUnreadableStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        _ = try XCTUnwrap(profiles.selected, "前提: 削除対象が選択されている")

        let journal = FakeCredentialJournalWriting()
        let callLog = FakeCredentialItemRemover.CallLog()
        let coordinator = SessionCoordinator(
            store: AppTunnelStore(), profiles: profiles,
            credentialRemover: FakeCredentialItemRemover(callLog: callLog),
            journal: journal)

        coordinator.removeSelectedProfile()

        XCTAssertFalse(profiles.hasUnverifiedWrite, "前提: 着地はしているので全体停止には落ちていない")
        XCTAssertFalse(profiles.isReadOnly)
        let text = Self.ladderText(coordinator)
        XCTAssertTrue(text.contains("削除結果を確認できません。保存したパスワードは残しています。"),
                      "確認不能を fail-closed で案内していない: \(text)")
        XCTAssertTrue(callLog.profileIDs.isEmpty, "確認不能では Keychain に触れてはならない")
        XCTAssertEqual(journal.records.count, 1, "確認不能でも事前の復旧記録は保持する")
        XCTAssertEqual(journal.reconcileCount, 1)
        XCTAssertNotNil(coordinator.profileError)
    }
}
