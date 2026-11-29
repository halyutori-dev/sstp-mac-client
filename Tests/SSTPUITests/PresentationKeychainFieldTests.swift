// PresentationKeychainFieldTests.swift — 計画 B WP19 段 1。
//
// 編集シート 2 ページ目（keychainReference lane）のパスワード欄まわりの表示を
// 真理値表で固定する。**特性化テスト**: 期待値は WP19 前の
// `ProfileEditorSheet.keychainReferenceFields` のリテラルと分岐をそのまま写したもの
// （入れ子三項の placeholder、確認不能／保存済み／未保存の 3 腕、旧形式と新形式のヒント）。
//
// ★ `CredentialLaneUIPinTests` の旧順序 pin（`if profile?.credentialID == nil {` の腕の中に
//   旧形式の案内、`} else {` の腕に再利用の案内）が守っていた意味はこの表が引き受ける。

import XCTest
@testable import SSTPApp
@testable import SSTPCore

final class PresentationKeychainFieldTests: XCTestCase {

    typealias Availability = SecureProfileEditorSession.Availability

    static let storedStatus = KeychainFieldPresentation.Status(
        text: "保存済み（更新するには入力）", systemImage: "checkmark.circle", tint: .green)
    static let unverifiedStatus = KeychainFieldPresentation.Status(
        text: "保存状態を確認できません", systemImage: "questionmark.circle", tint: .orange)
    static let legacyHint = "旧形式の保存です。パスワードを入力して保存すると、"
        + "ユーザーIDと一緒に新形式へ移行します。"
    static let reuseHint = "パスワード欄が空なら、保存済みパスワードを再利用します。ユーザーIDだけの変更も保存できます。"
    /// 連結後の 1 文字列（理由文字列の定数も展開した形）で固定する。
    static let notStoredHint = "まだ保存されていません。保存しないと接続時に「パスワードが保存されていません」で止まります。"

    /// 旧 view の分岐を写した期待値。`switch` は網羅なので、`Availability` に case が
    /// 増えるとここがコンパイルエラーになる（表の見直しを強制する）。
    static func expected(_ availability: Availability,
                         hasCredentialID: Bool) -> KeychainFieldPresentation {
        switch availability {
        case .unverified:
            return KeychainFieldPresentation(placeholder: "パスワード", status: unverifiedStatus,
                                             showsDelete: true, hint: nil)
        case .present:
            return KeychainFieldPresentation(
                placeholder: hasCredentialID ? "変更するときだけ入力" : "パスワード（移行のため再入力）",
                status: storedStatus, showsDelete: true,
                hint: hasCredentialID ? reuseHint : legacyHint)
        case .missing:
            return KeychainFieldPresentation(placeholder: "パスワード", status: nil,
                                             showsDelete: false, hint: notStoredHint)
        }
    }

    static let allAvailabilities: [Availability] = [.present, .missing, .unverified]

    // MARK: - 3 × 2 の真理値表

    func testEveryAvailabilityAndCredentialIDCombinationMatchesTheFormerView() {
        var rows = 0
        for availability in Self.allAvailabilities {
            for hasCredentialID in [true, false] {
                XCTAssertEqual(KeychainFieldPresentation(availability: availability,
                                                         hasCredentialID: hasCredentialID),
                               Self.expected(availability, hasCredentialID: hasCredentialID),
                               "availability=\(availability) hasCredentialID=\(hasCredentialID)")
                rows += 1
            }
        }
        XCTAssertEqual(rows, 6, "観測床: 3×2 の行を回していない")
    }

    /// 旧形式（credentialID なし）の保存には「空欄なら再利用」と言わない（F7-04）。
    /// 旧順序 pin の意味そのもの: 移行の案内は旧形式の腕、再利用の案内は新形式の腕だけ。
    func testTheReuseHintIsOnlyForTheNewFormatAndTheMigrationHintOnlyForTheLegacyOne() {
        for availability in Self.allAvailabilities {
            for hasCredentialID in [true, false] {
                let p = KeychainFieldPresentation(availability: availability,
                                                  hasCredentialID: hasCredentialID)
                XCTAssertEqual(p.hint == Self.reuseHint, availability == .present && hasCredentialID,
                               "再利用の案内の出方が違う: \(availability) / \(hasCredentialID)")
                XCTAssertEqual(p.hint == Self.legacyHint, availability == .present && !hasCredentialID,
                               "移行の案内の出方が違う: \(availability) / \(hasCredentialID)")
                XCTAssertEqual(p.placeholder == "パスワード（移行のため再入力）",
                               availability == .present && !hasCredentialID,
                               "移行の再入力を促す欄の出方が違う: \(availability) / \(hasCredentialID)")
            }
        }
    }

    /// 確認不能は「保存済み」にも「未保存」にも寄せない第 3 の表示で、削除ボタンは残す
    /// （Codex 第三者監査 round 1 指摘 2）。
    func testUnverifiedIsItsOwnStatusAndKeepsTheDeleteButton() {
        for hasCredentialID in [true, false] {
            let p = KeychainFieldPresentation(availability: .unverified,
                                              hasCredentialID: hasCredentialID)
            XCTAssertEqual(p.status, Self.unverifiedStatus)
            XCTAssertTrue(p.showsDelete, "確認不能で削除ボタンが消えた（再試行できない）")
            XCTAssertNotEqual(p.status, Self.storedStatus)
        }
    }

    // MARK: - profile → hasCredentialID の写像（WP14 で保留した optional chain）

    /// 旧 view は `profile?.credentialID == nil` を判定にしていた。optional chain なので
    /// **profile が nil のとき true**（旧形式の腕）。新しい写像
    /// `profile.map { !$0.needsCredentialMigration } ?? false` が nil を含む全行で同じ腕を選ぶこと。
    func testTheProfileMappingReproducesTheFormerOptionalChainIncludingNil() throws {
        let legacy = try JournalFixtures.profile(credentialID: nil)
        let current = try JournalFixtures.profile(credentialID: UUID())
        let profiles: [ConnectionProfile?] = [nil, legacy, current]
        var rows = 0
        for profile in profiles {
            // 旧 view の式をそのまま書いた参照値。
            let formerSaysNoCredentialID = profile?.credentialID == nil
            for availability in Self.allAvailabilities {
                XCTAssertEqual(KeychainFieldPresentation(availability: availability, profile: profile),
                               Self.expected(availability, hasCredentialID: !formerSaysNoCredentialID),
                               "profile=\(profile == nil ? "nil" : "credentialID=\(profile?.credentialID != nil)") "
                               + "availability=\(availability)")
                rows += 1
            }
        }
        XCTAssertEqual(rows, 9, "観測床: 3 種の profile × 3 の availability を回していない")

        // nil 行の明示（反転の罠: `profile?.needsCredentialMigration == true` は nil で false）。
        let nilRow = KeychainFieldPresentation(availability: .present, profile: nil)
        XCTAssertEqual(nilRow.hint, Self.legacyHint, "profile が nil のとき旧形式の腕を選んでいない")
        XCTAssertEqual(nilRow.placeholder, "パスワード（移行のため再入力）")
    }

    /// 未保存の案内は理由文字列の定数から組む（`CredentialLaneUIPinTests` が
    /// リテラルの宣言箇所を TunnelController 1 つに固定している）。
    func testTheNotStoredHintEmbedsTheSharedReasonString() {
        let p = KeychainFieldPresentation(availability: .missing, hasCredentialID: true)
        XCTAssertEqual(p.hint, "まだ保存されていません。保存しないと接続時に「"
                       + CredentialLaneMessages.notStored + "」で止まります。")
    }
}
