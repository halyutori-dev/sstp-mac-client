// IntegrityEntryPresentation.swift — 設定画面「資格情報の整合性」の 1 エントリの表示
// （計画 B WP19 段 3）。
//
// ★ 判断（説明文・再入力ボタン・編集中の案内・削除ボタン）はここに置き、`SettingsView`
//   は 1 対 1 で描く。ボタンの動作（`openWindow` / `beginEditingProfile` / 削除の確認）は
//   view に残す。表は `PresentationIntegrityEntryTests`。

import Foundation

struct IntegrityEntryPresentation: Equatable {
    let message: String
    /// 「パスワードを再入力」を出すか。
    let showsReentry: Bool
    /// 再入力を押せない理由（編集シートが出ている間だけ）。
    let editingHint: String?
    /// 「削除」を出すか。
    let showsDelete: Bool
}

extension IntegrityEntryPresentation {

    init(entry: CredentialJournalEntry, isUnverifiable: Bool, needsReentry: Bool,
         isEditing: Bool) {
        message = isUnverifiable
            ? "状態を確認できませんでした。時間をおいて「再処理」してください。"
            : entry.state.explanation
        showsReentry = needsReentry
        // ★ F7-05(b): 編集シートが既に出ている間は、再入力ボタンは
        //   届かない（view 側で無効化する）。無反応のボタンを押させるより、
        //   押せない理由を出して先に閉じてもらう。
        editingHint = needsReentry && isEditing ? "編集画面を閉じてから操作してください" : nil
        // ★ 削除ボタンは `orphanSuspected` にだけ出す。押すと `deleteOrphan` が
        //   **その時点で**永続化済みの参照を読み直し、まだ参照されていれば拒否する。
        showsDelete = entry.state == .orphanSuspected
    }
}
