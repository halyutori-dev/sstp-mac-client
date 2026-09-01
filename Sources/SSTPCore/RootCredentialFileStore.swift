// RootCredentialFileStore.swift — validated root-file publisher.
//
// The owner/group are injectable only through the internal initializer so the
// same state machine can be exercised in a user-owned temporary directory by
// unit tests. Production callers use the public initializer, which requires
// root:wheel metadata on every staged and published file.

import Foundation
import Darwin

public enum RootCredentialFileStoreError: Error, CustomStringConvertible, Equatable {
    case staleTemp
    case createTemp
    case inspectTemp
    case invalidTemp
    case rename
    case readback
    case rollback
    case busy

    public var description: String {
        switch self {
        case .staleTemp: return "stale_temp"
        case .createTemp: return "create_temp"
        case .inspectTemp: return "inspect_temp"
        case .invalidTemp: return "invalid_temp"
        case .rename: return "rename"
        case .readback: return "readback"
        case .rollback: return "rollback"
        case .busy: return "busy"
        }
    }
}

public struct RootCredentialFileRemovalResult: Equatable {
    public let removed: [String]
    public let failures: [String]

    public init(removed: [String], failures: [String]) {
        self.removed = removed
        self.failures = failures
    }
}

public struct RootCredentialFileStore {
    private let expectedUID: uid_t
    private let expectedGID: gid_t?
    private let renameOperation: (String, String) -> Int32
    private let renameAtOperation: ((Int32, String, Int32, String) -> Int32)?

    public init() {
        expectedUID = 0
        expectedGID = Self.wheelGID()
        renameOperation = { Darwin.rename($0, $1) }
        renameAtOperation = { oldFD, oldLeaf, newFD, newLeaf in
            oldLeaf.withCString { oldName in
                newLeaf.withCString { newName in
                    Darwin.renameat(oldFD, oldName, newFD, newName)
                }
            }
        }
    }

    // Test seam: never used by production call sites.
    internal init(expectedUID: uid_t, expectedGID: gid_t,
                  renameOperation: @escaping (String, String) -> Int32 = { Darwin.rename($0, $1) },
                  renameAtOperation: ((Int32, String, Int32, String) -> Int32)? = nil) {
        self.expectedUID = expectedUID
        self.expectedGID = expectedGID
        self.renameOperation = renameOperation
        self.renameAtOperation = renameAtOperation
    }

    public func install(path: String, username: String, secret: [UInt8]) throws {
        guard let group = expectedGID else { throw RootCredentialFileStoreError.invalidTemp }
        let parent = (path as NSString).deletingLastPathComponent
        let parentFD = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw RootCredentialFileStoreError.inspectTemp }
        defer { _ = close(parentFD) }
        var parentStat = stat()
        guard fstat(parentFD, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              parentStat.st_uid == expectedUID,
              parentStat.st_gid == group,
              (parentStat.st_mode & 0o022) == 0,
              ExtendedACL.hasNoEntries(fd: parentFD) else {
            throw RootCredentialFileStoreError.inspectTemp
        }
        let temp = path + ".tmp"
        let rollback = path + ".rollback"
        let leaf = (path as NSString).lastPathComponent
        let tempLeaf = leaf + ".tmp"
        let rollbackLeaf = leaf + ".rollback"
        let lockLeaf = leaf + ".lock"
        let lockFD = openat(parentFD, lockLeaf, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw RootCredentialFileStoreError.createTemp }
        defer { _ = close(lockFD) }
        // Inspect the object before changing any metadata. O_NOFOLLOW blocks
        // symlinks, but an existing FIFO/socket/device can still be opened;
        // fail closed without chown/chmod/ACL mutation in that case.
        var initialLockStat = stat()
        guard fstat(lockFD, &initialLockStat) == 0,
              (initialLockStat.st_mode & S_IFMT) == S_IFREG else {
            throw RootCredentialFileStoreError.busy
        }
        guard fchown(lockFD, expectedUID, group) == 0,
              fchmod(lockFD, 0o600) == 0,
              ExtendedACL.clearAndVerify(fd: lockFD) else {
            throw RootCredentialFileStoreError.busy
        }
        var lockStat = stat()
        guard fstat(lockFD, &lockStat) == 0,
              (lockStat.st_mode & S_IFMT) == S_IFREG,
              lockStat.st_uid == expectedUID,
              lockStat.st_gid == group,
              (lockStat.st_mode & 0o777) == 0o600,
              ExtendedACL.hasNoEntries(fd: lockFD),
              flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw RootCredentialFileStoreError.busy
        }
        let tempRemoved = Self.unlinkFileIfPresent(parentFD: parentFD, leaf: tempLeaf)
        let rollbackRemoved = Self.unlinkFileIfPresent(parentFD: parentFD, leaf: rollbackLeaf)
        guard tempRemoved, rollbackRemoved else {
            throw RootCredentialFileStoreError.staleTemp
        }

        var mutableRecord = try CredentialFileRecord.encode(username: username, secret: secret)
        defer { Self.zeroize(&mutableRecord) }
        let fd = openat(parentFD, tempLeaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RootCredentialFileStoreError.createTemp }
        var fdOpen = true
        defer {
            if fdOpen { _ = close(fd) }
            _ = Self.unlinkFileIfPresent(parentFD: parentFD, leaf: tempLeaf)
        }
        guard fchown(fd, expectedUID, group) == 0,
              fchmod(fd, 0o600) == 0,
              ExtendedACL.clearAndVerify(fd: fd),
              Self.writeAll(fd, &mutableRecord),
              fsync(fd) == 0 else {
            throw RootCredentialFileStoreError.createTemp
        }
        guard close(fd) == 0 else {
            fdOpen = false
            throw RootCredentialFileStoreError.createTemp
        }
        fdOpen = false

        var staged = try read(parentFD: parentFD, leaf: tempLeaf, path: temp, username: username)
        defer { staged.zeroize() }
        guard staged.username == username, staged.secret == secret else {
            throw RootCredentialFileStoreError.invalidTemp
        }

        let destinationExists: Bool
        switch Self.noFollowPathState(parentFD: parentFD, leaf: leaf) {
        case .absent:
            destinationExists = false
        case .present:
            destinationExists = true
        case .error:
            throw RootCredentialFileStoreError.inspectTemp
        }
        if destinationExists {
            // Existing data is preserved only when it is already a valid
            // credential, never when the path is a symlink or directory.
            var existing = try read(parentFD: parentFD, leaf: leaf, path: path, username: username)
            defer { existing.zeroize() }
            guard linkat(parentFD, leaf, parentFD, rollbackLeaf, 0) == 0 else {
                throw RootCredentialFileStoreError.rename
            }
            var rollbackCheck = try read(parentFD: parentFD, leaf: rollbackLeaf,
                                         path: rollback, username: username)
            defer { rollbackCheck.zeroize() }
            guard rollbackCheck.secret == existing.secret else {
                _ = Self.unlinkFileIfPresent(parentFD: parentFD, leaf: rollbackLeaf)
                throw RootCredentialFileStoreError.rename
            }
        }

        guard rename(from: temp, fromLeaf: tempLeaf, to: path, toLeaf: leaf, parentFD: parentFD) == 0 else {
            _ = Self.unlinkFileIfPresent(parentFD: parentFD, leaf: rollbackLeaf)
            throw RootCredentialFileStoreError.rename
        }

        do {
            var readback = try read(parentFD: parentFD, leaf: leaf, path: path, username: username)
            defer { readback.zeroize() }
            guard readback.username == username, readback.secret == secret else {
                throw RootCredentialFileStoreError.readback
            }
        } catch {
            if destinationExists {
                guard rename(from: rollback, fromLeaf: rollbackLeaf, to: path, toLeaf: leaf,
                             parentFD: parentFD) == 0 else {
                    throw RootCredentialFileStoreError.rollback
                }
            } else {
                guard Self.unlinkFileIfPresent(parentFD: parentFD, leaf: leaf) else {
                    throw RootCredentialFileStoreError.rollback
                }
            }
            throw error
        }
        if destinationExists, !Self.unlinkFileIfPresent(parentFD: parentFD, leaf: rollbackLeaf) {
            // The active record is valid; report cleanup failure so the caller
            // does not mistake a leftover rollback artifact for success.
            throw RootCredentialFileStoreError.rollback
        }
    }

    public func removeArtifacts(at path: String) -> RootCredentialFileRemovalResult {
        var removed: [String] = []
        var failures: [String] = []
        guard let group = expectedGID else {
            return RootCredentialFileRemovalResult(removed: [], failures: [path])
        }
        let parent = (path as NSString).deletingLastPathComponent
        let parentFD = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else {
            let openError = errno
            // Each candidate is optional. A missing parent means this candidate
            // has never been provisioned; there is nothing to remove. Any
            // other open failure remains fail-closed and is reported.
            if openError == ENOENT {
                return RootCredentialFileRemovalResult(removed: [], failures: [])
            }
            return RootCredentialFileRemovalResult(removed: [], failures: [path])
        }
        defer { _ = close(parentFD) }
        var parentStat = stat()
        guard fstat(parentFD, &parentStat) == 0,
              parentStat.st_uid == expectedUID, parentStat.st_gid == group,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              (parentStat.st_mode & 0o022) == 0,
              ExtendedACL.hasNoEntries(fd: parentFD) else {
            return RootCredentialFileRemovalResult(removed: [], failures: [path])
        }
        let leaf = (path as NSString).lastPathComponent
        let lockLeaf = leaf + ".lock"
        let lockFD = openat(parentFD, lockLeaf, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            return RootCredentialFileRemovalResult(removed: [], failures: [path + ".lock"])
        }
        defer { _ = close(lockFD) }
        // Do not normalize metadata on a pre-existing special file. The
        // initial type check must precede chown/chmod/ACL operations.
        var initialLockStat = stat()
        guard fstat(lockFD, &initialLockStat) == 0,
              (initialLockStat.st_mode & S_IFMT) == S_IFREG else {
            return RootCredentialFileRemovalResult(removed: [], failures: [path + ".lock"])
        }
        guard fchown(lockFD, expectedUID, group) == 0,
              fchmod(lockFD, 0o600) == 0,
              ExtendedACL.clearAndVerify(fd: lockFD) else {
            return RootCredentialFileRemovalResult(removed: [], failures: [path + ".lock"])
        }
        var lockStat = stat()
        guard fstat(lockFD, &lockStat) == 0,
              (lockStat.st_mode & S_IFMT) == S_IFREG,
              lockStat.st_uid == expectedUID,
              lockStat.st_gid == group,
              (lockStat.st_mode & 0o777) == 0o600,
              ExtendedACL.hasNoEntries(fd: lockFD),
              flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            return RootCredentialFileRemovalResult(removed: [], failures: [path + ".lock"])
        }
        for (target, targetLeaf) in [(path, leaf),
                                     (path + ".tmp", leaf + ".tmp"),
                                     (path + ".rollback", leaf + ".rollback")] {
            switch Self.noFollowPathState(parentFD: parentFD, leaf: targetLeaf) {
            case .absent:
                continue
            case .error:
                failures.append(target)
            case .present:
                if Self.unlinkFileIfPresent(parentFD: parentFD, leaf: targetLeaf),
                   Self.noFollowPathState(parentFD: parentFD, leaf: targetLeaf) == .absent {
                    removed.append(target)
                } else {
                    failures.append(target)
                }
            }
        }
        return RootCredentialFileRemovalResult(removed: removed, failures: failures)
    }

    private struct Decoded {
        let username: String
        var secret: [UInt8]

        mutating func zeroize() {
            RootCredentialFileStore.zeroize(&secret)
            secret.removeAll(keepingCapacity: false)
        }
    }

    private enum NoFollowPathState: Equatable {
        case absent
        case present
        case error(Int32)
    }

    private func read(parentFD: Int32, leaf: String, path: String, username: String) throws -> Decoded {
        let fd = openat(parentFD, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RootCredentialFileStoreError.readback }
        defer { _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw RootCredentialFileStoreError.inspectTemp
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == expectedUID,
              st.st_gid == (expectedGID ?? gid_t.max),
              (st.st_mode & 0o777) == 0o600 else {
            throw RootCredentialFileStoreError.invalidTemp
        }
        guard ExtendedACL.hasNoEntries(fd: fd) else {
            throw RootCredentialFileStoreError.invalidTemp
        }

        var bytes = [UInt8](repeating: 0, count: CredentialFileRecord.maxBytes + 1)
        var n = 0
        var failed = false
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { failed = true; return }
            while n < raw.count {
                let got = Darwin.read(fd, base.advanced(by: n), raw.count - n)
                if got < 0, errno == EINTR { continue }
                if got < 0 { failed = true; return }
                if got == 0 { return }
                n += got
            }
        }
        defer { Self.zeroize(&bytes) }
        guard !failed, n > 0, n <= CredentialFileRecord.maxBytes else {
            throw RootCredentialFileStoreError.invalidTemp
        }
        var record = Array(bytes[0..<n])
        defer { Self.zeroize(&record) }
        do {
            let decoded = try CredentialFileRecord.decode(record, path: path,
                                                           expectedUsername: username)
            guard Array(decoded.username.utf8) == Array(username.utf8) else {
                throw RootCredentialFileStoreError.invalidTemp
            }
            return Decoded(username: decoded.username, secret: decoded.secret)
        } catch is RootCredentialFileStoreError {
            throw RootCredentialFileStoreError.invalidTemp
        } catch {
            throw RootCredentialFileStoreError.invalidTemp
        }
    }

    private static func wheelGID() -> gid_t? {
        guard let group = getgrnam("wheel") else { return nil }
        return group.pointee.gr_gid
    }

    private static func noFollowPathState(parentFD: Int32, leaf: String) -> NoFollowPathState {
        var st = stat()
        let result = leaf.withCString { name in
            fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else {
            return errno == ENOENT ? .absent : .error(errno)
        }
        return .present
    }

    private static func unlinkFileIfPresent(parentFD: Int32, leaf: String) -> Bool {
        let result = leaf.withCString { name in
            unlinkat(parentFD, name, 0)
        }
        if result == 0 {
            if case .absent = noFollowPathState(parentFD: parentFD, leaf: leaf) { return true }
            return false
        }
        return errno == ENOENT
    }

    private func rename(from oldPath: String, fromLeaf: String,
                        to newPath: String, toLeaf: String, parentFD: Int32) -> Int32 {
        if let renameAtOperation {
            return renameAtOperation(parentFD, fromLeaf, parentFD, toLeaf)
        }
        return renameOperation(oldPath, newPath)
    }

    private static func writeAll(_ fd: Int32, _ bytes: inout [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        for i in bytes.indices { bytes[i] = 0 }
    }
}
