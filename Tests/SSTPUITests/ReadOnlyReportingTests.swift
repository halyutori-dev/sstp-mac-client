// ReadOnlyReportingTests.swift — read-only の保存に対する**報告の正直さ**を固定する。
//
// ★ なぜ必要か（監査で見つけた形、2026-08-30）:
//
//   R4-2 で「保存の一部を読めなかったら書き込みを止める」read-only 状態を作った。
//   `ProfileStoreObject.remove` / `select` は正しく何もせずに戻る。
//   ところが `SessionCoordinator` は戻り値を見ずに
//     append("接続先を削除しました: …")
//     append("接続先を選択: …")
//   を無条件に実行していた。ladder は `MainWindowView` に描画されるので、
//   **画面には「削除しました」と保護メッセージが同時に出る**。
//   一覧は減っていないので、利用者から見れば何が起きたか分からない。
//
//   このリポジトリが何度も踏んだ「黙った失敗」の裏返し —
//   **起きていない成功を報告する**形なので、ここで塞ぐ。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
@testable import SSTPUI

final class ReadOnlyReportingTests: XCTestCase {

    @MainActor
    func testReadOnlyDeleteIsNotReportedAsSuccess() throws {
        let coordinator = try Self.makeReadOnlyCoordinator()
        let target = try XCTUnwrap(coordinator.profiles.selected)
        let countBefore = coordinator.profiles.profileSet.profiles.count

        coordinator.removeSelectedProfile()

        XCTAssertEqual(coordinator.profiles.profileSet.profiles.count, countBefore,
                       "read-only で削除が実行された")
        XCTAssertFalse(Self.ladderText(coordinator).contains("接続先を削除しました"),
                       "削除できていないのに「削除しました」と画面に出している")
        XCTAssertTrue(Self.ladderText(coordinator).contains("削除できませんでした"),
                      "削除できなかった理由が画面に出ていない（黙って捨てている）")
        XCTAssertNotNil(coordinator.profileError,
                        "削除の失敗理由が profileError に残っていない")
        // 対象が消えていないこと（画面の一覧と実体が一致していること）。
        XCTAssertTrue(coordinator.profiles.profileSet.profiles.contains(where: {
            $0.id == target.id
        }), "対象が一覧から消えた")
    }

    @MainActor
    func testReadOnlySelectIsNotReportedAsSuccess() throws {
        let coordinator = try Self.makeReadOnlyCoordinator()
        let profiles = coordinator.profiles.profileSet.profiles
        XCTAssertGreaterThanOrEqual(profiles.count, 2, "観測床: 2 件ないと選択の移動を測れない")
        let other = try XCTUnwrap(profiles.first { $0.id != coordinator.profiles.selected?.id })
        let selectionBefore = coordinator.profiles.profileSet.selectedID

        coordinator.select(other)

        XCTAssertEqual(coordinator.profiles.profileSet.selectedID, selectionBefore,
                       "read-only で選択が動いた")
        XCTAssertFalse(Self.ladderText(coordinator).contains("接続先を選択:"),
                       "選択できていないのに「接続先を選択」と画面に出している")
        XCTAssertTrue(Self.ladderText(coordinator).contains("選択できませんでした"),
                      "選択できなかった理由が画面に出ていない")
    }

    /// 書ける状態では従来どおり成功を報告すること（逆方向の観測床）。
    /// これが無いと「常に失敗と報告する」実装でも上の 2 本が緑になる。
    @MainActor
    func testAWritableStoreStillReportsSuccess() throws {
        var set = ProfileSet()
        for i in 0 ..< 2 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        let storage = InMemoryProfileStorage(try set.encoded())
        let profiles = ProfileStoreObject(storage: storage, seedIfEmpty: false)
        XCTAssertFalse(profiles.isReadOnly, "前提: 書ける状態")
        // ★ round-2 self-audit 指摘 3: `removeSelectedProfile` はキーチェーンの
        //   資格情報項目も削除する。fake を注入し、このテストが利用者の本物の
        //   login キーチェーンへ `SecItemDelete` を投げないようにする
        //   （`CredentialItemRemoving` — `SessionCoordinatorRemovalTests.swift`）。
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                              credentialRemover: FakeCredentialItemRemover())

        let other = try XCTUnwrap(profiles.profileSet.profiles
            .first { $0.id != profiles.selected?.id })
        coordinator.select(other)
        XCTAssertEqual(profiles.profileSet.selectedID, other.id, "選択が動いていない")
        XCTAssertTrue(Self.ladderText(coordinator).contains("接続先を選択:"),
                      "成功したのに報告していない")

        let target = try XCTUnwrap(profiles.selected)
        coordinator.removeSelectedProfile()
        XCTAssertFalse(profiles.profileSet.profiles.contains(where: { $0.id == target.id }),
                       "削除が実行されていない")
        XCTAssertTrue(Self.ladderText(coordinator).contains("接続先を削除しました"),
                      "成功したのに報告していない")
    }

    // MARK: - Helpers

    @MainActor
    private static func ladderText(_ coordinator: SessionCoordinator) -> String {
        coordinator.ladder.map(\.text).joined(separator: "\n")
    }

    /// 3 件のうち「選択中でない 1 件」を壊した保存で read-only になった coordinator。
    @MainActor
    private static func makeReadOnlyCoordinator() throws -> SessionCoordinator {
        var set = ProfileSet()
        for i in 0 ..< 3 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: set.encoded())
            as? [String: Any])
        var raw = try XCTUnwrap(root["profiles"] as? [Any])
        raw[2] = ["name": "壊れた接続先"]
        root["profiles"] = raw
        let bytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(bytes),
                                          seedIfEmpty: false)
        XCTAssertTrue(profiles.isReadOnly, "前提: read-only になっている")
        return SessionCoordinator(store: AppTunnelStore(), profiles: profiles)
    }
}
