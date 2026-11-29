// ExtensionPhasePresentation.swift — システム拡張の導入段（`installer.phase`）の表示
// （計画 B WP19 段 5）。設定画面の説明文と、設定画面・主画面が共有する状態チップの
// 2 つの switch をここ 1 つにまとめる（文言を 2 箇所で組み立てると必ず食い違う）。
//
// ★ 表は `PresentationExtensionPhaseTests`。チップの `chipSymbol == nil` は記号の無い
//   `Text` で描く段（未インストール・要求中）。

import Foundation

struct ExtensionPhasePresentation: Equatable {
    /// 設定画面の説明文。
    let explanation: String
    let chipText: String
    let chipSymbol: String?
    let chipTint: PresentationTint
}

extension ExtensionPhasePresentation {

    init(phase: SystemExtensionInstaller.Phase) {
        // 状態に応じた説明。**入っているなら「必要です」と言わない**
        // （2026-08-29 に直した誤り。入っているのに未導入に見えると、
        //   利用者は要らない作業に時間を使う）。
        switch phase {
        case .alreadyInstalled(let version, let enabled):
            explanation = enabled
                ? "システム拡張 \(version) が有効です。"
                  + "この Mac の通信をトンネルに通す実体はこれです。ここでの作業はもうありません。"
                : "システム拡張 \(version) は入っていますが無効です。"
                  + "System Settings > 一般 > ログイン項目と機能拡張 で有効にしてください。"
        case .activated:
            explanation = "システム拡張が有効になりました。"
        case .awaitingUserApproval:
            explanation = "有効化の要求は OS に受理されました。"
                + "System Settings > 一般 > ログイン項目と機能拡張 で承認してください。"
        case .failed:
            explanation = "システム拡張の有効化に失敗しました。下のログを確認してください。"
        case .idle, .submitted:
            explanation = "この Mac の通信をトンネルに通すには、NetworkExtension のシステム拡張を"
                + "一度インストールする必要があります。有効化には macOS の承認が要ります。"
        }

        switch phase {
        case .idle:
            chipText = "未インストール"
            chipSymbol = nil
            chipTint = .secondary
        case .submitted:
            chipText = "要求中…"
            chipSymbol = nil
            chipTint = .secondary
        case .awaitingUserApproval:
            // ★「送信した」を「有効になった」と表示しない。人の承認が必要。
            chipText = "System Settings で承認してください"
            chipSymbol = "hand.raised.fill"
            chipTint = .orange
        case .activated:
            chipText = "有効"
            chipSymbol = "checkmark.seal.fill"
            chipTint = .green
        case .alreadyInstalled(let version, let enabled):
            chipText = enabled ? "有効 \(version)" : "無効 \(version)"
            chipSymbol = enabled ? "checkmark.seal.fill" : "pause.circle"
            chipTint = enabled ? .green : .orange
        case .failed(let code, _):
            chipText = code
            chipSymbol = "xmark.octagon.fill"
            chipTint = .red
        }
    }
}
