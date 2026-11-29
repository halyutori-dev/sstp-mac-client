// StatusObservationTests.swift — 状態の観測が自分自身の通知で無限に回らないこと（iOS 実機で発生）。
//
// ★ 実測（iPhone 16 Pro Max, iOS 27.2.1）: 「接続」で画面が固まり、アプリが EXC_RESOURCE
//   （PORT_SPACE: 1 プロセスあたりの Mach port 上限 131072 を超過）で落ちた。
//   `loadAllFromPreferences()` は新しい NEVPNConnection を作り、その生成で NE が
//   NEVPNStatusDidChange を投げる。通知のたびに読み直していたので、通知 → 読み直し →
//   通知 … が止まらず port を使い尽くした。
// ★ 規則: 状態通知では**読み直さない**（手元の manager の `connection.status` を読むだけ）。
//   読み直し（構成一覧の取得）は、明示の操作と低頻度のポーリングだけ。

import Foundation
import XCTest
@testable import SSTPKit

final class StatusObservationTests: XCTestCase {

    /// 最初の tick で必ず読み直す（ホストが refresh() を呼ばなくても状態が空のまま残らない）。
    /// 以降は N tick に 1 回だけ読み直し、他は手元の状態を読む。
    func testTheScheduleReloadsOnTheFirstTickThenEveryNthTick() {
        var schedule = StatusPollSchedule(reloadEvery: 3)
        XCTAssertEqual((0..<7).map { _ in schedule.tick() },
                       [.reload, .readCache, .readCache, .reload, .readCache, .readCache, .reload])
    }

    func testANonPositiveReloadIntervalStillReloadsOnTheFirstTickOnly() {
        var schedule = StatusPollSchedule(reloadEvery: 0)
        XCTAssertEqual((0..<4).map { _ in schedule.tick() }, [.reload, .readCache, .readCache, .readCache])
    }

    /// 読み直しの結果は**単調に**採用する（監査 round 4）:
    ///   * 古い読み直しが先に終われば採用する（呼び出し側は自分の読み直しの結果を見られる）
    ///   * 古い読み直しが新しいものより後に終われば捨てる（新しい結果を上書きしない）
    func testReloadResultsAreAppliedMonotonically() {
        var g = ReloadGenerations()
        let older = g.begin()
        let newer = g.begin()
        XCTAssertTrue(g.apply(older), "先に終わった古い読み直しを捨てると、呼び出し側が空の状態で動く")
        XCTAssertTrue(g.apply(newer))
        let late = g.begin()
        let latest = g.begin()
        XCTAssertTrue(g.apply(latest))
        XCTAssertFalse(g.apply(late), "新しい結果の後に終わった古い読み直しで上書きした")
        XCTAssertFalse(g.apply(late), "同じ世代を二度採用した")
    }

    /// 通知の受け口が構成一覧を読み直さないこと（ソース走査）。
    func testTheStatusNotificationHandlerNeverReloadsPreferences() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: root.appendingPathComponent("Sources/SSTPKit/SSTPVPNManager.swift"),
                             encoding: .utf8)
        guard let start = src.range(of: "forName: .NEVPNStatusDidChange"),
              let end = src.range(of: "\n        }\n", range: start.upperBound..<src.endIndex) else {
            return XCTFail("通知の受け口が見つからない（pin が空振りする）")
        }
        let handler = String(src[start.lowerBound..<end.upperBound])
        XCTAssertTrue(handler.contains("updateStatusesFromCache()"), "通知で手元の状態を読んでいない")
        for forbidden in ["refresh(", "loadAllFromPreferences", "refreshRecordingError"] {
            XCTAssertFalse(handler.contains(forbidden), "通知の受け口が読み直している: \(forbidden)")
        }
    }
}
