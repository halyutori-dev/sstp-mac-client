// CredentialAccountTests.swift — 「資格情報項目のキー」を `ConnectionProfile.credentialAccount`
// の 1 箇所に置くことの pin（WP14）。
//
// ★ 防ぐ失敗の形: 項目のキーは「新形式は credentialID、旧形式は profile.id」。
//   これを呼び出し側が `credentialID ?? id` と各自で書くと、片方だけ直したときに
//   「保存・削除・案内・旧世代の掃除」が別々のキーを指す（削除したつもりの項目が残る）。

import Foundation
import XCTest
@testable import SSTPCore

final class CredentialAccountTests: XCTestCase {

    func testCredentialAccountIsTheCredentialIDWhenMigrated() throws {
        let generation = UUID()
        let p = try ConnectionProfile.make(name: "synthetic-new", host: "vpn.invalid",
                                           port: 443, sni: "", username: "synthetic-user",
                                           credentialID: generation)
        XCTAssertEqual(p.credentialAccount, generation)
        XCTAssertNotEqual(p.credentialAccount, p.id)
    }

    func testCredentialAccountIsTheProfileIDForALegacyProfile() throws {
        let legacy = try ConnectionProfile.make(name: "synthetic-legacy", host: "vpn.invalid",
                                                port: 443, sni: "", username: "synthetic-user")
        XCTAssertNil(legacy.credentialID)
        XCTAssertEqual(legacy.credentialAccount, legacy.id)
    }

    /// 呼び出し側（プロファイルを持たない `Endpoint` など）も同じ導出を使えること。
    func testTheStaticFormMatchesTheInstanceForm() throws {
        let id = UUID(), generation = UUID()
        XCTAssertEqual(ConnectionProfile.credentialAccount(credentialID: generation, id: id), generation)
        XCTAssertEqual(ConnectionProfile.credentialAccount(credentialID: nil, id: id), id)
    }

    /// `Sources` のコードに `credentialID ?? ` の式を書かない（宣言は ConnectionProfile.swift の 1 箇所）。
    func testNoCredentialIDCoalescingOutsideConnectionProfile() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        let scan = try SourceScan(root: root)
        XCTAssertGreaterThan(scan.files.count, 20, "走査できていない（0 件の緑は何も検証しない）")
        XCTAssertTrue(scan.files.contains { $0.relativePath == "SSTPCore/ConnectionProfile.swift" })
        var offenders: [String] = []
        for file in scan.files where file.relativePath != "SSTPCore/ConnectionProfile.swift" {
            for (i, line) in file.lines.enumerated()
            where !SourceScan.isComment(line) && line.contains("credentialID ?? ") {
                offenders.append("\(file.relativePath):\(i + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "資格情報項目のキーを `credentialID ?? …` と直書きしている。"
                       + "`ConnectionProfile.credentialAccount` を使うこと")
    }
}
