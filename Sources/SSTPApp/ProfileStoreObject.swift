// ProfileStoreObject.swift — 保存された接続先の永続化と、画面への公開。
//
// ★ 分業の理由:
//   値としての性質（検査・選択の整合性・復元時の修復・件数上限）は
//   `SSTPCore.ProfileSet` が持ち、`swift test` で純粋に確かめられる。
//   このファイルは **UserDefaults との往復と ObservableObject 化だけ**を担う。
//   ロジックをここに書くと、UI を立ち上げないと検証できなくなる。
//
// ★ 保存先に**秘密は入らない**。プロファイルは接続名・ホスト・ポート・認証方式と、
//   資格情報への参照（`credentialID`）だけを持つ。パスワードは root 専用ファイル
//   （sysex）または Data Protection キーチェーン（appex）から接続時に解決し、
//   System キーチェーンは使わない。
//
// ★ 旧形式の保存はユーザーID を**平文で**持つ（`credentialID` が無い）。
//   移行するまでその値は残るので、未移行を画面に出す
//   （`ConnectionProfile.needsCredentialMigration` / `CredentialMigrationCopy`）。
//
// ★ 保存を注入可能にしてある理由: CLI のプローブ（`--ui-walk`）が実行されるたびに
//   利用者の実データを書き換えたら、検証が本番状態を汚す。プローブは
//   `InMemoryProfileStorage` を渡す。

import Foundation
import SSTPCore
import SSTPMacIdentity

/// プロファイル集合の保存先。**読めない/壊れている**と**空**を区別できる形にする
/// （区別できないと、壊れた保存を「初回起動」と誤認して黙って上書きする）。
///
/// ★ V3 WP-B 決定 1: `read()` は 3 値を返す —
///     * `Data`  … 保存がある
///     * `nil`   … 保存が**無い**（初回起動）
///     * `throw` … **読めない**（あるか無いかも決まらない、または読み取りが失敗）
///   以前は `try? Data(contentsOf:)` で「無い」と「読めない」が同じ `nil` だった。
///   読めない保存を初回起動と誤認すると、下の `load` が種 1 件を入れて
///   **利用者の接続先を上書きする**（消えたことにも気づけない）。
@MainActor
protocol ProfileStorage: AnyObject {
    func read() throws -> Data?
    func write(_ data: Data)
}

/// 本番の保存先。**App Group コンテナ内のファイル**。
///
/// ★ `UserDefaults` は 2 通り試して両方落ちた（2026-08-29 実測）:
///
///   1. `UserDefaults.standard` — サンドボックス下なのに cfprefsd がドメインを
///      コンテナ無しで解決し、`~/Library/Preferences/com.ratrun.sstpclient.plist`
///      へ書こうとして拒否される。ログにそのまま出る:
///        CFPrefsPlistSource<…> (Domain: com.ratrun.sstpclient, …,
///          Container: (null), …): Path not accessible
///   2. `UserDefaults(suiteName: <App Group>)` — プロセスを跨ぐと消える。
///
///   どちらも症状が最悪だった: 書き込みは例外を出さず、**同じプロセス内では読める**
///   （cfprefsd がプロセス内にキャッシュを持つので、書いた直後の読み戻しも成功する）。
///   消えるのはプロセスを跨いだときだけ。しかも初回起動で種を 1 件入れる実装なので、
///   一覧は常に「1 件」に見えて**種が失敗を隠していた**。
///
///   ⇒ cfprefsd に頼らず、コンテナ内のファイルへ自分で書く。App Group コンテナは
///     containermanagerd が明示的に許可している（ログ: "Requestor's signature allows
///     it to access a TCC-protected group container"）。ファイルなら
///     書けたかどうかを**自分で確かめられる**。
@MainActor
final class GroupContainerFileStorage: ProfileStorage {

    static let fileName = "connection-profiles.v1.json"

    private let url: URL?

    /// - Parameter fileName: コンテナ内のファイル名。既定はプロファイル集合。
    ///   資格情報ジャーナル（V3 WP-A）が同じ抽象を別ファイル名で再利用する —
    ///   保存先の性質（3 値の `read()`、temp+atomic rename、読み戻し検証）を
    ///   2 つ目の実装として書き直すと、片方だけ直る形になる。
    init(group: String = ProfileStoreObject.appGroup,
         fileName: String = GroupContainerFileStorage.fileName) {
        self.url = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent(fileName)
    }

    /// Internal seam for real-file tests. Production resolves its App Group above;
    /// no command-line or environment override can redirect the user's store.
    init(testURL: URL) {
        self.url = testURL
    }

    /// 実際の保存先（検証で見たいので公開する）。
    var path: String { url?.path ?? "(コンテナが取れない)" }

    /// Only an actual missing-file error means absence. `fileExists` also returns
    /// false when an ancestor cannot be searched (EACCES), so it cannot distinguish
    /// an empty store from a temporarily inaccessible profile or recovery journal.
    func read() throws -> Data? {
        guard let url else { throw ProfileStorageError.containerUnavailable }
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// temp + atomic rename。半分書けたものを次の起動で読まないため。
    func write(_ data: Data) {
        guard let url else { return }
        try? data.write(to: url, options: [.atomic])
    }
}

/// 保存先そのものが使えないこと（中身の破損ではない）。
enum ProfileStorageError: CaseNamedError, CustomStringConvertible {
    case containerUnavailable

    var caseName: String {
        switch self {
        case .containerUnavailable: return "containerUnavailable"
        }
    }

    var description: String {
        switch self {
        case .containerUnavailable: return "保存先（App Group コンテナ）を解決できません"
        }
    }
}

/// 検証用。実データに触れない。
///
/// ★ 「読めない」を注入できる（V3 WP-B 決定 1）。注入できないと、`load` が
///   読み取り失敗を「初回起動」へ読み替える形に戻っても緑のままになる。
///
/// ★ `writeCount` を持つ理由: 「元ファイルを上書きしていない」をバイト列の比較
///   だけで確かめると、**同じ内容を書き戻す**実装を検出できない（比較は一致する）。
///   書き込みが 1 度も起きていないことを数で固定する。
@MainActor
final class InMemoryProfileStorage: ProfileStorage {

    /// 検証用の読み取り失敗。理由に実パスも中身も載せない。
    struct InjectedReadFailure: Error, CustomStringConvertible {
        var description: String { "注入した読み取り失敗（検証用）" }
    }

    private var data: Data?
    private let failsToRead: Bool
    private(set) var writeCount = 0

    init(_ data: Data? = nil, failsToRead: Bool = false) {
        self.data = data
        self.failsToRead = failsToRead
    }

    func read() throws -> Data? {
        if failsToRead { throw InjectedReadFailure() }
        return data
    }

    func write(_ data: Data) {
        writeCount += 1
        self.data = data
    }
}

private enum ProfileStoreError: Error, CustomStringConvertible {
    case readOnly

    var description: String {
        "保存された接続先を一部読めなかったため、変更を保存できません。元のファイルを保護しています。"
    }
}

@MainActor
final class ProfileStoreObject: ObservableObject {

    /// アプリと拡張が共有する App Group。プロファイルの保存先でもある
    /// （`UserDefaults.standard` はサンドボックスで書けない。上の実測を参照）。
    ///
    /// ★ 値の宣言は `SSTPMacIdentity.AppGroup.identifier` が単一の正。ここは別名にすぎない。
    ///   以前はこの行がリテラルを持っており、拡張側（Info.plist の NEMachServiceName）
    ///   と sstpcred 側にも同じ文字列が散っていた。文字列の多重ミラーはドリフトする。
    static let appGroup = AppGroup.identifier

    /// 初回起動で入れる 1 件。**この 1 件だけは実測済みの endpoint**
    /// （`scripts/live-session.sh` と同じ）。空の一覧から始めると、
    /// 起動直後に「未設定」だけが出て何も試せない。
    static func seed() -> ConnectionProfile? {
        try? ConnectionProfile.make(name: "SoftEther (VPN Azure)",
                                    host: DefaultEndpoint.host,
                                    port: DefaultEndpoint.port,
                                    sni: DefaultEndpoint.host,
                                    username: DefaultEndpoint.user)
    }

    /// ★ 名前が `set` だと、computed property の中で Swift の setter キーワードと
    ///   衝突してパースが壊れる（実測: "expected '{' to start setter definition"）。
    @Published private(set) var profileSet = ProfileSet()
    /// 直近の失敗（保存できなかった・復元できなかった）。**黙って捨てない。**
    @Published private(set) var lastError: String?
    /// 個別プロファイルを落として復元した場合は、元ファイルを上書きしない。
    @Published private(set) var isReadOnly = false
    /// 書き込み後の実状態を読めない。再起動して読み直すまで接続・変更を止める。
    @Published private(set) var hasUnverifiedWrite = false

    private let storage: ProfileStorage
    /// この .app の包み方。**種を入れてよいかを決める**（V3 WP-B 決定 2）。
    private let packaging: AppPackaging
    private var readOnlyMessage = ""

    /// 読めなかった保存に出す理由。read 失敗と decode 失敗で**同じ扱い**にする
    /// （どちらも「元のファイルを保護して上書きしない」が正しい対処）。
    private static let unreadableMessage =
        "保存された接続先を読めませんでした。元のファイルを保護しています。"

    init(storage: ProfileStorage = GroupContainerFileStorage(),
         seedIfEmpty: Bool = true,
         packaging: AppPackaging = AppPackaging.current) {
        self.storage = storage
        self.packaging = packaging
        load(seedIfEmpty: seedIfEmpty)
    }

    /// ★ 種は **sysex 版だけ**に入れる（V3 WP-B 決定 2）。種は `username` を平文で
    ///   持つ旧形式なので、appex 版（App Store）で入れると「平文で保存されている」
    ///   と自分で警告する対象を自分で作ることになる。空の一覧は既定の
    ///   「接続先が登録されていません」表示で足りる。
    private func load(seedIfEmpty: Bool) {
        let stored: Data?
        do {
            stored = try storage.read()
        } catch {
            enterReadOnly(Self.unreadableMessage, detail: ErrorDiagnostics.errorCaseName(error))
            return
        }
        if let data = stored {
            do {
                let result = try ProfileSet.decodeTolerant(data)
                profileSet = result.profileSet
                if result.dropCount > 0 {
                    enterReadOnly("保存された接続先のうち \(result.dropCount) 件を読めませんでした。元のファイルは保護しています。")
                    return
                }
            } catch {
                // ★ 壊れた保存を黙って空にしない。理由を残し、**上書きもしない**
                //   （上書きすると復旧の手がかりが消える）。
                enterReadOnly(Self.unreadableMessage, detail: ErrorDiagnostics.errorCaseName(error))
                profileSet = ProfileSet()
                return
            }
        }
        guard profileSet.profiles.isEmpty, seedIfEmpty, packaging == .sysex,
              let seed = Self.seed() else { return }
        try? profileSet.upsert(seed)
        persist()
    }

    /// read-only へ落ちる唯一の入口。画面向けの理由（`readOnlyMessage`）と
    /// 詳細（`lastError`）を必ず両方埋める。
    private func enterReadOnly(_ message: String, detail: String? = nil) {
        isReadOnly = true
        readOnlyMessage = message
        lastError = detail.map { "\(message): \($0)" } ?? message
    }

    /// 保存し、**書けたことを読み直して確かめる**。
    ///
    /// ★ なぜ読み直すか: `UserDefaults` の書き込みは失敗しても例外を出さず、
    ///   同じプロセス内では読めてしまう。プロセスを跨いだときだけ消える
    ///   （実測で踏んだ。原因は `UserDefaults.standard` がサンドボックスで
    ///   書けないこと）。しかも初回起動の種 1 件が「一覧は 1 件ある」という
    ///   見た目を作るので、**壊れていても気づけない**。
    ///   だから書いた直後に読み戻して、バイト列が一致することを確かめる。
    ///   一致しなければ画面に理由を出す（黙って捨てない）。
    ///
    /// ★ Codex 第三者監査 round 1 指摘 1: 戻り値は「永続化が確認できたか」を
    ///   そのまま表す。以前は `Void` で、`remove(id:)` が読み戻し不一致でも
    ///   `true` を返す（`lastError` に記録するだけ）事故を起こしていた——
    ///   ディスク上にはまだ削除前のプロファイルが残っているのに、呼び出し側は
    ///   「削除できた」と信じて、その資格情報をキーチェーンから消しにいけた。
    ///   `save` / `remove` / `select` は全てこの戻り値で「確認済みの永続化」を
    ///   判定する規律に揃える。
    @discardableResult
    private func persist() -> Bool {
        guard !isReadOnly else { return false }
        do {
            let encoded = try profileSet.encoded()
            storage.write(encoded)
            guard let readBack = try storage.read() else {
                lastError = "接続先を保存できませんでした（書いた直後に読み戻せません）。"
                recoverMemoryAfterFailedWrite()
                return false
            }
            guard readBack == encoded else {
                lastError = "接続先の保存が一致しません（保存先が書き込みを受け付けていません）。"
                recoverMemoryAfterFailedWrite()
                return false
            }
            lastError = nil
            return true
        } catch {
            lastError = "接続先を保存できませんでした: \(error)"
            recoverMemoryAfterFailedWrite()
            return false
        }
    }

    /// 「失敗」でも書き込みは届いているかもしれない。旧値へ無条件に巻き戻さず、
    /// strict に読み直した実状態を採用する。確認不能なら未確定の参照を公開しない。
    private func recoverMemoryAfterFailedWrite() {
        do {
            let actual = try storage.read().map { try ProfileSet.decode($0) } ?? ProfileSet()
            profileSet = actual
            hasUnverifiedWrite = false
            // lastError は維持する。呼び出し側に今回の保存成功とは報告しない。
        } catch {
            hasUnverifiedWrite = true
            profileSet = ProfileSet()
            enterReadOnly("保存結果を確認できないため、接続と変更を停止しています。アプリを再起動して読み直してください。")
        }
    }

    // MARK: - 変更

    /// 追加または更新。検査を通らない値は `ConnectionProfile.make` の側で弾かれる
    /// ので、ここに届くのは妥当な値だけ。
    ///
    /// ★ `remove` / `select` と同じ「確認できた永続化だけを成功として返す」規律。
    ///   戻り値の `true` は `persist()` が**この書き込みの読み戻しを確認できたとき**だけ
    ///   （WP15）。確認できなくても `save` 自体は throw しない
    ///   （`persist()` 内部で `lastError` を残すだけ）。既存の呼び出し側
    ///   （`SessionCoordinator.commitProfile`）は `save` の直後に `lastError` を
    ///   読み、非 nil なら `ProfileCommitFailure.persistedButUnreadable` として
    ///   throw する——`save` の中で throw すると、その具体的なエラー型を
    ///   ここへ持ち込む必要が生じ、呼び出し側の pin
    ///   （`SessionCoordinatorRemovalTests.testCommitProfileThrowsWhenReadBackMismatches`）
    ///   が期待する型と重複する。
    ///
    /// ★ 戻り値が要る理由: `persist()` は成功で `lastError` を消す。連続操作
    ///   （probe の add → select など）で後の成功が前の失敗を消すので、
    ///   `lastError` の後読みだけでは途中の失敗を見落とす。
    @discardableResult
    func save(_ profile: ConnectionProfile) throws -> Bool {
        guard !isReadOnly else {
            lastError = readOnlyMessage
            throw ProfileStoreError.readOnly
        }
        try profileSet.upsert(profile)
        return persist()
    }

    /// 削除できたら true。**read-only では何もせず false**。
    ///
    /// ★ 戻り値が必要な理由: 呼び出し側（`SessionCoordinator`）が結果を見ずに
    ///   「接続先を削除しました」と画面へ出していた。read-only では削除が起きないので、
    ///   **起きていない成功を報告する**形になっていた（ladder は画面に描画される）。
    ///
    /// ★ Codex 第三者監査 round 1 指摘 1: `true` は `persist()` が
    ///   **確認できたとき**だけ返す。以前は `profileSet.remove` の後に
    ///   `persist()` の結果を見ずに常に `true` を返していたので、書いた直後の
    ///   読み戻しが不一致（保存先が書き込みを受け付けていない）でも「削除できた」
    ///   と呼び出し側へ伝えていた。`removeSelectedProfile` はこの戻り値を
    ///   キーチェーンの資格情報削除のゲートに使うので、確認できていない削除を
    ///   `true` にすると、ディスク上にまだ残っているプロファイルの資格情報を
    ///   消しうる。
    @discardableResult
    func remove(id: UUID) -> Bool {
        guard !isReadOnly else {
            lastError = readOnlyMessage
            return false
        }
        profileSet.remove(id: id)
        return persist()
    }

    /// 選択できたら true。実在しない id は `ProfileSet` が拒否し、
    /// read-only では何もせず、どちらも false を返す（選択は動かない）。
    ///
    /// ★ `remove` / `save` と同じ規律: `true` は `persist()` が確認できたとき
    ///   だけ返す（読み戻し不一致を「選択できた」に読み替えない）。
    @discardableResult
    func select(id: UUID) -> Bool {
        guard !isReadOnly else {
            lastError = readOnlyMessage
            return false
        }
        guard profileSet.select(id: id) else { return false }
        return persist()
    }

    var selected: ConnectionProfile? { profileSet.selected }

    /// **永続化済み**のプロファイル（`storage.read()` から復号したもの）。
    ///
    /// ★ V3 WP-A: 資格情報の照合はこれ**だけ**を根拠にする。`profileSet`
    ///   （メモリ上の値）を根拠にすると、ディスクへ届いていない参照切替を
    ///   「公開済み」と読み、生きている旧世代を削除しうる。
    ///
    /// ★ 寛容 decode（`decodeTolerant`）を使わない: 1 件落として残りを返す形だと、
    ///   落ちた 1 件がその世代を参照していても「参照されていない」に見える
    ///   （＝生きている資格情報を孤児と判定する fail-open）。1 件でも読めなければ
    ///   **確認不能として throw** し、照合そのものを止める。
    func persistedProfiles() throws -> [ConnectionProfile] {
        guard let data = try storage.read() else { return [] }
        return try ProfileSet.decode(data).profiles
    }
}
