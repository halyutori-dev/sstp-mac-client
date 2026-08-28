// PPPTestSupport.swift — lane C1 (W1-4/W1-5a/W1-5b) shared test helpers.
//
// Fixture provenance in this lane follows `docs/fixture-provenance.md` (W0-7):
// kinds (a) RFC / (b) capture / (c) reference for anything used as an ORACLE, and
// an explicit `FIXTURE INPUT (not an oracle)` label for values we chose. There is
// no "synthetic" oracle kind — see the headers of PPPOptionTests, LCPOpenTests
// and LCPRejectTests for this lane's citations.

import Foundation
import XCTest

/// Hex string -> bytes. Ignores spaces so fixtures can be written the way the
/// reference prints them.
func bytes(_ hex: String) -> [UInt8] {
    let cleaned = hex.filter { !$0.isWhitespace }
    precondition(cleaned.count % 2 == 0, "odd hex length")
    var out = [UInt8]()
    out.reserveCapacity(cleaned.count / 2)
    var idx = cleaned.startIndex
    while idx < cleaned.endIndex {
        let next = cleaned.index(idx, offsetBy: 2)
        guard let b = UInt8(cleaned[idx..<next], radix: 16) else {
            preconditionFailure("bad hex \(cleaned[idx..<next])")
        }
        out.append(b)
        idx = next
    }
    return out
}

/// Bytes -> lowercase hex, so a failed assertion prints something diffable.
func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

/// Repository root, derived from this file's own path
/// (`<root>/Tests/SSTPCoreTests/PPP/PPPTestSupport.swift`). Used by the
/// source-grep pins. Fails loudly rather than passing vacuously.
func repoRoot(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
    var url = URL(fileURLWithPath: "\(file)")
    for _ in 0..<4 { url.deleteLastPathComponent() }
    let sources = url.appendingPathComponent("Sources/SSTPCore")
    guard FileManager.default.fileExists(atPath: sources.path) else {
        XCTFail("repoRoot: Sources/SSTPCore not found under \(url.path) — a source-grep pin "
                + "must never pass because it could not find the tree", file: file, line: line)
        throw NSError(domain: "PPPTestSupport", code: 1)
    }
    return url
}

/// Every `.swift` file under `Sources/`. A grep pin that finds fewer than
/// `floor` files is treated as broken, not green (CONTEXT §14 discipline:
/// a zero-observation check is not a pass).
func swiftSourceFiles(floor: Int = 5,
                      file: StaticString = #filePath, line: UInt = #line) throws -> [URL] {
    let root = try repoRoot(file: file, line: line).appendingPathComponent("Sources")
    var found: [URL] = []
    let e = FileManager.default.enumerator(atPath: root.path)
    while let rel = e?.nextObject() as? String {
        if rel.hasSuffix(".swift") { found.append(root.appendingPathComponent(rel)) }
    }
    XCTAssertGreaterThanOrEqual(found.count, floor,
        "source-grep pin observed only \(found.count) swift files under \(root.path)",
        file: file, line: line)
    return found
}
