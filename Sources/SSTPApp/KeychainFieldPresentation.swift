// KeychainFieldPresentation.swift — 編集シートのパスワード欄（keychainReference lane）の
// パスワード欄まわりの表示（計画 B WP19 段 1）。
//
// ★ どの文言・どの記号・削除ボタン・ヒントを出すかの判断はここに置き、
//   `ProfileEditorSheet.keychainReferenceFields` はフィールドを 1 対 1 で描く。
//   真理値表（availability × credentialID の有無、profile が nil の行を含む）は
//   `PresentationKeychainFieldTests`。

import SSTPCore

struct KeychainFieldPresentation: Equatable {

    /// 保存状態の 1 行（ラベルの文言・記号・色）。未保存のときは行を描かない（`nil`）。
    struct Status: Equatable {
        let text: String
        let systemImage: String
        let tint: PresentationTint
    }

    let placeholder: String
    let status: Status?
    let showsDelete: Bool
    /// 欄の下の案内文。確認不能のときは出さない（`nil`）。
    let hint: String?
}

extension KeychainFieldPresentation {

    /// 画面が持つ値から作る入口。
    ///
    /// ★ WP14 で保留した optional chain の吸収: WP19 前の view は `profile?.credentialID == nil`
    ///   と書いていた。optional chain なので **profile が nil のとき true**（旧形式の腕）。
    ///   `profile?.needsCredentialMigration == true` と書くと nil で false になり分岐が反転するので、
    ///   nil は「credentialID なし」へ倒す。
    init(availability: SecureProfileEditorSession.Availability, profile: ConnectionProfile?) {
        self.init(availability: availability,
                  hasCredentialID: profile.map { !$0.needsCredentialMigration } ?? false)
    }

    init(availability: SecureProfileEditorSession.Availability, hasCredentialID: Bool) {
        // ★ F7-04: 旧形式（`credentialID` なし）は空欄保存では再利用できない
        //   （`SecureCommitPlan.plan` が `requireReentry` に倒す）。だから
        //   欄の側でも「変更するときだけ」と言ってはならない。
        let hasStoredPassword = availability == .present
        placeholder = !hasStoredPassword ? "パスワード"
                    : !hasCredentialID ? "パスワード（移行のため再入力）"
                    : "変更するときだけ入力"

        switch availability {
        case .unverified:
            // ★ Codex 第三者監査 round 1 指摘 2: 削除後の残存確認が失敗した
            //   ときに「保存済み」でも「未保存」でもない第 3 の表示を出す。
            //   どちらかへ寄せると、確認できていない事実を確定した事実として
            //   見せてしまう（fail-open）。削除ボタンは残す
            //   （利用者は再試行できるべき）。
            status = Status(text: "保存状態を確認できません",
                            systemImage: "questionmark.circle", tint: .orange)
            showsDelete = true
            hint = nil
        case .present:
            status = Status(text: "保存済み（更新するには入力）",
                            systemImage: "checkmark.circle", tint: .green)
            showsDelete = true
            // ★ F7-04: 再利用できるのは**新形式の参照（`credentialID`）を持つ
            //   保存**だけ。旧形式（第 1 段階の `profile.id` 名の項目）は
            //   `SecureCommitPlan.plan` の `hasCredentialID == false` で
            //   必ず `requireReentry` に倒れるので、「空欄なら再利用」は嘘になる
            //   （利用者は空欄で保存を押し、再入力要求だけを受け取る）。
            hint = !hasCredentialID
                ? "旧形式の保存です。パスワードを入力して保存すると、"
                  + "ユーザーIDと一緒に新形式へ移行します。"
                : "パスワード欄が空なら、保存済みパスワードを再利用します。ユーザーIDだけの変更も保存できます。"
        case .missing:
            status = nil
            showsDelete = false
            // ★ 嘘をつかない: 保存が無いままでは接続できない。
            hint = "まだ保存されていません。保存しないと接続時に「"
                + CredentialLaneMessages.notStored
                + "」で止まります。"
        }
    }
}
