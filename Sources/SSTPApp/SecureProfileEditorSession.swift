import Foundation
import SSTPCore
import SSTPMacIdentity
import SSTPKeychain

/// UIと同じ資格情報アクセスを合成データで実行するための境界。
protocol EditorCredentialAccess {
    func username(generation: UUID) throws -> String?
    func exists(generation: UUID) throws -> Bool
    func store(generation: UUID, username: String,
               source: SecureProfileCommit.PasswordSource, originalUsername: String?,
               entered: inout [UInt8]) throws -> Data
    func verify(reference: Data, username: String) throws
    func delete(generation: UUID) throws
}

struct KeychainEditorCredentialAccess: EditorCredentialAccess {
    let scope: KeychainScope
    init(scope: KeychainScope = .production) { self.scope = scope }

    func username(generation: UUID) throws -> String? {
        guard let ref = try KeychainCredentialStore.persistentReference(profileID: generation, scope: scope) else {
            return nil
        }
        var resolved = try KeychainCredentialStore.resolve(
            persistentReference: ref, expectedUsername: nil, scope: scope)
        defer { zeroize(&resolved.secret) }
        return resolved.username
    }

    func exists(generation: UUID) throws -> Bool {
        try KeychainCredentialStore.credentialExists(profileID: generation, scope: scope)
    }

    func store(generation: UUID, username: String,
               source: SecureProfileCommit.PasswordSource, originalUsername: String?,
               entered: inout [UInt8]) throws -> Data {
        switch source {
        case .entered:
            return try KeychainCredentialStore.store(profileID: generation, username: username,
                                                     secret: &entered, scope: scope)
        case .stored(let old):
            guard let originalUsername else { throw KeychainCredentialError.notFound }
            return try KeychainCredentialStore.storeReusingPassword(
                from: old, expectedUsername: originalUsername, newGeneration: generation,
                username: username, scope: scope)
        }
    }

    func verify(reference: Data, username: String) throws {
        var resolved = try KeychainCredentialStore.resolve(
            persistentReference: reference, expectedUsername: username, scope: scope)
        zeroize(&resolved.secret)
    }

    func delete(generation: UUID) throws {
        try KeychainCredentialStore.delete(profileID: generation, scope: scope)
    }
}

/// シートの寿命に対応する編集状態。保存失敗後の古いdraftは二度と公開しない。
/// begin / refresh / commit / deleteを本番UIと実行テストの両方から使う。
@MainActor
final class SecureProfileEditorSession: ObservableObject {
    enum Availability: Equatable { case present, missing, unverified }

    @Published private(set) var availability: Availability = .missing
    @Published private(set) var error: String?
    @Published private(set) var mustReopen = false
    private(set) var originalUsername: String?
    private(set) var editingID: UUID?
    private var hasBegun = false
    /// 直前の保存で**入力されたパスワードが保存されなかった**（新世代を作れず破棄した）。
    ///
    /// ★ なぜ覚えるか: その失敗でロックしなくなった（F7-01）ので、利用者は同じ画面で
    ///   もう一度「保存」を押せる。そのとき入力欄は空に戻っているので、素通しすると
    ///   `SecureCommitPlan` は「空欄 = 保存済みを再利用」と読み、**旧パスワードのまま
    ///   保存できた**ように見せてしまう。入力し直しを要求して、その読み替えを塞ぐ。
    private var enteredPasswordUnsaved = false
    private let credentials: EditorCredentialAccess
    private let resolveStrategy: () -> CredentialStrategy

    /// このシートの資格情報の経路。**セッションごとに 1 回だけ**解決して保持する。
    ///
    /// ★ なぜ: `CredentialStrategyStore.current` はコンテナのファイルを読む
    ///   （legacy 値の書き戻しは計画 C C16 から起動時の 1 回だけ）。SwiftUI の `body` から直接呼ぶと打鍵ごとに（説明文・コマンド表示・
    ///   コピーの 3 箇所で）読み直していた。`selectableStrategies` は配布形態ごとに 1 値なので、
    ///   1 回解決すれば以後の解決と必ず同じ値になる。
    /// ★ `lazy`: 参照されないテストや 1 ページ目では、コンテナに一切触れない。
    private(set) lazy var strategy: CredentialStrategy = resolveStrategy()

    init(credentials: EditorCredentialAccess = KeychainEditorCredentialAccess(),
         strategy: @escaping () -> CredentialStrategy = { CredentialStrategyStore.current }) {
        self.credentials = credentials
        self.resolveStrategy = strategy
    }

    /// onAppear/onChangeで同じ初期化を使う。同じシートの再表示では失敗ロックを解除しない。
    @discardableResult
    func begin(draft: inout ProfileDraft?, packaging: AppPackaging) -> Bool {
        guard !hasBegun || editingID != draft?.id else { return false }
        hasBegun = true
        editingID = draft?.id
        mustReopen = false
        error = nil
        enteredPasswordUnsaved = false
        availability = .missing
        originalUsername = draft?.isNew == false ? draft?.username : nil
        guard let id = draft?.credentialID, packaging == .appex else { return true }
        do {
            if let username = try credentials.username(generation: id) {
                draft?.username = username
                originalUsername = username
                availability = .present
            } else {
                originalUsername = nil
                error = "保存済みの資格情報が見つかりません。ユーザーIDとパスワードを入力してください。"
            }
        } catch {
            originalUsername = nil
            availability = .unverified
            self.error = "保存したユーザー情報を読み取れませんでした。確認できる状態で開き直してください。"
        }
        return true
    }

    func refresh(_ profile: ConnectionProfile?) {
        guard !mustReopen, let profile else { return }
        do {
            availability = try credentials.exists(generation: profile.credentialAccount)
                ? .present : .missing
        } catch {
            availability = .unverified
            self.error = SecureCommitPlan.credentialUnverifiedReason
        }
    }

    /// true はシートを閉じてよい成功だけ。秘密はこの同期呼び出しの間だけ保持する。
    func commit(profile: ConnectionProfile, isNew: Bool, password: inout String,
                journal: CredentialJournalWriting,
                publish: (ConnectionProfile) throws -> Void) -> Bool {
        var bytes = [UInt8](password.utf8)
        password = ""
        defer { zeroize(&bytes) }
        // ★ 前段ガードは `preflight`（純粋）。順序と文言は抽出前のまま。可用性だけは `refresh` が
        //   副作用（キーチェーン確認）を起こすので、先頭 2 つのガードを通った後に閉包で評価する。
        //   `enteredPasswordUnsaved` は閉包より先に値渡しされる。これが安全なのは、それを読むガードが
        //   `passwordEmpty` のときだけ働き、閉包がそれを立てるのは `!passwordEmpty` のときだけだから。
        //   順序を入れ替えるときはこの前提を崩さないこと。
        let rejection = Self.preflight(
            mustReopen: mustReopen, editingID: editingID, committingID: profile.id,
            passwordEmpty: bytes.isEmpty, isNew: isNew,
            needsCredentialMigration: profile.needsCredentialMigration,
            username: profile.username, originalUsername: originalUsername,
            enteredPasswordUnsaved: enteredPasswordUnsaved,
            availability: {
                // 検証前の失敗でも入力した秘密は破棄される。空欄での再試行を
                // 「保存済みを再利用」に変換しないよう、内容ではなく未保存の事実を保持する。
                if !bytes.isEmpty { enteredPasswordUnsaved = true }
                refresh(profile)
                return availability
            })
        if let rejection {
            if rejection == .targetChanged { lock("編集対象が変わりました。") }
            if let message = rejection.message { error = message }
            return false
        }

        let generation = UUID()
        let result = JournaledSecureCommit.run(
            profile: profile, isNew: isNew, hasStored: availability == .present,
            passwordEmpty: bytes.isEmpty,
            usernameChanged: originalUsername != nil && originalUsername != profile.username,
            newGeneration: generation, journal: journal,
            existingCredentialExists: { try credentials.exists(generation: $0) },
            store: { generation, username, source in
                try credentials.store(generation: generation, username: username, source: source,
                                      originalUsername: originalUsername, entered: &bytes)
            },
            verify: { try credentials.verify(reference: $0, username: $1) },
            discard: { try credentials.delete(generation: $0) },
            publish: publish,
            retire: { try credentials.delete(generation: $0) })

        switch result.outcome {
        case .committed, .savedProfileOnly:
            error = nil
            enteredPasswordUnsaved = false
            // シートが閉じるまでの二重操作も止める。
            mustReopen = true
            return true
        case .requireReentry(let reason):
            refresh(profile)
            error = reason
        case .publicationUncertain:
            lock("接続先の保存結果を確認できませんでした。")
        case .profileSaveFailed:
            lock("接続先の保存を確認できませんでした。")
        case .preparationFailed(let cleanupFailed):
            // ★ F7-01(b): 閉じ込めるのは「何かが残ったかもしれない」失敗だけ。
            //   - cleanupFailed: 新世代を破棄できたか確認できない ⇒ 残っているかも ⇒ lock。
            //   - journalBlocked: `preparing` を記録できず**新世代を作る前に**止めた
            //     （fail-closed）⇒ 何も残らない。
            //   - それ以外: 作成／読み戻しに失敗し、その新世代を削除できた
            //     ⇒ 公開もしていないので旧世代のまま何も変わっていない。
            //   後 2 者は通常のエラー表示に留め、同じ画面で入力し直して再試行できる。
            if cleanupFailed {
                lock("資格情報の保存と未使用項目の削除を確認できませんでした。")
            } else {
                refresh(profile)
                // ★ self-audit（V8 WP-1）: 再確認そのものが失敗したら `refresh` が
                //   `unverified` にしている。以後の保存はその状態で必ず止まるので、
                //   汎用文で上書きせず「確認できる状態で開き直す」出口を残す。
                if availability == .unverified {
                    error = SecureCommitPlan.credentialUnverifiedReason
                } else {
                    error = result.journalBlocked
                        ? "資格情報の記録を保存できなかったため、保存を中止しました。"
                        : "資格情報を保存・検証できませんでした。"
                }
            }
        case .retirementFailed(let published):
            originalUsername = published.username
            lock("新しい設定は保存しましたが、旧資格情報の削除を確認できませんでした。")
        }
        return false
    }

    /// `commit` が書き込みを始める前の拒否。**純粋**（キーチェーンにも自分の状態にも触れない）。
    /// 検査の順序は固定: ロック済み → 編集対象の変更 → 確認不能 → ユーザーID 空 →
    /// 保存済みユーザーID 不明 → 先に入力したパスワードが未保存。
    enum Rejection: Equatable {
        /// 既にロック済み。黙って戻る。
        case locked
        /// 編集対象が変わった。呼び出し側がロックする。
        case targetChanged
        /// 資格情報の存在を確認できない。理由は `refresh` が設定済みなので黙って戻る。
        case unverified
        case emptyUsername
        case originalUsernameUnknown
        case enteredPasswordUnsaved

        /// 画面に出す文言。nil = 追加の文言なし（`locked` / `unverified` は黙って戻り、
        /// `targetChanged` は呼び出し側の `lock(...)` が文言を持つ）。
        var message: String? {
            switch self {
            case .locked, .targetChanged, .unverified:
                return nil
            case .emptyUsername:
                // ★ F7-01(a): 新形式（`credentialID != nil`）では `ConnectionProfile.make` が
                //   空のユーザーID を通す — 名前はプロファイル JSON ではなくキーチェーンの
                //   暗号化ペイロードの中にあるので、項目が消えていると draft は空のままになる。
                //   そのまま進めると `KeychainCredentialStore.store` が `.empty` で弾き、
                //   「保存・検証できませんでした」という**原因を示さないロック**になる。
                //   どの経路でも空のユーザーID は保存できないので、ここで欄を名指しして止める。
                //   何も触っていないのでロックはしない（1 ページ目で入れ直せば保存できる）。
                return "ユーザーIDが空です。「戻る」で 1 ページ目にユーザーIDを入力してください。"
            case .originalUsernameUnknown:
                return "保存したユーザーIDを確認できません。パスワードを入力するか、編集を開き直してください。"
            case .enteredPasswordUnsaved:
                // ★ 直前に入力したパスワードが保存されなかったのに、空欄のまま押し直された。
                //   「空欄 = 保存済みを再利用」に読み替えると旧パスワードのまま成功に見える。
                return "先に入力したパスワードは保存されていません。"
                    + "もう一度パスワードを入力してから保存してください。"
            }
        }
    }

    /// `availability` は先頭 2 つのガードを通ったときだけ評価する（`refresh` の副作用を、
    /// 抽出前と同じ位置・同じ回数に保つため）。
    static func preflight(mustReopen: Bool, editingID: UUID?, committingID: UUID,
                          passwordEmpty: Bool, isNew: Bool, needsCredentialMigration: Bool,
                          username: String, originalUsername: String?,
                          enteredPasswordUnsaved: Bool,
                          availability: () -> Availability) -> Rejection? {
        guard !mustReopen else { return .locked }
        guard editingID == committingID else { return .targetChanged }
        guard availability() != .unverified else { return .unverified }
        guard !username.isEmpty else { return .emptyUsername }
        if passwordEmpty, !isNew, !needsCredentialMigration, originalUsername == nil {
            return .originalUsernameUnknown
        }
        if passwordEmpty, enteredPasswordUnsaved { return .enteredPasswordUnsaved }
        return nil
    }

    private func lock(_ reason: String) {
        mustReopen = true
        availability = .unverified
        error = reason + " 古い情報で上書きしないため、この画面での再保存・削除を停止しました。"
            + "閉じて接続先を開き直してください。読み直せない場合はアプリを再起動してください。"
    }

    func delete(_ profile: ConnectionProfile?) {
        guard !mustReopen, let profile, editingID == profile.id else { return }
        do {
            try credentials.delete(generation: profile.credentialAccount)
            refresh(profile)
            if availability == .missing {
                error = nil
                // 保存済みが無くなったので「先に入力したパスワードは保存されていません」は
                // もう当てはまらない。以後の空欄保存は通常の再入力案内に任せる。
                enteredPasswordUnsaved = false
            }
        } catch {
            refresh(profile)
            self.error = availability == .unverified
                ? "資格情報の削除結果を確認できません。確認できる状態で開き直してください。"
                : "資格情報の削除処理でエラーが発生しました。現在の保存状態を確認してください。"
        }
    }
}
