// PresentationIntegrityEntryTests.swift — 計画 B WP19 段 3。
//
// 設定画面「資格情報の整合性」の 1 エントリの表示（説明文・再入力ボタン・編集中の案内・
// 削除ボタン）を表で固定する。**特性化テスト**: 期待値は WP19 前の
// `SettingsView.credentialIntegritySection` の `ForEach` の中身を写したもの。
// view が読んでいた入力は 4 つ: `integrity.isUnverifiable(entry)`、`integrity.needsReentry(entry)`、
// `entry.state`、`coordinator.editingProfile != nil`。
//
// ★ `CredentialLaneUIPinTests.testTheReentryButtonIsDisabledWhileTheEditorSheetIsPresented`
//   の旧順序 pin（無効化の後ろに「編集画面を閉じてから操作してください」）の文言側は
//   この表が引き受ける。

import XCTest
@testable import SSTPApp
@testable import SSTPCore

final class PresentationIntegrityEntryTests: XCTestCase {

    static let unverifiableMessage = "状態を確認できませんでした。時間をおいて「再処理」してください。"
    static let editingHint = "編集画面を閉じてから操作してください"

    func testEveryInputCombinationMatchesTheFormerSettingsView() {
        XCTAssertEqual(CredentialJournalState.allCases.count, 6, "状態が増減した（表を見直すこと）")
        var rows = 0
        for state in CredentialJournalState.allCases {
            let entry = JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                              previous: nil, state: state)
            for isUnverifiable in [false, true] {
                for needsReentry in [false, true] {
                    for isEditing in [false, true] {
                        let p = IntegrityEntryPresentation(entry: entry,
                                                           isUnverifiable: isUnverifiable,
                                                           needsReentry: needsReentry,
                                                           isEditing: isEditing)
                        let expected = IntegrityEntryPresentation(
                            message: isUnverifiable ? Self.unverifiableMessage : state.explanation,
                            showsReentry: needsReentry,
                            editingHint: needsReentry && isEditing ? Self.editingHint : nil,
                            showsDelete: state == .orphanSuspected)
                        XCTAssertEqual(p, expected,
                                       "state=\(state.rawValue) unverifiable=\(isUnverifiable) "
                                       + "reentry=\(needsReentry) editing=\(isEditing)")
                        rows += 1
                    }
                }
            }
        }
        XCTAssertEqual(rows, 48, "観測床: 6 状態 × 2 × 2 × 2 を回していない")
    }

    /// 確認不能を「不在」と読まない: 状態の説明ではなく、再処理を促す文を出す。
    func testAnUnverifiableEntryNeverShowsItsStateExplanation() {
        for state in CredentialJournalState.allCases {
            let entry = JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                              previous: nil, state: state)
            let p = IntegrityEntryPresentation(entry: entry, isUnverifiable: true,
                                               needsReentry: false, isEditing: false)
            XCTAssertEqual(p.message, Self.unverifiableMessage, "state=\(state.rawValue)")
        }
    }

    /// 削除ボタンは `orphanSuspected` にだけ出す（押すと `deleteOrphan` が再確認する）。
    func testOnlyAnOrphanSuspectedEntryOffersDeletion() {
        let offering = CredentialJournalState.allCases.filter { state in
            IntegrityEntryPresentation(
                entry: JournalFixtures.entry(profile: UUID(), generation: UUID(),
                                             previous: nil, state: state),
                isUnverifiable: false, needsReentry: true, isEditing: false).showsDelete
        }
        XCTAssertEqual(offering, [.orphanSuspected])
    }
}
