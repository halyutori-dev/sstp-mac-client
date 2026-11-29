// ErrorCaseNameTests.swift — 計画 C C15（S14）: `lastError` の文言からパスと coding path を消す。
//
// `ErrorDiagnostics.errorCaseName` の 4 分岐（CocoaError / DecodingError / 自前 enum /
// その他）と、`lastError` へ流れる 3 つの出口（ジャーナル・接続先の保存・整合性画面）。
// テストは合成値と `InMemoryProfileStorage` のみ。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
@testable import SSTPUI

final class ErrorCaseNameTests: XCTestCase {

    private struct OtherError: Error, CustomStringConvertible {
        var description: String { "/Users/someone/secret.json を読めません" }
    }

    func testCocoaErrorIsReducedToItsCodeWithoutThePath() {
        let error = CocoaError(.fileReadNoSuchFile,
                               userInfo: [NSFilePathErrorKey: "/Users/someone/secret.json"])
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(error), "CocoaError.260")
    }

    func testDecodingErrorIsReducedToItsCaseWithoutTheCodingPath() {
        let key = AnyCodingKey("secretKey")
        let ctx = DecodingError.Context(codingPath: [key], debugDescription: "secretValue")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            DecodingError.keyNotFound(key, ctx)), "keyNotFound")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            DecodingError.typeMismatch(String.self, ctx)), "typeMismatch")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            DecodingError.valueNotFound(String.self, ctx)), "valueNotFound")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            DecodingError.dataCorrupted(ctx)), "dataCorrupted")
    }

    func testOwnEnumsGiveTheirCaseNameNotTheirPayloadOrDescription() {
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            CredentialJournalError.unreadable("/Users/someone/secret.json")), "unreadable")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            CredentialJournalError.tooManyEntries(limit: 3)), "tooManyEntries")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(CredentialJournalError.readOnly), "readOnly")
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(
            ProfileStorageError.containerUnavailable), "containerUnavailable")
    }

    // ★ CaseNamedError でない・説明文も持たない自前 enum。付随値（パスなど）を出してはならない。
    func testPayloadBearingEnumGivesItsLabelNotThePayload() {
        enum E: Error { case decode(String) }
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(E.decode("/Users/someone/secret.json")),
                       "decode")
    }

    // 付随値の無い enum（`CustomStringConvertible` でない）は `String(describing:)` が case 名。
    func testPayloadFreeEnumGivesItsCaseName() {
        enum E: Error { case plain }
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(E.plain), "plain")
    }

    // 付随値の無い enum でも説明文を持つなら、説明文（パスを含みうる）は使わず型名へ落ちる。
    func testPayloadFreeEnumWithDescriptionFallsBackToTheTypeName() {
        enum E: Error, CustomStringConvertible {
            case plain
            var description: String { "/Users/someone/secret.json" }
        }
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(E.plain), "E")
    }

    func testAnyOtherErrorIsReducedToItsTypeName() {
        XCTAssertEqual(ErrorDiagnostics.errorCaseName(OtherError()), "OtherError")
    }

    // MARK: - lastError の出口

    @MainActor
    func testJournalLastErrorNamesTheCaseOnly() {
        let corrupt = CredentialJournalStore(
            storage: InMemoryProfileStorage(Data("{ これは JSON ではない".utf8)),
            now: { JournalFixtures.fixedDate })
        XCTAssertEqual(corrupt.lastError,
                       "資格情報ジャーナルが壊れています: unreadable。元のファイルは保護しています。")

        let unreadable = CredentialJournalStore(
            storage: InMemoryProfileStorage(failsToRead: true),
            now: { JournalFixtures.fixedDate })
        XCTAssertEqual(unreadable.lastError,
                       "資格情報ジャーナルを読めませんでした: InjectedReadFailure。元のファイルは保護しています。")
    }

    @MainActor
    func testProfileStoreLastErrorNamesTheCaseOnly() {
        let unreadable = ProfileStoreObject(storage: InMemoryProfileStorage(failsToRead: true),
                                            seedIfEmpty: false, packaging: .sysex)
        XCTAssertEqual(unreadable.lastError,
                       "保存された接続先を読めませんでした。元のファイルを保護しています。: InjectedReadFailure")
    }

    // decode 失敗の経路（read 失敗ではなく）。`lastError` に coding path も JSON の断片も出ない。
    @MainActor
    func testProfileStoreDecodeFailureNamesTheCaseOnly() {
        let corrupt = ProfileStoreObject(
            storage: InMemoryProfileStorage(Data(#"{"SECRETKEY": "SECRETMARKER", "#.utf8)),
            seedIfEmpty: false, packaging: .sysex)
        XCTAssertEqual(corrupt.lastError,
                       "保存された接続先を読めませんでした。元のファイルを保護しています。: decode")
    }

    /// パス入りの `CocoaError` を投げる保存先（`persistedProfiles()` の read 失敗用）。
    private final class PathLeakingStorage: ProfileStorage {
        func read() throws -> Data? {
            throw CocoaError(.fileReadNoSuchFile,
                             userInfo: [NSFilePathErrorKey: "/Users/someone/SECRETPATH.json"])
        }
        func write(_ data: Data) {}
    }

    @MainActor
    private func integrityModel(profilesStorage: ProfileStorage) -> CredentialIntegrityModel {
        let profiles = ProfileStoreObject(storage: profilesStorage, seedIfEmpty: false,
                                          packaging: .sysex)
        let journalStore = CredentialJournalStore(storage: InMemoryProfileStorage(),
                                                  now: { JournalFixtures.fixedDate })
        return CredentialIntegrityModel(profiles: profiles, journalStore: journalStore,
                                        probe: StubCredentialItemProbe(present: []),
                                        remover: RecordingCredentialItemRemover())
    }

    @MainActor
    func testReconcileAndDeleteOrphanNameTheCaseOnlyWhenProfilesCannotBeRead() {
        let corrupt = Data(#"{"profiles":[{"name":"SECRETMARKER"}]}"#.utf8)
        let cases: [(ProfileStorage, String)] = [
            (PathLeakingStorage(), "CocoaError.260"),
            (InMemoryProfileStorage(corrupt), "decode"),
        ]
        for (storage, name) in cases {
            let model = integrityModel(profilesStorage: storage)
            model.reconcile()
            XCTAssertEqual(model.lastError,
                           "保存された接続先を読み直せなかったため、照合しませんでした（\(name)）。")
            let entry = CredentialJournalEntry(profileID: UUID(), generation: UUID(),
                                               previousGeneration: nil, state: .orphanSuspected,
                                               updatedAt: JournalFixtures.fixedDate)
            model.deleteOrphan(entry)
            XCTAssertEqual(model.lastError,
                           "保存された接続先を読み直せなかったため、削除しませんでした（\(name)）。")
        }
    }

    @MainActor
    func testIntegrityModelFailureNoteNamesTheCaseOnly() throws {
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(), seedIfEmpty: false)
        let journalStore = CredentialJournalStore(
            storage: InMemoryProfileStorage(Data("{ 壊れ".utf8)),
            now: { JournalFixtures.fixedDate })
        let model = CredentialIntegrityModel(profiles: profiles, journalStore: journalStore,
                                             probe: StubCredentialItemProbe(present: []),
                                             remover: RecordingCredentialItemRemover())
        XCTAssertThrowsError(try model.record(profile: UUID(), generation: UUID(),
                                              previousGeneration: nil, state: .preparing))
        XCTAssertEqual(model.lastError, "資格情報の記録を保存できませんでした（readOnly）。")
    }
}

private struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
