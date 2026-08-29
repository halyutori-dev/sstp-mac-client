// ProfileStoreObject.swift — 保存された接続先の永続化と、画面への公開。
//
// ★ 分業の理由:
//   値としての性質（検査・選択の整合性・復元時の修復・件数上限）は
//   `SSTPCore.ProfileSet` が持ち、`swift test` で純粋に確かめられる。
//   このファイルは **UserDefaults との往復と ObservableObject 化だけ**を担う。
//   ロジックをここに書くと、UI を立ち上げないと検証できなくなる。
//
// ★ 保存先に**秘密は入らない**。プロファイルは接続名・ホスト・ポート・ユーザー名・
//   認証方式だけを持つ。パスワードは System キーチェーンにしか存在しない。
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

/// 本番の保存先。アプリ自身の `UserDefaults`（サンドボックス内のコンテナ）。
/// 拡張はここを読まない — 拡張が必要な値は `providerConfiguration` で渡す。
@MainActor
final class UserDefaultsProfileStorage: ProfileStorage {
    static let key = "connectionProfiles.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func read() -> Data? { defaults.data(forKey: Self.key) }
    func write(_ data: Data) { defaults.set(data, forKey: Self.key) }
}

/// 検証用。実データに触れない。
@MainActor
final class InMemoryProfileStorage: ProfileStorage {
    private var data: Data?
    init(_ data: Data? = nil) { self.data = data }
    func read() -> Data? { data }
    func write(_ data: Data) { self.data = data }
}

@MainActor
final class ProfileStoreObject: ObservableObject {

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

    private let storage: ProfileStorage

    init(storage: ProfileStorage = UserDefaultsProfileStorage(),
         seedIfEmpty: Bool = true) {
        self.storage = storage
        load(seedIfEmpty: seedIfEmpty)
    }

    private func load(seedIfEmpty: Bool) {
        if let data = storage.read() {
            do {
                profileSet = try ProfileSet.decode(data)
            } catch {
                // ★ 壊れた保存を黙って空にしない。理由を残し、**上書きもしない**
                //   （上書きすると復旧の手がかりが消える）。
                lastError = "保存された接続先を読めませんでした: \(error)"
                profileSet = ProfileSet()
                return
            }
        }
        guard profileSet.profiles.isEmpty, seedIfEmpty, let seed = Self.seed() else { return }
        try? profileSet.upsert(seed)
        persist()
    }

    private func persist() {
        do {
            storage.write(try profileSet.encoded())
            lastError = nil
        } catch {
            lastError = "接続先を保存できませんでした: \(error)"
        }
    }

    // MARK: - 変更

    /// 追加または更新。検査を通らない値は `ConnectionProfile.make` の側で弾かれる
    /// ので、ここに届くのは妥当な値だけ。
    func save(_ profile: ConnectionProfile) throws {
        try profileSet.upsert(profile)
        persist()
    }

    func remove(id: UUID) {
        profileSet.remove(id: id)
        persist()
    }

    /// 選択。実在しない id は `ProfileSet` が拒否する（選択は動かない）。
    func select(id: UUID) {
        guard profileSet.select(id: id) else { return }
        persist()
    }

    var selected: ConnectionProfile? { profileSet.selected }
}
