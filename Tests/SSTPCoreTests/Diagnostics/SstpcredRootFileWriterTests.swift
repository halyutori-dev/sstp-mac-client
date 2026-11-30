// SstpcredRootFileWriterTests.swift — runtime tests for root-file publication.

#if os(macOS)  // root 専用ファイルの lane は macOS（sysex）専用。並行 install の検査は LOCK_NB の重なりに依存する
import Darwin
import Foundation
import XCTest
@testable import SSTPCore

private final class LockedInstallOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Result<Void, Error>] = []

    func append(_ value: Result<Void, Error>) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [Result<Void, Error>] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

final class SstpcredRootFileWriterTests: XCTestCase {

    func testSameLengthDifferentSecretIsPublishedByteForByte() throws {
        let (dir, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        let first = Array("AAAA".utf8)
        let second = Array("BBBB".utf8)
        try store.install(path: path, username: "test", secret: first)
        try store.install(path: path, username: "test", secret: second)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoded = try CredentialFileRecord.decode(Array(bytes), path: path,
                                                       expectedUsername: "test")
        XCTAssertTrue(decoded.secret.elementsEqual(second))
        XCTAssertFalse(decoded.secret.elementsEqual(first))
    }

    func testInjectedRenameFailureKeepsOldCredentialAndLeavesNoTemp() throws {
        let (dir, goodStore) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        let old = Array("OLD!".utf8)
        let newer = Array("NEW!".utf8)
        try goodStore.install(path: path, username: "test", secret: old)
        let failingStore = RootCredentialFileStore(expectedUID: getuid(), expectedGID: getgid(),
                                                    renameOperation: { _, _ in -1 })
        XCTAssertThrowsError(try failingStore.install(path: path, username: "test", secret: newer)) { error in
            XCTAssertEqual(error as? RootCredentialFileStoreError, .rename)
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoded = try CredentialFileRecord.decode(Array(bytes), path: path,
                                                       expectedUsername: "test")
        XCTAssertTrue(decoded.secret.elementsEqual(old))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".tmp"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".rollback"))
    }

    func testConcurrentInstallsAreSerializedAndLeaveConsistentResult() throws {
        let (dir, _) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        let values = [Array("AAAA".utf8), Array("BBBB".utf8)]
        let outcomeStore = LockedInstallOutcomes()
        let expectedUID = getuid()
        let expectedGID = getgid()
        DispatchQueue.concurrentPerform(iterations: values.count) { index in
            let store = RootCredentialFileStore(expectedUID: expectedUID, expectedGID: expectedGID)
            do {
                try store.install(path: path, username: "test", secret: values[index])
                outcomeStore.append(.success(()))
            } catch {
                outcomeStore.append(.failure(error))
            }
        }
        let outcomes = outcomeStore.snapshot()
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(outcomes.compactMap { if case .success = $0 { return true }; return nil }.count, 1)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoded = try CredentialFileRecord.decode(Array(bytes), path: path,
                                                       expectedUsername: "test")
        XCTAssertTrue(decoded.secret.elementsEqual(values[0]) || decoded.secret.elementsEqual(values[1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".tmp"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".rollback"))
        let lockPath = path + ".lock"
        let lockAttrs = try FileManager.default.attributesOfItem(atPath: lockPath)
        XCTAssertEqual((lockAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let lockFD = open(lockPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        if lockFD >= 0 {
            XCTAssertTrue(ExtendedACL.hasNoEntries(fd: lockFD))
            _ = close(lockFD)
        }
    }

    func testInstallRejectsSpecialLockBeforeMetadataMutation() throws {
        let (dir, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        let lockPath = path + ".lock"
        XCTAssertEqual(mkfifo(lockPath, 0o644), 0)
        defer { unlink(lockPath) }

        XCTAssertThrowsError(try store.install(path: path, username: "test",
                                               secret: Array("PASS".utf8))) { error in
            XCTAssertEqual(error as? RootCredentialFileStoreError, .busy)
        }
        var st = stat()
        XCTAssertEqual(lstat(lockPath, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(st.st_mode & 0o777, 0o644)
    }

    func testRemoveArtifactsRejectsSpecialLockBeforeMetadataMutation() throws {
        let (dir, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        let lockPath = path + ".lock"
        XCTAssertEqual(mkfifo(lockPath, 0o644), 0)
        defer { unlink(lockPath) }

        let result = store.removeArtifacts(at: path)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertEqual(result.failures, [lockPath])
        var st = stat()
        XCTAssertEqual(lstat(lockPath, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(st.st_mode & 0o777, 0o644)
    }

    func testParentSymlinkAndWorldWritableDirectoryAreRejected() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sstpcred-parent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let real = base.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let link = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let store = RootCredentialFileStore(expectedUID: getuid(), expectedGID: getgid())
        XCTAssertThrowsError(try store.install(path: link.appendingPathComponent("credential.bin").path,
                                                username: "test", secret: Array("PASS".utf8)))
        let openDir = real.appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: openDir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o777])
        XCTAssertThrowsError(try store.install(path: openDir.appendingPathComponent("credential.bin").path,
                                                username: "test", secret: Array("PASS".utf8)))
        let aclDir = real.appendingPathComponent("acl", isDirectory: true)
        try FileManager.default.createDirectory(at: aclDir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let dirFD = open(aclDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(dirFD, 0)
        guard dirFD >= 0 else { return }
        defer { close(dirFD) }
        var value: acl_t? = acl_init(1)
        XCTAssertNotNil(value)
        guard value != nil else { return }
        defer { if let value { acl_free(UnsafeMutableRawPointer(value)) } }
        var entry: acl_entry_t?
        guard acl_create_entry(&value, &entry) == 0, let entry,
              acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 else { return XCTFail("ACL entry") }
        var perms: acl_permset_t?
        guard acl_get_permset(entry, &perms) == 0, let perms,
              acl_add_perm(perms, ACL_READ_DATA) == 0 else { return XCTFail("ACL permission") }
        guard let value, acl_set_fd_np(dirFD, value, ACL_TYPE_EXTENDED) == 0 else {
            return XCTFail("ACL を親ディレクトリへ付与できない")
        }
        XCTAssertThrowsError(try store.install(path: aclDir.appendingPathComponent("credential.bin").path,
                                                username: "test", secret: Array("PASS".utf8)))
    }

    func testStaleTempIsRemovedAndWriteFailureLeavesNoResidue() throws {
        let (dir, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        FileManager.default.createFile(atPath: path + ".tmp", contents: Data([1]))
        FileManager.default.createFile(atPath: path + ".rollback", contents: Data([2]))
        let failingStore = RootCredentialFileStore(expectedUID: getuid(), expectedGID: getgid(),
                                                    renameOperation: { _, _ in -1 })
        XCTAssertThrowsError(try failingStore.install(path: path, username: "test", secret: Array("FAIL".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".tmp"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".rollback"))
        try store.install(path: path, username: "test", secret: Array("PASS".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".tmp"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".rollback"))
    }

    func testRemoveArtifactsUnlinksSymlinksAndReportsDirectoryFailure() throws {
        let (dir, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("credential.bin").path
        let outside = dir.appendingPathComponent("outside").path
        FileManager.default.createFile(atPath: outside, contents: Data([7]))
        try FileManager.default.createSymbolicLink(atPath: path + ".tmp", withDestinationPath: outside)
        try FileManager.default.createDirectory(atPath: path + ".rollback",
                                                 withIntermediateDirectories: false)
        let result = store.removeArtifacts(at: path)
        XCTAssertEqual(result.removed, [path + ".tmp"])
        XCTAssertEqual(result.failures, [path + ".rollback"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".rollback"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside))
    }

    func testRemoveArtifactsTreatsMissingParentAsNothingToRemove() {
        let parent = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sstpcred-missing-parent-\(UUID().uuidString)", isDirectory: true)
        let path = parent.appendingPathComponent("credential.bin").path
        let store = RootCredentialFileStore(expectedUID: getuid(), expectedGID: getgid())

        let result = store.removeArtifacts(at: path)

        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertTrue(result.failures.isEmpty)
    }

    func testExtendedACLIsClearedAndVerifiedThroughOpenFD() throws {
        let (dir, _) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("acl-check").path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        XCTAssertTrue(ExtendedACL.clearAndVerify(fd: fd))
        XCTAssertTrue(ExtendedACL.hasNoEntries(fd: fd))
    }

    func testExtendedACLAllowEntryIsRejectedThenCleared() throws {
        let (dir, _) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("acl-entry-check").path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var value: acl_t? = acl_init(1)
        guard value != nil else { return XCTFail("ACL を作れない") }
        defer { if let value { acl_free(UnsafeMutableRawPointer(value)) } }
        var entry: acl_entry_t?
        guard acl_create_entry(&value, &entry) == 0, let entry,
              acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 else {
            return XCTFail("ACL entry を作れない")
        }
        var perms: acl_permset_t?
        guard acl_get_permset(entry, &perms) == 0, let perms,
              acl_add_perm(perms, ACL_READ_DATA) == 0 else {
            return XCTFail("ACL permission を作れない")
        }
        guard let value else { return XCTFail("ACL が消えた") }
        let attached = acl_set_fd_np(fd, value, ACL_TYPE_EXTENDED) == 0
        XCTAssertTrue(attached)
        XCTAssertFalse(ExtendedACL.hasNoEntries(fd: fd))
        XCTAssertTrue(ExtendedACL.clearAndVerify(fd: fd))
        XCTAssertTrue(ExtendedACL.hasNoEntries(fd: fd))
    }

    func testMainOnlyDelegatesInstallAndRemovalToStore() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/sstpcred/main.swift"),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("RootCredentialFileStore().install"))
        XCTAssertTrue(source.contains("store.removeArtifacts(at: path)"))
        let installCase = source.components(separatedBy: "case \"--install-file\":").dropFirst()
            .first?.components(separatedBy: "case \"--remove-file\":").first ?? ""
        XCTAssertFalse(installCase.contains("removeItem(atPath: path)"))
        let reader = try String(contentsOf: root.appendingPathComponent("Sources/SSTPTunnel/RootFileCredentials.swift"),
                                encoding: .utf8)
        XCTAssertTrue(reader.contains("ExtendedACL.hasNoEntries(fd: fd)"))
    }

    private func makeStore() throws -> (URL, RootCredentialFileStore) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sstpcred-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        return (dir, RootCredentialFileStore(expectedUID: getuid(), expectedGID: getgid()))
    }
}
#endif
