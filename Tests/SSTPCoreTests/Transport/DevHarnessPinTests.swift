// DevHarnessPinTests.swift — W2-1. The compensating pins for two existing checks
// that W2-1 had to narrow, plus the positive pins for the new transport.
//
// WHY THIS FILE EXISTS
//
// Two pins used to scan all of `Sources/` and were narrowed to `Sources/SSTPCore`:
//
//   1. CallConnectedTests.testForbiddenVerifyBlockAPIAppearsNowhereUnderSources
//      The local W0-1 oracle presents a SELF-SIGNED certificate (measured:
//      `CN=<container hostname>`, no subjectAltName). Network.framework offers
//      exactly one way to make a per-connection trust decision, and it is the
//      forbidden API. Without one gated use of it in the dev harness, W2-1's
//      done-definition — a real session against a real SoftEther server — is
//      unreachable.
//
//   2. MSCHAPv2AuthTests.testNoRNGOrChallengeLiteralsOutsideTests, the
//      `withSecret` call-site half. Any `CredentialProvider` IMPLEMENTATION must
//      declare `func withSecret`, so a string scan cannot tell a provider from a
//      third consumer. Putting the Keychain provider in `Sources/SSTPCore`
//      instead is not an option: SecretHygieneTests pins the module interface at
//      exactly two closure lends.
//
// So the narrowing is deliberate, and this file covers the part that was given
// up — and more. Every scan below asserts an observation floor first, because a
// scan that finds nothing must not read as "no violations".

import XCTest
@testable import SSTPCore

final class DevHarnessPinTests: XCTestCase {

    // MARK: - Scanning helpers

    static var repositoryRoot: URL {
        var url = URL(fileURLWithPath: #filePath)   // …/Tests/SSTPCoreTests/Transport/<this>
        for _ in 0..<4 { url = url.deletingLastPathComponent() }
        return url
    }

    struct Scanned {
        let relativePath: String
        let text: String
        /// Non-comment lines only, so prose describing a forbidden token does not
        /// trip the pin that forbids it.
        let code: String
    }

    static func scan(_ relativeDirectory: String) throws -> [Scanned] {
        let root = repositoryRoot.appendingPathComponent(relativeDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw NSError(domain: "DevHarnessPinTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "scan root missing: \(root.path) — a pin must never "
                    + "pass because it could not find the tree",
            ])
        }
        var out: [Scanned] = []
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let relative = enumerator?.nextObject() as? String {
            guard relative.hasSuffix(".swift") else { continue }
            let url = root.appendingPathComponent(relative)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    guard let range = line.range(of: "//") else { return String(line) }
                    return String(line[line.startIndex..<range.lowerBound])
                }
                .joined(separator: "\n")
            out.append(Scanned(relativePath: "\(relativeDirectory)/\(relative)",
                               text: text, code: code))
        }
        return out.sorted { $0.relativePath < $1.relativePath }
    }

    /// Assembled, never written whole, so this literal does not itself become the
    /// thing the SSTPCore-scoped pin is looking for.
    static let forbiddenVerifyAPI = "sec_protocol_options_set_verify" + "_block"

    // MARK: - 1. The trust override: exactly one, gated, and it really evaluates

    func testTrustOverrideLivesInExactlyOneHarnessFileAndReallyEvaluates() throws {
        let harness = try Self.scan("Sources/sstpctl")
        XCTAssertGreaterThanOrEqual(harness.count, 3,
            "harness scan found \(harness.count) files — too few to be scanning anything")

        let users = harness.filter { $0.code.contains(Self.forbiddenVerifyAPI) }
        XCTAssertEqual(users.map(\.relativePath), ["Sources/sstpctl/LocalAnchorTrust.swift"],
            "the TLS verify hook must exist in exactly one dev-harness file")

        let file = try XCTUnwrap(users.first)
        // It must run a real evaluation against anchors it was handed…
        for required in ["SecTrustEvaluateWithError",
                         "SecTrustSetAnchorCertificates",
                         "SecTrustSetAnchorCertificatesOnly",
                         "SecPolicyCreateBasicX509",
                         "isLoopbackLiteral"] {
            XCTAssertTrue(file.code.contains(required),
                          "\(file.relativePath) must contain \(required): a hook that does not "
                          + "actually evaluate is the D2 failure this pin exists to prevent")
        }
        // …and it must never answer yes without one.
        XCTAssertFalse(file.code.contains("complete(true)"),
            "an unconditional complete(true) disables the outer TLS trust evaluation entirely")
        XCTAssertTrue(file.code.contains("complete(trusted)"),
            "the completion must be fed by the evaluation's own result")
        // Reject paths must exist, or "never unconditionally yes" is untested.
        XCTAssertGreaterThanOrEqual(
            file.code.components(separatedBy: "complete(false)").count - 1, 2,
            "there must be explicit reject paths for the setup failures")
    }

    /// The gate: the flag is refused for anything but a loopback literal, in the
    /// CLI as well as inside the builder.
    func testInsecureAnchorFlagIsRefusedOffLoopback() throws {
        let harness = try Self.scan("Sources/sstpctl")
        let main = try XCTUnwrap(harness.first { $0.relativePath.hasSuffix("main.swift") })
        XCTAssertTrue(main.code.contains("--insecure-local-anchor"))
        XCTAssertTrue(main.code.contains("insecureLocalAnchor != nil, !isLoopback"),
            "main.swift must refuse the flag before anything touches the network")
        // Synthetic credentials are gated the same way, which is what structurally
        // keeps a real password out of argv.
        XCTAssertTrue(main.code.contains("syntheticUser != nil || args.syntheticPassword != nil"))
        XCTAssertTrue(main.code.contains("guard isLoopback else"))
    }

    /// Behavioural half of the gate — the recogniser itself, with both outcomes.
    func testLoopbackRecogniserAcceptRejectPair() {
        for host in ["127.0.0.1", "127.1.2.3", "127.0.0.255", "::1", "[::1]"] {
            XCTAssertTrue(LocalAnchorTrustProbe.isLoopbackLiteral(host), host)
        }
        for host in ["localhost", "128.0.0.1", "192.168.8.96", "0.0.0.0",
                     "vpn624027891.vpnazure.net", "127.0.0", "127.0.0.1.5", ""] {
            XCTAssertFalse(LocalAnchorTrustProbe.isLoopbackLiteral(host), host)
        }
    }

    // MARK: - 2. The credential provider: one file, Keychain API, no shelling out

    func testKeychainProviderIsTheOnlyHarnessSecretBoundaryAndUsesTheAPIDirectly() throws {
        let harness = try Self.scan("Sources/sstpctl")
        XCTAssertGreaterThanOrEqual(harness.count, 3)

        let lends = harness.filter { $0.code.contains("withSecret") }
        XCTAssertEqual(lends.map(\.relativePath), ["Sources/sstpctl/KeychainCredentials.swift"],
            "the harness may lend the secret from exactly one file")

        let file = try XCTUnwrap(lends.first)
        XCTAssertTrue(file.code.contains("func withSecret"),
            "the single occurrence must be the CredentialProvider DECLARATION, not a new consumer")
        XCTAssertTrue(file.code.contains("SecItemCopyMatching"),
            "the live credential must come from the Keychain API")
    }

    /// The reason `SecItemCopyMatching` is used at all: `security
    /// find-generic-password -w` puts the password in the process table, in shell
    /// traces, and in the session transcript.
    func testHarnessNeverShellsOutForACredential() throws {
        let harness = try Self.scan("Sources/sstpctl")
        var offenders: [String] = []
        for file in harness {
            // 検査するのは**プロセスを起こすプリミティブ**だけにする。
            // `security find-generic-password` というツール名自体を禁止語にすると、
            // 使用例（--password-stdin の運用形をユーザーに示す help 文字列）に誤爆する。
            // 名前を書けても、下のプリミティブ無しでは起動できないので検査力は落ちない。
            for token in ["Process(", "posix_spawn", "system(",
                          "/usr/bin/security", "NSTask"] where file.code.contains(token) {
                offenders.append("\(file.relativePath): \(token)")
            }
        }
        XCTAssertEqual(offenders, [], "the harness must not spawn anything to read a secret:\n"
                       + offenders.joined(separator: "\n"))
    }

    /// A secret must never be turned back into a `String` (which cannot be wiped)
    /// nor interpolated. Lengths only.
    func testHarnessNeverStringifiesTheSecret() throws {
        let harness = try Self.scan("Sources/sstpctl")
        let file = try XCTUnwrap(harness.first { $0.relativePath.hasSuffix("KeychainCredentials.swift") })
        for token in ["String(decoding: bytes", "String(data: data", "\\(bytes)", "print("] {
            XCTAssertFalse(file.code.contains(token), "\(token) in \(file.relativePath)")
        }
        XCTAssertTrue(file.code.contains("secret.len="),
                      "the debug surface must be a length")
    }

    // MARK: - 3. What stays out of the product module

    func testProductModuleReadsNoKeychainAndMintsNoPAPConsent() throws {
        let core = try Self.scan("Sources/SSTPCore")
        XCTAssertGreaterThanOrEqual(core.count, 20,
            "SSTPCore scan found \(core.count) files — too few to be scanning anything")
        var offenders: [String] = []
        for file in core {
            // W3-6: the extension resolves credentials through CredentialProvider,
            // never by calling the Keychain itself.
            if file.code.contains("SecItemCopyMatching") {
                offenders.append("\(file.relativePath): SecItemCopyMatching")
            }
            // D3/W4-4b: the consent mint path is the disclosure screen's, not the
            // core's. The core may only RECEIVE a grant.
            if file.code.contains("PAPConsent.grant") {
                offenders.append("\(file.relativePath): PAPConsent.grant")
            }
        }
        XCTAssertEqual(offenders, [], offenders.joined(separator: "\n"))
    }

    /// Positive pin: the harness's own mint path exists and is exactly one.
    /// ★ 2026-08-29 に性質が**強くなった**: 以前は「同意を mint する経路が
    ///   ハーネスにちょうど 1 つ」を pin していた。PAP を型から削除したので、
    ///   いまは **どこにも存在しない**ことを pin する。
    ///   平文の経路は「選ばない」のではなく存在しない。
    /// ★ **PAP がどこにも「既定」として現れないこと**を走査で固定する。
    ///
    ///   PAP は型から削除済みなので `.pap` は書けないが、構成は plist なので
    ///   文字列で `?? "pap"` のような既定を書くことは**まだ可能**。それが残ると
    ///   「構成が壊れたら平文へ落ちる」ように読めてしまう（実際には落ちないが、
    ///   読み手が誤解する既定値は消す）。
    ///
    ///   検出力は decoy で確認する（`?? "pap"` を 1 行入れると赤くなる）。
    func testNoPlaintextAuthDefaultAnywhereInSources() throws {
        let scan = try SourceScan(root: SecretHygieneTests.repoRoot
            .appendingPathComponent("Sources"))
        XCTAssertGreaterThanOrEqual(scan.files.count, 8, "走査したファイルが少なすぎる")

        // 「既定として pap を採る」形。コメント行は除く（説明で言及するのは正当）。
        let patterns = ["?? \"pap\"", "= \"pap\"", ": \"pap\"", "?? .pap", "= .pap"]
        var offenders: [String] = []
        for file in scan.files {
            for (i, line) in file.lines.enumerated() where !SourceScan.isComment(line) {
                for pattern in patterns where line.contains(pattern) {
                    offenders.append("\(file.relativePath):\(i + 1) \(pattern)")
                }
            }
        }
        XCTAssertEqual(offenders, [],
                       "PAP を既定にしている箇所がある:\n\(offenders.joined(separator: "\n"))")

        // ★ 検査が空振りしていないことの自己確認: 合成行が実際に一致すること。
        let synthetic = "let authRaw = (conf[\"auth\"] as? String) ?? \"pap\""
        XCTAssertTrue(patterns.contains { synthetic.contains($0) },
                      "検査パターンが合成入力に一致しない（空振り）")
    }

    func testNoConsentMintPathExistsAnywhere() throws {
        let scan = try SourceScan(root: SecretHygieneTests.repoRoot
            .appendingPathComponent("Sources"))
        // 観測床: 走査が空振りしていないこと。
        XCTAssertGreaterThanOrEqual(scan.files.count, 8, "走査したファイルが少なすぎる")

        for token in ["PAPConsent", "PlaintextPasswordUse", "PAPClient"] {
            let offenders = scan.files
                .filter { f in f.lines.contains { $0.contains(token) && !SourceScan.isComment($0) } }
                .map(\.relativePath)
            XCTAssertEqual(offenders, [],
                           "\(token) が Sources/ に残っている（平文の経路が復活している）: \(offenders)")
        }
    }

    // MARK: - 4. Positive pins for the new transport

    /// The whole point of NWTLSTransport. A negative-only pin would stay green if
    /// the call were deleted, and Network.framework's silent fallback (no SNI at
    /// all for an IP endpoint) is exactly the failure the relay punishes.
    func testTransportSetsSNIExplicitlyExactlyOnce() throws {
        let core = try Self.scan("Sources/SSTPCore")
        let setters = core.filter { $0.code.contains("sec_protocol_options_set_tls_server_name") }
        XCTAssertEqual(setters.map(\.relativePath),
                       ["Sources/SSTPCore/Transport/NWTLSTransport.swift"])
    }

    /// The driver must construct `LCPConfig` with the seam's timers. `LCPConfig`'s
    /// own defaults are still RFC 1661's 3 s x 10 = 30 s, which does not fit inside
    /// D5's 12 s attempt, so a call that omits them compiles and then loses.
    func testDriverPassesTheSeamTimersToLCPConfig() throws {
        let core = try Self.scan("Sources/SSTPCore")
        let driver = try XCTUnwrap(core.first { $0.relativePath.hasSuffix("SSTPSessionDriver.swift") })
        for required in ["restartInterval: SSTPTiming.lcpRestartInterval",
                         "maxConfigure: SSTPTiming.lcpMaxConfigure",
                         "maxTerminate: SSTPTiming.lcpMaxTerminate"] {
            XCTAssertTrue(driver.code.contains(required),
                          "SSTPSessionDriver must pass \(required) — LCPConfig's default is "
                          + "RFC 1661's, which blows the attempt deadline")
        }
        // And it must not define timing constants of its own.
        for forbidden in [".seconds(2)", ".seconds(5)", ".seconds(9)", ".seconds(15)"] {
            XCTAssertFalse(driver.code.contains(forbidden),
                           "\(forbidden) in the driver duplicates a seam constant")
        }
    }

    /// The mandatory drain: `LCPEchoDriver` observes misses, and the machine folds
    /// them into `LivenessSample`. Ticking without draining discards the evidence,
    /// which fails OPEN — the primary oracle silently stops working.
    func testDriverDrainsTheEchoReporterIntoTheLivenessSample() throws {
        let core = try Self.scan("Sources/SSTPCore")
        let driver = try XCTUnwrap(core.first { $0.relativePath.hasSuffix("SSTPSessionDriver.swift") })
        XCTAssertTrue(driver.code.contains("echoDriver.tick(now: now)"))
        XCTAssertTrue(driver.code.contains("ingestLCPEchoEvents(from: echoDriver"))
        XCTAssertTrue(driver.code.contains("echoDriver.ingest(actions, now: now)"),
                      "every LCP action batch must reach the echo driver, not just ticks")
    }

    /// A failure reason must be built from typed errors, never from a received
    /// payload — otherwise peer bytes could reach stdout.
    func testFailureReasonsAreNeverBuiltFromPayloads() throws {
        let core = try Self.scan("Sources/SSTPCore")
        let driver = try XCTUnwrap(core.first { $0.relativePath.hasSuffix("SSTPSessionDriver.swift") })
        for forbidden in ["reason: \"\\(payload", "reason: \"\\(frame", "reason: \"\\(bytes",
                          "reason: \"\\(chunk"] {
            XCTAssertFalse(driver.code.contains(forbidden), forbidden)
        }
    }
}

/// A copy of the harness's loopback rule, kept here because `Sources/sstpctl` is
/// an executable target and cannot be imported by the test bundle.
///
/// A second copy would normally be a drift risk, so
/// `testInsecureAnchorFlagIsRefusedOffLoopback` pins that the harness still
/// contains the gate, and `local-e2e.sh` exercises the real refusal end-to-end
/// with a non-loopback host. That pair is what keeps the copy honest.
enum LocalAnchorTrustProbe {
    static func isLoopbackLiteral(_ host: String) -> Bool {
        if host == "::1" || host == "[::1]" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let first = UInt16(parts[0]), first == 127 else { return false }
        return parts.dropFirst().allSatisfy { UInt16($0) != nil }
    }
}
