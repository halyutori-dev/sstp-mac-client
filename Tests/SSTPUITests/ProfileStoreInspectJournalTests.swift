// ProfileStoreInspectJournalTests.swift — V3 WP-C2 追加 D の赤テスト。
//
// `--profile-store-inspect` に資格情報ジャーナルの要約を足す:
//   credential-journal: absent|ok entries=N と state ごとの件数。
//   UUID も値も出さない。壊れていれば credential-journal: error <case>。
//
// `ProfileStoreInspectTests` と同じ流儀: 整形は純粋関数（`report` /
// `inspectJournal`）に切り出してあるので、合成のジャーナルを流して
// 「値が出ていないこと」を実際に確かめる。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
import SSTPMacIdentity

@MainActor
final class ProfileStoreInspectJournalTests: XCTestCase {

    private static let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func entry(state: CredentialJournalState) -> CredentialJournalEntry {
        CredentialJournalEntry(profileID: UUID(), generation: UUID(),
                               previousGeneration: UUID(), state: state,
                               updatedAt: Self.fixedDate)
    }

    // MARK: - 1. absent / ok の整形

    func testAbsentJournalReportsAbsent() {
        let outcome = ProfileStoreInspect.inspectJournal(
            storage: InMemoryProfileStorage(nil))
        XCTAssertEqual(outcome, .absent)
        let text = ProfileStoreInspect.report(read: .absent, decode: .notAttempted,
                                              legacy: .absent, journal: outcome)
        XCTAssertTrue(text.contains("credential-journal: absent"), text)
    }

    /// 状態ごとの件数がすべて出て、合計は entries の総数と一致すること。
    func testOkJournalReportsCountsPerState() throws {
        let entries = [entry(state: .preparing), entry(state: .prepared),
                        entry(state: .prepared), entry(state: .published),
                        entry(state: .retireFailed), entry(state: .publicationUncertain),
                        entry(state: .orphanSuspected), entry(state: .orphanSuspected)]
        let journal = CredentialJournal(entries: entries)
        let storage = InMemoryProfileStorage(try journal.encoded())
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        XCTAssertEqual(outcome,
                       .ok(counts: .init(entries: entries)))

        let text = ProfileStoreInspect.report(read: .ok(byteCount: 1), decode: .notAttempted,
                                              legacy: .absent, journal: outcome)
        XCTAssertTrue(text.contains("credential-journal: ok entries=8"), text)
        XCTAssertTrue(text.contains("preparing=1"), text)
        XCTAssertTrue(text.contains("prepared=2"), text)
        XCTAssertTrue(text.contains("published=1"), text)
        XCTAssertTrue(text.contains("retireFailed=1"), text)
        XCTAssertTrue(text.contains("publicationUncertain=1"), text)
        XCTAssertTrue(text.contains("orphanSuspected=2"), text)
    }

    /// `total` は手で足し合わせず entries の件数そのもの（全状態を含む journal で一致）。
    func testJournalStateCountsTotalEqualsEntryCountForAllStates() {
        let states: [CredentialJournalState] = [
            .preparing, .prepared, .prepared, .published, .retireFailed,
            .publicationUncertain, .orphanSuspected, .orphanSuspected,
        ]
        let entries = states.map { entry(state: $0) }
        XCTAssertEqual(ProfileStoreInspect.JournalStateCounts(entries: entries).total,
                       entries.count)
        XCTAssertEqual(ProfileStoreInspect.JournalStateCounts(entries: []).total, 0)
        XCTAssertEqual(ProfileStoreInspect.JournalStateCounts().total, 0)
    }

    func testEmptyJournalReportsZeroCounts() throws {
        let storage = InMemoryProfileStorage(try CredentialJournal(entries: []).encoded())
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        let text = ProfileStoreInspect.report(read: .absent, decode: .notAttempted,
                                              legacy: .absent, journal: outcome)
        XCTAssertTrue(text.contains("credential-journal: ok entries=0 preparing=0 prepared=0"
                                    + " published=0 retireFailed=0 publicationUncertain=0"
                                    + " orphanSuspected=0"), text)
    }

    // MARK: - 2. 壊れている／読めない

    func testUnreadableStorageReportsReadFailedCase() {
        let storage = InMemoryProfileStorage(nil, failsToRead: true)
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        guard case .error(let name) = outcome else {
            return XCTFail("読めない保存先を error として扱っていない: \(outcome)")
        }
        XCTAssertEqual(name, "readFailed")
        let text = ProfileStoreInspect.report(read: .absent, decode: .notAttempted,
                                              legacy: .absent, journal: outcome)
        XCTAssertTrue(text.contains("credential-journal: error readFailed"), text)
    }

    /// 版が新しすぎるジャーナルは `unsupportedVersion` として区別する。
    func testUnsupportedVersionReportsItsOwnCase() throws {
        let raw = try JSONSerialization.data(withJSONObject: [
            "version": 99, "entries": [] as [Any],
        ])
        let storage = InMemoryProfileStorage(raw)
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        XCTAssertEqual(outcome, .error("unsupportedVersion"))
    }

    /// 件数の上限を超えたジャーナルは `tooManyEntries` として区別する。
    func testTooManyEntriesReportsItsOwnCase() throws {
        let overLimit = (0..<(CredentialJournal.maxEntries + 1)).map { _ -> [String: Any] in
            ["profileID": UUID().uuidString, "generation": UUID().uuidString,
             "state": "preparing",
             "updatedAt": ISO8601DateFormatter().string(from: Self.fixedDate)]
        }
        let raw = try JSONSerialization.data(withJSONObject: [
            "version": 1, "entries": overLimit,
        ])
        let storage = InMemoryProfileStorage(raw)
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        XCTAssertEqual(outcome, .error("tooManyEntries"))
    }

    /// 壊れた JSON は `unreadable` として区別する。
    func testCorruptJSONReportsUnreadableCase() {
        let storage = InMemoryProfileStorage(Data("not json".utf8))
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        XCTAssertEqual(outcome, .error("unreadable"))
    }

    // MARK: - 3. 値は出さない（合成の UUID を流して実際に確かめる）

    func testNoUUIDOrTimestampEverReachesTheJournalReportLine() throws {
        let e = entry(state: .orphanSuspected)
        let journal = CredentialJournal(entries: [e])
        let storage = InMemoryProfileStorage(try journal.encoded())
        let outcome = ProfileStoreInspect.inspectJournal(storage: storage)
        let text = ProfileStoreInspect.report(read: .absent, decode: .notAttempted,
                                              legacy: .absent, journal: outcome)
        XCTAssertFalse(text.contains(e.profileID.uuidString), "profileID が出ている")
        XCTAssertFalse(text.contains(e.generation.uuidString), "generation が出ている")
        if let previous = e.previousGeneration {
            XCTAssertFalse(text.contains(previous.uuidString), "previousGeneration が出ている")
        }
    }

    // MARK: - 4. ソース走査: main.swift の出荷経路に配線されていること

    func testMainInvokesTheJournalSummaryThroughTheSameShippingEntry() throws {
        let code = try ContractSource.text(of: "Sources/SSTPApp/ProfileStoreInspect.swift")
        XCTAssertTrue(code.contains("inspectJournal(storage:"),
                      "run() がジャーナルの要約を組み立てていない")
        XCTAssertTrue(code.contains("credential-journal:"),
                      "credential-journal の行を出していない")
        // 値の面に触れていないこと（既存 pin と同じ語のうち、ここに現れうるもの。
        // `.username` は既存の `testTheInspectSourceNeverTouchesAValueBearingField`
        // が別の規律（`.isEmpty` としてしか使わない）で固定しているので、ここでは見ない）。
        for forbidden in ["destinationLabel", ".name", ".host", ".sni", ".port"]
            where code.contains(forbidden) {
            XCTFail("ジャーナル要約が値の面に触れている: \(forbidden)")
        }
    }
}
