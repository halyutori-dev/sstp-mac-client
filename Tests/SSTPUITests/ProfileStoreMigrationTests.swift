// ProfileStoreMigrationTests.swift — V3 WP-B の 3 つの性質を実経路で固定する。
//
//   1. 「読めない」を「無い」へ読み替えない（読み替えると種で上書きする）
//   2. appex（App Store）版は種を入れない（種は平文 username を持つ旧形式）
//   3. 未移行の表示と移行導線（次の 1 件を選んで資格情報ページを開く）
//
// ★ 実測した失敗の形（2026-09-12）:
//   * 利用者の保存 JSON は 5 件中 4 件が旧形式（`username` 平文・`credentialID` 無し）
//     のまま残っていた。未移行が画面に出ないので、移行が止まっていることに
//     気づく手段が無かった。
//   * `GroupContainerFileStorage.read` は `try? Data(contentsOf:)` で「無い」と
//     「読めない」を区別していなかった。`load` は nil を初回起動として扱い、
//     種 1 件を入れて **persist で上書きする**。
//
// テストは合成値と `InMemoryProfileStorage` のみ。利用者の実データには触れない。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
@testable import SSTPUI

final class ProfileStoreMigrationTests: XCTestCase {

    // MARK: - 1. 「読めない」と「無い」を区別する

    @MainActor
    func testAStorageReadFailureIsReadOnlyAndNeitherSeedsNorWrites() {
        let storage = InMemoryProfileStorage(failsToRead: true)
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .sysex)

        XCTAssertTrue(store.isReadOnly, "読めなかった保存を read-only として扱っていない")
        XCTAssertTrue(store.profileSet.profiles.isEmpty, "読めない保存に種を入れている")
        XCTAssertEqual(storage.writeCount, 0,
                       "読めない保存へ書き込んだ（復旧の手がかりが消える）")
        XCTAssertNotNil(store.lastError, "読めなかった理由を画面へ出していない")
    }

    /// read が throw したあとは、利用者の操作でも元ファイルを触らない。
    @MainActor
    func testAfterAReadFailureEveryMutationIsRefusedWithoutWriting() throws {
        let storage = InMemoryProfileStorage(failsToRead: true)
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .sysex)
        let added = try ConnectionProfile.make(name: "追加", host: "added.invalid",
                                                port: 443, sni: "", username: "u")

        XCTAssertThrowsError(try store.save(added), "read-only なのに保存を受理した")
        XCTAssertFalse(store.remove(id: added.id), "read-only なのに削除を成功と報告した")
        XCTAssertFalse(store.select(id: added.id), "read-only なのに選択を成功と報告した")
        XCTAssertEqual(storage.writeCount, 0, "read-only の保存先へ書き込んだ")
    }

    // MARK: - Codex 第三者監査 round 1 指摘 1: remove/select は persist() が
    //   確認できたときだけ true を返す（読み戻し不一致を「できた」に読み替えない）

    /// 初期ロードの読み戻しは一致させ、**その後の書込みだけ**不一致にする
    /// （`persist()` の内部で使う `storage.write` → `storage.read` の対だけを
    /// 狙って落とす。初期ロードまで不一致にすると read-only へ落ちて、
    /// 別のシナリオ（`testAStorageReadFailureIsReadOnlyAndNeitherSeedsNorWrites`
    /// 相当）を検査してしまう）。
    private final class MismatchesAfterFirstWriteStorage: ProfileStorage {
        private var stored: Data?
        private var wroteAtLeastOnce = false

        init(_ initial: Data) { self.stored = initial }

        func read() throws -> Data? {
            guard let stored else { return nil }
            return wroteAtLeastOnce ? stored + [0x00] : stored
        }

        func write(_ data: Data) {
            stored = data
            wroteAtLeastOnce = true
        }
    }

    @MainActor
    func testRemoveReturnsFalseAndLeavesLastErrorWhenPersistCannotBeConfirmed() throws {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = MismatchesAfterFirstWriteStorage(try set.encoded())
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        XCTAssertFalse(store.isReadOnly,
                       "前提: 通常の書込み経路であること（読み戻し不一致は remove の中で起きる）")
        let target = try XCTUnwrap(store.profileSet.profiles.first)

        XCTAssertFalse(store.remove(id: target.id),
                       "persist() が読み戻しを確認できないのに remove(id:) が true を返した")
        XCTAssertNotNil(store.lastError, "確認できなかった理由が lastError に残っていない")
    }

    @MainActor
    func testSelectReturnsFalseWhenPersistCannotBeConfirmed() throws {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = MismatchesAfterFirstWriteStorage(try set.encoded())
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        let other = try XCTUnwrap(store.profileSet.profiles.last)

        XCTAssertFalse(store.select(id: other.id),
                       "persist() が読み戻しを確認できないのに select(id:) が true を返した")
        XCTAssertNotNil(store.lastError, "確認できなかった理由が lastError に残っていない")
    }

    @MainActor
    func testAnAbsentFileStillSeedsUnderTheSysexPackaging() {
        let storage = InMemoryProfileStorage()
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .sysex)

        XCTAssertFalse(store.isReadOnly, "保存が無いだけで read-only にしている")
        XCTAssertEqual(store.profileSet.profiles.count, 1,
                       "sysex 版の初回起動で種が入らない（既存の挙動を変えている）")
        XCTAssertGreaterThan(storage.writeCount, 0, "種が検証つきの保存を通っていない")
    }

    // MARK: - 2. appex では種を入れない

    @MainActor
    func testAnAbsentFileNeverSeedsUnderTheAppexPackaging() {
        let storage = InMemoryProfileStorage()
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .appex)

        XCTAssertTrue(store.profileSet.profiles.isEmpty,
                      "appex 版で種を入れている（拡張が平文 username の旧形式を得る）")
        XCTAssertEqual(storage.writeCount, 0, "appex 版が空の一覧を書き出している")
        XCTAssertFalse(store.isReadOnly,
                       "空の保存を read-only にしている（追加すらできなくなる）")
        XCTAssertNil(store.lastError, "種を入れないことを失敗として報告している")
    }

    /// appex でも**登録はできる**（種が無いことと書けないことは別）。
    @MainActor
    func testTheAppexStoreStillAcceptsAProfileTheUserAdds() throws {
        let storage = InMemoryProfileStorage()
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .appex)
        let added = try ConnectionProfile.make(name: "追加", host: "added.invalid", port: 443,
                                                sni: "", username: "u", credentialID: UUID())

        try store.save(added)

        XCTAssertEqual(store.profileSet.profiles.count, 1)
        XCTAssertEqual(storage.writeCount, 1, "利用者の追加が保存されていない")
        XCTAssertNil(store.lastError)
    }

    /// 既定の packaging はビルドから取る（注入値で固定していない）。
    /// テストホストは `SSTPPackaging` を持たないので sysex = 種が入る側。
    @MainActor
    func testTheDefaultPackagingComesFromTheBuildNotFromAHardcodedValue() {
        XCTAssertEqual(AppPackaging.current, .sysex, "前提: テストホストは sysex に見える")
        let storage = InMemoryProfileStorage()
        _ = ProfileStoreObject(storage: storage, seedIfEmpty: true)
        XCTAssertEqual(storage.writeCount, 1,
                       "既定の packaging がビルドの値を読んでいない")
    }

    // MARK: - 3. 未移行の検出（保存された旧形式を読む実経路）

    @MainActor
    func testALegacyStoreLoadsAsPendingMigrationWithoutRewritingTheFile() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "synthetic-legacy", host: "h1.invalid",
                                                   port: 443, sni: "",
                                                   username: "synthetic-legacy-user"))
        try set.upsert(try ConnectionProfile.make(name: "synthetic-new", host: "h2.invalid",
                                                   port: 443, sni: "",
                                                   username: "synthetic-new-user",
                                                   credentialID: UUID()))
        let storage = InMemoryProfileStorage(try set.encoded())
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .appex)

        XCTAssertEqual(store.profileSet.profiles.count, 2)
        XCTAssertEqual(store.profileSet.credentialMigrationCount, 1,
                       "旧形式 1 件を未移行として数えていない")
        XCTAssertEqual(store.profileSet.nextProfileNeedingCredentialMigration?.name,
                       "synthetic-legacy")
        XCTAssertEqual(storage.writeCount, 0, "読めた保存を起動時に書き直している")
    }

    // MARK: - 4. 移行導線（SessionCoordinator）

    @MainActor
    private static func makeStore(_ set: ProfileSet, packaging: AppPackaging = .appex)
        throws -> (ProfileStoreObject, InMemoryProfileStorage) {
        let storage = InMemoryProfileStorage(try set.encoded())
        return (ProfileStoreObject(storage: storage, seedIfEmpty: false, packaging: packaging),
                storage)
    }

    @MainActor
    func testTheMigrationEntrySelectsTheNextPendingProfileAndOpensTheCredentialPage() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "already", host: "h1.invalid", port: 443,
                                                   sni: "", username: "u1",
                                                   credentialID: UUID()))
        try set.upsert(try ConnectionProfile.make(name: "pending", host: "h2.invalid", port: 443,
                                                   sni: "", username: "synthetic-legacy-user"))
        let (profiles, _) = try Self.makeStore(set)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles)
        XCTAssertEqual(profiles.selected?.name, "already",
                       "前提: 未移行でない方が選ばれている（選択の移動を観測できる）")

        coordinator.beginMigratingNextProfile()

        XCTAssertEqual(profiles.selected?.name, "pending", "未移行の接続先を選んでいない")
        XCTAssertEqual(coordinator.editingProfile?.id, profiles.selected?.id,
                       "編集シートが選択と別の接続先を開いている")
        XCTAssertEqual(coordinator.sheetInitialPage, .credential,
                       "移行導線が資格情報ページから開いていない（パスワード入力が要る）")
    }

    /// 未移行が無ければ**何も開かない**（押しても何も起きないボタンを出さないのは
    /// 画面側の責務だが、導線そのものも空振りで開いてはならない）。
    @MainActor
    func testTheMigrationEntryOpensNothingWhenEverythingIsMigrated() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "already", host: "h1.invalid", port: 443,
                                                   sni: "", username: "u1",
                                                   credentialID: UUID()))
        let (profiles, _) = try Self.makeStore(set)
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles)

        coordinator.beginMigratingNextProfile()

        XCTAssertNil(coordinator.editingProfile, "未移行が無いのに編集シートを開いた")
    }

    /// read-only（保存の一部が読めない）では選択が動かない。動かないまま
    /// シートを開くと、**別の接続先を編集する画面**になる。
    @MainActor
    func testTheMigrationEntryOpensNothingWhenTheStoreIsReadOnly() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "already", host: "h1.invalid", port: 443,
                                                   sni: "", username: "u1",
                                                   credentialID: UUID()))
        try set.upsert(try ConnectionProfile.make(name: "pending", host: "h2.invalid", port: 443,
                                                   sni: "", username: "synthetic-legacy-user"))
        try set.upsert(try ConnectionProfile.make(name: "doomed", host: "h3.invalid", port: 443,
                                                   sni: "", username: "u3"))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: set.encoded())
            as? [String: Any])
        var raw = try XCTUnwrap(root["profiles"] as? [Any])
        raw[2] = ["name": "壊れた接続先"]          // 1 件だけ壊す → read-only
        root["profiles"] = raw
        let bytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let storage = InMemoryProfileStorage(bytes)
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false, packaging: .appex)
        XCTAssertTrue(profiles.isReadOnly, "前提: read-only になっている")
        XCTAssertEqual(profiles.selected?.name, "already", "前提: 選択は未移行でない方")
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles)

        coordinator.beginMigratingNextProfile()

        XCTAssertNil(coordinator.editingProfile,
                     "選択が動かないのに編集シートを開いた（別の接続先を編集する画面になる）")
        XCTAssertEqual(profiles.selected?.name, "already", "read-only で選択が動いた")
        XCTAssertEqual(storage.writeCount, 0, "read-only の保存先へ書き込んだ")
    }

    // MARK: - 5. 画面の配線（実装者は UI をクリックできないのでソースで固定する）

    func testTheProfileRowShowsTheBadgeAndTheWindowOffersTheMigrationEntry() throws {
        let code = try ContractSource.text(of: "Sources/SSTPApp/MainWindowView.swift")
        XCTAssertTrue(code.contains("struct MainWindowView"), "走査対象を読めていない")

        XCTAssertTrue(code.contains("profile.needsCredentialMigration"),
                      "一覧の行が未移行を導出プロパティから判定していない")
        XCTAssertTrue(code.contains("CredentialMigrationCopy.rowBadge"),
                      "一覧の行に未移行バッジの文言が無い")
        XCTAssertTrue(code.contains("CredentialMigrationCopy.pendingCount("),
                      "「未移行 N 件」の表示が無い")
        XCTAssertTrue(code.contains("credentialMigrationCount"),
                      "件数を集合の導出から取っていない")
        XCTAssertTrue(code.contains("coordinator.beginMigratingNextProfile()"),
                      "次の 1 件を開く導線が画面に無い")
    }

    /// Production keeps using the same reader tested against temporary files in
    /// ProfileStorageDiskTests. Do not restore the fileExists permission-error bug.
    func testTheProductionStorageSeparatesAbsenceFromAReadFailure() throws {
        let source = try ContractSource.text(of: "Sources/SSTPApp/ProfileStoreObject.swift")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
        XCTAssertTrue(code.contains("final class GroupContainerFileStorage"),
                      "走査対象を読めていない（pin が空振りする）")

        // ★ 窓は**次の宣言の手前まで**。固定長で切ると `write` の
        //   `try? data.write(...)` を拾って「握り潰している」と誤検出する（実測）。
        guard let body = Self.declarationBody(of: "func read() throws -> Data? {",
                                              in: code) else {
            return XCTFail("GroupContainerFileStorage.read の宣言が見つからない")
        }
        XCTAssertFalse(body.contains("fileExists"),
                       "fileExists は権限不足でも false になるので不在判定に使えない")
        XCTAssertTrue(body.contains("error.code == .fileReadNoSuchFile"),
                      "不在以外のエラーを nil として扱っていないか確認する")
        XCTAssertTrue(body.contains("try Data(contentsOf: url)"),
                      "読み取りの失敗を呼び出し側へ伝えていない")
        XCTAssertFalse(body.contains("try?"),
                       "read が失敗を握り潰している（種で上書きする経路へ落ちる）")

        // `load` も同じ握り潰しをしていないこと（ここが本来の事故現場）。
        guard let loadBody = Self.declarationBody(of: "private func load(", in: code) else {
            return XCTFail("load() が見つからない")
        }
        XCTAssertFalse(loadBody.contains("try? storage.read()"),
                       "load が read の失敗を「保存が無い」へ読み替えている")
        XCTAssertTrue(loadBody.contains("try storage.read()"),
                      "load が read の 3 値（あり/無し/読めない）を受け取っていない")
        XCTAssertTrue(loadBody.contains("packaging == .sysex"),
                      "種を入れる条件が配布形態を見ていない")
    }

    /// 宣言 1 つ分の本体を**次の宣言の手前まで**で切り出す
    /// （`ProfilePersistencePinTests.declarationBody` と同じ理由・同じ形）。
    private static func declarationBody(of signature: String, in code: String) -> String? {
        guard let range = code.range(of: signature) else { return nil }
        let after = code[range.upperBound...]
        let stops = ["\n    func ", "\n    private func ", "\n    @discardableResult",
                     "\n    var ", "\n    private var ", "\n    static func ",
                     "\n    // MARK:", "\n}"]
        let end = stops.compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        return String(after[..<end])
    }

    /// ★ 切り出しの検出力の自己確認: 窓が**次の宣言へ流れ込まない**こと。
    ///   流れ込むと `write` の `try?` を read の本文として拾い、上の pin が誤検出する
    ///   （固定長の窓で実際に踏んだ）。
    func testTheDeclarationWindowDoesNotLeakIntoTheNextDeclaration() throws {
        let synthetic = """
            @MainActor
            final class GroupContainerFileStorage {
                func read() throws -> Data? {
                    return try Data(contentsOf: url)
                }

                func write(_ data: Data) {
                    try? data.write(to: url, options: [.atomic])
                }
            }
            """
        let body = try XCTUnwrap(Self.declarationBody(of: "func read() throws -> Data? {",
                                                      in: synthetic))
        XCTAssertFalse(body.contains("try?"),
                       "窓が次の宣言（write）へ流れ込んでいる")
        let write = try XCTUnwrap(Self.declarationBody(of: "func write(", in: synthetic))
        XCTAssertTrue(write.contains("try?"),
                      "逆方向の観測床: write 側の try? を検出できない（切り出しが短すぎる）")
    }

    /// 文言のリテラルは 1 箇所だけ（2 面に出すので、散ると片方だけ直る）。
    func testTheMigrationCopyIsDeclaredInExactlyOneFile() throws {
        let files = try ContractSource.swiftFiles(under: "Sources/SSTPApp")
        XCTAssertGreaterThanOrEqual(files.count, 10, "走査したファイルが少なすぎる")
        let literal = "\"ユーザーIDが平文で保存されています"
        let declarers = files.filter { $0.code.contains(literal) }.map(\.relativePath).sorted()
        XCTAssertEqual(declarers, ["Sources/SSTPApp/CredentialMigrationCopy.swift"],
                       "未移行バッジの文言がリテラルで複数箇所に散っている")
    }

    func testTheMigrationCopyNamesTheProblemAndTheFix() {
        XCTAssertEqual(CredentialMigrationCopy.pendingCount(4), "未移行 4 件")
        XCTAssertEqual(CredentialMigrationCopy.pendingCount(0), "未移行 0 件")
        XCTAssertTrue(CredentialMigrationCopy.rowBadge.contains("平文"),
                      "何が起きているかを言っていない")
        XCTAssertTrue(CredentialMigrationCopy.rowBadge.contains("再保存"),
                      "直し方を言っていない（利用者は何をすればよいか分からない）")
        XCTAssertFalse(CredentialMigrationCopy.migrateNextButton.isEmpty)
    }
}
