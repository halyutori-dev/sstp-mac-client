// LaneDescription.swift — 設定画面「パスワードの保管場所」で、選んだ lane の性質を
// **そのまま**出す説明（計画 B WP19 段 2）。良く見せない。
//
// ★ 判断（どの lane にどの文言・記号・色）はここに置き、`SettingsView` は 1 対 1 で描く。
//   `CredentialStrategy.allCases` の表は `PresentationLaneDescriptionTests`。

import SSTPCore

struct LaneDescription: Equatable {

    /// 1 行（`Label` の文言・記号・色）。
    struct Line: Equatable {
        let text: String
        let systemImage: String
        let tint: PresentationTint
    }

    /// 別 OS ユーザー・他アプリからの読み取りについて。
    let boundary: Line
    /// ログインしていない状態で接続できるか。
    let session: Line
    /// lane 固有の補足（rootFile / keychainReference のみ）。
    let note: Line?
}

extension LaneDescription {

    init(strategy: CredentialStrategy) {
        switch strategy {
        case .keychainReference:
            // ★ U2（別 OS ユーザー・他アプリから読めないこと）は**まだ
            //   測っていない**。`closesCrossUserBoundary == true` は
            //   「設計上そうなるはず」で、実測ではない（rootFile /
            //   systemKeychain は実測がある）。だからこの lane だけは
            //   断定形を使わず、「設計上」と「実機で測定中」を分けて書く。
            //
            // ★ V3 WP-B: 「login キーチェーン」とは書かない。現行方式は
            //   **Data Protection キーチェーン**（明示的な共有 access group）で、
            //   ファイル型の login キーチェーンではない
            //   （docs/appstore-credential-implementation.md）。
            //   文言は登録ダイアログ（`CredentialSetupInstructions`）と揃える。
            boundary = Line(text: "設計上このアプリと VPN 拡張だけが読める Data Protection キーチェーンに保存します"
                                + "（別 OS ユーザー・他アプリからの読み取り不可は実機で測定中）",
                            systemImage: "lock.fill", tint: .secondary)
        case .rootFile, .systemKeychain, .appSupplied:
            boundary = Line(text: strategy.closesCrossUserBoundary
                                ? "この Mac の他の OS ユーザーからは読めません"
                                : "この Mac のすべての OS ユーザーから読めます（実測済み）",
                            systemImage: strategy.closesCrossUserBoundary
                                ? "lock.fill" : "exclamationmark.triangle.fill",
                            tint: strategy.closesCrossUserBoundary ? .green : .orange)
        }
        session = Line(text: strategy.worksWithoutLoggedInUser
                           ? "サインインしていなくても接続できます"
                           : "接続にはこの App が動いている必要があります",
                       systemImage: strategy.worksWithoutLoggedInUser
                           ? "power" : "person.crop.circle",
                       tint: .secondary)
        if strategy == .rootFile {
            note = Line(text: "保存時の暗号化はありません（FileVault が全体を守ります）。"
                            + "設定はターミナルから: sudo sstpcred --install-file --user <名前>",
                        systemImage: "info.circle", tint: .secondary)
        } else if strategy == .keychainReference {
            note = Line(text: "パスワードは接続先の編集画面（ユーザーの欄の下）で保存・変更・削除します。",
                        systemImage: "info.circle", tint: .secondary)
        } else {
            note = nil
        }
    }
}
