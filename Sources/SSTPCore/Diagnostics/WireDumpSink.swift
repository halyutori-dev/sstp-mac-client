// WireDumpSink.swift — W0-4: where a ring snapshot is persisted. See
// WireDump.swift for the SSTP_WIRE_DUMP gating rationale.
//
// Two real sink locations are named in the brief but deliberately NOT
// constructed anywhere in this file:
//   - the App Group container (app-extension arm)
//   - `/Library/Application Support/<bundle>/`, root-owned, 0700 (the
//     system-extension arm: it runs as root and has no App Group
//     container of its own -- D8/D4 in PLAN.md)
// Both are just directory URLs a future caller supplies to
// `FileWireDumpSink`. This file does not create, resolve, or depend on
// either directory existing: doing so now would need privileges this
// task does not have (root, for the second one) and a bundle identifier
// that has not been chosen yet (packaging is W3-1). Wiring in the real
// directory is explicitly Wave 3's job (W3-2 names this hand-off).

#if SSTP_WIRE_DUMP

import Foundation

public enum WireDumpSinkError: Error, Equatable {
    case writeFailed(String)
}

/// Where a ring's rendered snapshot goes. Injectable so every test in
/// this module can run against an in-memory double instead of a real
/// filesystem location.
public protocol WireDumpSink: Sendable {
    func write(_ text: String) throws
}

/// Test-only sink: captures every write in memory. Nothing ever touches
/// disk, so tests can run with no filesystem side effects and no risk of
/// a decoy secret surviving anywhere.
public final class InMemoryWireDumpSink: WireDumpSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _writes: [String] = []

    public init() {}

    public func write(_ text: String) throws {
        lock.lock(); defer { lock.unlock() }
        _writes.append(text)
    }

    /// Every write, in order, oldest first.
    public var writes: [String] {
        lock.lock(); defer { lock.unlock() }
        return _writes
    }

    public var lastWrite: String? { writes.last }
}

/// Production sink: temp-file (in the same directory, so the rename below
/// is on one filesystem) + atomic replace, mode 0600. The caller owns
/// choosing and creating `directory` (App Group container, or the
/// root-owned Application Support path for the system-extension arm);
/// this type never creates it and fails with `.writeFailed` if it does
/// not exist or is not writable -- it does not silently fall back to
/// anywhere else.
public final class FileWireDumpSink: WireDumpSink, Sendable {
    private let directory: URL
    private let filename: String

    public init(directory: URL, filename: String = "wire-dump.log") {
        self.directory = directory
        self.filename = filename
    }

    public func write(_ text: String) throws {
        let finalURL = directory.appendingPathComponent(filename)
        let tempURL = directory.appendingPathComponent(".\(filename).tmp-\(UUID().uuidString)")
        do {
            try text.write(to: tempURL, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            _ = try FileManager.default.replaceItemAt(finalURL, withItemAt: tempURL,
                                                       options: [.usingNewMetadataOnly])
            // Belt and suspenders: don't rely solely on
            // `.usingNewMetadataOnly`'s documented behavior for which
            // side's permissions win on replace -- assert the mode we
            // actually require, explicitly, every time.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: finalURL.path)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw WireDumpSinkError.writeFailed("\(error)")
        }
    }
}

#endif
