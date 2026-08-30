// CredentialPathPinTests.swift — 資格情報ファイル案（案 A）の足場を固定する。
//
// ★ ここが守るのは「採用の宣言」ではなく**単一の正**である。
//   書き手（root の sstpcred）と読み手（root の拡張）が別々にパスを持つと、
//   書いた場所と読む場所が食い違い、「資格情報が無い」に見える壊れ方をする。
//   だから候補パスと App Group の識別子は SSTPCore の 1 箇所だけで宣言する。

import Foundation
import XCTest
@testable import SSTPCore

final class CredentialPathPinTests: XCTestCase {

    func testTheAppGroupIdentifierIsDeclaredOnlyOnceInSources() throws {
        let root = Self.repositoryRoot
        var offenders: [String] = []
        for module in ["Sources/SSTPApp", "Sources/SSTPUI", "Sources/SSTPCore",
                       "Sources/SSTPTunnel", "Sources/sstpcred", "Sources/sstpctl"] {
            let dir = root.appendingPathComponent(module, isDirectory: true)
            guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
            else { continue }
            for case let url as URL in e where url.pathExtension == "swift" {
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { line -> String in
                        guard let r = line.range(of: "//") else { return String(line) }
                        return String(line[line.startIndex..<r.lowerBound])
                    }
                    .joined(separator: "\n")
                // リテラルとして書いている箇所を探す（宣言そのものは除く）。
                if code.contains("\"2U5G544JTD.com.ratrun.sstpclient\"") {
                    offenders.append(url.path.replacingOccurrences(of: root.path + "/", with: ""))
                }
            }
        }
        XCTAssertEqual(offenders, ["Sources/SSTPCore/CredentialFilePaths.swift"],
                       "App Group の識別子がリテラルで複数箇所に散っている（ドリフトする）")
        XCTAssertEqual(AppGroup.identifier, "2U5G544JTD.com.ratrun.sstpclient")
    }

    /// 候補パスの性質。**採用の是非ではなく、測定の足場が壊れていないこと**を見る。
    func testCandidatePathsAreUsableAsAMeasurementScaffold() {
        let dirs = CredentialFilePaths.candidateDirectories
        XCTAssertGreaterThanOrEqual(dirs.count, 2, "候補が 1 つだと切り分けにならない")
        XCTAssertEqual(Set(dirs).count, dirs.count, "候補が重複している")
        for d in dirs {
            XCTAssertTrue(d.hasPrefix("/"), "候補は絶対パスであること: \(d)")
            XCTAssertFalse(d.hasSuffix("/"), "末尾のスラッシュは付けない: \(d)")
            // 利用者のホーム配下を候補にしてはならない。root 専用にできないし、
            // 実測で「root が利用者の container へ書くと EPERM」が確定している。
            XCTAssertFalse(d.hasPrefix("/Users/"), "利用者のホーム配下は候補にしない: \(d)")
        }
        // 第 1 候補は拡張自身の group container（実測で UserDefaults がここへ落ちる）。
        XCTAssertTrue(dirs[0].hasPrefix("/var/root/Library/Group Containers/"),
                      "第 1 候補が拡張自身の container ではない: \(dirs[0])")
        XCTAssertTrue(dirs[0].hasSuffix(AppGroup.identifier),
                      "第 1 候補の container が App Group と一致しない: \(dirs[0])")
    }

    /// 測定用マーカーと本番のファイル名が**別**であること。
    /// 同じにすると、測定が本番の資格情報を上書きする。
    func testTheProbeMarkerNameDiffersFromTheProductionName() {
        XCTAssertNotEqual(CredentialFilePaths.probeFileName,
                          CredentialFilePaths.credentialFileName,
                          "測定用マーカーが本番のファイル名と同じ（本番を壊す）")
        XCTAssertTrue(CredentialFilePaths.probeFileName.contains("probe"),
                      "マーカーだと分かる名前にする")
        XCTAssertEqual(CredentialFilePaths.probePaths.count,
                       CredentialFilePaths.candidateDirectories.count)
        for p in CredentialFilePaths.probePaths {
            XCTAssertTrue(p.hasSuffix(CredentialFilePaths.probeFileName))
        }
    }

    /// ★ 拡張の probe が**秘密を出力しない**こと。
    ///   ログに値が出る形にすると、測定そのものが漏洩経路になる。
    func testTheExtensionProbeNeverLogsFileContents() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                             encoding: .utf8)
        guard let range = src.range(of: "func probeCredentialFilePaths()") else {
            return XCTFail("probeCredentialFilePaths が見つからない")
        }
        let body = String(src[range.lowerBound...].prefix(2000))
        // 読んだバイトをログへ載せていないこと。
        XCTAssertFalse(body.contains("byte, privacy"), "読んだバイトをログに出している")
        XCTAssertFalse(body.contains("\\(byte)"), "読んだバイトを文字列補間している")
        // 観測床: 実際に読んでいること（読まない probe は何も測らない）。
        XCTAssertTrue(body.contains("read(fd"), "1 バイトも読んでいない（測定になっていない）")
        XCTAssertTrue(body.contains("errno"), "errno を記録していない（原因が分からない）")
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
