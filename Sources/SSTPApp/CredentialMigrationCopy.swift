// CredentialMigrationCopy.swift — 旧形式（平文 username）の接続先について
// 画面に出す文言。**宣言はここ 1 箇所だけ**（V3 WP-B 決定 3）。
//
// ★ なぜ 1 箇所に集めるか: 同じ事実（未移行）を一覧の行バッジと「未移行 N 件」の
//   2 面に出す。文言を各 View に直接書くと、片方だけ直った状態が作れる
//   （`ProfileStoreMigrationTests` が「リテラルはこのファイルだけ」を固定する）。
//
// ★ 断定するのは**保存ファイルを見れば分かる事実**だけにする。
//   「平文で保存されている」は実ファイルの形（`username` キーがある・
//   `credentialID` が無い）から決まるので推測ではない。一方で
//   「再保存すれば他アプリから読めなくなる」は未測定なので書かない。

enum CredentialMigrationCopy {

    /// 一覧の行に付けるバッジ。何が起きているかと、直し方を 1 行で言う。
    static let rowBadge = "ユーザーIDが平文で保存されています — 再保存で暗号化"

    /// 未移行の件数。0 件のときは呼び出し側が出さない。
    static func pendingCount(_ count: Int) -> String { "未移行 \(count) 件" }

    /// 次の 1 件を開くボタン。**一括では移行しない** — 移行には
    /// パスワードの再入力が要る（`SecureCommitPlan.plan` は `hasCredentialID ==
    /// false` を `requireReentry` に倒す）。自動で回すと入力する人が居ない。
    static let migrateNextButton = "次の 1 件を移行"

    /// 主画面に出す、資格情報の整合性の未処理件数（V3 WP-C2 追加 A）。
    /// 設定画面を閉じていると `CredentialIntegrityModel` の状態が見えなくなるので、
    /// 「未移行 N 件」の行と同じ流儀で主画面にも 1 行出す。0 件のときは
    /// 呼び出し側が出さない（他の件数系の行と同じ規律）。
    static func pendingIntegrityCount(_ count: Int) -> String {
        "資格情報の整合性に未処理 \(count) 件（設定で確認）"
    }
}
