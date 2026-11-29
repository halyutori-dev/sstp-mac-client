// SSTPVPNManagerPinTests.swift — SSTPVPNManager の配線（NE の実行環境が無いのでソース走査で固定する）。
//
// 監査 round 2/3 の指摘の配線を固定する:
//   * save / remove は最初の await より前に `claim` で印を立てる（MainActor の再入で二重保存しない）
//   * save は username を照合した参照（verifiedReference）だけを使う（未照合の persistentReference を使わない）
//   * save は余分な重複を消し、**動いている**重複を残す。remove は重複を全部消す
//   * refresh は世代で古い結果を捨てる

import Foundation
import XCTest

final class SSTPVPNManagerPinTests: XCTestCase {

    private func source() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/SSTPKit/SSTPVPNManager.swift"),
                              encoding: .utf8)
        XCTAssertFalse(text.isEmpty)
        return text
    }

    /// `public func <name>(` から次の `    public func` / `    private func` までを返す。
    private func body(of name: String, in src: String) throws -> String {
        let start = try XCTUnwrap(src.range(of: "public func \(name)("), "\(name) が見つからない")
        let rest = src[start.upperBound...]
        let end = [rest.range(of: "\n    public func "), rest.range(of: "\n    private func "),
                   rest.range(of: "\n    func ")].compactMap { $0?.lowerBound }.min() ?? rest.endIndex
        return String(src[start.lowerBound..<end])
    }

    func testSaveAndRemoveClaimBeforeTheirFirstAwait() throws {
        let src = try source()
        for name in ["save", "remove"] {
            let b = try body(of: name, in: src)
            let claim = try XCTUnwrap(b.range(of: "try claim("), "\(name) が claim していない")
            let firstAwait = try XCTUnwrap(b.range(of: "await "), "\(name) に await が無い（pin が空振り）")
            XCTAssertLessThan(claim.lowerBound, firstAwait.lowerBound, "\(name) の claim が最初の await より後")
        }
    }

    func testSaveUsesTheVerifiedReferenceOnly() throws {
        let b = try body(of: "save", in: try source())
        XCTAssertTrue(b.contains("credentials.verifiedReference(for:"), "save が username を照合していない")
        XCTAssertFalse(b.contains("persistentReference("), "save が未照合の参照を使っている")
    }

    func testSaveRemovesExtraDuplicatesButKeepsTheActiveOne() throws {
        let b = try body(of: "save", in: try source())
        XCTAssertTrue(b.contains("SSTPManagerSelection.keeper("), "save が残す 1 つを選ぶ規則を通していない")
        XCTAssertTrue(b.contains("where i != keep"), "save が残すべき（動いている）構成まで消しうる")
        XCTAssertTrue(b.contains("removeFromPreferences()"), "save が余分な重複を消していない")
    }

    /// 保存・削除の後の一覧の読み直しは失敗しても致命にしない（操作自体は済んでいる）。最後の await がそれ。
    func testTheFinalListReloadAfterSaveAndRemoveIsNonFatal() throws {
        let src = try source()
        for name in ["save", "remove"] {
            let b = try body(of: name, in: src)
            let last = try XCTUnwrap(b.range(of: "await ", options: .backwards))
            XCTAssertTrue(b[last.lowerBound...].hasPrefix("await refreshRecordingError()"),
                          "\(name) の最後の読み直しが致命的（成功した操作を失敗と報告しうる）")
        }
    }

    func testRemoveDeletesEveryDuplicate() throws {
        let b = try body(of: "remove", in: try source())
        XCTAssertTrue(b.contains("for manager in managers[id] ?? []"), "remove が重複を全部消していない")
        XCTAssertTrue(b.contains("removeFromPreferences()"))
    }

    func testRefreshDiscardsStaleResults() throws {
        let b = try body(of: "refresh", in: try source())
        XCTAssertTrue(b.contains("reloads.begin()"), "refresh が世代を取っていない")
        XCTAssertTrue(b.contains("reloads.apply("), "refresh が結果を単調に採用していない")
    }

    /// connect / lastDisconnectError も、重複から動いているものを選ぶ（save・状態表示と同じ規則）。
    func testConnectAndLastErrorPickTheSameDuplicateAsEverythingElse() throws {
        let src = try source()
        for name in ["connect", "lastDisconnectError"] {
            let b = try body(of: name, in: src)
            XCTAssertTrue(b.contains("chosenManager(for:"), "\(name) が重複の選び方を共有していない")
            XCTAssertFalse(b.contains("?.first"), "\(name) が先頭の重複を決め打ちしている")
        }
    }

    /// ポーリングが StatusPollSchedule に従い、reload の tick で読み直すこと。
    func testThePollerIsWiredToTheSchedule() throws {
        let src = try source()
        let start = try XCTUnwrap(src.range(of: "public init(environment: SSTPEnvironment, pollInterval:"))
        let end = try XCTUnwrap(src.range(of: "\n    deinit", range: start.upperBound..<src.endIndex))
        let initBody = String(src[start.lowerBound..<end.lowerBound])
        for needle in ["StatusPollSchedule(reloadEvery:", "schedule.tick()",
                       "case .reload: await self.refreshRecordingError()",
                       "case .readCache: self.updateStatusesFromCache()"] {
            XCTAssertTrue(initBody.contains(needle), "ポーリングの配線が欠けている: \(needle)")
        }
    }
}
