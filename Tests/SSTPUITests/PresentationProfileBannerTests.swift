// PresentationProfileBannerTests.swift — 計画 B WP19 段 4。
//
// 主画面の接続先一覧まわりの 2 つの判断を SC の導出プロパティとして表で固定する。
// **特性化テスト**: 期待値は WP19 前の `MainWindowView` の式を写したもの。
//   * 警告の 1 行: `coordinator.profileError ?? profiles.lastError`（SC の文言が優先。
//     SC は store の文言を `profileError` へ写してから自分の文言で上書きするので、
//     順序を逆にすると store 側の古い文言が復活する）
//   * 一覧の操作を塞ぐ: `coordinator.isBusy || profiles.isReadOnly`（2 箇所の `.disabled`）
//
// すべて in-memory の保存・偽 NE・偽ネットワーク。本物の NE にもキーチェーンにも触れない。

import XCTest
@testable import SSTPApp
@testable import SSTPCore
@testable import SSTPUI

@MainActor
final class PresentationProfileBannerTests: XCTestCase {

    /// 書ける保存（`lastError == nil`, `isReadOnly == false`）か、1 件壊れた保存
    /// （`lastError != nil`, `isReadOnly == true`）で SC を作る。
    private func makeCoordinator(readOnly: Bool) throws -> SessionCoordinator {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        var bytes = try set.encoded()
        if readOnly {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var raw = try XCTUnwrap(root["profiles"] as? [Any])
            raw[1] = ["name": "壊れた接続先"]
            root["profiles"] = raw
            bytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(bytes), seedIfEmpty: false)
        XCTAssertEqual(profiles.isReadOnly, readOnly, "前提: 保存の read-only 状態")
        XCTAssertEqual(profiles.lastError != nil, readOnly, "前提: 保存の lastError")
        return SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                  tunnel: FakeTunnel(), network: FakeNetwork())
    }

    func testTheBannerPrefersTheCoordinatorMessageOverTheStoreMessage() throws {
        var rows = 0
        for readOnly in [false, true] {
            for coordinatorMessage in [nil, "合成: SC の文言"] as [String?] {
                let coordinator = try makeCoordinator(readOnly: readOnly)
                coordinator.profileError = coordinatorMessage
                // 旧 view の式をそのまま書いた参照値。
                let former = coordinator.profileError ?? coordinator.profiles.lastError
                XCTAssertEqual(coordinator.profileBanner, former,
                               "readOnly=\(readOnly) profileError=\(coordinatorMessage ?? "nil")")
                rows += 1
            }
        }
        XCTAssertEqual(rows, 4, "観測床: 2×2 を回していない")

        // 明示の行: 両方あれば SC の文言、SC が nil なら store の文言、両方 nil なら出さない。
        let both = try makeCoordinator(readOnly: true)
        both.profileError = "合成: SC の文言"
        XCTAssertEqual(both.profileBanner, "合成: SC の文言")
        both.profileError = nil
        XCTAssertEqual(both.profileBanner, both.profiles.lastError)
        XCTAssertNotNil(both.profileBanner)
        let neither = try makeCoordinator(readOnly: false)
        neither.profileError = nil
        XCTAssertNil(neither.profileBanner)
    }

    func testTheListIsLockedWhileBusyOrReadOnly() throws {
        var rows = 0
        for readOnly in [false, true] {
            for busy in [false, true] {
                let coordinator = try makeCoordinator(readOnly: readOnly)
                if busy { coordinator.store.beginConnecting() }
                XCTAssertEqual(coordinator.isBusy, busy, "前提: isBusy")
                // 旧 view の式をそのまま書いた参照値。
                let former = coordinator.isBusy || coordinator.profiles.isReadOnly
                XCTAssertEqual(coordinator.profileListLocked, former,
                               "readOnly=\(readOnly) busy=\(busy)")
                XCTAssertEqual(coordinator.profileListLocked, readOnly || busy)
                rows += 1
            }
        }
        XCTAssertEqual(rows, 4, "観測床: 2×2 を回していない")
    }
}
