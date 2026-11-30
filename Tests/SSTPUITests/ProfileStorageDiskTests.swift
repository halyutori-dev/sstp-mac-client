import Darwin
import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore

final class ProfileStorageDiskTests: XCTestCase {
    func testCredentialPageDoesNotClaimEverySavedCredentialNeedsRegistration() throws {
        let source = try ContractSource.text(of: "Sources/SSTPApp/ProfileEditorSheet.swift")
        // 観測床: 資格情報の入力面（1 ページ構成ではユーザーの欄の下）を読めていること。
        XCTAssertTrue(source.contains("private func credentialSection("))
        XCTAssertFalse(source.contains("資格情報の登録が必要です"))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sstp-storage-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    @MainActor
    func testAnActuallyMissingFileIsAbsentAndRoundTripsOnDisk() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = GroupContainerFileStorage(testURL: directory.appendingPathComponent("profile.json"))
        XCTAssertNil(try storage.read())
        let bytes = Data("synthetic-store".utf8)
        storage.write(bytes)
        XCTAssertEqual(try storage.read(), bytes)
    }

    @MainActor
    func testAnUnsearchableParentIsUnreadableNotAbsent() throws {
        guard getuid() != 0 else { throw XCTSkip("Permission denial needs a non-root test process") }
        let directory = try temporaryDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("profile.json")
        let sentinel = Data("synthetic-existing-store".utf8)
        try sentinel.write(to: url)
        let storage = GroupContainerFileStorage(testURL: url)
        XCTAssertEqual(try storage.read(), sentinel, "Positive control before denying traversal")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "Fixture must reproduce fileExists masking a permission error")
        XCTAssertThrowsError(try storage.read(), "Permission denial must not look like first launch")
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: true, packaging: .appex)
        XCTAssertTrue(profiles.isReadOnly)
        let journal = CredentialJournalStore(storage: storage)
        XCTAssertTrue(journal.isReadOnly)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        XCTAssertEqual(try storage.read(), sentinel, "Positive control after restoring traversal")
    }

    @MainActor
    func testADirectoryInsteadOfAFileIsAnError() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try GroupContainerFileStorage(testURL: directory).read())
    }

    @MainActor
    func testEveryJournalStageSurvivesRecreatingTheStoreFromDisk() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("journal.json")
        let profileID = UUID(), old = UUID(), generation = UUID()
        for state in CredentialJournalState.allCases {
            let writer = CredentialJournalStore(storage: GroupContainerFileStorage(testURL: url))
            try writer.record(profile: profileID, generation: generation,
                              previousGeneration: old, state: state)
            let restarted = CredentialJournalStore(storage: GroupContainerFileStorage(testURL: url))
            XCTAssertFalse(restarted.isReadOnly)
            let entry = try XCTUnwrap(restarted.journal.entries.first)
            XCTAssertEqual(entry.state, state)
            XCTAssertEqual(entry.previousGeneration, old)
            XCTAssertEqual(entry.generation, generation)
            let beforePublication = try ConnectionProfile.make(id: profileID, name: "fixture", host: "test.invalid",
                port: 443, sni: "", username: "synthetic-private-id", credentialID: old)
            let outcome = CredentialReconciler.reconcile(journal: restarted.journal,
                persistedProfiles: [beforePublication], exists: { _ in true })
            XCTAssertTrue(outcome.actions.isEmpty, "An unpublished generation must not trigger deletion")
            XCTAssertEqual(outcome.journal.entries.first?.state, .orphanSuspected)
        }
    }

    @MainActor
    func testRecoveryAfterPublicationUsesTheProfilesReadBackFromDisk() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profileURL = directory.appendingPathComponent("profiles.json")
        let journalURL = directory.appendingPathComponent("journal.json")
        let old = UUID(), generation = UUID()
        let profile = try ConnectionProfile.make(name: "fixture", host: "test.invalid", port: 443,
            sni: "", username: "synthetic-private-id", credentialID: generation)
        let writer = ProfileStoreObject(storage: GroupContainerFileStorage(testURL: profileURL),
            seedIfEmpty: false, packaging: .appex)
        try writer.save(profile)
        let journal = CredentialJournalStore(storage: GroupContainerFileStorage(testURL: journalURL))
        // Simulate publication reaching disk before its final journal update.
        try journal.record(profile: profile.id, generation: generation,
                           previousGeneration: old, state: .prepared)
        let restartedProfiles = ProfileStoreObject(storage: GroupContainerFileStorage(testURL: profileURL),
            seedIfEmpty: false, packaging: .appex)
        let restartedJournal = CredentialJournalStore(storage: GroupContainerFileStorage(testURL: journalURL))
        let persisted = try restartedProfiles.persistedProfiles()
        let recovered = CredentialReconciler.reconcile(journal: restartedJournal.journal,
            persistedProfiles: persisted, exists: { _ in true })
        XCTAssertEqual(recovered.actions, [.retireOldGeneration(profileID: profile.id,
            generation: generation, old: old)])
        let unreadableKeychain = CredentialReconciler.reconcile(journal: restartedJournal.journal,
            persistedProfiles: persisted, exists: { _ in throw CocoaError(.fileReadNoPermission) })
        XCTAssertEqual(unreadableKeychain.actions,
                       [.unverifiable(profileID: profile.id, generation: generation)])
        XCTAssertEqual(unreadableKeychain.journal, restartedJournal.journal)
    }

    @MainActor
    func testPrivateProfileAndJournalFilesDoNotContainTheSyntheticUsername() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let username = "synthetic-private-user-\(UUID().uuidString)"
        let profile = try ConnectionProfile.make(name: "fixture", host: "test.invalid", port: 443,
            sni: "", username: username, credentialID: UUID())
        let profileURL = directory.appendingPathComponent("profiles.json")
        let profiles = ProfileStoreObject(storage: GroupContainerFileStorage(testURL: profileURL),
            seedIfEmpty: false, packaging: .appex)
        try profiles.save(profile)
        let journalURL = directory.appendingPathComponent("journal.json")
        let journal = CredentialJournalStore(storage: GroupContainerFileStorage(testURL: journalURL))
        try journal.record(profile: profile.id, generation: try XCTUnwrap(profile.credentialID),
                           previousGeneration: nil, state: .published)
        for url in [profileURL, journalURL] {
            let data = try Data(contentsOf: url)
            XCTAssertFalse(data.isEmpty)
            XCTAssertNil(String(decoding: data, as: UTF8.self).range(of: username))
        }
        let restarted = ProfileStoreObject(storage: GroupContainerFileStorage(testURL: profileURL),
            seedIfEmpty: false, packaging: .appex)
        XCTAssertEqual(restarted.profileSet.profiles.first?.credentialID, profile.credentialID)
        XCTAssertEqual(restarted.profileSet.profiles.first?.username, "")
    }
}
