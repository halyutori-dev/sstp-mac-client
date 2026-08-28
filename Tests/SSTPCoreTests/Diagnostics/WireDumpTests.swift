// WireDumpTests.swift — W0-4 done-definition: `swift test --filter
// WireDumpTests` (run WITH `-Xswiftc -DSSTP_WIRE_DUMP` -- see WireDump.swift
// for why: everything this file exercises is gated behind that flag end to
// end, so a flag-less invocation of this exact filter is EXPECTED to match
// zero tests; that is the correct "you forgot the flag" signal, not a
// silent pass, and it is why this whole file -- not just the production
// code -- lives inside the same `#if SSTP_WIRE_DUMP` guard).
//
// Credential discipline: `sentinel` below is a synthetic marker string
// invented for this test file. It is never read from Keychain, never
// derived from the real `sstp-live` production password, and is not a
// secret in its own right -- it exists only to prove the redaction
// contract, the same way RFC2759Tests.swift permanently commits RFC
// example vectors as fixture data.

import XCTest
@testable import SSTPCore

#if SSTP_WIRE_DUMP

final class WireDumpTests: XCTestCase {

    /// Synthetic marker, not a real credential. See file header.
    let sentinel = "WIREDUMP-TEST-SENTINEL-4f9c2a"

    private func makeSecret() -> SecretBytes { SecretBytes(utf8Of: sentinel) }

    // MARK: - Redaction: the core contract

    func testRedaction_credentialFieldsNeverEmitSentinelBytes_onlyLengthMarkers() throws {
        let sink = InMemoryWireDumpSink()
        let dump = WireDump(capacity: 8, sink: sink)
        let secretBytes = Array(sentinel.utf8)
        // A distinctive 16-byte pattern standing in for "the NT hash of
        // the sentinel" -- NTHash is a fixed 16-byte type in the seam, so
        // it can't literally hold the variable-length sentinel string;
        // this pattern plays the same role (recognizable bytes that must
        // not appear in the rendered output).
        let ntHashPattern: [UInt8] = (0..<16).map { UInt8(0xA0 + $0) }

        try dump.record(label: "decoy MSCHAPv2 frame", fields: [
            .raw([0xFF, 0x03, 0xC0, 0x21]),
            .text("ConfReq"),
            .count(4),
            .password(makeSecret()),
            .ntHash(NTHash(ntHashPattern)),
            .challenge(secretBytes),
            .response(secretBytes),
            .nonce(secretBytes),
            .mppeKey(secretBytes),
            .hlak(secretBytes),
        ], at: .now)

        let out = try XCTUnwrap(sink.lastWrite)

        XCTAssertFalse(out.contains(sentinel), "sentinel bytes leaked into the wire dump")
        // ★ 16 進形も検査する。dump はバイト列を 16 進で描画するので、ASCII の
        // sentinel だけを探す検査は「.raw 経由で秘密が漏れた」ケースを見逃す。
        // この行が無いと本体の redaction テストは hex 漏洩に対して空虚だった
        // （decoy テストの失敗が暴いた実際の穴）。
        XCTAssertFalse(out.contains(WireDumpHex.format(secretBytes)),
                        "sentinel bytes leaked in hex form into the wire dump")
        // WireDumpHex is package-internal, not public -- visible here
        // only because of `@testable import` above.
        XCTAssertFalse(out.contains(WireDumpHex.format(ntHashPattern)),
                        "NT-hash-shaped bytes leaked into the wire dump")

        // Length markers ARE present -- the record proves it observed
        // the data, not that it silently dropped the fields.
        XCTAssertTrue(out.contains("<redacted password len=\(secretBytes.count)>"))
        XCTAssertTrue(out.contains("<redacted ntHash len=16>"))
        XCTAssertTrue(out.contains("<redacted challenge len=\(secretBytes.count)>"))
        XCTAssertTrue(out.contains("<redacted response len=\(secretBytes.count)>"))
        XCTAssertTrue(out.contains("<redacted nonce len=\(secretBytes.count)>"))
        XCTAssertTrue(out.contains("<redacted mppeKey len=\(secretBytes.count)>"))
        XCTAssertTrue(out.contains("<redacted hlak len=\(secretBytes.count)>"))

        // Non-secret fields ARE visible -- proving redaction is
        // selective, not "everything is hidden" (which would make the
        // assertions above meaningless).
        XCTAssertTrue(out.contains("ConfReq"))
        XCTAssertTrue(out.contains("FF 03 C0 21"))
    }

    /// The required decoy: if a future caller mistakenly routes
    /// credential-derived bytes through `.raw` instead of one of the
    /// `redacted*` constructors, the dump DOES contain them. This proves
    /// the assertions above are actually discriminating -- not vacuously
    /// true because the renderer hides everything regardless of which
    /// case was used. If someone "fixed" `.raw` to also redact (which
    /// would break it for its real, non-secret purpose), this test would
    /// go red, which is the point.
    func testDecoy_rawMisuseOfSecretData_doesLeak_provingRedactionTestIsNotVacuous() throws {
        let sink = InMemoryWireDumpSink()
        let dump = WireDump(capacity: 4, sink: sink)
        let secretBytes = Array(sentinel.utf8)

        try dump.record(label: "decoy: misused .raw for secret data",
                         fields: [.raw(secretBytes)])

        let out = try XCTUnwrap(sink.lastWrite)
        // `.raw` は 16 進で描画するので、漏洩は 16 進形で現れる。ASCII で探していた
        // 元の実装はこの decoy を赤くし、その赤が本体テストの穴を暴いた。
        XCTAssertTrue(out.contains(WireDumpHex.format(secretBytes)),
            "decoy did not leak as expected -- .raw must pass bytes through verbatim (as hex) for non-secret data; if this fails, .raw's behavior changed and the main redaction test would no longer mean anything")
        XCTAssertFalse(out.contains(sentinel),
            "sanity: .raw renders hex, so the ASCII form must NOT appear -- which is exactly why the main test needs the hex assertion too")
    }

    // MARK: - Ring bound

    func testRing_boundedCapacity_dropsOldestAndCountsDrops() {
        let capacity = 5
        let ring = WireDumpRing(capacity: capacity)
        let totalPushed = 137
        for i in 0..<totalPushed {
            ring.push(WireDumpRecord(at: .now, label: "frame-\(i)", fields: [.count(i)]))
        }
        XCTAssertEqual(ring.count, capacity, "resident size must stay pinned at capacity")
        XCTAssertEqual(ring.droppedCount, totalPushed - capacity)

        let snapshot = ring.renderedSnapshot()
        for i in (totalPushed - capacity)..<totalPushed {
            XCTAssertTrue(snapshot.contains("frame-\(i)"), "expected recent frame-\(i) to still be resident")
        }
        XCTAssertFalse(snapshot.contains("frame-0 "), "oldest record should have been evicted")
        XCTAssertFalse(snapshot.contains("frame-0\n"), "oldest record should have been evicted")
    }

    func testRing_underCapacity_dropsNothing() {
        let ring = WireDumpRing(capacity: 10)
        for i in 0..<4 {
            ring.push(WireDumpRecord(at: .now, label: "frame-\(i)", fields: []))
        }
        XCTAssertEqual(ring.count, 4)
        XCTAssertEqual(ring.droppedCount, 0)
    }

    // MARK: - Sinks

    func testSink_inMemory_capturesEachWriteInOrder() throws {
        let sink = InMemoryWireDumpSink()
        try sink.write("first")
        try sink.write("second")
        XCTAssertEqual(sink.writes, ["first", "second"])
        XCTAssertEqual(sink.lastWrite, "second")
    }

    func testSink_file_tempRenameAtomicAndMode0600() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wiredump-sink-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sink = FileWireDumpSink(directory: dir, filename: "dump.log")
        try sink.write("first snapshot")
        let finalURL = dir.appendingPathComponent("dump.log")
        XCTAssertEqual(try String(contentsOf: finalURL, encoding: .utf8), "first snapshot")

        let attrs = try FileManager.default.attributesOfItem(atPath: finalURL.path)
        let perm = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perm, 0o600, "sink file must be mode 0600")

        try sink.write("second snapshot (replaces first)")
        XCTAssertEqual(try String(contentsOf: finalURL, encoding: .utf8), "second snapshot (replaces first)")

        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(remaining, ["dump.log"], "no temp/leftover files should remain after a write: \(remaining)")
    }

    func testSink_file_failsClosedWhenDirectoryDoesNotExist() {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wiredump-sink-does-not-exist-\(UUID().uuidString)")
        let sink = FileWireDumpSink(directory: missingDir, filename: "dump.log")
        XCTAssertThrowsError(try sink.write("should not silently succeed")) { error in
            guard case WireDumpSinkError.writeFailed = error else {
                return XCTFail("expected .writeFailed, got \(error)")
            }
        }
    }

    // MARK: - Release-build symbol check (with positive control)

    func testReleaseBuild_dumpSymbolsAbsent_withPositiveControl() throws {
        let repoRoot = WireDumpTests.repoRootFromThisFile()

        // Deliberately NOT passing -DSSTP_WIRE_DUMP: this is the shipping
        // default this entire check exists to verify.
        // The nested build MUST use its own scratch path. Building into the repo's
        // own .build while `swift test` is running deadlocks: the child waits for
        // the SwiftPM lock the parent already holds, both sit at 0% CPU forever.
        // Observed live (xctest + swift-build -c release, both stalled >40 min).
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sstp-release-symbolcheck", isDirectory: true)
        let (buildStatus, buildOut) = try WireDumpTests.run("/usr/bin/swift",
            ["build", "-c", "release", "--package-path", repoRoot.path,
             "--scratch-path", scratch.path])
        XCTAssertEqual(buildStatus, 0, "release build (no SSTP_WIRE_DUMP) must succeed:\n\(buildOut)")

        let libPath = scratch.appendingPathComponent("release/libSSTPCore.a").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: libPath), "expected release archive at \(libPath)")

        let (nmStatus, nmOut) = try WireDumpTests.run("/usr/bin/nm", [libPath])
        XCTAssertEqual(nmStatus, 0, "nm must succeed:\n\(nmOut)")

        // nm prints a bare "SomeFile.swift.o:" divider line per archive
        // member. Confirmed by hand while building this test: a source
        // file that happens to be named after one of its own gated types
        // (e.g. WireDumpRing.swift.o, for the WireDumpRing class) would
        // otherwise false-positive against its OWN divider line even
        // when the file compiled to zero real symbols -- with the flag
        // off, WireDumpRing.swift.o contains only generic per-object-file
        // boilerplate (___swift_reflection_version,
        // __swift_FORCE_LOAD_$_..., ltmpN), none of which mentions
        // "WireDumpRing". Stripping divider lines before searching avoids
        // that false positive; the fragment list below was ALSO chosen
        // to avoid colliding with any of this module's own filenames, as
        // a second, independent safeguard.
        let realSymbolLines = nmOut
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasSuffix(".o:") }
            .joined(separator: "\n")

        XCTAssertTrue(realSymbolLines.contains("isDiagnosticsModuleLinked"),
            "positive control not found -- nm found nothing real in this artifact, so the absence assertions below would be vacuous")

        let gatedFragments = [
            "InMemoryWireDumpSink", "FileWireDumpSink", "WireDumpSinkError", "WireDumpRecord",
            "redactedPassword", "redactedNTHash", "redactedMPPEKey", "redactedHLAK",
            "redactedNonce", "redactedChallenge", "redactedResponse",
        ]
        for frag in gatedFragments {
            XCTAssertFalse(realSymbolLines.contains(frag),
                "found gated symbol fragment '\(frag)' in a release build with no -DSSTP_WIRE_DUMP")
        }
    }

    // MARK: - Helpers

    private static func repoRootFromThisFile() -> URL {
        // .../Tests/SSTPCoreTests/Diagnostics/WireDumpTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Diagnostics/
            .deletingLastPathComponent() // SSTPCoreTests/
            .deletingLastPathComponent() // Tests/
            .deletingLastPathComponent() // repo root
    }

    private static func run(_ executablePath: String, _ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executablePath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

#endif
