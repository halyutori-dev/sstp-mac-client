// ProviderStatusChannelTests.swift — 拡張 → アプリの理由伝達の pin。
//
// この経路の目的は「黙った失敗をなくす」ことなので、**古い理由を新しい失敗として
// 見せない**ことと、**秘密を運べる形になっていない**ことを固定する。

import XCTest
@testable import SSTPCore

final class ProviderStatusChannelTests: XCTestCase {

    /// ★ 鮮度の窓。前回の接続の理由が今回の失敗として出ると、原因追跡が壊れる。
    func testStaleFailureIsNotReturned() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // 窓の内側 / 外側の**両方**を踏む（片側だけでは向きの取り違えを見逃す）。
        ProviderStatusChannel.recordFailure("fresh", at: now.addingTimeInterval(-10))
        XCTAssertEqual(ProviderStatusChannel.lastFailure(freshWithin: 120, now: now)?.reason,
                       "fresh")
        ProviderStatusChannel.recordFailure("stale", at: now.addingTimeInterval(-3600))
        XCTAssertNil(ProviderStatusChannel.lastFailure(freshWithin: 120, now: now),
                     "窓の外の理由を返してはいけない")
        ProviderStatusChannel.clear()
    }

    /// 未来の日付を持つ記録も返さない（時計のずれで永久に「新しい」ままになるのを防ぐ）。
    func testFutureDatedFailureIsNotReturned() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        ProviderStatusChannel.recordFailure("future", at: now.addingTimeInterval(3600))
        XCTAssertNil(ProviderStatusChannel.lastFailure(freshWithin: 120, now: now))
        ProviderStatusChannel.clear()
    }

    func testClearRemovesTheRecord() {
        let now = Date()
        ProviderStatusChannel.recordFailure("something", at: now)
        XCTAssertNotNil(ProviderStatusChannel.lastFailure(now: now))
        ProviderStatusChannel.clear()
        XCTAssertNil(ProviderStatusChannel.lastFailure(now: now), "clear した後に残ってはいけない")
    }

    /// ★ 理由文は sanitize を通ること。改行や制御文字で UI を壊せない。
    func testReasonIsSanitisedAndBounded() {
        let now = Date()
        let nasty = "line1\nline2\r\tcontrol" + String(repeating: "x", count: 500)
        ProviderStatusChannel.recordFailure(nasty, at: now)
        let got = ProviderStatusChannel.lastFailure(now: now)?.reason ?? ""
        XCTAssertFalse(got.contains("\n"), "改行が残っている")
        XCTAssertFalse(got.contains("\r"), "復帰が残っている")
        XCTAssertLessThanOrEqual(got.count, ProviderStatusChannel.maxReasonLength + 1,
                                 "上限を超えている（\(got.count) 文字）")
        ProviderStatusChannel.clear()
    }

    /// 空文字は「理由なし」として扱う（空の吹き出しを出さない）。
    func testEmptyReasonIsTreatedAsAbsent() {
        let now = Date()
        ProviderStatusChannel.clear()
        ProviderStatusChannel.recordFailure("", at: now)
        XCTAssertNil(ProviderStatusChannel.lastFailure(now: now))
        ProviderStatusChannel.clear()
    }
}
