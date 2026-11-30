// ProviderFailureWiringPinTests.swift — V3 WP-C 赤テスト。
//
// `TunnelController` は NetworkExtension を叩くので unit test できない
// （`CredentialPathPinTests` と同じ制約）。ここは配線が崩れていないことをソース走査で
// 固定する — 実際の値の検証は `ProviderFailurePresentationTests` /
// `ProviderFailureNSErrorTests` が持つ。`SessionCoordinator` 側（691 で資格情報ページを
// 開く）は偽の NE を注入した `SessionCoordinatorBehaviorTests` が出力で固定する
// （計画 B WP12 でソース走査の pin を引退）。

import Foundation
import XCTest

final class ProviderFailureWiringPinTests: XCTestCase {

    /// `.disconnected` へ**遷移した直後だけ** `fetchLastDisconnectError` を呼ぶこと。
    /// 毎秒呼ぶと NE への問い合わせが徒に増えるだけでなく、古い切断の理由を
    /// 何度も上書きし続けて「いつの理由か」が曖昧になる。
    func testTunnelControllerFetchesLastDisconnectErrorOnlyOnTheDisconnectedEdge() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        XCTAssertTrue(src.contains("fetchLastDisconnectError"),
                      "fetchLastDisconnectError を呼んでいない（未実装のまま）")
        XCTAssertTrue(src.contains("providerFailureCode"),
                      "code を保持するプロパティが無い（SessionCoordinator が判定できない）")

        let code = Self.stripComments(src)
        // 状態遷移のガード（前回は disconnected でなく、今回は disconnected）を
        // 経由してから呼んでいること。
        XCTAssertTrue(code.contains("previousStatus != .disconnected") ||
                      code.contains("previousStatus, .disconnected"),
                      "disconnected への遷移エッジを見ずに呼んでいる可能性がある")
    }

    /// ★ WP-C self-audit 指摘 P1: `.disconnected` へ遷移するとき、切断理由の取得
    ///   （`observeProviderFailure` の await）は **`status` の公開より前**に終わって
    ///   いること。`SessionCoordinator.syncFromTunnel` は別の 1 秒ループで
    ///   `tunnel.status` のエッジを一度きり消費するので、status を先に公開すると
    ///   await 中の MainActor 再入で理由 nil のままエッジが消費され、691 の専用文言と
    ///   資格情報から開く自動オープンが間欠的に不発になる。
    func testTunnelControllerResolvesTheFailureReasonBeforePublishingDisconnected() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        let code = Self.stripComments(src)
        let pollStart = try XCTUnwrap(code.range(of: "func pollOnce()"), "pollOnce が無い")
        let body = code[pollStart.upperBound...]
        let observe = try XCTUnwrap(body.range(of: "await observeProviderFailure("),
                                    "pollOnce が observeProviderFailure を呼んでいない")
        let publish = try XCTUnwrap(body.range(of: "status = newStatus"),
                                    "pollOnce が新しい status をローカルに持ってから公開する形になっていない")
        XCTAssertLessThan(observe.lowerBound, publish.lowerBound,
                          "切断理由の取得より前に status を公開している（理由 nil のままエッジが消費される）")
        // 観測床: 旧形（status を直接代入してから await）が残っていないこと。
        XCTAssertFalse(body.contains("status = m.connection.status"),
                       "status を m.connection.status から直接公開する旧形が残っている")
    }

    /// NE がエラーを包む場合に備え、`NSUnderlyingErrorKey` を辿る経路を持つこと
    /// （実際のロジックは `ProviderFailurePresentation` に集約する）。
    func testTunnelControllerDelegatesTextDecisionToProviderFailurePresentation() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        XCTAssertTrue(src.contains("ProviderFailurePresentation"),
                      "文言の決定を ProviderFailurePresentation へ委譲していない")
    }

    /// 計画 C C8 / §5 S21a: 中止された開始は `startVPNTunnel` に進まない。`connect` の
    /// `Task.checkCancellation()` は 2 か所だけ — 構成の保存の前（do/catch の外。中に置くと
    /// `Failure.save` に包まれる）と、保存・再読込の後で `startVPNTunnel` の前。
    /// 中止で cancel する側は `SessionCoordinatorBehaviorTests` が出力で固定する。
    func testTunnelControllerConnectChecksCancellationBeforeSavingAndBeforeStarting() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        let code = Self.stripComments(src)
        let connectStart = try XCTUnwrap(code.range(of: "func connect("), "connect が無い")
        let connectEnd = try XCTUnwrap(code.range(of: "func disconnect()", range: connectStart.upperBound..<code.endIndex),
                                       "connect の後ろに disconnect が無い")
        let body = code[connectStart.upperBound..<connectEnd.lowerBound]
        let checks = body.ranges(of: "try Task.checkCancellation()")
        XCTAssertEqual(checks.count, 2, "connect の checkCancellation は保存の前と開始の前の 2 か所だけ")
        XCTAssertEqual(code.ranges(of: "Task.checkCancellation()").count, 2, "connect の外に checkCancellation がある")
        guard checks.count == 2 else { return }
        let save = try XCTUnwrap(body.range(of: "try await manager.saveToPreferences()"))
        let saveDo = try XCTUnwrap(body.range(of: "do {", range: checks[0].upperBound..<save.lowerBound),
                                   "保存の do/catch の外で確認していない")
        let reload = try XCTUnwrap(body.range(of: "try await manager.loadFromPreferences()"))
        let start = try XCTUnwrap(body.range(of: "startVPNTunnel()"))
        XCTAssertLessThan(checks[0].lowerBound, saveDo.lowerBound)
        XCTAssertLessThan(reload.upperBound, checks[1].lowerBound)
        XCTAssertLessThan(checks[1].upperBound, start.lowerBound)
    }

    private static func stripComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
