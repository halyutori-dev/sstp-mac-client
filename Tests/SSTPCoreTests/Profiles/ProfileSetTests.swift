// ProfileSetTests.swift — 「保存された複数の接続先から選ぶ」ことの性質。
//
// ★ このファイルが守る最重要の不変条件:
//   **選択が実在しないプロファイルを指したままにならない。**
//   指したままにすると「接続」ボタンが宛先の無い接続を試み、画面は理由も出さずに
//   未接続へ戻る（このリポジトリで何度も踏んだ「黙った失敗」の形）。
//   だから削除・復元・不正 id のすべての経路で、選択の整合性を固定する。

import Foundation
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

    /// 64 件中 1 件だけが壊れていても、残り 63 件と dropCount を返す。
    /// 保存側はこの dropCount を見て read-only になり、元のバイト列を上書きしない。
    func testTolerantDecodeKeepsValidProfilesAndReportsDroppedCount() throws {
        var set = ProfileSet()
        for i in 0 ..< ProfileSet.maxProfiles {
            try set.upsert(try profile("P\(i)"))
        }
        let original = try set.encoded()
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: original)
            as? [String: Any])
        var profiles = try XCTUnwrap(root["profiles"] as? [Any])
        // Codable が受理しない 1 件を配列内に置く（他の 63 件はそのまま）。
        profiles[17] = ["name": "壊れた接続先"]
        root["profiles"] = profiles
        let corrupted = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])

        let beforeDecode = corrupted
        let result = try ProfileSet.decodeTolerant(corrupted)

        XCTAssertEqual(result.profileSet.profiles.count, 63)
        XCTAssertEqual(result.dropCount, 1)
        // decode は入力 Data を変更しない。永続化の抑止は App 側でこの値を使う。
        XCTAssertEqual(corrupted, beforeDecode)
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

// MARK: - 5. ★旧形式からの昇格（フィールドを足したときに保存を壊さない）

extension ProfileSetTests {

    /// ★ なぜこのテストが必要か:
    ///   `ConnectionProfile` にフィールドを足すと、Swift の合成 Decodable は
    ///   **そのキーが無い JSON を拒否する**。保存済みのファイルは当然その
    ///   キーを持たないので、decode が throw し、`ProfileSet.decode` が投げ、
    ///   アプリは「保存された接続先を読めませんでした」で**一覧を空にする**。
    ///   = 利用者の保存済み接続先が全部消える。
    ///
    ///   fresh-DB のテストだけでは絶対に捕まらない（新形式で書いて新形式で読むので）。
    ///   だから**旧形式の実バイト列**をリテラルで置いて、昇格経路を固定する。
    ///
    /// この JSON は `autoReconnect` を足す前の実際の保存形式。
    static let legacyPayload = """
    {"profiles":[{"auth":"mschapv2","host":"vpn.example.com","id":"1B4E28BA-2FA1-11D2-883F-0016D3CCA427","name":"旧形式","port":443,"sni":"","username":"test"}],"selectedID":"1B4E28BA-2FA1-11D2-883F-0016D3CCA427"}
    """

    func testAProfileSavedBeforeTheAutoReconnectFieldExistedStillLoads() throws {
        let data = Data(Self.legacyPayload.utf8)
        let set = try ProfileSet.decode(data)
        XCTAssertEqual(set.profiles.count, 1, "旧形式の保存が読めていない（保存が消える）")
        XCTAssertEqual(set.profiles.first?.name, "旧形式")
        XCTAssertEqual(set.profiles.first?.host, "vpn.example.com")
        XCTAssertEqual(set.selectedID, set.profiles.first?.id,
                       "選択が復元されていない")
    }

    /// 昇格したときの既定値。**自動再接続は既定 OFF**
    /// （既存の利用者の挙動を黙って変えない）。
    func testTheAutoReconnectDefaultForALegacyProfileIsOff() throws {
        let set = try ProfileSet.decode(Data(Self.legacyPayload.utf8))
        XCTAssertEqual(set.profiles.first?.autoReconnect, false,
                       "旧形式から昇格したプロファイルが自動再接続 ON になっている")
    }

    /// 新形式で書いたものは値を保つ（既定で潰さない）。
    func testAutoReconnectSurvivesARoundTrip() throws {
        var set = ProfileSet()
        var p = try ConnectionProfile.make(name: "A", host: "h.example", port: 443,
                                           sni: "", username: "u", autoReconnect: true)
        try set.upsert(p)
        var restored = try ProfileSet.decode(try set.encoded())
        XCTAssertEqual(restored.profiles.first?.autoReconnect, true,
                       "round trip で自動再接続の設定が落ちた")

        // 切り替えて往復（true→false も保つ）。
        p.autoReconnect = false
        try restored.upsert(p)
        let again = try ProfileSet.decode(try restored.encoded())
        XCTAssertEqual(again.profiles.first(where: { $0.id == p.id })?.autoReconnect, false)
    }

    /// 新しいフィールドが**保存形式に実際に現れる**こと。
    /// 現れていなければ、次回の読み込みは毎回「既定 OFF」に戻る（設定が保存されない）。
    func testTheEncodedFormActuallyCarriesTheAutoReconnectKey() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "A", host: "h.example", port: 443,
                                                  sni: "", username: "u",
                                                  autoReconnect: true))
        let json = String(decoding: try set.encoded(), as: UTF8.self)
        XCTAssertTrue(json.contains("autoReconnect"),
                      "保存形式に autoReconnect が無い（設定が永続化されない）: \(json)")
    }
}

// MARK: - 6. ★本番が通る復元経路（decodeTolerant）を、同じ強さで固定する

extension ProfileSetTests {

    /// ★ なぜ必要か（監査で見つけた形、2026-08-30）:
    ///
    ///   R4-2 で本番の復元経路は `decodeTolerant` に切り替わった。ところが
    ///   §5 の昇格テストと §4 の上限テストは **strict な `decode` を呼び続けていた** —
    ///   つまり `ProfileSet.decode` はテストからしか呼ばれない状態になり、
    ///   「フィールドを足したときに保存を壊さない」守りが**本番経路から外れていた。**
    ///
    ///   `decodeTolerant` の 1 件ごとの昇格が壊れると、旧形式の保存は全件 drop され、
    ///   read-only になって一覧が空で立ち上がる。それでも §5 は緑のまま通る。
    ///   ⇒ 本番経路にも同じ期待を置く。
    func testTheProductionTolerantPathAlsoUpgradesTheLegacyFormat() throws {
        let result = try ProfileSet.decodeTolerant(Data(Self.legacyPayload.utf8))
        XCTAssertEqual(result.dropCount, 0,
                       "旧形式が落とされている（利用者の一覧が空になり read-only になる）")
        XCTAssertEqual(result.profileSet.profiles.count, 1,
                       "旧形式の保存が読めていない")
        XCTAssertEqual(result.profileSet.profiles.first?.name, "旧形式")
        XCTAssertEqual(result.profileSet.profiles.first?.host, "vpn.example.com")
        XCTAssertEqual(result.profileSet.profiles.first?.autoReconnect, false,
                       "旧形式から昇格したプロファイルが自動再接続 ON になっている")
        XCTAssertEqual(result.profileSet.selectedID, result.profileSet.profiles.first?.id,
                       "選択が復元されていない")
    }

    /// 上限も本番経路で拒否すること（raw 配列長で見るので寛容 decode でも回避できない）。
    func testTheProductionTolerantPathAlsoRefusesTooManyProfiles() throws {
        var set = ProfileSet()
        set.profiles = try (0 ... ProfileSet.maxProfiles).map { try profile("P\($0)") }
        XCTAssertGreaterThan(set.profiles.count, ProfileSet.maxProfiles)
        XCTAssertThrowsError(try ProfileSet.decodeTolerant(try set.encoded()))
    }

    /// ★ 同じ入力に対して strict と tolerant が**同じ結果**を返すこと。
    ///
    ///   同一ロジックの 2 実装はドリフトする。strict 側は本番から外れたので、
    ///   ここで機械的に縛る（片方だけ直す変更を赤にする）。
    ///   壊れた 1 件を含む入力は定義上ふるまいが違うので対象にしない。
    func testTolerantAndStrictDecodeAgreeOnValidPayloads() throws {
        var withTwo = ProfileSet()
        try withTwo.upsert(try profile("A"))
        try withTwo.upsert(try profile("B", host: "b.example"))

        var withAuto = ProfileSet()
        try withAuto.upsert(try ConnectionProfile.make(name: "auto", host: "a.example",
                                                       port: 8443, sni: "sni.example",
                                                       username: "u", autoReconnect: true))

        var dangling = withTwo
        dangling.selectedID = UUID()          // 実在しない選択（両方が修復する経路）

        let payloads: [(String, Data)] = [
            ("legacy", Data(Self.legacyPayload.utf8)),
            ("empty", try ProfileSet().encoded()),
            ("two", try withTwo.encoded()),
            ("autoReconnect", try withAuto.encoded()),
            ("danglingSelection", try dangling.encoded()),
        ]

        // 観測床: 対象が実際に 5 通り走っていること（0 件実行の緑を作らない）。
        XCTAssertEqual(payloads.count, 5)

        for (label, data) in payloads {
            let strict = try ProfileSet.decode(data)
            let tolerant = try ProfileSet.decodeTolerant(data)
            XCTAssertEqual(tolerant.dropCount, 0, "\(label): 妥当な入力で件数が落ちた")
            XCTAssertEqual(tolerant.profileSet, strict,
                           "\(label): strict と tolerant の復元結果が食い違う")
        }
    }
}
