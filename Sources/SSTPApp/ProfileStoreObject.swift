// ProfileStoreObject.swift — 保存された接続先の永続化と、画面への公開。
//
// ★ 分業の理由:
//   値としての性質（検査・選択の整合性・復元時の修復・件数上限）は
//   `SSTPCore.ProfileSet` が持ち、`swift test` で純粋に確かめられる。
//   このファイルは **UserDefaults との往復と ObservableObject 化だけ**を担う。
//   ロジックをここに書くと、UI を立ち上げないと検証できなくなる。
//
// ★ 保存先に**秘密は入らない**。プロファイルは接続名・ホスト・ポート・ユーザー名・
//   認証方式だけを持つ。パスワードは root-file または login キーチェーンから
//   接続時に解決し、System キーチェーンは使わない。
//
// ★ 保存を注入可能にしてある理由: CLI のプローブ（`--ui-walk`）が実行されるたびに
//   利用者の実データを書き換えたら、検証が本番状態を汚す。プローブは
//   `InMemoryProfileStorage` を渡す。

import Foundation
import SSTPCore

/// プロファイル集合の保存先。**読めない/壊れている**と**空**を区別できる形にする
/// （区別できないと、壊れた保存を「初回起動」と誤認して黙って上書きする）。
@MainActor
protocol ProfileStorage: AnyObject {
    func read() -> Data?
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

    init(group: String = ProfileStoreObject.appGroup) {
        self.url = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent(Self.fileName)
    }

    /// 実際の保存先（検証で見たいので公開する）。
    var path: String { url?.path ?? "(コンテナが取れない)" }

    func read() -> Data? {
        guard let url else { return nil }
        return try? Data(contentsOf: url)
    }

    /// temp + atomic rename。半分書けたものを次の起動で読まないため。
    func write(_ data: Data) {
        guard let url else { return }
        try? data.write(to: url, options: [.atomic])
    }
}

/// 検証用。実データに触れない。
@MainActor
final class InMemoryProfileStorage: ProfileStorage {
    private var data: Data?
    init(_ data: Data? = nil) { self.data = data }
    func read() -> Data? { data }
    func write(_ data: Data) { self.data = data }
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
    /// ★ 値の宣言は `SSTPCore.AppGroup.identifier` が単一の正。ここは別名にすぎない。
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

    private let storage: ProfileStorage
    private var readOnlyMessage = ""

    init(storage: ProfileStorage = GroupContainerFileStorage(),
         seedIfEmpty: Bool = true) {
        self.storage = storage
        load(seedIfEmpty: seedIfEmpty)
    }

    private func load(seedIfEmpty: Bool) {
        if let data = storage.read() {
            do {
                let result = try ProfileSet.decodeTolerant(data)
                profileSet = result.profileSet
                if result.dropCount > 0 {
                    isReadOnly = true
                    readOnlyMessage = "保存された接続先のうち \(result.dropCount) 件を読めませんでした。元のファイルは保護しています。"
                    lastError = readOnlyMessage
                    return
                }
            } catch {
                // ★ 壊れた保存を黙って空にしない。理由を残し、**上書きもしない**
                //   （上書きすると復旧の手がかりが消える）。
                isReadOnly = true
                readOnlyMessage = "保存された接続先を読めませんでした。元のファイルを保護しています。"
                lastError = "\(readOnlyMessage): \(error)"
                profileSet = ProfileSet()
                return
            }
        }
        guard profileSet.profiles.isEmpty, seedIfEmpty, let seed = Self.seed() else { return }
        try? profileSet.upsert(seed)
        persist()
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
    private func persist() {
        guard !isReadOnly else { return }
        do {
            let encoded = try profileSet.encoded()
            storage.write(encoded)
            guard let readBack = storage.read() else {
                lastError = "接続先を保存できませんでした（書いた直後に読み戻せません）。"
                return
            }
            guard readBack == encoded else {
                lastError = "接続先の保存が一致しません（保存先が書き込みを受け付けていません）。"
                return
            }
            lastError = nil
        } catch {
            lastError = "接続先を保存できませんでした: \(error)"
        }
    }

    // MARK: - 変更

    /// 追加または更新。検査を通らない値は `ConnectionProfile.make` の側で弾かれる
    /// ので、ここに届くのは妥当な値だけ。
    func save(_ profile: ConnectionProfile) throws {
        guard !isReadOnly else {
            lastError = readOnlyMessage
            throw ProfileStoreError.readOnly
        }
        try profileSet.upsert(profile)
        persist()
    }

    /// 削除できたら true。**read-only では何もせず false**。
    ///
    /// ★ 戻り値が必要な理由: 呼び出し側（`SessionCoordinator`）が結果を見ずに
    ///   「接続先を削除しました」と画面へ出していた。read-only では削除が起きないので、
    ///   **起きていない成功を報告する**形になっていた（ladder は画面に描画される）。
    @discardableResult
    func remove(id: UUID) -> Bool {
        guard !isReadOnly else {
            lastError = readOnlyMessage
            return false
        }
        profileSet.remove(id: id)
        persist()
        return true
    }

    /// 選択できたら true。実在しない id は `ProfileSet` が拒否し、
    /// read-only では何もせず、どちらも false を返す（選択は動かない）。
    @discardableResult
    func select(id: UUID) -> Bool {
        guard !isReadOnly else {
            lastError = readOnlyMessage
            return false
        }
        guard profileSet.select(id: id) else { return false }
        persist()
        return true
    }

    var selected: ConnectionProfile? { profileSet.selected }
}
