// ReconnectNetworkWaitTests.swift — ネットワークが無い間の自動再接続と、その表示。
//
// ★ 実測（2026-10-03, build33）: Wi-Fi を約 90 秒切ると、無ネットワークの試行 5 回
//   （NE が 2 ms で打ち切る）で上限に達して諦め、Wi-Fi が戻っても自動で戻らなかった。
//   ネットワークが無いと**分かっている**間は試行を出さず、回数も消費せずに待つ。
//   分からない（監視がまだ値を出していない）ときは従来どおり試行する（回数で有界）。
//
// 判定は純粋関数に切り出して unit test する。配線（保留・復帰・中止・再試行の表示）は
// 偽の NE を注入した `SessionCoordinatorBehaviorTests` が出力で固定する（計画 B WP12 で
// ソース走査の pin の大半を引退）。ここに残る走査は、挙動テストが引き受けていない規律だけ。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPUI

final class ReconnectNetworkWaitTests: XCTestCase {

    // MARK: - 純粋な判定

    func testAKnownOfflineNetworkDefersTheAttempt() {
        XCTAssertTrue(SessionCoordinator.shouldDeferReconnect(networkSatisfied: false),
                      "ネットワークが無いのに試行して回数を消費する（約 90 秒で諦める）")
    }

    func testAnOnlineOrUnknownNetworkDoesNotDefer() {
        XCTAssertFalse(SessionCoordinator.shouldDeferReconnect(networkSatisfied: true))
        XCTAssertFalse(SessionCoordinator.shouldDeferReconnect(networkSatisfied: nil),
                       "監視の値が無いだけで永久に待つ（従来の有界な試行に戻るべき）")
    }

    func testAVanishedManualStartIsReportedAsOfflineOnlyWhenKnownOffline() {
        XCTAssertEqual(SessionCoordinator.vanishedStartError(networkSatisfied: false), .offline)
        XCTAssertNil(SessionCoordinator.vanishedStartError(networkSatisfied: true),
                     "ネットワークがあるのに offline と出す（直す場所を間違わせる）")
        XCTAssertNil(SessionCoordinator.vanishedStartError(networkSatisfied: nil),
                     "分からないのに offline と断定している")
    }

    // MARK: - 配線（走査のみ）

    func testARetryWhoseStartThrowsDoesNotFlashAFailure() throws {
        let body = try Self.body(of: "private func startSession")
        let catchRange = try XCTUnwrap(body.range(of: "} catch {"))
        let tail = String(body[catchRange.upperBound...])
        let guardRange = try XCTUnwrap(tail.range(of: "if !isRetry {"),
                                       "自動再接続の試行でも失敗を表示している（約 5 秒ちらつく）")
        let failed = try XCTUnwrap(tail.range(of: "self.store.failed(.unexpected(detail: detail))"))
        XCTAssertLessThan(guardRange.lowerBound, failed.lowerBound)
    }

    /// 利用者が止めた開始は「失敗」と出さない（再レビュー Open Question）。
    func testAUserStoppedStartIsNotReportedAsAFailure() throws {
        let body = try Self.body(of: "func syncFromTunnel")
        let stopped = try XCTUnwrap(body.range(of: "} else if userRequestedStop {"),
                                    "利用者が止めた開始を失敗として表示しうる")
        let offline = try XCTUnwrap(body.range(of: "} else if let offline = Self.vanishedStartError("))
        XCTAssertLessThan(stopped.lowerBound, offline.lowerBound)
    }

    /// 監視はメインキューで受け、更新の順序を保つ（self-audit P3: 個別 Task に分けると
    /// 順序が保証されず、古い「無い」が残って永久に待ちうる）。
    func testThePathWatcherDeliversUpdatesInOrderOnTheMainQueue() throws {
        let src = try ContractSource.text(of: "Sources/SSTPApp/NetworkPathWatcher.swift")
        XCTAssertTrue(src.contains("monitor.start(queue: .main)"))
        XCTAssertTrue(src.contains("MainActor.assumeIsolated"))
        XCTAssertFalse(src.contains("Task { @MainActor"), "更新ごとに Task を作ると順序が保証されない")
    }

    /// 監視は接続を始めるときに起動する（アプリ起動・単体テストで常駐させない）。
    func testThePathWatcherStartsWithTheFirstSessionNotAtInit() throws {
        let initBody = try Self.body(of: "    init(store: AppTunnelStore")
        XCTAssertFalse(initBody.contains("network.start()"), "init で監視を起動している（テストでも常駐する）")
        let start = try Self.body(of: "private func startSession")
        XCTAssertTrue(start.contains("network.start()"), "接続開始で監視を起動していない（値が nil のまま）")
    }

    // MARK: - helpers

    private static func body(of signature: String) throws -> String {
        let src = try ContractSource.text(of: "Sources/SSTPApp/SessionCoordinator.swift")
        let code = stripComments(src)
        let start = try XCTUnwrap(code.range(of: signature), "\(signature) を読めていない（pin が空振りする）")
        let after = code[start.upperBound...]
        let end = ["\n    func ", "\n    private func ", "\n    // MARK:"]
            .compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        return String(after[..<end])
    }

    private static func stripComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
    }
}
