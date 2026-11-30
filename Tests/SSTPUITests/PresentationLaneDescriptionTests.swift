// PresentationLaneDescriptionTests.swift — 計画 B WP19 段 2。
//
// 設定画面「パスワードの保管場所」の、選んだ lane の性質の説明（文言・記号・色）を
// `CredentialStrategy.allCases` の表で固定する。**特性化テスト**: 期待値は WP19 前の
// `SettingsView.credentialStrategySection` の `switch strategy` と
// `closesCrossUserBoundary` / `worksWithoutLoggedInUser` の三項を写したもの。
//
// ★ `CredentialLaneUIPinTests.testTheKeychainLaneDescriptionDoesNotClaimTheUnmeasuredCrossUserResult`
//   の旧順序 pin（「設計上」→「測定中」の並び、keychainReference が断定文の腕に落ちていない）
//   が守っていた意味はこの表が引き受ける。

import XCTest
@testable import SSTPApp
@testable import SSTPCore

final class PresentationLaneDescriptionTests: XCTestCase {

    typealias Line = LaneDescription.Line

    static let keychainBoundary = Line(
        text: "設計上このアプリと VPN 拡張だけが読める Data Protection キーチェーンに保存します"
            + "（別 OS ユーザー・他アプリからの読み取り不可は実機で測定中）",
        systemImage: "lock.fill", tint: .secondary)
    static let closedBoundary = Line(text: "この Mac の他の OS ユーザーからは読めません",
                                     systemImage: "lock.fill", tint: .green)
    static let openBoundary = Line(text: "この Mac のすべての OS ユーザーから読めます（実測済み）",
                                   systemImage: "exclamationmark.triangle.fill", tint: .orange)
    static let worksSignedOut = Line(text: "サインインしていなくても接続できます",
                                     systemImage: "power", tint: .secondary)
    static let needsTheApp = Line(text: "接続にはこの App が動いている必要があります",
                                  systemImage: "person.crop.circle", tint: .secondary)
    static let rootFileNote = Line(
        text: "保存時の暗号化はありません（FileVault が全体を守ります）。"
            + "設定はターミナルから: sudo sstpcred --install-file --user <名前>",
        systemImage: "info.circle", tint: .secondary)
    static let keychainNote = Line(text: "パスワードは接続先の編集画面（ユーザーの欄の下）で保存・変更・削除します。",
                                   systemImage: "info.circle", tint: .secondary)

    /// lane ごとの期待値。`switch` は網羅なので、lane が増えるとコンパイルエラーになる。
    static func expected(_ strategy: CredentialStrategy) -> LaneDescription {
        switch strategy {
        case .keychainReference:
            return LaneDescription(boundary: keychainBoundary, session: needsTheApp,
                                   note: keychainNote)
        case .rootFile:
            return LaneDescription(boundary: closedBoundary, session: worksSignedOut,
                                   note: rootFileNote)
        case .systemKeychain:
            return LaneDescription(boundary: openBoundary, session: worksSignedOut, note: nil)
        case .appSupplied:
            return LaneDescription(boundary: closedBoundary, session: needsTheApp, note: nil)
        }
    }

    func testEveryStrategyIsDescribedExactlyAsTheFormerSettingsView() {
        XCTAssertEqual(CredentialStrategy.allCases.count, 4, "lane が増減した（表を見直すこと）")
        for strategy in CredentialStrategy.allCases {
            XCTAssertEqual(LaneDescription(strategy: strategy), Self.expected(strategy),
                           "strategy=\(strategy.rawValue)")
        }
    }

    /// 期待値が lane の性質（`closesCrossUserBoundary` / `worksWithoutLoggedInUser`）から
    /// 導かれていること。性質を直したのに説明が古いまま、を塞ぐ。
    func testTheNonKeychainLinesFollowTheStrategyProperties() {
        for strategy in CredentialStrategy.allCases {
            let d = LaneDescription(strategy: strategy)
            XCTAssertEqual(d.session == Self.worksSignedOut, strategy.worksWithoutLoggedInUser,
                           "strategy=\(strategy.rawValue)")
            guard strategy != .keychainReference else { continue }
            XCTAssertEqual(d.boundary == Self.closedBoundary, strategy.closesCrossUserBoundary,
                           "strategy=\(strategy.rawValue)")
        }
    }

    /// U2（別 OS ユーザー・他アプリから読めないこと）は keychainReference について**未測定**。
    /// 断定文（「読めません」）を出さず、「設計上」の主張の後ろに「測定中」の但し書きを置く。
    func testTheKeychainLaneNeverClaimsTheUnmeasuredCrossUserResult() throws {
        let d = LaneDescription(strategy: .keychainReference)
        XCTAssertNotEqual(d.boundary, Self.closedBoundary,
                          "keychainReference が断定文の側に落ちている（U2 未測定なのに断定する）")
        let design = try XCTUnwrap(d.boundary.text.range(of: "設計上"))
        let pending = try XCTUnwrap(d.boundary.text.range(of: "実機で測定中"))
        XCTAssertLessThan(design.upperBound, pending.lowerBound,
                          "「測定中」の但し書きが主張より前にある（文として読めない）")
        for stale in ["login キーチェーン", "ログインキーチェーン"] {
            for line in [d.boundary, d.session, d.note].compactMap({ $0 }) {
                XCTAssertFalse(line.text.contains(stale), "旧方式の語が残っている: \(stale)")
            }
        }
    }
}
