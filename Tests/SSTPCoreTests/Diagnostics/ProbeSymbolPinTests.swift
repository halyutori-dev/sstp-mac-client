// ProbeSymbolPinTests.swift — WP5 probe-symbol contract.
//
// The build gate has two deliberately opposite modes: a normal release must
// contain none of the diagnostic probe types, while a probe build must contain
// at least one (and, in practice, all currently declared probes).  Keep the
// type-name collection here, in the test target, as the one declaration that
// both mode checks follow.  A probe can be renamed, merged, or removed by
// changing this list and its source declaration together; the invariant is not
// duplicated between two checks.

import Foundation
import XCTest

final class ProbeSymbolPinTests: XCTestCase {

    /// The diagnostic probe types that are intentionally absent from a shipped
    /// app and present in an opt-in `SSTP_PROBES` build.
    ///
    /// Keep this as a simple quoted list: `build-app.sh` reads this test-side
    /// declaration when it performs its nm check, so the shipping and probe
    /// paths cannot silently acquire independent allowlists.
    static let probeTypeNames: [String] = [
        "UIConnectProbe",
        "UIWalkProbe",
        "ProfilePersistenceProbe",
        "ReconnectDrillProbe",
        "VPNTunnelProbe",
        "VPNCredentialCommand",
        "SystemExtensionActivationProbe",
    ]

    func testProbeTypeDeclarationIsNonEmptyAndUnique() {
        XCTAssertFalse(Self.probeTypeNames.isEmpty,
                       "a probe build must retain at least one measurable probe")
        XCTAssertEqual(Set(Self.probeTypeNames).count, Self.probeTypeNames.count,
                       "probe type names must not be duplicated")
    }

    func testEveryDeclaredProbeTypeHasExactlyOneProductionDeclaration() throws {
        let sourceRoot = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp",
                                                                     isDirectory: true)
        let files = try Self.swiftFiles(under: sourceRoot)
        XCTAssertGreaterThanOrEqual(files.count, 8,
                                    "SSTPApp scan found too few files to be meaningful")

        let source = files
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map(Self.codeWithoutLineComments)
            .joined(separator: "\n")

        for name in Self.probeTypeNames {
            // All current probes are enums.  Counting the declaration token,
            // rather than the name alone, avoids matching comments and uses.
            let declaration = "enum \(name)"
            let occurrences = source.components(separatedBy: declaration).count - 1
            XCTAssertEqual(occurrences, 1,
                           "declared probe \(name) must have exactly one enum declaration")
        }
    }

    func testEveryDeclaredProbeIsGatedAsAWhole() throws {
        let sourceRoot = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp",
                                                                     isDirectory: true)
        for name in Self.probeTypeNames {
            let file = sourceRoot.appendingPathComponent("\(name).swift")
            let text = try String(contentsOf: file, encoding: .utf8)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(trimmed.hasPrefix("#if SSTP_PROBES"),
                          "\(name) must be gated from the first source token")
            XCTAssertTrue(trimmed.hasSuffix("#endif"),
                          "\(name) must be gated through the final source token")
        }
    }

    func testLaunchArgumentsAreReadOnlyByMain() throws {
        let sourceRoot = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp",
                                                                     isDirectory: true)
        let files = try Self.swiftFiles(under: sourceRoot)
        let scanned = try files.map { file in
            (file.path.replacingOccurrences(of: Self.repositoryRoot.path + "/", with: ""),
             try String(contentsOf: file, encoding: .utf8))
        }
        let offenders = Self.launchArgumentUsers(scanned)
        XCTAssertEqual(offenders, ["Sources/SSTPApp/main.swift"],
                       "launch arguments must be read once and passed into probes/views")

        // Decoy: adding the same read to a second source file must make this
        // pin red.  This keeps the check from silently becoming a no-op or
        // accidentally accepting multiple argument readers.
        let decoy = scanned + [("Sources/SSTPApp/Decoy.swift",
                                "let decoy = CommandLine.arguments")]
        XCTAssertEqual(Self.launchArgumentUsers(decoy),
                       ["Sources/SSTPApp/Decoy.swift", "Sources/SSTPApp/main.swift"],
                       "the single-reader pin must detect a second reader")
    }

    // MARK: - Helpers

    private static var repositoryRoot: URL {
        // .../Tests/SSTPCoreTests/Diagnostics/ProbeSymbolPinTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Diagnostics/
            .deletingLastPathComponent() // SSTPCoreTests/
            .deletingLastPathComponent() // Tests/
            .deletingLastPathComponent() // repository root
    }

    private static func swiftFiles(under root: URL) throws -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path,
                                              isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw NSError(domain: "ProbeSymbolPinTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "probe source root is missing: \(root.path)",
            ])
        }

        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        let files = enumerator
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        return files.sorted { $0.path < $1.path }
    }

    private static func launchArgumentUsers(_ files: [(String, String)]) -> [String] {
        files.filter { _, text in
            codeWithoutLineComments(text).contains("CommandLine.arguments")
        }.map(\.0).sorted()
    }

    /// A type name may be mentioned in a file header or explanatory prose.
    /// Those mentions are not production declarations and must not affect the
    /// one-definition pin.
    private static func codeWithoutLineComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let range = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<range.lowerBound])
            }
            .joined(separator: "\n")
    }
}
