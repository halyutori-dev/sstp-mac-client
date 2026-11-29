// ProfileStoreObjectRecoveryTests.swift — V8 WP-2: V6-04 残り。
//
// `ProfileStoreObject.persist()` が失敗したときの `recoverMemoryAfterFailedWrite()`
// の故障形 a〜d と、`remove(id:)`/`select(id:)` でも同じ規律が働くこと（e）を、
// `ProfileStoreObject` を直接（`SessionCoordinator` を経由せず）固定する。
//
// ★ ここで検査する挙動はすでに `ProfileStoreObject.swift` に実装済み
//   （このファイルはその実装を変更しない — WP-2 の所有ファイル外）。よって
//   このファイルのテストは自然には赤にならない。報告に mutation 確認
//   （実装を 1 行壊して赤を確認し、戻す）の結果を貼る。
//
// ★ `ProfileStorage.write` は non-throwing なので「write が throw する」ことは
//   表現できない。代わりに「write を黙って捨てる」（`dropsWrites`）で表現する
//   （brief の指示どおり）。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore

/// `save`/`remove`/`select` の内部 `persist()` に対する故障を注入する
/// `ProfileStorage` の fake。「着地したか」（`dropsWrites`）と「直後の読み戻しが
/// どう故障するか」（`readAfterWrite`）を分けて表現する
/// （`SecureProfileEditorSessionTests.EditorFaultStorage` と同じ考え方）。
private final class RecoveryFaultStorage: ProfileStorage {

    enum ReadAfterWrite {
        /// 直後の読み戻しが 1 回だけ throw し、以降は成功する（着地はしている）。
        case failsOnce
        /// 最初の書き込みの直後の読み戻しだけが 1 回 throw する。2 回目以降の書き込みは
        /// 読み戻しも成功する（連続操作で「前の失敗」と「今回の成功」を区別するため）。
        case failsFirstWriteOnly
        /// 直後の読み戻しから恒久的に throw する（着地はしているが読めない）。
        case failsForever
        /// 直後の読み戻しが壊れたバイト列を返す（着地はしているが decode できない）。
        case corruptForever
        /// 何も故障しない。
        case none
    }

    struct InjectedFailure: Error, CustomStringConvertible {
        var description: String { "注入した読み取り失敗（検証用）" }
    }

    private var data: Data?
    private let dropsWrites: Bool
    private let behavior: ReadAfterWrite
    private var remainingFailures = 0
    private(set) var writeCount = 0

    init(_ data: Data?, dropsWrites: Bool = false, readAfterWrite: ReadAfterWrite = .none) {
        self.data = data
        self.dropsWrites = dropsWrites
        self.behavior = readAfterWrite
    }

    func read() throws -> Data? {
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw InjectedFailure()
        }
        // `writeCount > 0` = 初回ロードより後（= 少なくとも 1 回書き込みが試みられた後）。
        // 初回ロードの読み取りまで壊すと、故障の注入前にストアが read-only へ落ちてしまう。
        if writeCount > 0 {
            switch behavior {
            case .failsForever: throw InjectedFailure()
            case .corruptForever: return Data([0xFF, 0x00, 0xFF])
            case .failsOnce, .failsFirstWriteOnly, .none: break
            }
        }
        return data
    }

    func write(_ newData: Data) {
        writeCount += 1
        guard !dropsWrites else { return }
        data = newData
        if behavior == .failsOnce { remainingFailures = 1 }
        if behavior == .failsFirstWriteOnly && writeCount == 1 { remainingFailures = 1 }
    }
}

@MainActor
final class ProfileStoreObjectRecoveryTests: XCTestCase {

    private func makeExisting() throws -> (set: ProfileSet, profile: ConnectionProfile) {
        var set = ProfileSet()
        let profile = try ConnectionProfile.make(name: "旧", host: "old.example", port: 443,
                                                  sni: "", username: "u-old")
        try set.upsert(profile)
        return (set, profile)
    }

    // MARK: - a. save: write 着地 + 直後の read が 1 回 throw

    func testSaveWithLandedWriteAndOnceFailingReadbackKeepsWritableAndMatchesDisk() throws {
        let (set, existing) = try makeExisting()
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsOnce)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let updated = try ConnectionProfile.make(id: existing.id, name: "新", host: "new.example",
                                                  port: 443, sni: "", username: "u-new")

        try profiles.save(updated)

        XCTAssertNotNil(profiles.lastError, "着地直後の読み戻し失敗を黙って捨ててはならない")
        XCTAssertEqual(profiles.profileSet.profiles.first?.host, "new.example",
                       "着地している以上、メモリはディスクの新世代と一致するはず")
        XCTAssertFalse(profiles.hasUnverifiedWrite)
        XCTAssertFalse(profiles.isReadOnly)
    }

    // MARK: - a'. save の戻り値は「この保存が確認できたか」（WP15）

    /// 1 回目は読み戻し失敗、2 回目は成功。戻り値が `lastError` の後読みに頼らず、
    /// 各回の結果をそのまま表すこと（2 回目の成功が 1 回目の失敗を消しても、
    /// 1 回目の戻り値は false のまま）。
    func testSaveReturnsWhetherThisWriteWasVerifiedAcrossConsecutiveSaves() throws {
        let (set, existing) = try makeExisting()
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsFirstWriteOnly)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let first = try ConnectionProfile.make(id: existing.id, name: "一", host: "one.example",
                                               port: 443, sni: "", username: "u-one")
        let second = try ConnectionProfile.make(id: existing.id, name: "二", host: "two.example",
                                                port: 443, sni: "", username: "u-two")

        let firstVerified = try profiles.save(first)
        XCTAssertFalse(firstVerified, "読み戻しが確認できなかった保存は false")
        XCTAssertNotNil(profiles.lastError)

        let secondVerified = try profiles.save(second)
        XCTAssertTrue(secondVerified, "読み戻しが一致した保存は true")
        XCTAssertNil(profiles.lastError, "成功は lastError を消す（だから戻り値が要る）")
        XCTAssertEqual(profiles.profileSet.profiles.first?.host, "two.example")
    }

    // MARK: - b. save: write 捨て（ディスクは旧のまま）

    func testSaveWithDroppedWriteKeepsOldProfileSetAndReportsError() throws {
        let (set, existing) = try makeExisting()
        let storage = RecoveryFaultStorage(try set.encoded(), dropsWrites: true)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let updated = try ConnectionProfile.make(id: existing.id, name: "新", host: "new.example",
                                                  port: 443, sni: "", username: "u-new")

        try profiles.save(updated)

        XCTAssertEqual(profiles.profileSet.profiles.first?.host, "old.example",
                       "書き込みが届いていない以上、メモリはディスクの旧世代を維持するはず"
                       + "（旧メモリへ無条件に戻すのではなく、ディスクの実状態を採用した結果が旧と一致する）")
        XCTAssertNotNil(profiles.lastError)
        XCTAssertFalse(profiles.hasUnverifiedWrite)
    }

    // MARK: - c. save: write 着地 + read が恒久 throw

    func testSaveWithLandedWriteAndPermanentlyFailingReadbackLocksTheStore() throws {
        let (set, existing) = try makeExisting()
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsForever)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let updated = try ConnectionProfile.make(id: existing.id, name: "新", host: "new.example",
                                                  port: 443, sni: "", username: "u-new")

        try profiles.save(updated)

        XCTAssertTrue(profiles.hasUnverifiedWrite)
        XCTAssertTrue(profiles.isReadOnly)
        XCTAssertTrue(profiles.profileSet.profiles.isEmpty, "確認不能に落ちたら公開しない")

        XCTAssertThrowsError(try profiles.save(updated), "ロック後の save は throw するはず")
        XCTAssertFalse(profiles.remove(id: existing.id), "ロック後の remove は false のはず")
        XCTAssertFalse(profiles.select(id: existing.id), "ロック後の select は false のはず")
        XCTAssertTrue(profiles.profileSet.profiles.isEmpty)
    }

    // MARK: - d. save: read が壊れたバイト列を返す（decode 失敗）→ c と同じ

    func testSaveWithLandedWriteAndCorruptReadbackLocksTheStoreLikePermanentFailure() throws {
        let (set, existing) = try makeExisting()
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .corruptForever)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let updated = try ConnectionProfile.make(id: existing.id, name: "新", host: "new.example",
                                                  port: 443, sni: "", username: "u-new")

        try profiles.save(updated)

        XCTAssertTrue(profiles.hasUnverifiedWrite)
        XCTAssertTrue(profiles.isReadOnly)
        XCTAssertTrue(profiles.profileSet.profiles.isEmpty)
    }

    // MARK: - e. remove(id:) でも a/c が成立

    func testRemoveWithLandedWriteAndOnceFailingReadbackRecoversToDiskButReturnsFalse() throws {
        var set = ProfileSet()
        let keep = try ConnectionProfile.make(name: "残す", host: "keep.example", port: 443,
                                              sni: "", username: "u-keep")
        let drop = try ConnectionProfile.make(name: "消す", host: "drop.example", port: 443,
                                              sni: "", username: "u-drop")
        try set.upsert(keep)
        try set.upsert(drop)
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsOnce)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)

        let removed = profiles.remove(id: drop.id)

        // ★ これが F7-02 の機構そのもの: 着地している（recover が実際に確認する）のに、
        //   persist() 自身の最初の読み戻しが throw したので remove() は false を返す。
        XCTAssertFalse(removed,
                       "persist() の直後の読み戻し失敗は catch で無条件に false を返す（F7-02 の前提）")
        XCTAssertNotNil(profiles.lastError)
        XCTAssertFalse(profiles.hasUnverifiedWrite)
        XCTAssertFalse(profiles.profileSet.profiles.contains { $0.id == drop.id },
                       "着地している以上、メモリはディスクの新状態（削除後）と一致するはず")
    }

    func testRemoveWithLandedWriteAndPermanentlyFailingReadbackLocksTheStore() throws {
        var set = ProfileSet()
        let keep = try ConnectionProfile.make(name: "残す", host: "keep.example", port: 443,
                                              sni: "", username: "u-keep")
        try set.upsert(keep)
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsForever)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)

        let removed = profiles.remove(id: keep.id)

        XCTAssertFalse(removed)
        XCTAssertTrue(profiles.hasUnverifiedWrite)
        XCTAssertTrue(profiles.isReadOnly)
        XCTAssertTrue(profiles.profileSet.profiles.isEmpty)
        XCTAssertFalse(profiles.remove(id: keep.id), "以降 remove は false のまま")
        XCTAssertFalse(profiles.select(id: keep.id), "以降 select は false のまま")
    }

    // MARK: - e. select(id:) でも a/c が成立

    func testSelectWithLandedWriteAndOnceFailingReadbackRecoversToDiskButReturnsFalse() throws {
        var set = ProfileSet()
        let first = try ConnectionProfile.make(name: "P0", host: "h0.example", port: 443,
                                               sni: "", username: "u0")
        let second = try ConnectionProfile.make(name: "P1", host: "h1.example", port: 443,
                                                sni: "", username: "u1")
        try set.upsert(first)
        try set.upsert(second)
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsOnce)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        XCTAssertEqual(profiles.selected?.id, first.id, "前提: 1 件目が自動的に選択されている")

        let selected = profiles.select(id: second.id)

        XCTAssertFalse(selected,
                       "persist() の直後の読み戻し失敗は catch で無条件に false を返す（F7-02 と同じ機構）")
        XCTAssertNotNil(profiles.lastError)
        XCTAssertFalse(profiles.hasUnverifiedWrite)
        XCTAssertEqual(profiles.profileSet.selectedID, second.id,
                       "着地している以上、メモリの選択はディスクの新状態（second）と一致するはず")
    }

    func testSelectWithLandedWriteAndPermanentlyFailingReadbackLocksTheStore() throws {
        var set = ProfileSet()
        let first = try ConnectionProfile.make(name: "P0", host: "h0.example", port: 443,
                                               sni: "", username: "u0")
        let second = try ConnectionProfile.make(name: "P1", host: "h1.example", port: 443,
                                                sni: "", username: "u1")
        try set.upsert(first)
        try set.upsert(second)
        let storage = RecoveryFaultStorage(try set.encoded(), readAfterWrite: .failsForever)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)

        let selected = profiles.select(id: second.id)

        XCTAssertFalse(selected)
        XCTAssertTrue(profiles.hasUnverifiedWrite)
        XCTAssertTrue(profiles.isReadOnly)
        XCTAssertTrue(profiles.profileSet.profiles.isEmpty)
    }
}
