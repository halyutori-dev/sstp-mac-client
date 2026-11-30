// SDKDependencyPinTests.swift — SDK（sstp-sdk）は GitLab の URL とタグで参照する。
//
// ★ 以前は隣のディレクトリ（../sstp-sdk）を path で参照していた。それだとこのリポジトリだけを
//   取り出してもビルドできず、どの版の SDK で作ったかも残らない。
// ★ pin が読む SDK のソースも、**ビルドに使われたのと同じ木**でなければならない
//   （隣に古い clone が残っていると、それを読んで緑になりうる）。だから SDKLocation は
//   SwiftPM の checkout を使い、その版が Package.resolved の revision と一致することを確かめる。

import Foundation
import XCTest
import MacTestSupport

final class SDKDependencyPinTests: XCTestCase {

    private static func manifestCode() throws -> String {
        let text = try String(contentsOf: SDKLocation.appRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        return text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// path 依存ではなく、GitLab の URL と厳密な版（exact）で参照する。
    func testTheSDKIsReferencedByURLAndAnExactVersion() throws {
        let code = try Self.manifestCode()
        XCTAssertTrue(code.contains("products: ["), "manifest を読めていない（空振り）")
        XCTAssertFalse(code.contains(".package(path:"), "SDK を path で参照している（このリポジトリだけではビルドできない）")
        XCTAssertTrue(code.contains(".package(url: \"\(SDKLocation.sdkURL)\", exact: \"\(SDKLocation.sdkVersion)\")"),
                      "SDK を GitLab の URL と厳密な版で参照していない")
    }

    /// 解決結果（Package.resolved）をコミットし、manifest の版と一致させる。
    /// ★ `swift test` は走る前に解決し直して古い lockfile を黙って書き換えるので、この検査だけでは
    ///   コミットされた lockfile の古さを捕まえられない。scripts/test.sh が実行後に
    ///   `git diff -- Package.resolved` で書き換えられていないことを確かめる。
    func testPackageResolvedPinsTheSameVersion() throws {
        if SDKLocation.isOverridden, !FileManager.default.fileExists(
            atPath: SDKLocation.appRoot.appendingPathComponent("Package.resolved").path) {
            // `swift package edit` の間は SwiftPM が lockfile を作業木から外す（unedit で戻る）。
            throw XCTSkip("SSTP_SDK_ROOT で手元の SDK を使っている間は Package.resolved が無い（swift package edit）")
        }
        let pin = try SDKLocation.resolvedPin()
        XCTAssertEqual(pin.version, SDKLocation.sdkVersion, "Package.resolved の版が manifest と違う")
        XCTAssertEqual(pin.revision.count, 40, "Package.resolved の revision が完全な SHA ではない")
        XCTAssertEqual(pin.location, SDKLocation.sdkURL)
    }

    /// pin が読む SDK の木は、Package.resolved の revision のもの（古い clone を読まない）。
    func testTheScannedSDKTreeIsTheResolvedRevision() throws {
        let root = try SDKLocation.root()
        guard !SDKLocation.isOverridden else {
            throw XCTSkip("SSTP_SDK_ROOT で明示した木を使っている（版の一致は利用者の責任）")
        }
        let pinned = try SDKLocation.resolvedPin().revision
        XCTAssertEqual(try SDKLocation.headRevision(of: root), pinned,
                       "\(root.path) は Package.resolved の revision ではない（swift package resolve で取り直す）")
        // 版の名前（タグ）と revision が食い違っていないこと（lockfile の revision だけ別の commit に
        // 書き換えても、SwiftPM は「0.1.0 で解決した」と表示したままその commit を取り出す）。
        XCTAssertEqual(try SDKLocation.revision(of: "refs/tags/\(SDKLocation.sdkVersion)^{commit}", in: root), pinned,
                       "Package.resolved の revision がタグ \(SDKLocation.sdkVersion) の commit ではない")
    }
}
