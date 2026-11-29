// CredentialJournalTests.swift — V3 WP-A の赤テスト。
//
// 守るもの:
//   1. 照合（`CredentialReconciler.reconcile`）の規則。**推測で削除しない**こと —
//      `orphanSuspected` は削除アクションを出さない、存在確認の throw は状態を
//      変えない、参照先が無い世代は retire せず再入力を求める。
//   2. ジャーナル I/O。書き戻し検証、壊れた JSON は read-only（**上書きしない**）、
//      「読めない」を「無い」と読み替えない。
//   3. ジャーナルに**秘密もユーザーIDも入らない**こと（JSON のキー集合を固定）。
//   4. コミットの各段でジャーナルが進むこと（本番と同じ配線
//      `JournaledSecureCommit.run` を注入クロージャで実際に走らせる）。
//
// すべて in-memory・合成値。production の Keychain にも利用者の実データにも触れない。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore

// MARK: - 足場

/// `CredentialJournalWriting` の記録用 fake。書いた順序をそのまま残す。
@MainActor
final class RecordingJournalWriter: CredentialJournalWriting {

    enum Step: Equatable, CustomStringConvertible {
        case record(generation: UUID, previous: UUID?, state: CredentialJournalState)
        case forget(generation: UUID)

        var description: String {
            switch self {
            case .record(_, _, let state): return "record(\(state.rawValue))"
            case .forget:                  return "forget"
            }
        }
    }

    struct InjectedWriteFailure: Error, CustomStringConvertible {
        var description: String { "注入したジャーナル書き込み失敗（検証用）" }
    }

    private(set) var steps: [Step] = []
    private(set) var notes: [String] = []
    private(set) var reconcileCount = 0

    /// この状態の記録だけを失敗させる（`nil` なら全部成功）。
    var failsRecordingOf: CredentialJournalState?
    var failsForget = false

    /// 状態遷移だけを読みやすく並べたもの。
    var trace: [String] { steps.map(\.description) }

    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws {
        if state == failsRecordingOf { throw InjectedWriteFailure() }
        steps.append(.record(generation: generation, previous: previousGeneration, state: state))
    }

    func forget(profile: UUID, generation: UUID) throws {
        if failsForget { throw InjectedWriteFailure() }
        steps.append(.forget(generation: generation))
    }

    func noteJournalFailure(_ message: String) { notes.append(message) }

    func reconcileAfterCommit() { reconcileCount += 1 }
}

/// 書いた値と違うバイト列を返す保存先。読み戻し検証が必ず落ちる。
@MainActor
final class MismatchingJournalStorage: ProfileStorage {
    private var stored: Data?
    private(set) var writeCount = 0

    func read() throws -> Data? {
        guard let stored else { return nil }
        return stored + [0x00]
    }

    func write(_ data: Data) {
        writeCount += 1
        stored = data
    }
}

enum JournalFixtures {

    static func profile(id: UUID = UUID(), name: String = "合成接続先",
                        credentialID: UUID?) throws -> ConnectionProfile {
        try ConnectionProfile.make(id: id, name: name, host: "synthetic.example",
                                   port: 443, sni: "", username: "synthetic-user",
                                   credentialID: credentialID)
    }

    static let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    static func entry(profile: UUID, generation: UUID, previous: UUID?,
                      state: CredentialJournalState) -> CredentialJournalEntry {
        CredentialJournalEntry(profileID: profile, generation: generation,
                               previousGeneration: previous, state: state,
                               updatedAt: fixedDate)
    }
}

final class CredentialJournalTests: XCTestCase {

    // MARK: - 1. 照合の規則

    /// 永続化済みプロファイルが新世代を指していて、項目も実在する →
    /// 旧世代の削除アクションを出す。
    func testAPublishedGenerationThatThePersistedProfileReferencesRetiresTheOldOne() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .published),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.actions,
                       [.retireOldGeneration(profileID: profileID, generation: generation,
                                             old: old)],
                       "永続化済み参照で確認できた旧世代の削除アクションが出ていない")
        XCTAssertEqual(outcome.journal.entries.count, 1,
                       "削除の成否が分かる前にエントリを消している")
    }

    /// `retireFailed` も同じ規則で再試行する（失敗したまま忘れない）。
    func testARetireFailedEntryIsRetriedOnTheNextReconcile() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .retireFailed),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.actions,
                       [.retireOldGeneration(profileID: profileID, generation: generation,
                                             old: old)])
        XCTAssertEqual(outcome.journal.entries.first?.state, .retireFailed,
                       "再試行の前に状態を書き換えている（失敗の記録が消える）")
    }

    /// 参照切替の成否が不明なまま、実は**届いていた** → `published` へ昇格して
    /// 旧世代を削除する（再起動をまたいだ復旧そのもの）。
    func testAnUncertainPublicationThatActuallyLandedIsPromotedAndRetired() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .publicationUncertain),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.journal.entries.first?.state, .published,
                       "永続化済み参照で確認できたのに published へ昇格していない")
        XCTAssertEqual(outcome.actions,
                       [.retireOldGeneration(profileID: profileID, generation: generation,
                                             old: old)])
    }

    /// 参照切替が**届いていなかった** → 孤児の疑い。**削除アクションは出さない。**
    func testAnUncertainPublicationThatDidNotLandBecomesAnOrphanWithNoDeleteAction() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .publicationUncertain),
        ])
        // 永続化済みのプロファイルはまだ**旧世代**を指している。
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: old)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.journal.entries.first?.state, .orphanSuspected)
        XCTAssertEqual(outcome.actions, [],
                       "参照されていない疑いの項目を自動で削除しようとしている")
    }

    /// prepare 途中・publish 前に落ちた（プロファイルがまだ旧形式）→ 孤児の疑い。
    func testAPreparedGenerationTheProfileNeverReferencedBecomesAnOrphan() throws {
        let profileID = UUID(), generation = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: profileID, state: .prepared),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: nil)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.journal.entries.first?.state, .orphanSuspected)
        XCTAssertEqual(outcome.actions, [])
    }

    /// プロファイルそのものが消えている → 孤児の疑い。削除は利用者操作だけ。
    func testAGenerationWhoseProfileIsGoneBecomesAnOrphanWithNoDeleteAction() {
        let profileID = UUID(), generation = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: nil, state: .published),
        ])

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: [],
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.journal.entries.first?.state, .orphanSuspected)
        XCTAssertEqual(outcome.actions, [])
    }

    /// 参照先の項目が**無い** → 「再入力が必要」。旧世代は削除しない
    /// （不整合な状態で不可逆な操作をしない）。
    func testAReferencedGenerationMissingFromTheKeychainAsksForReentryAndDoesNotRetire() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .published),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in false })

        XCTAssertEqual(outcome.actions,
                       [.requireReentry(profileID: profileID, generation: generation)],
                       "参照先が無いのに再入力を求めていない")
        XCTAssertFalse(outcome.actions.contains {
            if case .retireOldGeneration = $0 { return true } else { return false }
        }, "参照先が無い状態で旧世代を削除しようとしている")
    }

    /// 存在確認そのものが失敗した → **状態を変えない**。不在と読まない。
    func testAnExistenceCheckThatThrowsChangesNothingAndReportsUnverifiable() throws {
        struct ProbeFailure: Error {}
        let profileID = UUID(), generation = UUID(), old = UUID()
        let entry = JournalFixtures.entry(profile: profileID, generation: generation,
                                          previous: old, state: .publicationUncertain)
        let journal = CredentialJournal(entries: [entry])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: old)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in throw ProbeFailure() })

        XCTAssertEqual(outcome.journal.entries, [entry],
                       "確認不能なのに状態を書き換えている（確認不能を不在と読んでいる）")
        XCTAssertEqual(outcome.actions,
                       [.unverifiable(profileID: profileID, generation: generation)])
    }

    /// 旧世代が無い（新規プロファイル）で整合している → エントリは消える。
    func testAConsistentEntryWithNothingToRetireLeavesTheJournal() throws {
        let profileID = UUID(), generation = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: nil, state: .published),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.journal.entries, [],
                       "することが残っていない記録を消していない（画面に永久に残る）")
        XCTAssertEqual(outcome.actions, [])
    }

    /// 旧世代が**別のプロファイル**から参照されている → 削除しない。
    /// （同じ判定を `confirmOrphanDeletion` だけに置くと、自動経路から同じ事故が起きる。）
    func testAnOldGenerationStillReferencedByAnotherProfileIsNotRetired() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .published),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation),
                         try JournalFixtures.profile(name: "別の接続先", credentialID: old)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in true })

        XCTAssertEqual(outcome.actions, [],
                       "別の接続先が使っている資格情報を削除しようとしている")
        XCTAssertEqual(outcome.journal.entries, [],
                       "孤児が残らないのに記録を残している")
    }

    /// キーチェーンにも項目が無く、誰も参照していない → 記録を消す。
    /// （残すと「押しても何も消えない削除ボタン」の行が永久に残る。）
    func testAnEntryWithNeitherAnItemNorAReferenceIsDropped() throws {
        let profileID = UUID(), generation = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: nil, state: .preparing),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: nil)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in false })

        XCTAssertEqual(outcome.journal.entries, [])
        XCTAssertEqual(outcome.actions, [])
    }

    /// §5 S7 で修正済み（計画 C C2）: 新世代が参照されず項目も無いので記録を消すとき、
    /// 旧世代がまだ誰からも参照されていなければ、旧世代を `orphanSuspected` として
    /// キーを付け替えて残す（自動削除はしない）。以前は旧世代ごと忘れていた。
    func testDroppingAnUnreferencedMissingGenerationKeepsItsPreviousGenerationAsAnOrphan() throws {
        let profileID = UUID(), generation = UUID(), old = UUID(), current = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .retireFailed),
        ])
        // 永続化済みのプロファイルは**さらに別の世代**を指している。
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: current)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { $0 == old })

        XCTAssertEqual(outcome.journal.entries,
                       [JournalFixtures.entry(profile: profileID, generation: old,
                                              previous: nil, state: .orphanSuspected)],
                       "削除されていない旧世代を記録ごと忘れている")
        XCTAssertEqual(outcome.actions, [],
                       "参照されていない旧世代を自動で削除しようとしている")
    }

    /// 計画 C C2（§5 S7）: 記録を消すとき、旧世代が永続化済みのプロファイルから
    /// **参照されている**（生きている）なら、旧世代を孤児の疑いとして残さない。
    func testDroppingAnUnreferencedMissingGenerationDoesNotTrackAPreviousGenerationStillInUse() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .publicationUncertain),
        ])
        // 永続化済みのプロファイルはまだ**旧世代**を指している（参照切替が届かなかった）。
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: old)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { $0 == old })

        XCTAssertEqual(outcome.journal.entries, [],
                       "使われている旧世代を孤児の疑いとして残している")
        XCTAssertEqual(outcome.actions, [])
    }

    /// §5 S7 で修正済み（計画 C C2）: 参照ありで項目が無いエントリが `retireFailed` なら、
    /// `published` で上書きせず `retireFailed` のまま残す（昇格の規則と同じ）。
    func testAReferencedMissingGenerationKeepsRetireFailed() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: profileID, generation: generation,
                                  previous: old, state: .retireFailed),
        ])
        let persisted = [try JournalFixtures.profile(id: profileID, credentialID: generation)]

        let outcome = CredentialReconciler.reconcile(journal: journal,
                                                     persistedProfiles: persisted,
                                                     exists: { _ in false })

        XCTAssertEqual(outcome.journal.entries,
                       [JournalFixtures.entry(profile: profileID, generation: generation,
                                              previous: old, state: .retireFailed)],
                       "旧世代の削除に失敗したという記録を published で上書きしている")
        XCTAssertEqual(outcome.actions,
                       [.requireReentry(profileID: profileID, generation: generation)])
    }

    // MARK: - 2. 利用者操作の削除は再確認してから

    func testOrphanDeletionIsAllowedOnlyWhenNoPersistedProfileReferencesTheGeneration() throws {
        let profileID = UUID(), generation = UUID()
        let entry = JournalFixtures.entry(profile: profileID, generation: generation,
                                          previous: nil, state: .orphanSuspected)

        XCTAssertEqual(CredentialReconciler.confirmOrphanDeletion(entry: entry,
                                                                  persistedProfiles: []),
                       .delete(generation: generation))
    }

    /// **別の**プロファイルが参照していても拒否する（対象を profileID だけで
    /// 判定すると、参照の付け替え後に生きている項目を消せてしまう）。
    func testOrphanDeletionIsRefusedWhenAnyPersistedProfileStillReferencesIt() throws {
        let profileID = UUID(), generation = UUID()
        let entry = JournalFixtures.entry(profile: profileID, generation: generation,
                                          previous: nil, state: .orphanSuspected)
        let other = [try JournalFixtures.profile(credentialID: generation)]

        XCTAssertEqual(CredentialReconciler.confirmOrphanDeletion(entry: entry,
                                                                  persistedProfiles: other),
                       .refuse(reason: CredentialReconciler.refuseStillReferenced))
    }

    func testOrphanDeletionIsRefusedForEveryStateOtherThanOrphanSuspected() {
        for state in CredentialJournalState.allCases where state != .orphanSuspected {
            let entry = JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                              previous: nil, state: state)
            XCTAssertEqual(CredentialReconciler.confirmOrphanDeletion(entry: entry,
                                                                      persistedProfiles: []),
                           .refuse(reason: CredentialReconciler.refuseNotOrphan),
                           "state=\(state.rawValue) を削除可能と判定している")
        }
    }

    // MARK: - 3. ジャーナル I/O

    @MainActor
    func testAnAbsentJournalStartsEmptyAndIsWritable() throws {
        let storage = InMemoryProfileStorage()
        let store = CredentialJournalStore(storage: storage,
                                           now: { JournalFixtures.fixedDate })
        XCTAssertFalse(store.isReadOnly, "不在を「読めない」と混同している")
        XCTAssertEqual(store.journal.entries, [])

        let profileID = UUID(), generation = UUID()
        try store.record(profile: profileID, generation: generation,
                         previousGeneration: nil, state: .preparing)
        XCTAssertEqual(store.journal.entries.count, 1)
        XCTAssertEqual(store.journal.entries.first?.state, .preparing)
        XCTAssertEqual(storage.writeCount, 1)
    }

    @MainActor
    func testSavingVerifiesTheWriteByReadingItBack() throws {
        let storage = MismatchingJournalStorage()
        let store = CredentialJournalStore(storage: storage,
                                           now: { JournalFixtures.fixedDate })

        XCTAssertThrowsError(try store.record(profile: UUID(), generation: UUID(),
                                              previousGeneration: nil, state: .preparing)) {
            XCTAssertEqual($0 as? CredentialJournalError, .writeNotVerified,
                           "読み戻しの不一致を成功として扱っている: \($0)")
        }
        XCTAssertEqual(store.journal.entries, [],
                       "書けていない内容をメモリ上のジャーナルへ反映している")
    }

    @MainActor
    func testACorruptedJournalIsReadOnlyAndIsNeverOverwritten() throws {
        let garbage = Data("{ これは JSON ではない".utf8)
        let storage = InMemoryProfileStorage(garbage)
        let store = CredentialJournalStore(storage: storage,
                                           now: { JournalFixtures.fixedDate })

        XCTAssertTrue(store.isReadOnly, "壊れたジャーナルを read-only にしていない")
        XCTAssertNotNil(store.lastError, "壊れた理由を黙って捨てている")
        XCTAssertThrowsError(try store.record(profile: UUID(), generation: UUID(),
                                              previousGeneration: nil, state: .preparing)) {
            XCTAssertEqual($0 as? CredentialJournalError, .readOnly)
        }
        XCTAssertEqual(storage.writeCount, 0, "壊れた元ファイルを上書きした")
        XCTAssertEqual(try storage.read(), garbage)
    }

    @MainActor
    func testAnUnreadableJournalIsReadOnlyAndNotTreatedAsAbsent() throws {
        let storage = InMemoryProfileStorage(nil, failsToRead: true)
        let store = CredentialJournalStore(storage: storage,
                                           now: { JournalFixtures.fixedDate })

        XCTAssertTrue(store.isReadOnly, "「読めない」を「無い」と読み替えている")
        XCTAssertEqual(storage.writeCount, 0)
    }

    @MainActor
    func testAJournalRoundTripsThroughTheStorageAcrossInstances() throws {
        let storage = InMemoryProfileStorage()
        let profileID = UUID(), generation = UUID(), old = UUID()
        let first = CredentialJournalStore(storage: storage,
                                           now: { JournalFixtures.fixedDate })
        try first.record(profile: profileID, generation: generation,
                         previousGeneration: old, state: .preparing)
        try first.record(profile: profileID, generation: generation,
                         previousGeneration: nil, state: .published)

        let second = CredentialJournalStore(storage: storage,
                                            now: { JournalFixtures.fixedDate })
        XCTAssertFalse(second.isReadOnly)
        XCTAssertEqual(second.journal.entries.count, 1)
        XCTAssertEqual(second.journal.entries.first?.state, .published)
        XCTAssertEqual(second.journal.entries.first?.previousGeneration, old,
                       "旧世代の値が後の段の記録で消えた（削除すべき世代を見失う）")
    }

    @MainActor
    func testForgettingAnEntryPersistsTheRemoval() throws {
        let storage = InMemoryProfileStorage()
        let profileID = UUID(), generation = UUID()
        let store = CredentialJournalStore(storage: storage,
                                           now: { JournalFixtures.fixedDate })
        try store.record(profile: profileID, generation: generation,
                         previousGeneration: nil, state: .published)
        try store.forget(profile: profileID, generation: generation)

        let reloaded = CredentialJournalStore(storage: storage,
                                              now: { JournalFixtures.fixedDate })
        XCTAssertEqual(reloaded.journal.entries, [])
    }

    func testTheJournalRejectsAnOversizedEntryListAndAFutureVersion() throws {
        let tooMany = CredentialJournal(entries: (0 ..< (CredentialJournal.maxEntries + 1))
            .map { _ in JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                              previous: nil, state: .preparing) })
        XCTAssertThrowsError(try CredentialJournal.decode(try tooMany.encoded())) {
            XCTAssertEqual($0 as? CredentialJournalError,
                           .tooManyEntries(limit: CredentialJournal.maxEntries))
        }

        let future = CredentialJournal(version: CredentialJournal.currentVersion + 1,
                                       entries: [])
        XCTAssertThrowsError(try CredentialJournal.decode(try future.encoded())) {
            XCTAssertEqual($0 as? CredentialJournalError,
                           .unsupportedVersion(CredentialJournal.currentVersion + 1))
        }

        XCTAssertThrowsError(try CredentialJournal.decode(Data()))
    }

    /// 旧世代が無いエントリ（新規プロファイル）は `previousGeneration` の**キーが
    /// 無い** JSON になる。それが読めなければ、新規保存の記録が全部読めなくなる。
    func testAnEntryWithoutAPreviousGenerationRoundTrips() throws {
        let entry = JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                          previous: nil, state: .preparing)
        let bytes = try CredentialJournal(entries: [entry]).encoded()
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let raw = try XCTUnwrap(root["entries"] as? [[String: Any]])
        XCTAssertFalse(raw[0].keys.contains("previousGeneration"),
                       "観測床: nil のキーは書かれない形であること")
        XCTAssertEqual(try CredentialJournal.decode(bytes).entries, [entry])
    }

    // MARK: - 4. ジャーナルに秘密もユーザーIDも入らない

    /// JSON のキー集合を固定する。フィールドを足したときに、
    /// 「ついでに username も入れる」変更がここで落ちる。
    func testTheJournalJSONCarriesNoSecretAndNoUsername() throws {
        let journal = CredentialJournal(entries: [
            JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                  previous: UUID(), state: .publicationUncertain),
        ])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: try journal.encoded())
            as? [String: Any])
        XCTAssertEqual(Set(root.keys), ["version", "entries"])
        let entries = try XCTUnwrap(root["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1, "走査対象が空（pin が空振りする）")
        XCTAssertEqual(Set(entries[0].keys),
                       ["profileID", "generation", "previousGeneration", "state", "updatedAt"],
                       "ジャーナルのエントリにキーが増減した（秘密・ユーザーIDの混入を確認せよ）")
    }

    /// 実装そのものにも秘密・ユーザーIDの語が現れないこと（散文は除く）。
    func testTheJournalSourceNeverTouchesASecretOrAUsername() throws {
        let source = try ContractSource.text(of: "Sources/SSTPApp/CredentialJournal.swift")
        XCTAssertTrue(source.contains("struct CredentialJournalEntry"),
                      "走査対象を読めていない（pin が空振りする）")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
        // ★ 語そのものではなく「秘密を運べる形」を禁じる。`passwordEmpty: Bool`
        //   （判定表の入力フラグ）は秘密を運べないので、素の "password" では
        //   検査にならない（偽赤になるか、緩めて偽緑になる）。
        for forbidden in ["secret", "[UInt8]", "SecureField", "kSecValueData",
                          "password:", "password =", "\\(password"] {
            XCTAssertFalse(code.contains(forbidden),
                           "ジャーナルの実装が秘密を運べる形を持っている: \(forbidden)")
        }
        // ★ 検査の検出力の自己確認: 合成入力が実際に一致すること。
        XCTAssertTrue("var buffer: [UInt8] = []".contains("[UInt8]"),
                      "検査語が合成入力に一致しない（空振り）")
        // `username` は `store`/`verify` クロージャのラベルとして通過するだけ。
        // ジャーナルの記録に渡す引数へ混ざっていないことを見る。
        for call in code.components(separatedBy: "journal.record(").dropFirst() {
            let arguments = String(call.prefix(while: { $0 != ")" }))
            XCTAssertFalse(arguments.contains("username"),
                           "ジャーナルの記録にユーザーIDを渡している: \(arguments)")
        }
        XCTAssertGreaterThanOrEqual(code.components(separatedBy: "journal.record(").count - 1, 5,
                                    "走査した記録の呼び出しが少なすぎる（pin が空振りする）")
    }

    // MARK: - 5. コミットの各段でジャーナルが進む（本番と同じ配線を走らせる）

    @MainActor
    private func runCommit(writer: RecordingJournalWriter,
                           isNew: Bool = false,
                           credentialID: UUID? = nil,
                           generation: UUID,
                           storeFails: Bool = false,
                           discardFails: Bool = false,
                           publishFails: Bool = false,
                           retireFails: Bool = false,
                           storeCalls: inout Int,
                           retired: inout [UUID]) throws -> JournaledSecureCommit.Result {
        struct Injected: Error {}
        let profile = try JournalFixtures.profile(credentialID: credentialID)
        var calls = 0
        var retiredLocal: [UUID] = []
        let result = JournaledSecureCommit.run(
            profile: profile, isNew: isNew, hasStored: credentialID != nil,
            passwordEmpty: false, usernameChanged: false, newGeneration: generation,
            journal: writer,
            existingCredentialExists: { _ in true },
            store: { _, _, _ in
                calls += 1
                if storeFails { throw Injected() }
                return Data([0x01])
            },
            verify: { _, _ in },
            discard: { _ in if discardFails { throw Injected() } },
            publish: { _ in if publishFails { throw Injected() } },
            retire: { old in
                if retireFails { throw Injected() }
                retiredLocal.append(old)
            })
        storeCalls = calls
        retired = retiredLocal
        return result
    }

    @MainActor
    func testUsernameOnlyUpdateJournalsBeforeReusingTheExactOldGeneration() throws {
        let writer = RecordingJournalWriter()
        let old = UUID(), generation = UUID()
        var profile = try JournalFixtures.profile(credentialID: old)
        profile.username = "edited-synthetic-user"
        let result = JournaledSecureCommit.run(
            profile: profile, isNew: false, hasStored: true,
            passwordEmpty: true, usernameChanged: true, newGeneration: generation,
            journal: writer,
            existingCredentialExists: { _ in true },
            store: { newID, username, source in
                XCTAssertEqual(writer.trace, ["record(preparing)"])
                XCTAssertEqual(newID, generation)
                XCTAssertEqual(username, profile.username)
                XCTAssertEqual(source, .stored(generation: old))
                return Data([0x01])
            },
            verify: { _, username in XCTAssertEqual(username, profile.username) },
            discard: { _ in XCTFail("成功時に新世代を削除した") },
            publish: { next in XCTAssertEqual(next.credentialID, generation) },
            retire: { oldID in
                XCTAssertEqual(oldID, old)
                XCTAssertEqual(writer.trace.last, "record(published)")
            })
        guard case .committed = result.outcome else { return XCTFail("保存できなかった") }
        XCTAssertEqual(writer.trace,
                       ["record(preparing)", "record(prepared)", "record(published)", "forget"])
        XCTAssertEqual(writer.reconcileCount, 1)
    }

    @MainActor
    func testTheHappyPathWalksPreparingPreparedPublishedAndThenForgetsTheEntry() throws {
        let writer = RecordingJournalWriter()
        let generation = UUID(), previous = UUID()
        var calls = 0
        var retired: [UUID] = []

        let result = try runCommit(writer: writer, credentialID: previous,
                                   generation: generation,
                                   storeCalls: &calls, retired: &retired)

        guard case .committed(let published) = result.outcome else {
            return XCTFail("committed ではない: \(result.outcome)")
        }
        XCTAssertEqual(published.credentialID, generation,
                       "公開したプロファイルが新世代を指していない")
        XCTAssertEqual(writer.trace,
                       ["record(preparing)", "record(prepared)", "record(published)", "forget"],
                       "コミットの各段でジャーナルが進んでいない: \(writer.trace)")
        XCTAssertEqual(retired, [previous], "旧世代を削除していない")
        XCTAssertEqual(writer.reconcileCount, 1, "コミット後の照合が走っていない")
        XCTAssertFalse(result.journalBlocked)
    }

    /// 旧世代の値は**最初の記録**で入る（`isNew == false` なら
    /// `credentialID ?? profile.id`）。そこを取りこぼすと削除対象を見失う。
    @MainActor
    func testTheFirstJournalRecordCarriesTheGenerationThatWillBeRetired() throws {
        let writer = RecordingJournalWriter()
        let generation = UUID(), previous = UUID()
        var calls = 0
        var retired: [UUID] = []
        _ = try runCommit(writer: writer, credentialID: previous, generation: generation,
                          storeCalls: &calls, retired: &retired)

        guard case .record(_, let recorded, let state) = try XCTUnwrap(writer.steps.first) else {
            return XCTFail("最初の記録が record ではない")
        }
        XCTAssertEqual(state, .preparing)
        XCTAssertEqual(recorded, previous, "削除する旧世代を最初の記録に残していない")
    }

    /// 新規プロファイルでは旧世代が無い（`nil`）。`profile.id` を旧世代として
    /// 記録すると、存在しない項目の削除を永久に再試行する行が残る。
    @MainActor
    func testANewProfileRecordsNoPreviousGeneration() throws {
        let writer = RecordingJournalWriter()
        var calls = 0
        var retired: [UUID] = []
        _ = try runCommit(writer: writer, isNew: true, credentialID: nil,
                          generation: UUID(), storeCalls: &calls, retired: &retired)

        guard case .record(_, let recorded, _) = try XCTUnwrap(writer.steps.first) else {
            return XCTFail("最初の記録が record ではない")
        }
        XCTAssertNil(recorded)
        XCTAssertEqual(retired, [], "新規プロファイルで旧世代の削除を呼んでいる")
    }

    /// ★ fail-closed: ジャーナルへ書けないなら**新世代を作らない**。
    @MainActor
    func testAJournalThatCannotBeWrittenStopsTheCommitBeforeCreatingAGeneration() throws {
        let writer = RecordingJournalWriter()
        writer.failsRecordingOf = .preparing
        var calls = 0
        var retired: [UUID] = []

        // §5 S8 で修正済み（計画 C C3）: 作っていない世代は破棄しない。
        //   discard が呼ばれれば throw して `cleanupFailed: true`（ロック文言）になる。
        let result = try runCommit(writer: writer, credentialID: UUID(),
                                   generation: UUID(), discardFails: true,
                                   storeCalls: &calls, retired: &retired)

        XCTAssertEqual(calls, 0, "ジャーナルへ書けないのにキーチェーンへ書いている")
        XCTAssertTrue(result.journalBlocked, "ジャーナル起因の中断が呼び出し側へ伝わらない")
        XCTAssertEqual(result.outcome, .preparationFailed(cleanupFailed: false))
        XCTAssertEqual(writer.trace, [],
                       "作らなかった世代のエントリを残している")
    }

    /// 参照切替の成否が不明 → `publicationUncertain` を残して次の照合に回す。
    @MainActor
    func testAnUncertainPublicationIsRecordedForTheNextReconcile() throws {
        let writer = RecordingJournalWriter()
        var calls = 0
        var retired: [UUID] = []

        let result = try runCommit(writer: writer, credentialID: UUID(),
                                   generation: UUID(), publishFails: true,
                                   storeCalls: &calls, retired: &retired)

        XCTAssertEqual(result.outcome, .publicationUncertain)
        XCTAssertEqual(writer.trace,
                       ["record(preparing)", "record(prepared)", "record(publicationUncertain)"],
                       "成否不明を記録していない（再起動後に照合できない）: \(writer.trace)")
        XCTAssertEqual(retired, [], "成否不明なのに旧世代を削除している")
    }

    /// 旧世代を消せなかった → `retireFailed` を残す。
    @MainActor
    func testAFailedRetirementIsRecordedSoItCanBeRetried() throws {
        let writer = RecordingJournalWriter()
        var calls = 0
        var retired: [UUID] = []

        let result = try runCommit(writer: writer, credentialID: UUID(),
                                   generation: UUID(), retireFails: true,
                                   storeCalls: &calls, retired: &retired)

        guard case .retirementFailed = result.outcome else {
            return XCTFail("retirementFailed ではない: \(result.outcome)")
        }
        XCTAssertEqual(writer.trace.last, "record(retireFailed)",
                       "旧世代の削除失敗を記録していない: \(writer.trace)")
    }

    /// 新世代の作成に失敗し、その破棄も**確認できなかった** → 孤児の疑いを残す。
    @MainActor
    func testACleanupFailureAfterAFailedPreparationLeavesAnOrphanSuspectedEntry() throws {
        let writer = RecordingJournalWriter()
        var calls = 0
        var retired: [UUID] = []

        let result = try runCommit(writer: writer, credentialID: UUID(),
                                   generation: UUID(), storeFails: true, discardFails: true,
                                   storeCalls: &calls, retired: &retired)

        XCTAssertEqual(result.outcome, .preparationFailed(cleanupFailed: true))
        XCTAssertEqual(writer.trace.last, "record(orphanSuspected)",
                       "破棄を確認できなかった項目の記録が残らない（誰も気づけない孤児）: \(writer.trace)")
    }

    /// 破棄まで確認できたなら記録を残さない（画面に無用の行を残さない）。
    @MainActor
    func testAConfirmedCleanupAfterAFailedPreparationForgetsTheEntry() throws {
        let writer = RecordingJournalWriter()
        var calls = 0
        var retired: [UUID] = []

        let result = try runCommit(writer: writer, credentialID: UUID(),
                                   generation: UUID(), storeFails: true,
                                   storeCalls: &calls, retired: &retired)

        XCTAssertEqual(result.outcome, .preparationFailed(cleanupFailed: false))
        XCTAssertEqual(writer.trace.last, "forget", "確認済みの破棄で記録が消えていない")
    }

    /// 公開が成功した後のジャーナル書き込み失敗は、**公開の失敗として報告しない**
    /// （記録できなかった事実は残す）。
    @MainActor
    func testAJournalFailureAfterASuccessfulPublicationDoesNotReportAFailedCommit() throws {
        let writer = RecordingJournalWriter()
        writer.failsRecordingOf = .published
        var calls = 0
        var retired: [UUID] = []
        let previous = UUID()

        let result = try runCommit(writer: writer, credentialID: previous,
                                   generation: UUID(),
                                   storeCalls: &calls, retired: &retired)

        guard case .committed = result.outcome else {
            return XCTFail("ジャーナルの書けなさが公開の失敗として報告された: \(result.outcome)")
        }
        XCTAssertEqual(retired, [previous])
        XCTAssertFalse(writer.notes.isEmpty, "記録できなかった事実を黙って捨てている")
    }

    // MARK: - 6. シートが本番の配線を通ること（ソース pin）

    func testTheEditorSheetCommitsThroughTheJournaledWiring() throws {
        let source = try ContractSource.text(of: "Sources/SSTPApp/ProfileEditorSheet.swift")
        XCTAssertTrue(source.contains("struct ProfileEditorSheet"),
                      "走査対象を読めていない（pin が空振りする）")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
        XCTAssertTrue(code.contains("editor.commit("),
                      "シートが検証済みの編集セッションを呼んでいない")
        let session = try ContractSource.text(of: "Sources/SSTPApp/SecureProfileEditorSession.swift")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment).joined(separator: "\n")
        XCTAssertTrue(session.contains("JournaledSecureCommit.run("),
                      "シートがジャーナル付きの配線を通っていない（記録が残らない）")
        XCTAssertTrue(session.contains("journalBlocked"),
                      "ジャーナルへ書けなかったことを画面で区別していない")
    }

    // MARK: - 7. 状態遷移の表（計画 B WP17。記述であって強制ではない）
    //
    // ★ `CredentialJournalState.transitionsInUse` は「いまのコードが取る辺」の記述。
    //   `record` は任意→任意を受け付けるので、表はコードを縛らない（縛るかは S7 の判断）。
    //   このテストは 4 つの実経路を in-memory の fake で走らせ、**ディスクへ書かれた
    //   スナップショットの連続する差**から辺を観測して、宣言と一致することを見る。
    //   辺が増減すると、どの (from, to) かを名指しして赤になる。

    private typealias Edge = CredentialJournalTransition

    /// 経路 1: `JournaledSecureCommit.run`。ジャーナル書込みの縮退
    /// （`prepared` / `published` の記録だけ失敗）も含めて、失敗の出方を全部走らせる。
    @MainActor
    private func edgesFromJournaledCommit() throws -> Set<Edge> {
        struct Injected: Error {}
        enum Fault: CaseIterable {
            case none, store, storeAndDiscard, verify, verifyAndDiscard, publish, retire
        }
        let degradedJournals: [Set<CredentialJournalState>] =
            [[], [.prepared], [.published], [.prepared, .published]]
        var edges = Set<Edge>()
        for failing in degradedJournals {
            for fault in Fault.allCases {
                let storage = try SnapshotRecordingJournalStorage(seed: CredentialJournal())
                let store = CredentialJournalStore(storage: storage,
                                                   now: { JournalFixtures.fixedDate })
                let journal = StoreBackedJournal(store: store, failing: failing)
                let profile = try JournalFixtures.profile(credentialID: UUID())
                _ = JournaledSecureCommit.run(
                    profile: profile, isNew: false, hasStored: true,
                    passwordEmpty: false, usernameChanged: false, newGeneration: UUID(),
                    journal: journal,
                    existingCredentialExists: { _ in true },
                    store: { _, _, _ in
                        if fault == .store || fault == .storeAndDiscard { throw Injected() }
                        return Data([0x01])
                    },
                    verify: { _, _ in
                        if fault == .verify || fault == .verifyAndDiscard { throw Injected() }
                    },
                    discard: { _ in
                        if fault == .storeAndDiscard || fault == .verifyAndDiscard {
                            throw Injected()
                        }
                    },
                    publish: { _ in if fault == .publish { throw Injected() } },
                    retire: { _ in if fault == .retire { throw Injected() } })
                XCTAssertEqual(storage.undecodableWrites, 0)
                edges.formUnion(storage.observedEdges)
            }
        }
        return edges
    }

    /// 経路 2: 純粋関数 `CredentialReconciler.reconcile`。入力の組合せを全部走らせる
    /// （参照の有無 × 項目の実在 / 存在確認の throw × 旧世代の有無 × 旧世代の別参照）。
    private func edgesFromPureReconcile() throws -> Set<Edge> {
        struct ExistsFailure: Error {}
        enum Presence: CaseIterable { case present, absent, throwing }
        var edges = Set<Edge>()
        for seeded in CredentialJournalState.allCases {
            for referenced in [true, false] {
                for presence in Presence.allCases {
                    for hasOld in [true, false] {
                        for oldReferencedElsewhere in [true, false] {
                            let profileID = UUID(), generation = UUID(), old = UUID()
                            var persisted: [ConnectionProfile] = []
                            if referenced {
                                persisted.append(try JournalFixtures.profile(
                                    id: profileID, credentialID: generation))
                            }
                            if oldReferencedElsewhere {
                                persisted.append(try JournalFixtures.profile(credentialID: old))
                            }
                            let before = CredentialJournal(entries: [
                                JournalFixtures.entry(profile: profileID, generation: generation,
                                                      previous: hasOld ? old : nil, state: seeded),
                            ])
                            let outcome = CredentialReconciler.reconcile(
                                journal: before, persistedProfiles: persisted,
                                exists: { _ in
                                    switch presence {
                                    case .present:  return true
                                    case .absent:   return false
                                    case .throwing: throw ExistsFailure()
                                    }
                                })
                            edges.formUnion(SnapshotRecordingJournalStorage.edges(
                                from: before, to: outcome.journal))
                        }
                    }
                }
            }
        }
        return edges
    }

    /// 経路 3: `CredentialIntegrityModel.reconcile`（昇格の永続化と、retire 失敗 →
    /// `retireFailed`）。
    @MainActor
    private func edgesFromIntegrityModel() throws -> Set<Edge> {
        var edges = Set<Edge>()
        for seeded in CredentialJournalState.allCases {
            for referenced in [true, false] {
                for present in [true, false] {
                    for removerFails in [true, false] {
                        let profileID = UUID(), generation = UUID(), old = UUID()
                        var set = ProfileSet()
                        if referenced {
                            try set.upsert(try JournalFixtures.profile(
                                id: profileID, credentialID: generation))
                        }
                        let profiles = ProfileStoreObject(
                            storage: InMemoryProfileStorage(try set.encoded()),
                            seedIfEmpty: false)
                        let storage = try SnapshotRecordingJournalStorage(seed: CredentialJournal(
                            entries: [JournalFixtures.entry(profile: profileID,
                                                            generation: generation,
                                                            previous: old, state: seeded)]))
                        let remover = RecordingCredentialItemRemover()
                        remover.fails = removerFails
                        let model = CredentialIntegrityModel(
                            profiles: profiles,
                            journalStore: CredentialJournalStore(
                                storage: storage, now: { JournalFixtures.fixedDate }),
                            probe: StubCredentialItemProbe(present: present ? [generation] : []),
                            remover: remover)
                        model.reconcile()
                        XCTAssertEqual(storage.undecodableWrites, 0)
                        edges.formUnion(storage.observedEdges)
                    }
                }
            }
        }
        return edges
    }

    /// 経路 4: `SessionCoordinator.removeSelectedProfile`（削除前に `record(... .orphanSuspected)`
    /// を既存エントリの上に重ねる）。エントリ無し（nil）と全 6 状態を種にする。
    @MainActor
    private func edgesFromProfileRemoval() throws -> Set<Edge> {
        var edges = Set<Edge>()
        let seeds: [CredentialJournalState?] = [nil] + CredentialJournalState.allCases.map { $0 }
        for seeded in seeds {
            let generation = UUID()
            let profile = try JournalFixtures.profile(credentialID: generation)
            var set = ProfileSet()
            try set.upsert(profile)
            let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try set.encoded()),
                                              seedIfEmpty: false)
            let entries = seeded.map {
                [JournalFixtures.entry(profile: profile.id, generation: generation,
                                       previous: UUID(), state: $0)]
            } ?? []
            let storage = try SnapshotRecordingJournalStorage(
                seed: CredentialJournal(entries: entries))
            let integrity = CredentialIntegrityModel(
                profiles: profiles,
                journalStore: CredentialJournalStore(storage: storage,
                                                     now: { JournalFixtures.fixedDate }),
                probe: StubCredentialItemProbe(present: [generation]),
                remover: RecordingCredentialItemRemover())
            let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                                 credentialRemover: RecordingCredentialItemRemover(),
                                                 journal: integrity)
            coordinator.removeSelectedProfile()
            XCTAssertEqual(storage.undecodableWrites, 0)
            edges.formUnion(storage.observedEdges)
        }
        return edges
    }

    @MainActor
    func testTransitionsInUseAreExactlyTheEdgesTheCodePathsTake() throws {
        var observed = Set<Edge>()
        observed.formUnion(try edgesFromJournaledCommit())
        observed.formUnion(try edgesFromPureReconcile())
        observed.formUnion(try edgesFromIntegrityModel())
        observed.formUnion(try edgesFromProfileRemoval())
        XCTAssertFalse(observed.isEmpty, "辺を 1 本も観測していない（走らせた経路が空振りしている）")

        let declared = CredentialJournalState.transitionsInUse
        let fromStates: [CredentialJournalState?] = [nil] + CredentialJournalState.allCases.map { $0 }
        for from in fromStates {
            for to in CredentialJournalState.allCases where from != to {
                let edge = Edge(from, to)
                let name = "\(from?.rawValue ?? "nil") -> \(to.rawValue)"
                XCTAssertEqual(observed.contains(edge), declared.contains(edge),
                               observed.contains(edge)
                               ? "コードが取る辺が transitionsInUse に無い: \(name)"
                               : "transitionsInUse の辺をどの経路も取らない: \(name)")
            }
        }
        XCTAssertTrue(declared.allSatisfy { $0.from != $0.to },
                      "表は状態が変わる辺だけを持つ（自己ループは遷移ではない）")
    }
}

// MARK: - 状態遷移の観測用 fake（WP17）

/// 書かれるたびに全文を残す保存先。連続するスナップショットの差が「実際に永続化された
/// 状態遷移」になる（`record` / `reconcile` / `forget` のどれが書いたかによらない）。
@MainActor
final class SnapshotRecordingJournalStorage: ProfileStorage {
    private var data: Data?
    private(set) var snapshots: [CredentialJournal]
    /// 書かれたバイト列が decode できなかった回数（0 でなければ観測が欠けている）。
    private(set) var undecodableWrites = 0

    init(seed: CredentialJournal) throws {
        data = try seed.encoded()
        snapshots = [seed]
    }

    func read() throws -> Data? { data }

    func write(_ newData: Data) {
        data = newData
        do {
            snapshots.append(try CredentialJournal.decode(newData))
        } catch {
            undecodableWrites += 1
        }
    }

    var observedEdges: Set<CredentialJournalTransition> {
        var edges = Set<CredentialJournalTransition>()
        for (before, after) in zip(snapshots, snapshots.dropFirst()) {
            edges.formUnion(Self.edges(from: before, to: after))
        }
        return edges
    }

    /// 同じエントリの状態が変わった辺と、新しく現れたエントリの `nil` 始点の辺。
    /// 消えたエントリは辺ではない（`retired` という状態は無い）。
    nonisolated static func edges(from before: CredentialJournal,
                                  to after: CredentialJournal) -> Set<CredentialJournalTransition> {
        var edges = Set<CredentialJournalTransition>()
        for entry in after.entries {
            let previous = before.entries.first { $0.id == entry.id }?.state
            if previous != entry.state {
                edges.insert(CredentialJournalTransition(previous, entry.state))
            }
        }
        return edges
    }
}

/// 実 `CredentialJournalStore` の上で `record` / `forget` を通す `CredentialJournalWriting`。
/// `failing` に入れた状態の記録だけ失敗させる（ジャーナル書込みの縮退を再現する）。
@MainActor
final class StoreBackedJournal: CredentialJournalWriting {
    private let store: CredentialJournalStore
    private let failing: Set<CredentialJournalState>

    init(store: CredentialJournalStore, failing: Set<CredentialJournalState> = []) {
        self.store = store
        self.failing = failing
    }

    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws {
        if failing.contains(state) { throw RecordingJournalWriter.InjectedWriteFailure() }
        try store.record(profile: profile, generation: generation,
                         previousGeneration: previousGeneration, state: state)
    }

    func forget(profile: UUID, generation: UUID) throws {
        try store.forget(profile: profile, generation: generation)
    }

    func noteJournalFailure(_ message: String) {}
    func reconcileAfterCommit() {}
}
