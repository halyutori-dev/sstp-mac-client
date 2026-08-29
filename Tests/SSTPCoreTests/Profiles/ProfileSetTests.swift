// ProfileSetTests.swift — 「保存された複数の接続先から選ぶ」ことの性質。
//
// ★ このファイルが守る最重要の不変条件:
//   **選択が実在しないプロファイルを指したままにならない。**
//   指したままにすると「接続」ボタンが宛先の無い接続を試み、画面は理由も出さずに
//   未接続へ戻る（このリポジトリで何度も踏んだ「黙った失敗」の形）。
//   だから削除・復元・不正 id のすべての経路で、選択の整合性を固定する。

import XCTest
@testable import SSTPCore

final class ProfileSetTests: XCTestCase {

    private func profile(_ name: String, host: String = "h.example",
                         port: Int = 443, user: String = "u") throws -> ConnectionProfile {
        try ConnectionProfile.make(name: name, host: host, port: port, sni: "", username: user)
    }

    // MARK: - 1. 追加と更新

    func testUpsertAddsANewProfileAndReplacesAnExistingOneInPlace() throws {
        var set = ProfileSet()
        let a = try profile("A")
        let b = try profile("B")
        try set.upsert(a)
        try set.upsert(b)
        XCTAssertEqual(set.profiles.map(\.name), ["A", "B"])

        var renamed = a
        renamed.name = "A2"
        try set.upsert(renamed)
        XCTAssertEqual(set.profiles.map(\.name), ["A2", "B"],
                       "更新が追加になって重複した")
        XCTAssertEqual(set.profiles.count, 2)
    }

    /// 最初に入れたものが自動的に選択される。選択が nil のままだと、
    /// 1 件しか無いのに「未設定」と表示される。
    func testTheFirstProfileBecomesTheSelectionAutomatically() throws {
        var set = ProfileSet()
        XCTAssertNil(set.selected)
        let a = try profile("A")
        try set.upsert(a)
        XCTAssertEqual(set.selected?.id, a.id)
    }

    /// 2 件目を足しただけで選択が移らない（利用者の選択を勝手に変えない）。
    func testAddingASecondProfileDoesNotStealTheSelection() throws {
        var set = ProfileSet()
        let a = try profile("A")
        try set.upsert(a)
        try set.upsert(try profile("B"))
        XCTAssertEqual(set.selected?.id, a.id)
    }

    // MARK: - 2. ★選択の整合性

    func testRemovingTheSelectedProfileMovesTheSelectionToAnExistingOne() throws {
        var set = ProfileSet()
        let a = try profile("A")
        let b = try profile("B")
        try set.upsert(a)
        try set.upsert(b)
        XCTAssertEqual(set.selected?.id, a.id)

        set.remove(id: a.id)
        XCTAssertEqual(set.profiles.map(\.name), ["B"])
        XCTAssertEqual(set.selected?.id, b.id,
                       "選択されていたものを消したのに、選択が実在しない id を指している")
    }

    func testRemovingTheLastProfileLeavesNoSelectionRatherThanADanglingOne() throws {
        var set = ProfileSet()
        let a = try profile("A")
        try set.upsert(a)
        set.remove(id: a.id)
        XCTAssertTrue(set.profiles.isEmpty)
        XCTAssertNil(set.selectedID, "空なのに選択 id が残っている")
        XCTAssertNil(set.selected)
    }

    func testRemovingAnUnselectedProfileKeepsTheSelection() throws {
        var set = ProfileSet()
        let a = try profile("A")
        let b = try profile("B")
        try set.upsert(a)
        try set.upsert(b)
        set.remove(id: b.id)
        XCTAssertEqual(set.selected?.id, a.id)
    }

    func testSelectingAnUnknownIdIsRefusedAndLeavesTheSelectionAlone() throws {
        var set = ProfileSet()
        let a = try profile("A")
        try set.upsert(a)
        XCTAssertFalse(set.select(id: UUID()))
        XCTAssertEqual(set.selected?.id, a.id)
    }

    func testSelectingAKnownIdSucceeds() throws {
        var set = ProfileSet()
        let a = try profile("A")
        let b = try profile("B")
        try set.upsert(a)
        try set.upsert(b)
        XCTAssertTrue(set.select(id: b.id))
        XCTAssertEqual(set.selected?.id, b.id)
    }

    // MARK: - 3. 保存と復元

    func testEncodeDecodeRoundTripPreservesProfilesAndSelection() throws {
        var set = ProfileSet()
        let a = try profile("A", host: "a.example", port: 8443, user: "ua")
        let b = try profile("B", host: "b.example")
        try set.upsert(a)
        try set.upsert(b)
        XCTAssertTrue(set.select(id: b.id))

        let restored = try ProfileSet.decode(try set.encoded())
        XCTAssertEqual(restored, set)
        XCTAssertEqual(restored.selected?.id, b.id)
        XCTAssertEqual(restored.profiles.first?.port, 8443)
    }

    /// ★ 復元時の**修復**。保存済みデータは手で編集されうる（plist なので）。
    ///   選択が実在しない id を指していたら、黙って先頭に寄せる。
    ///   ここを通さないと、起動直後に宛先の無い接続を試す状態になる。
    func testDecodeRepairsASelectionThatPointsAtNothing() throws {
        var set = ProfileSet()
        let a = try profile("A")
        try set.upsert(a)
        var tampered = set
        tampered.selectedID = UUID()          // 実在しない id
        let restored = try ProfileSet.decode(try tampered.encoded())
        XCTAssertEqual(restored.selectedID, a.id,
                       "実在しない選択が復元後も残っている")
    }

    func testDecodeOfAnEmptySetKeepsTheSelectionNil() throws {
        let restored = try ProfileSet.decode(try ProfileSet().encoded())
        XCTAssertTrue(restored.profiles.isEmpty)
        XCTAssertNil(restored.selectedID)
    }

    func testDecodeOfGarbageThrowsRatherThanReturningAnEmptySetSilently() {
        XCTAssertThrowsError(try ProfileSet.decode(Data([0x00, 0x01, 0x02])))
        XCTAssertThrowsError(try ProfileSet.decode(Data()))
    }

    // MARK: - 4. 件数の上限（parse の前に拒否する）

    func testUpsertRefusesToGrowBeyondTheCapAndTheCapIsSmallEnoughToMatter() throws {
        var set = ProfileSet()
        for i in 0 ..< ProfileSet.maxProfiles {
            try set.upsert(try profile("P\(i)"))
        }
        XCTAssertEqual(set.profiles.count, ProfileSet.maxProfiles)
        XCTAssertThrowsError(try set.upsert(try profile("overflow")))
        // 上限に達しても**更新**は通る（更新まで塞ぐと編集不能になる）。
        var first = set.profiles[0]
        first.name = "P0-renamed"
        XCTAssertNoThrow(try set.upsert(first))
        XCTAssertEqual(set.profiles.count, ProfileSet.maxProfiles)
    }

    func testDecodeRefusesAPayloadWithTooManyProfiles() throws {
        var set = ProfileSet()
        // 上限を超えた配列を、検査を通さずに直接組む（保存データの改変を模す）。
        set.profiles = try (0 ... ProfileSet.maxProfiles).map { try profile("P\($0)") }
        XCTAssertGreaterThan(set.profiles.count, ProfileSet.maxProfiles)
        XCTAssertThrowsError(try ProfileSet.decode(try set.encoded()))
    }
}
