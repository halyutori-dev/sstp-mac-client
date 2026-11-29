import Foundation
import SSTPCore

/// Independent of UI and Keychain. The caller supplies a fresh, unreferenced ID.
enum CredentialGenerationTransaction {
    enum Outcome: Equatable {
        case committed
        case preparationFailed(cleanupFailed: Bool)
        case publicationUncertain
        case retirementFailed
    }

    static func run(prepare: () throws -> Void,
                    discardNew: () throws -> Void,
                    publish: () throws -> Void,
                    retireOld: () throws -> Void) -> Outcome {
        do { try prepare() }
        catch {
            do { try discardNew(); return .preparationFailed(cleanupFailed: false) }
            catch { return .preparationFailed(cleanupFailed: true) }
        }
        // A failed readback does not prove that publication failed to reach disk.
        // Retain both generations rather than delete a possibly live credential.
        do { try publish() }
        catch { return .publicationUncertain }
        do { try retireOld() }
        catch { return .retirementFailed }
        return .committed
    }
}

/// keychainReference lane の保存が「何をするか」だけを決める純粋関数
/// （V3 WP-D 決定 3）。
///
/// ★ なぜ切り出すか: 旧構造（`ProfileCommitDecision.preflight` +
///   `ProfileCommitTransaction`）は「保存トグル」を前提にした判定表で、
///   keychainReference lane からは**一度も呼ばれていなかった**（`commit()` は
///   この lane では `commitSecureProfile` へ抜ける）。判定が
///   `ProfileEditorSheet` の `@State` を直接読む形で埋まっていたので、
///   利用者が押す保存の規則そのものにテストが無かった。
///
///   ここは SwiftUI にもキーチェーンにも触れない（`Bool` を 5 つ受けるだけ）。
enum SecureCommitPlan: Equatable {

    /// パスワードの入力が必要。**シートを閉じない**（閉じると、資格情報を
    /// 保存していないのに保存できたように見える）。
    case requireReentry(reason: String)

    /// 資格情報の存在を再確認し、書き換えずにプロファイルだけ保存する
    /// （既存 + 保存済みあり + ユーザーID 不変 + 入力なし = 何も変わっていない）。
    case saveProfileOnly

    /// 入力されたパスワードで**新しい世代**を作る（作成 → 読み戻し →
    /// プロファイルの参照切替 → 旧世代の削除）。
    case newGeneration

    /// 保存済みパスワードと編集後のユーザーIDで新世代を作る。
    /// プロファイルだけの保存では暗号化ペイロードのユーザーIDが古いままになる。
    case reuseStoredPassword

    /// まだ暗号化保存が無い（新規・保存済みなし・参照 ID なし）。
    static let passwordRequiredReason =
        "ユーザーIDとパスワードを暗号化保存するため、パスワードを再入力してください。"
    static let credentialUnverifiedReason =
        "保存済み資格情報の状態を確認できないため、保存しませんでした。確認できる状態で開き直してください。"

    /// - Parameters:
    ///   - isNew: 新規プロファイルの作成か。
    ///   - hasCredentialID: プロファイルが資格情報の参照 ID を持っているか。
    ///   - hasStored: その ID の項目が実際にキーチェーンにあるか
    ///     （**推測せずキーチェーンへ訊いた結果**を渡す）。
    ///   - passwordEmpty: `SecureField` の入力が空か。
    ///   - usernameChanged: シートを開いた時点のユーザーID と、保存する
    ///     ユーザーID が異なるか（新規では常に false）。
    static func plan(isNew: Bool, hasCredentialID: Bool, hasStored: Bool,
                     passwordEmpty: Bool, usernameChanged: Bool) -> SecureCommitPlan {
        guard passwordEmpty else { return .newGeneration }
        guard !isNew, hasCredentialID, hasStored else {
            return .requireReentry(reason: passwordRequiredReason)
        }
        return usernameChanged ? .reuseStoredPassword : .saveProfileOnly
    }
}

/// `SecureCommitPlan` の判定に従って、実際の保存を回す実行器（V3 WP-D 決定 4）。
///
/// ★ キーチェーンにも SwiftUI にも触れない: store / 読み戻し / 破棄 /
///   プロファイル保存 / 旧世代削除を**クロージャで受け取る**。だから
///   `SecureProfileCommitTests` が「利用者が押す保存」そのものを、合成値だけで
///   実際に回して固定できる（旧構造のテストは到達不能なコードを試していた）。
enum SecureProfileCommit {

    /// 秘密そのものは運ばず、保存時に使う入力元だけを明示する。
    enum PasswordSource: Equatable {
        case entered
        case stored(generation: UUID)
    }

    enum Outcome: Equatable {
        /// 入力が必要。何一つ呼ばれていない。
        case requireReentry(reason: String)
        /// 資格情報の存在を確認し、プロファイルだけ保存した。
        case savedProfileOnly
        /// そのプロファイル保存が失敗した（資格情報は変えていない）。
        case profileSaveFailed(reason: String)
        /// 新世代の作成・読み戻しが失敗し、新世代を捨てた。
        /// `cleanupFailed` はその破棄自体も確認できなかったことを表す。
        case preparationFailed(cleanupFailed: Bool)
        /// 参照切替（プロファイル保存）の成否が不明。**両世代を残す** —
        /// 書き込みがディスクへ届いてから読み戻しが失敗した可能性があるので、
        /// 生きているかもしれない資格情報を消さない。
        case publicationUncertain
        /// 新世代は公開できたが、旧世代を消せたか確認できなかった。
        /// プロファイルは新世代を指している（`published`）。
        case retirementFailed(published: ConnectionProfile)
        /// 全段成功。`published` は新世代を指すプロファイル。
        case committed(published: ConnectionProfile)
    }

    /// - Parameters:
    ///   - profile: 検査を通った保存対象。
    ///   - isNew: 新規プロファイルの作成か。**`profile.credentialID == nil` から
    ///     推測しない** — 旧形式の既存プロファイルも `credentialID` を持たないので、
    ///     推測すると旧世代（`profile.id` の項目）の削除を取りこぼす。
    ///   - hasStored: キーチェーンへ訊いた「保存済みか」。
    ///   - newGeneration: 呼び出し側が用意した**未使用の**参照 ID。
    ///   - store: 新世代を `newGeneration` の名前で保存し、永続参照を返す。
    ///   - verify: その永続参照から読み戻して照合する（秘密の後始末は呼び出し側）。
    ///   - discard: 検証できなかった新世代を削除する。
    ///   - publish: プロファイルを永続化する（参照切替はこれで確定する）。
    ///   - retire: 旧世代の項目を削除する。**新規プロファイルでは呼ばれない**。
    static func run(profile: ConnectionProfile,
                    isNew: Bool,
                    hasStored: Bool,
                    passwordEmpty: Bool,
                    usernameChanged: Bool,
                    newGeneration: UUID,
                    existingCredentialExists: (_ generation: UUID) throws -> Bool,
                    store: (_ generation: UUID, _ username: String,
                            _ source: PasswordSource) throws -> Data,
                    verify: (_ reference: Data, _ expectedUsername: String) throws -> Void,
                    discard: (_ generation: UUID) throws -> Void,
                    publish: (ConnectionProfile) throws -> Void,
                    retire: (_ old: UUID) throws -> Void) -> Outcome {

        let passwordSource: PasswordSource
        switch SecureCommitPlan.plan(isNew: isNew,
                                     hasCredentialID: !profile.needsCredentialMigration,
                                     hasStored: hasStored,
                                     passwordEmpty: passwordEmpty,
                                     usernameChanged: usernameChanged) {
        case .requireReentry(let reason):
            return .requireReentry(reason: reason)
        case .saveProfileOnly:
            do {
                guard let id = profile.credentialID, try existingCredentialExists(id) else {
                    return .requireReentry(reason: SecureCommitPlan.passwordRequiredReason)
                }
            } catch {
                return .requireReentry(reason: SecureCommitPlan.credentialUnverifiedReason)
            }
            do { try publish(profile) }
            catch { return .profileSaveFailed(reason: "\(error)") }
            return .savedProfileOnly
        case .newGeneration:
            passwordSource = .entered
        case .reuseStoredPassword:
            guard let old = profile.credentialID else {
                return .requireReentry(reason: SecureCommitPlan.passwordRequiredReason)
            }
            passwordSource = .stored(generation: old)
        }

        var next = profile
        next.credentialID = newGeneration

        // 旧世代は**既存プロファイルにだけ**ある。新規で `profile.id` を消しに
        // 行くと、削除する対象が無いのに失敗を報告しうる（そして「旧世代の削除に
        // 失敗した」という嘘の理由が画面に出る）。旧形式（`credentialID` なし）の
        // 既存プロファイルの項目は `profile.id` の名前で作られている。
        let old: UUID? = isNew ? nil : profile.credentialAccount

        let outcome = CredentialGenerationTransaction.run(
            prepare: {
                let reference = try store(newGeneration, profile.username, passwordSource)
                try verify(reference, profile.username)
            },
            discardNew: { try discard(newGeneration) },
            publish: { try publish(next) },
            retireOld: {
                guard let old else { return }
                try retire(old)
            })

        switch outcome {
        case .committed:
            return .committed(published: next)
        case .preparationFailed(let cleanupFailed):
            return .preparationFailed(cleanupFailed: cleanupFailed)
        case .publicationUncertain:
            return .publicationUncertain
        case .retirementFailed:
            return .retirementFailed(published: next)
        }
    }
}
