// CredentialMigrationStateTests.swift — 旧形式（平文 username）と新形式（暗号化保存
// への参照）を**保存データから区別できる**ことの pin（V3 WP-B 決定 3）。
//
// ★ 防ぐ失敗の形: 利用者の保存 JSON は「一部だけ移行済み」になりうる（実測:
//   5 件中 4 件が旧形式のまま残っていた）。区別が導出プロパティとして 1 箇所に
//   無いと、画面・件数・移行導線・診断が別々に `credentialID == nil` を書き、
//   片方だけ直した状態（バッジは出ないのに件数には入る）が作れる。
//
// テストは合成値のみ。利用者の実データには触れない。

import Foundation
import XCTest
@testable import SSTPCore

final class CredentialMigrationStateTests: XCTestCase {

    func testALegacyProfileIsMarkedForMigrationAndKeepsItsUsernameUntilItRuns() throws {
        let legacy = try ConnectionProfile.make(name: "synthetic-legacy", host: "vpn.invalid",
                                                 port: 443, sni: "",
                                                 username: "synthetic-legacy-user")
        XCTAssertTrue(legacy.needsCredentialMigration, "旧形式が移行対象として見えない")

        // 保存 → 復元を通しても性質が保たれること（画面が読むのは復元後の値）。
        let restored = try ProfileSet.decode(ProfileSet(profiles: [legacy]).encoded())
        let first = try XCTUnwrap(restored.profiles.first)
        XCTAssertTrue(first.needsCredentialMigration, "復元後に移行対象として見えない")
        XCTAssertEqual(first.username, "synthetic-legacy-user",
                       "移行前に username を失っている（移行画面に出す値が無くなる）")
    }

    func testAMigratedProfileIsNotMarkedForMigration() throws {
        let migrated = try ConnectionProfile.make(name: "synthetic-new", host: "vpn.invalid",
                                                   port: 443, sni: "",
                                                   username: "synthetic-new-user",
                                                   credentialID: UUID())
        XCTAssertFalse(migrated.needsCredentialMigration)

        let restored = try ProfileSet.decode(ProfileSet(profiles: [migrated]).encoded())
        XCTAssertEqual(restored.profiles.first?.needsCredentialMigration, false,
                       "新形式が移行対象として見えている（移行が終わらない）")
    }

    /// 件数と「次の 1 件」は**同じ集合**から導く。別々に導出すると、
    /// 表示件数とボタンが開く対象が食い違う。
    func testTheSetDerivesThePendingProfilesInStoredOrder() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "already", host: "h1.invalid",
                                                   port: 443, sni: "", username: "u1",
                                                   credentialID: UUID()))
        try set.upsert(try ConnectionProfile.make(name: "pending-first", host: "h2.invalid",
                                                   port: 443, sni: "", username: "u2"))
        try set.upsert(try ConnectionProfile.make(name: "pending-second", host: "h3.invalid",
                                                   port: 443, sni: "", username: "u3"))

        XCTAssertEqual(set.credentialMigrationCount, 2)
        XCTAssertEqual(set.profilesNeedingCredentialMigration.map(\.name),
                       ["pending-first", "pending-second"], "保存順が保たれていない")
        XCTAssertEqual(set.nextProfileNeedingCredentialMigration?.name, "pending-first",
                       "「次の 1 件」が件数と同じ集合から取られていない")
    }

    func testAFullyMigratedSetHasNothingPending() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "already", host: "h1.invalid",
                                                   port: 443, sni: "", username: "u1",
                                                   credentialID: UUID()))
        XCTAssertEqual(set.credentialMigrationCount, 0)
        XCTAssertTrue(set.profilesNeedingCredentialMigration.isEmpty)
        XCTAssertNil(set.nextProfileNeedingCredentialMigration)
    }

    /// 空集合でも 0 件を返す（`nil` や負数にしない — 画面が「未移行 -1 件」を
    /// 出す形を作らない）。
    func testAnEmptySetHasNothingPending() {
        let set = ProfileSet()
        XCTAssertEqual(set.credentialMigrationCount, 0)
        XCTAssertNil(set.nextProfileNeedingCredentialMigration)
    }
}
