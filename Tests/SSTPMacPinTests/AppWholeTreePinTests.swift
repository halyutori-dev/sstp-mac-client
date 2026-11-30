// AppWholeTreePinTests.swift — 分離前は SDK の whole-tree pin（Sources/ や Tests/ 全体の走査）が
// アプリのソースも一緒に見ていた。分離後の SDK 側はアプリを見ないので、同じ不変条件を
// **アプリ側の木**に対してここで固定する（SDK 側の pin はそのまま SDK にある）。
//
//   SDK 側の対応する pin:
//     * CredentialPathPinTests.testTestsNeverUseTheProductionKeychainScope
//     * CredentialPathPinTests.testNoSourceBuildsAnInMemoryCredentialFromABytesArgument
//     * MSCHAPv2AuthTests.testNoRNGOrChallengeLiteralsOutsideTests
//     * CredentialAccountTests.testNoCredentialIDCoalescingOutsideConnectionProfile
//     * PPPOptionTests.testNoProductionCallSiteEncodesHDLC
//
// ★ どれも「アプリ側の走査が空振りしない」ことを件数の下限で先に確かめる。

import Foundation
import XCTest
import MacTestSupport

final class AppWholeTreePinTests: XCTestCase {

    private static func appSources() throws -> SourceScan {
        let scan = try SourceScan(root: SDKLocation.appRoot.appendingPathComponent("Sources"))
        // 分離時点のアプリ側は 49 ファイル（SSTPApp / SSTPUI / sstpctl / sstpcred / 入口 2 本）。
        XCTAssertGreaterThanOrEqual(scan.files.count, 30, "アプリの Sources を走査できていない（空振り）")
        for dir in ["SSTPApp/", "SSTPUI/", "SSTPMacIdentity/", "sstpctl/", "sstpcred/", "SSTPTunnelSysex/", "SSTPTunnelAppex/"] {
            XCTAssertTrue(scan.files.contains { $0.relativePath.hasPrefix(dir) }, "走査に \(dir) が無い")
        }
        return scan
    }

    private static func code(_ file: ScannedFile) -> [(Int, String)] {
        file.lines.enumerated().filter { !SourceScan.isComment($0.element) }.map { ($0.offset + 1, $0.element) }
    }

    /// アプリのテストも login キーチェーン（`KeychainScope.production`）に触れない。
    func testAppTestsNeverUseTheProductionKeychainScope() throws {
        let testsRoot = SDKLocation.appRoot.appendingPathComponent("Tests")
        let files = try FileManager.default.subpathsOfDirectory(atPath: testsRoot.path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(files.count, 30, "アプリの Tests を走査できていない（空振り）")
        var sawTheStore = false
        // この pin 自身の中には平文で書かず、部品から組む（自己一致を避ける）。
        let scopeWord = "production"
        let forbidden = ["KeychainScope." + scopeWord, "scope: ." + scopeWord, "." + scopeWord + ")"]
        for rel in files {
            if rel.hasSuffix("AppWholeTreePinTests.swift") { continue }
            // ★ CredentialPathPinTests は削除処理のソースに `scope: .production` があることを
            //   検査する（分離前の SDK 側 pin も同じファイル名で自分を除外していた）。
            if rel.hasSuffix("CredentialPathPinTests.swift") { continue }
            // ★ MacIdentityPinTests は本番 scope の**値**（access group と service の字面）を golden で
            //   比べるだけで、キーチェーンには触れない。許した形（allowlist）だけであることを確かめてから除外する:
            //   `KeychainCredentialStore.` は `.service` だけ、本番 scope は `.accessGroup` / `.service` だけ、SecItem は無し。
            if rel.hasSuffix("MacIdentityPinTests.swift") {
                let text = try String(contentsOf: testsRoot.appendingPathComponent(rel), encoding: .utf8)
                XCTAssertFalse(text.contains("SecItem"), "MacIdentityPinTests が SecItem を使っている")
                let storeUses = text.components(separatedBy: "KeychainCredentialStore.").dropFirst()
                XCTAssertFalse(storeUses.isEmpty, "MacIdentityPinTests を読めていない（空振り）")
                for use in storeUses where !use.hasPrefix("service") {
                    XCTFail("MacIdentityPinTests が KeychainCredentialStore.\(use.prefix(20)) を使っている")
                }
                for use in text.components(separatedBy: "KeychainScope." + scopeWord).dropFirst()
                where !(use.hasPrefix(".accessGroup") || use.hasPrefix(".service")) {
                    XCTFail("MacIdentityPinTests が本番 scope を値の比較以外に使っている: \(use.prefix(20))")
                }
                continue
            }
            // ★ CredentialLaneUIPinTests は ProfileEditorSheet.swift の**ソーステキスト**に
            //   `scope: .production` の字面があるかを検査するメタテストで、自分では叩かない。
            if rel.hasSuffix("CredentialLaneUIPinTests.swift") { continue }
            let text = try String(contentsOf: testsRoot.appendingPathComponent(rel), encoding: .utf8)
            if text.contains("KeychainCredentialStore.") { sawTheStore = true }
            for pattern in forbidden {
                XCTAssertFalse(text.contains(pattern),
                               "\(rel) が production scope を使っている（login キーチェーンに触れる）: \(pattern)")
            }
        }
        XCTAssertTrue(sawTheStore, "KeychainCredentialStore を使うアプリのテストが 1 つも無い（pin が空振り）")
    }

    /// アプリも `InMemoryCredential(username:bytes:)` を使わない（所有権は `consuming:` で移す）。
    func testAppNeverBuildsAnInMemoryCredentialFromABytesArgument() throws {
        var offenders: [String] = []
        for file in try Self.appSources().files {
            let text = Self.code(file).map(\.1).joined(separator: "\n")
            if text.contains("init(username: String, bytes:") { offenders.append(file.relativePath + " (declaration)") }
            var from = text.startIndex
            while let r = text.range(of: "InMemoryCredential(username:", range: from..<text.endIndex) {
                if text[r.upperBound...].prefix(while: { $0 != ")" }).contains("bytes:") {
                    offenders.append(file.relativePath)
                }
                from = r.upperBound
            }
        }
        XCTAssertEqual(offenders, [], "InMemoryCredential(username:bytes:) を使っている（consuming: &secret に移す）")
    }

    /// アプリに注入不能な RNG・`SecRandomCopyBytes`・固定の challenge/nonce リテラルが無い。
    /// （`UUID()` は SDK 側と同じく除外。KeychainSelfTest はこれを前提に UUID でバイト列を作る）
    func testAppHasNoRNGOrChallengeLiterals() throws {
        let scan = try Self.appSources()
        let forbiddenRNG = [
            "arc4random", "SystemRandomNumberGenerator", "RandomNumberGenerator",
            ".random(in:", "Int.random", "UInt8.random", "Double.random",
            ".shuffled()", "drand48", "srandom(", "rand()", "SecRandomCopyBytes",
        ]
        var hits: [String] = []
        for file in scan.files {
            for (n, line) in Self.code(file) {
                for token in forbiddenRNG where line.contains(token) { hits.append("\(file.relativePath):\(n): \(token)") }
            }
        }
        XCTAssertEqual(hits, [], "アプリに注入不能な RNG がある:\n\(hits.joined(separator: "\n"))")
        let literals = scan.challengeNonceByteLiterals()
        XCTAssertEqual(literals, [], "アプリに固定の challenge/nonce リテラルがある:\n\(literals.joined(separator: "\n"))")
    }

    /// 資格情報項目のキーは `ConnectionProfile.credentialAccount` だけが導く（`credentialID ?? ` を書かない）。
    func testAppNeverCoalescesTheCredentialID() throws {
        var offenders: [String] = []
        for file in try Self.appSources().files {
            for (n, line) in Self.code(file) where line.contains("credentialID ?? ") {
                offenders.append("\(file.relativePath):\(n)")
            }
        }
        XCTAssertEqual(offenders, [], "`credentialID ?? …` を直書きしている。`ConnectionProfile.credentialAccount` を使うこと")
    }

    /// HDLC の encoder は SSTP の送信経路に載せない（アプリ・ツールからも呼ばない）。
    func testAppNeverEncodesHDLC() throws {
        let offenders = try Self.appSources().files
            .filter { f in Self.code(f).contains { $0.1.contains("PPPHDLC.encode") } }
            .map(\.relativePath)
        XCTAssertEqual(offenders, [], "HDLC framing must never be on the SSTP send path")
    }
}
