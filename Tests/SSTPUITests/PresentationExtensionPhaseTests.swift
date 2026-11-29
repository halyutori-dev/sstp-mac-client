// PresentationExtensionPhaseTests.swift — 計画 B WP19 段 5（システム拡張の状態）。
//
// `installer.phase` の 2 つの switch（設定画面の説明文と、設定画面・主画面が共有する状態チップ）
// を 1 つの表示型で固定する。**特性化テスト**: 期待値は WP19 前の
// `SettingsView.explanation` と `ExtensionStatusChip.body` のリテラルを写したもの。

import XCTest
@testable import SSTPApp

final class PresentationExtensionPhaseTests: XCTestCase {

    typealias Phase = SystemExtensionInstaller.Phase

    static let notInstalledExplanation = "この Mac の通信をトンネルに通すには、NetworkExtension のシステム拡張を"
        + "一度インストールする必要があります。有効化には macOS の承認が要ります。"

    /// `switch` は網羅なので、段が増えるとコンパイルエラーになる。
    static func expected(_ phase: Phase) -> ExtensionPhasePresentation {
        switch phase {
        case .idle:
            return ExtensionPhasePresentation(explanation: notInstalledExplanation,
                                              chipText: "未インストール", chipSymbol: nil,
                                              chipTint: .secondary)
        case .submitted:
            return ExtensionPhasePresentation(explanation: notInstalledExplanation,
                                              chipText: "要求中…", chipSymbol: nil,
                                              chipTint: .secondary)
        case .awaitingUserApproval:
            return ExtensionPhasePresentation(
                explanation: "有効化の要求は OS に受理されました。"
                    + "System Settings > 一般 > ログイン項目と機能拡張 で承認してください。",
                chipText: "System Settings で承認してください", chipSymbol: "hand.raised.fill",
                chipTint: .orange)
        case .activated:
            return ExtensionPhasePresentation(explanation: "システム拡張が有効になりました。",
                                              chipText: "有効", chipSymbol: "checkmark.seal.fill",
                                              chipTint: .green)
        case .alreadyInstalled(let version, true):
            return ExtensionPhasePresentation(
                explanation: "システム拡張 \(version) が有効です。"
                    + "この Mac の通信をトンネルに通す実体はこれです。ここでの作業はもうありません。",
                chipText: "有効 \(version)", chipSymbol: "checkmark.seal.fill", chipTint: .green)
        case .alreadyInstalled(let version, false):
            return ExtensionPhasePresentation(
                explanation: "システム拡張 \(version) は入っていますが無効です。"
                    + "System Settings > 一般 > ログイン項目と機能拡張 で有効にしてください。",
                chipText: "無効 \(version)", chipSymbol: "pause.circle", chipTint: .orange)
        case .failed(let code, _):
            return ExtensionPhasePresentation(
                explanation: "システム拡張の有効化に失敗しました。下のログを確認してください。",
                chipText: code, chipSymbol: "xmark.octagon.fill", chipTint: .red)
        }
    }

    static let allPhases: [Phase] = [
        .idle, .submitted, .awaitingUserApproval, .activated(version: "1.2.3"),
        .alreadyInstalled(version: "1.2.3", enabled: true),
        .alreadyInstalled(version: "1.2.3", enabled: false),
        .failed(code: "SYSX-4", detail: "合成の詳細"),
    ]

    func testEveryPhaseMatchesTheFormerExplanationAndChip() {
        XCTAssertEqual(Self.allPhases.count, 7, "観測床: 6 段（alreadyInstalled は有効/無効の 2 行）")
        for phase in Self.allPhases {
            XCTAssertEqual(ExtensionPhasePresentation(phase: phase), Self.expected(phase),
                           "phase=\(phase)")
        }
    }

    /// 「送信した」を「有効になった」と表示しない（人の承認が要る）。
    /// 入っているなら「必要です」と言わない（2026-08-29 に直した誤り）。
    func testTheChipAndTheExplanationDoNotOverclaim() {
        let awaiting = ExtensionPhasePresentation(phase: .awaitingUserApproval)
        XCTAssertNotEqual(awaiting.chipText, "有効")
        XCTAssertNotEqual(awaiting.chipTint, .green)
        for phase in [Phase.alreadyInstalled(version: "1", enabled: true),
                      .alreadyInstalled(version: "1", enabled: false), .activated(version: "1")] {
            XCTAssertFalse(ExtensionPhasePresentation(phase: phase).explanation.contains("必要があります"),
                           "入っているのに導入が必要と言っている: \(phase)")
        }
        // 失敗詳細（detail）はチップに出さない（コードだけ。詳細はログ）。
        XCTAssertFalse(ExtensionPhasePresentation(phase: .failed(code: "C", detail: "合成の詳細"))
                        .chipText.contains("合成の詳細"))
    }
}
