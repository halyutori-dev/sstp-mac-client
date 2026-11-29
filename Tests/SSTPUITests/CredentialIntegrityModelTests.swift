// CredentialIntegrityModelTests.swift — V3 WP-A の赤テスト（照合の駆動と GUI）。
//
// 守るもの:
//   1. 照合は**永続化済み**プロファイル（`storage.read()` 由来）を根拠にする。
//      メモリ上の値を根拠にすると、ディスクへ届いていない参照切替を「公開済み」と
//      読み、生きている旧世代を削除する。
//   2. 自動で削除するのは**旧世代の retire だけ**。`orphanSuspected` は
//      自動削除しない。
//   3. 利用者が押した削除は、押された時点で永続化済み参照を読み直して
//      不一致を**再確認**してから実行する。
//   4. 確認できない（存在確認の throw、保存の読み直し失敗、ジャーナルが壊れている）
//      ときは何も削除せず、理由を画面に残す。
//   5. 未処理 0 件でも画面に文が出る（描かれない状態は「起きていない」と読まれる）。
//
// すべて in-memory・合成値。production の Keychain にも利用者の実データにも触れない。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore

/// 削除要求を**記録するだけ**の fake。production の Keychain には触れない。
final class RecordingCredentialItemRemover: CredentialItemRemoving {
    struct InjectedFailure: Error, CustomStringConvertible {
        var description: String { "注入した削除失敗（検証用）" }
    }

    private(set) var deleted: [UUID] = []
    var fails = false

    func delete(generation: UUID) throws {
        if fails { throw InjectedFailure() }
        deleted.append(generation)
    }
}

/// 存在確認の fake。`throws` を注入できる（確認不能を不在と読まないため）。
struct StubCredentialItemProbe: CredentialItemProbing {
    struct InjectedFailure: Error, CustomStringConvertible {
        var description: String { "注入した存在確認失敗（検証用）" }
    }

    var present: Set<UUID> = []
    var throwsFailure = false

    func exists(profileID: UUID) throws -> Bool {
        if throwsFailure { throw InjectedFailure() }
        return present.contains(profileID)
    }
}

@MainActor
final class CredentialIntegrityModelTests: XCTestCase {

    private struct Harness {
        let model: CredentialIntegrityModel
        let remover: RecordingCredentialItemRemover
        let journalStorage: InMemoryProfileStorage
        let profileStorage: InMemoryProfileStorage
        let profiles: ProfileStoreObject
    }

    /// 永続化済みの ProfileSet と、そこから独立したジャーナルを in-memory で組む。
    private func makeHarness(persisted: [ConnectionProfile],
                             entries: [CredentialJournalEntry],
                             probe: StubCredentialItemProbe,
                             profileStorageFailsToRead: Bool = false,
                             corruptProfileBytes: Bool = false) throws -> Harness {
        var set = ProfileSet()
        for p in persisted { try set.upsert(p) }
        var bytes = try set.encoded()
        if corruptProfileBytes {
            // 1 件だけ壊す（寛容 decode なら残りを返すが、照合は止めなければならない）。
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes)
                as? [String: Any])
            var raw = try XCTUnwrap(root["profiles"] as? [Any])
            raw[0] = ["name": "壊れた接続先"]
            root["profiles"] = raw
            bytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
        let profileStorage = InMemoryProfileStorage(bytes,
                                                    failsToRead: profileStorageFailsToRead)
        let profiles = ProfileStoreObject(storage: profileStorage, seedIfEmpty: false)

        let journalStorage = InMemoryProfileStorage(
            entries.isEmpty ? nil : try CredentialJournal(entries: entries).encoded())
        let journalStore = CredentialJournalStore(storage: journalStorage,
                                                  now: { JournalFixtures.fixedDate })
        let remover = RecordingCredentialItemRemover()
        let model = CredentialIntegrityModel(profiles: profiles, journalStore: journalStore,
                                             probe: probe, remover: remover)
        return Harness(model: model, remover: remover,
                       journalStorage: journalStorage, profileStorage: profileStorage,
                       profiles: profiles)
    }

    // MARK: - 1. 旧世代の retire は自動で走り、記録が消える

    func testReconcileRetiresTheOldGenerationAndClearsTheEntry() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: old, state: .publicationUncertain)],
            probe: StubCredentialItemProbe(present: [generation]))

        h.model.reconcile()

        XCTAssertEqual(h.remover.deleted, [old], "永続化済み参照で確認した旧世代を削除していない")
        XCTAssertEqual(h.model.entries, [], "削除できたのに記録が残っている")
        XCTAssertNil(h.model.lastError)
        XCTAssertFalse(h.model.summary.isEmpty, "0 件でも文を出していない")
    }

    func testAFailedRetirementKeepsTheEntryAsRetireFailedAndSaysSo() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: old, state: .published)],
            probe: StubCredentialItemProbe(present: [generation]))
        h.remover.fails = true

        h.model.reconcile()

        XCTAssertEqual(h.model.entries.count, 1)
        XCTAssertEqual(h.model.entries.first?.state, .retireFailed)
        XCTAssertNotNil(h.model.lastError, "削除の失敗を黙って捨てている")

        // 記録は**ディスクに残る**（次の起動で再試行できる）。
        let reloaded = CredentialJournalStore(storage: h.journalStorage,
                                              now: { JournalFixtures.fixedDate })
        XCTAssertEqual(reloaded.journal.entries.first?.state, .retireFailed,
                       "失敗した削除の再試行の手がかりがディスクに残っていない")
    }

    // MARK: - 2. 孤児は自動削除しない

    func testAnOrphanSuspectedEntryIsNeverDeletedAutomatically() throws {
        let profileID = UUID(), generation = UUID()
        // 永続化済みのプロファイルは**この世代を指していない**（旧形式のまま）。
        let profile = try JournalFixtures.profile(id: profileID, credentialID: nil)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: nil, state: .prepared)],
            probe: StubCredentialItemProbe(present: [generation]))

        h.model.reconcile()

        XCTAssertEqual(h.remover.deleted, [],
                       "参照されていない疑いの項目を自動で削除した（利用者操作でしか消さない）")
        XCTAssertEqual(h.model.entries.first?.state, .orphanSuspected)
        XCTAssertTrue(h.model.summary.contains("1"), "未処理の件数を出していない: \(h.model.summary)")
    }

    // MARK: - 3. 利用者操作の削除は押された時点で再確認する

    func testDeletingAnOrphanRechecksThePersistedReferenceAndThenDeletes() throws {
        let profileID = UUID(), generation = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: nil)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: nil, state: .orphanSuspected)],
            probe: StubCredentialItemProbe(present: [generation]))

        h.model.reconcile()
        let entry = try XCTUnwrap(h.model.entries.first)
        h.model.deleteOrphan(entry)

        XCTAssertEqual(h.remover.deleted, [generation])
        XCTAssertEqual(h.model.entries, [])
        XCTAssertNil(h.model.lastError)
    }

    /// §5 S7 で修正済み（計画 C C2）: 旧世代を持つ孤児を利用者が削除したら、
    /// まだ誰からも参照されていない旧世代を `orphanSuspected` として残す。
    /// 以前は旧世代ごと記録から忘れていた。
    func testDeletingAnOrphanWithAPreviousGenerationKeepsThePreviousGenerationTracked() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: nil)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: old, state: .orphanSuspected)],
            probe: StubCredentialItemProbe(present: [generation, old]))

        h.model.reconcile()
        let entry = try XCTUnwrap(h.model.entries.first)
        h.model.deleteOrphan(entry)

        XCTAssertEqual(h.remover.deleted, [generation])
        XCTAssertEqual(h.model.entries,
                       [JournalFixtures.entry(profile: profileID, generation: old,
                                              previous: nil, state: .orphanSuspected)],
                       "削除されていない旧世代を記録ごと忘れている")
        let reloaded = CredentialJournalStore(storage: h.journalStorage,
                                              now: { JournalFixtures.fixedDate })
        XCTAssertEqual(reloaded.journal.entries, h.model.entries,
                       "残した旧世代がディスクの記録に無い")
        XCTAssertNil(h.model.lastError)
    }

    /// §5 S1 で修正済み（計画 C C1）: 旧形式プロファイル（`credentialID == nil`、保存キーは `id`）が
    /// 世代 = `id` の項目を指しているなら「参照されている」。整合として落ち、削除は拒否される。
    func testALegacyProfileKeyedByItsIDIsNeverTreatedAsAnOrphan() throws {
        let profileID = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: nil)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: profileID,
                                            previous: nil, state: .orphanSuspected)],
            probe: StubCredentialItemProbe(present: [profileID]))

        h.model.reconcile()
        let entry = JournalFixtures.entry(profile: profileID, generation: profileID,
                                          previous: nil, state: .orphanSuspected)
        h.model.deleteOrphan(entry)

        XCTAssertEqual(h.remover.deleted, [], "旧形式プロファイルが使っている項目を削除した")
        XCTAssertFalse(h.model.entries.contains { $0.state == .orphanSuspected },
                       "旧形式プロファイルの項目が孤児候補として残っている")
    }

    /// 押されたときに**保存が変わっていた**（参照が戻っていた）→ 削除しない。
    func testDeletingAnOrphanIsRefusedWhenThePersistedProfileReferencesItAgain() throws {
        let profileID = UUID(), generation = UUID()
        let stale = JournalFixtures.entry(profile: profileID, generation: generation,
                                          previous: nil, state: .orphanSuspected)
        // 永続化済みのプロファイルは**この世代を指している**。
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let h = try makeHarness(persisted: [profile], entries: [stale],
                                probe: StubCredentialItemProbe(present: [generation]))

        h.model.deleteOrphan(stale)

        XCTAssertEqual(h.remover.deleted, [],
                       "参照されている資格情報を利用者操作で削除した")
        XCTAssertEqual(h.model.lastError, CredentialReconciler.refuseStillReferenced)
    }

    /// 保存を読み直せない → 削除しない（「確認できませんでした」）。
    func testDeletingAnOrphanIsRefusedWhenThePersistedProfilesCannotBeRead() throws {
        let profileID = UUID(), generation = UUID()
        let entry = JournalFixtures.entry(profile: profileID, generation: generation,
                                          previous: nil, state: .orphanSuspected)
        let h = try makeHarness(persisted: [], entries: [entry],
                                probe: StubCredentialItemProbe(present: [generation]),
                                profileStorageFailsToRead: true)

        h.model.deleteOrphan(entry)

        XCTAssertEqual(h.remover.deleted, [], "確認できないのに削除した")
        XCTAssertNotNil(h.model.lastError)
    }

    // MARK: - 4. 確認できないときは何もしない

    func testAnExistenceCheckThatThrowsDeletesNothingAndReportsIt() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let entry = JournalFixtures.entry(profile: profileID, generation: generation,
                                          previous: old, state: .published)
        let h = try makeHarness(persisted: [profile], entries: [entry],
                                probe: StubCredentialItemProbe(throwsFailure: true))

        h.model.reconcile()

        XCTAssertEqual(h.remover.deleted, [], "確認不能なのに削除した")
        XCTAssertEqual(h.model.entries.first?.state, .published, "確認不能で状態を書き換えた")
        XCTAssertEqual(h.model.unverifiable, [generation],
                       "確認できなかったことを画面へ出していない")
    }

    /// 保存された接続先が 1 件でも読めない → 照合そのものを止める。
    /// （寛容 decode で 1 件落とすと、落ちた 1 件が参照していた世代を
    ///   「参照されていない」と誤判定する。）
    func testOneUnreadableProfileStopsTheWholeReconciliation() throws {
        let profileID = UUID(), generation = UUID(), old = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: old, state: .published)],
            probe: StubCredentialItemProbe(present: [generation]),
            corruptProfileBytes: true)

        h.model.reconcile()

        XCTAssertEqual(h.remover.deleted, [],
                       "保存を完全に読めていないのに削除の判断をした")
        XCTAssertNotNil(h.model.lastError, "照合できなかった理由を黙って捨てている")
    }

    /// ジャーナルが壊れている → 記録は fail-closed（throw）で、元ファイルは無傷。
    func testACorruptedJournalFailsClosedAndIsNotOverwritten() throws {
        let garbage = Data("{ 壊れたジャーナル".utf8)
        let journalStorage = InMemoryProfileStorage(garbage)
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try ProfileSet().encoded()),
                                          seedIfEmpty: false)
        let remover = RecordingCredentialItemRemover()
        let model = CredentialIntegrityModel(
            profiles: profiles,
            journalStore: CredentialJournalStore(storage: journalStorage,
                                                 now: { JournalFixtures.fixedDate }),
            probe: StubCredentialItemProbe(), remover: remover)

        XCTAssertThrowsError(try model.record(profile: UUID(), generation: UUID(),
                                              previousGeneration: nil, state: .preparing))
        model.reconcile()

        XCTAssertEqual(journalStorage.writeCount, 0, "壊れたジャーナルを上書きした")
        XCTAssertEqual(try journalStorage.read(), garbage)
        XCTAssertEqual(remover.deleted, [])
        XCTAssertNotNil(model.lastError)
        XCTAssertFalse(model.summary.isEmpty)
    }

    // MARK: - 5. 画面（ソース pin）

    /// 設定画面に「資格情報の整合性」節があり、未処理件数・状態・再処理・
    /// 孤児の削除（確認ダイアログ付き）が出ていること。
    func testTheSettingsScreenShowsTheIntegritySectionWithItsControls() throws {
        let source = try ContractSource.text(of: "Sources/SSTPApp/SettingsView.swift")
        XCTAssertTrue(source.contains("struct SettingsView"),
                      "走査対象を読めていない（pin が空振りする）")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")

        XCTAssertTrue(code.contains("資格情報の整合性"), "整合性の節が無い")
        XCTAssertTrue(code.contains("integrity.summary"),
                      "未処理件数（0 件を含む）の文を出していない")
        XCTAssertTrue(code.contains("integrity.entries"), "未処理エントリの一覧が無い")
        XCTAssertTrue(code.contains("state.displayName"), "各エントリの状態を出していない")
        XCTAssertTrue(code.contains("integrity.reconcile()"), "「再処理」の導線が無い")
        XCTAssertTrue(code.contains("deleteOrphan"), "孤児の削除ボタンが無い")
        XCTAssertTrue(code.contains("confirmationDialog"),
                      "削除に確認ダイアログが無い（不可逆な操作を 1 クリックで実行している）")
        XCTAssertTrue(code.contains("再入力"), "参照先が無い項目の再入力導線が無い")
    }

    /// 起動時に照合が走ること。
    func testTheAppReconcilesOnLaunch() throws {
        let source = try ContractSource.text(of: "Sources/SSTPApp/SSTPClientApp.swift")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
        XCTAssertTrue(code.contains("struct SSTPClientApp"),
                      "走査対象を読めていない（pin が空振りする）")
        XCTAssertTrue(code.contains("integrity.reconcile()"),
                      "起動時に照合していない（再起動をまたいだ復旧が走らない）")
    }

    /// 一覧に出せない状態が無いこと（「何も描かない」組み合わせを作らない）。
    func testEveryJournalStateHasVisibleCopy() {
        XCTAssertEqual(CredentialJournalState.allCases.count, 6,
                       "状態が増減した（画面の文言も見直すこと）")
        for state in CredentialJournalState.allCases {
            XCTAssertFalse(state.displayName.isEmpty, "\(state.rawValue) の状態名が空")
            XCTAssertFalse(state.explanation.isEmpty, "\(state.rawValue) の説明が空")
        }
        XCTAssertEqual(Set(CredentialJournalState.allCases.map(\.displayName)).count, 6,
                       "状態名が重複している（別の状態が同じに見える）")
    }

    // MARK: - 6. `summary` の文（計画 B WP19 段 6。特性化: 期待値は WP19 前の
    //   `refresh()` の多段 `+=` と、照合できない 2 経路・初期値のリテラルを写したもの）

    /// 一部の世代だけ確認不能にできる fake（`StubCredentialItemProbe` は全部か無しか）。
    private struct PartialProbe: CredentialItemProbing {
        struct InjectedFailure: Error {}
        var present: Set<UUID> = []
        var throwing: Set<UUID> = []
        func exists(profileID: UUID) throws -> Bool {
            if throwing.contains(profileID) { throw InjectedFailure() }
            return present.contains(profileID)
        }
    }

    /// 照合する前（起動直後、`.task` の reconcile より前）の文。
    func testTheSummaryBeforeTheFirstReconciliation() throws {
        let h = try makeHarness(persisted: [], entries: [], probe: StubCredentialItemProbe())
        XCTAssertEqual(h.model.summary, "まだ照合していません。")
    }

    func testTheSummaryWithNoPendingEntries() throws {
        let h = try makeHarness(persisted: [], entries: [], probe: StubCredentialItemProbe())
        h.model.reconcile()
        XCTAssertEqual(h.model.entries, [])
        XCTAssertEqual(h.model.summary, "未処理の資格情報はありません。")
    }

    func testTheSummaryCountsThePendingEntries() throws {
        let a = UUID(), b = UUID()
        // 永続化済みの参照はどちらの世代も指していない → 2 件とも孤児の疑いで残る。
        let h = try makeHarness(
            persisted: [],
            entries: [JournalFixtures.entry(profile: UUID(), generation: a, previous: nil,
                                            state: .prepared),
                      JournalFixtures.entry(profile: UUID(), generation: b, previous: nil,
                                            state: .prepared)],
            probe: StubCredentialItemProbe(present: [a, b]))
        h.model.reconcile()
        XCTAssertEqual(h.model.entries.count, 2)
        XCTAssertEqual(h.model.summary, "未処理の資格情報が 2 件あります。")
    }

    func testTheSummaryNamesTheUnverifiableEntries() throws {
        let profileID = UUID(), generation = UUID()
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: UUID(), state: .published)],
            probe: StubCredentialItemProbe(throwsFailure: true))
        h.model.reconcile()
        XCTAssertEqual(h.model.unverifiable, [generation], "前提: 確認不能が 1 件")
        XCTAssertEqual(h.model.summary,
                       "未処理の資格情報が 1 件あります。 うち 1 件は状態を確認できませんでした。")
    }

    func testTheSummaryNamesTheEntriesThatNeedReentry() throws {
        let profileID = UUID(), generation = UUID()
        // 参照はあるのにキーチェーンに項目が無い → 再入力が必要。
        let profile = try JournalFixtures.profile(id: profileID, credentialID: generation)
        let h = try makeHarness(
            persisted: [profile],
            entries: [JournalFixtures.entry(profile: profileID, generation: generation,
                                            previous: nil, state: .published)],
            probe: StubCredentialItemProbe(present: []))
        h.model.reconcile()
        XCTAssertEqual(h.model.reentryNeeded.count, 1, "前提: 再入力が必要な世代が 1 件")
        XCTAssertEqual(h.model.summary,
                       "未処理の資格情報が 1 件あります。 うち 1 件はパスワードの再入力が必要です。")
    }

    /// 両方あるときの並び（確認不能 → 再入力）。
    func testTheSummaryListsUnverifiableBeforeReentry() throws {
        let p1 = UUID(), g1 = UUID(), p2 = UUID(), g2 = UUID()
        let h = try makeHarness(
            persisted: [try JournalFixtures.profile(id: p1, credentialID: g1),
                        try JournalFixtures.profile(id: p2, credentialID: g2)],
            entries: [JournalFixtures.entry(profile: p1, generation: g1, previous: nil,
                                            state: .published),
                      JournalFixtures.entry(profile: p2, generation: g2, previous: nil,
                                            state: .published)],
            probe: StubCredentialItemProbe())
        // `makeHarness` は Stub を受けるので、確認不能を 1 件だけ作るモデルを組み直す。
        let model = CredentialIntegrityModel(profiles: h.profiles,
                                             journalStore: CredentialJournalStore(
                                                storage: h.journalStorage,
                                                now: { JournalFixtures.fixedDate }),
                                             probe: PartialProbe(throwing: [g1]),
                                             remover: h.remover)
        model.reconcile()
        XCTAssertEqual(model.entries.count, 2)
        XCTAssertEqual(model.unverifiable, [g1])
        XCTAssertEqual(model.reentryNeeded.count, 1)
        XCTAssertEqual(model.summary,
                       "未処理の資格情報が 2 件あります。 うち 1 件は状態を確認できませんでした。"
                       + " うち 1 件はパスワードの再入力が必要です。")
    }

    /// 保存された接続先を読み直せない経路: 一覧は持ち越すが、文は件数から作らない。
    /// その後の記録（`record`）では件数の文へ戻る。
    func testTheSummaryWhenThePersistedProfilesCannotBeReadAndAfterTheNextRecord() throws {
        let generation = UUID()
        let h = try makeHarness(
            persisted: [],
            entries: [JournalFixtures.entry(profile: UUID(), generation: generation,
                                            previous: nil, state: .orphanSuspected)],
            probe: StubCredentialItemProbe(present: [generation]),
            profileStorageFailsToRead: true)
        h.model.reconcile()
        XCTAssertEqual(h.model.entries.count, 1, "前提: 一覧は持ち越す")
        XCTAssertEqual(h.model.summary, "保存された接続先を読み直せないため、照合できません。")

        try h.model.record(profile: UUID(), generation: UUID(), previousGeneration: nil,
                           state: .preparing)
        XCTAssertEqual(h.model.summary, "未処理の資格情報が 2 件あります。")
    }

    /// 資格情報の記録（ジャーナル）が壊れていて読めない経路。
    func testTheSummaryWhenTheJournalCannotBeRead() throws {
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try ProfileSet().encoded()),
                                          seedIfEmpty: false)
        let model = CredentialIntegrityModel(
            profiles: profiles,
            journalStore: CredentialJournalStore(storage: InMemoryProfileStorage(Data("{ 壊れた".utf8)),
                                                 now: { JournalFixtures.fixedDate }),
            probe: StubCredentialItemProbe(), remover: RecordingCredentialItemRemover())
        model.reconcile()
        XCTAssertEqual(model.entries, [])
        XCTAssertEqual(model.summary, "資格情報の記録を読めないため、照合できません。")
    }
}
