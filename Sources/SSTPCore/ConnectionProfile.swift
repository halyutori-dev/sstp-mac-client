// ConnectionProfile.swift — 保存する接続先（プロファイル）。
//
// 要件（2026-08-29、利用者）:
//   * ホスト・ポート・ユーザー・認証名を **1 つのプロファイル**として保存する。
//   * 利用者は保存済みの複数の接続先から選んで接続する。
//   * 画面に出すのは Windows の SSTP 設定と同じ **接続名と接続先だけ**。
//     ホストと SNI を両方並べない（どちらか一方）。
//
// ★ ここに**秘密は入らない**。パスワードは root 専用ファイル（sysex）または
//   Data Protection キーチェーン（appex）から接続時に解決し、System キーチェーンは
//   使わない。プロファイルは JSON として保存されるので、秘密を入れたら平文で
//   置くことになる。
//
// ★ `credentialID` を持つ新形式では `username` も保存に載らない（暗号化保存の
//   ペイロード側に入る）。旧形式は `username` を平文で持つので、移行が必要かを
//   `needsCredentialMigration` で導出する。
//
// ★ 検査を通らない値は**作れない**（`make` が唯一の入口で throw する）。
//   「保存できたのに接続できないプロファイル」を作らせないため。押しても
//   何も起きない画面は、このリポジトリで何度も踏んだ黙った失敗の形。

import Foundation

public enum ProfileError: Error, CustomStringConvertible, Equatable {
    case emptyName
    case emptyHost
    case emptyUsername
    case portOutOfRange(Int)
    case tooMany(limit: Int)
    case decode(String)

    public var description: String {
        switch self {
        case .emptyName:            return "接続名を入れてください"
        case .emptyHost:            return "接続先（ホスト名か IP）を入れてください"
        case .emptyUsername:        return "ユーザー名を入れてください"
        case .portOutOfRange(let p): return "ポート \(p) は 1〜65535 の範囲外です"
        case .tooMany(let limit):   return "プロファイルは \(limit) 件までです"
        case .decode(let why):      return "保存された接続先を読めませんでした: \(why)"
        }
    }
}

public struct ConnectionProfile: Codable, Sendable, Equatable, Identifiable {

    /// 既定のポート。`destinationLabel` はこの値のときポートを省く。
    public static let defaultPort = 443

    public let id: UUID
    /// 接続名（画面の 1 列目）。
    public var name: String
    /// 実際に TCP で繋ぐ先。IP リテラルでもよい。
    public var host: String
    public var port: Int
    /// TLS の SNI。空なら `host` を使う。IP を host にしたときだけ意味を持つ。
    public var sni: String
    public var username: String
    /// Non-secret generation identifier. When present, username is memory-only.
    public var credentialID: UUID? = nil
    /// 認証方式。要件どおりプロファイルの一部だが、受理される値は 1 つだけ。
    public var auth: RequestedAuthMethod
    /// 切れたときに自動で張り直すか。**接続先ごとの設定**（利用者の要求）。
    ///
    /// ★ 既定は **false**。既存の利用者の挙動を黙って変えないため。
    ///   旧形式の保存（このキーが無い）から昇格したときも false になる（下の init(from:)）。
    public var autoReconnect: Bool

    /// 明示的なメンバワイズ初期化子。
    /// `init(from:)` を自分で書くと合成のメンバワイズ初期化子が消えるので、必要。
    /// **公開の入口は `make`** — こちらは検査を通さないので internal に留める。
    init(id: UUID, name: String, host: String, port: Int,
         sni: String, username: String, auth: RequestedAuthMethod,
         autoReconnect: Bool) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.sni = sni
        self.username = username
        self.auth = auth
        self.autoReconnect = autoReconnect
    }

    /// ★ 保存形式の昇格。**フィールドを足したときに保存済みのファイルを壊さない。**
    ///
    ///   Swift の合成 `Decodable` は、足したキーが無い JSON を**拒否する**。
    ///   保存済みのファイルは当然そのキーを持たないので、decode が throw し、
    ///   `ProfileSet.decode` が投げ、アプリは一覧を空にする
    ///   = **利用者の保存済み接続先が全部消える**。
    ///   fresh な保存で書いて読むテストでは絶対に捕まらない失敗なので、
    ///   旧形式の実バイト列を置いた昇格テストと対で入れている
    ///   （`ProfileSetTests.testAProfileSavedBeforeTheAutoReconnectFieldExistedStillLoads`）。
    ///
    ///   新しいキーを足すときは**必ずここに `decodeIfPresent` + 既定値**を足すこと。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        sni = try c.decode(String.self, forKey: .sni)
        credentialID = try c.decodeIfPresent(UUID.self, forKey: .credentialID)
        username = credentialID == nil ? try c.decode(String.self, forKey: .username) : ""
        auth = try c.decode(RequestedAuthMethod.self, forKey: .auth)
        // 旧形式にはこのキーが無い。**既定は OFF**（挙動を黙って変えない）。
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, sni, username, auth, autoReconnect, credentialID
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(sni, forKey: .sni)
        try c.encode(auth, forKey: .auth)
        try c.encode(autoReconnect, forKey: .autoReconnect)
        try c.encodeIfPresent(credentialID, forKey: .credentialID)
        if credentialID == nil { try c.encode(username, forKey: .username) }
    }

    /// 唯一の入口。**検査を通った値しか作れない。**
    public static func make(id: UUID = UUID(),
                            name: String,
                            host: String,
                            port: Int,
                            sni: String,
                            username: String,
                            auth: RequestedAuthMethod = .msChapV2,
                            autoReconnect: Bool = false,
                            credentialID: UUID? = nil) throws -> ConnectionProfile {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = sni.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw ProfileError.emptyName }
        guard !h.isEmpty else { throw ProfileError.emptyHost }
        guard !u.isEmpty || credentialID != nil else { throw ProfileError.emptyUsername }
        guard (1...65_535).contains(port) else { throw ProfileError.portOutOfRange(port) }
        var result = ConnectionProfile(id: id, name: n, host: h, port: port,
                                 sni: s, username: u, auth: auth,
                                 autoReconnect: autoReconnect)
        result.credentialID = credentialID
        return result
    }

    /// 保存済みの値を検査し直す（復元経路で使う。手で編集された plist を通さない）。
    public func revalidated() throws -> ConnectionProfile {
        try Self.make(id: id, name: name, host: host, port: port,
                      sni: sni, username: username, auth: auth,
                      autoReconnect: autoReconnect, credentialID: credentialID)
    }

    /// TLS で実際に検証される名前。SNI が空ならホスト名がそれになる。
    public var effectiveSNI: String { sni.isEmpty ? host : sni }

    /// ★ 画面に出す「接続先」— **1 つの文字列**。
    ///
    ///   ホストと SNI を両方並べない（要件）。出すのは
    ///   **TLS で実際に検証される名前**（= `effectiveSNI`）。
    ///   両者が一致する通常の構成ではホスト名そのものになり、IP 直打ち + SNI の
    ///   構成では証明書の名前が出る。人が識別に使うのは常にそちら。
    ///   ポートは既定（443）のときだけ省く。
    public var destinationLabel: String {
        port == Self.defaultPort ? effectiveSNI : "\(effectiveSNI):\(port)"
    }

    /// 認証方式の表示名。
    public var authLabel: String { auth.displayName }

    /// 旧形式（`username` を平文で保存し、暗号化保存への参照を持たない）か。
    ///
    /// ★ 判定をここ 1 箇所に置く理由: 「未移行かどうか」は一覧のバッジ・未移行の
    ///   件数・移行導線が開く「次の 1 件」・診断出力の 4 面が読む。各所で
    ///   `credentialID == nil` と書くと判定が 4 つに増え、片方だけ変えたときに
    ///   「バッジは出ないのに件数には入る」という食い違いが作れる。
    public var needsCredentialMigration: Bool { credentialID == nil }

    /// 資格情報項目（キーチェーン）の account。**新形式は `credentialID`、旧形式は `id`。**
    ///
    /// ★ 保存・削除・案内・旧世代の掃除が同じキーを指す必要がある。各所で
    ///   `credentialID` と `id` の合成を書くと、片方だけ直したときに
    ///   「削除したつもりの項目が残る」食い違いが作れるので、導出はここに 1 つだけ置く
    ///   （`CredentialAccountTests` が `Sources` 全体で直書きを禁じている）。
    public var credentialAccount: UUID {
        Self.credentialAccount(credentialID: credentialID, id: id)
    }

    /// プロファイルそのものを持たない呼び出し側（`TunnelController.Endpoint`）向けの同じ導出。
    public static func credentialAccount(credentialID: UUID?, id: UUID) -> UUID {
        credentialID ?? id
    }
}

/// 保存された接続先の集合と、いま選ばれているもの。
///
/// ★ 不変条件: **`selectedID` は必ず実在するプロファイルを指す（または nil）。**
///   dangling な選択を許すと、「接続」が宛先の無い接続を試み、画面は理由も出さずに
///   未接続へ戻る。だから追加・削除・復元のすべての経路でここを閉じる。
public struct ProfileSet: Codable, Sendable, Equatable {

    /// 個別プロファイルの復元に失敗した件数を、復元できた集合と一緒に返す。
    ///
    /// 1 件の破損で全件を失わないための結果型。ただし `dropCount > 0` の
    /// ときは保存側が read-only になり、欠損を含む元ファイルを上書きしない。
    public struct DecodeResult: Sendable, Equatable {
        public let profileSet: ProfileSet
        public let dropCount: Int

        public init(profileSet: ProfileSet, dropCount: Int) {
            self.profileSet = profileSet
            self.dropCount = dropCount
        }
    }

    /// 件数の上限。保存データは手で編集されうるので parse 側でも拒否する。
    public static let maxProfiles = 64

    public var profiles: [ConnectionProfile]
    public var selectedID: UUID?

    public init(profiles: [ConnectionProfile] = [], selectedID: UUID? = nil) {
        self.profiles = profiles
        self.selectedID = selectedID
    }

    public var selected: ConnectionProfile? {
        guard let selectedID else { return nil }
        return profiles.first { $0.id == selectedID }
    }

    /// 未移行（平文 username のまま）のプロファイル。**保存順を保つ**。
    /// 順序が安定していないと、移行導線の「次の 1 件」が同じ操作で違う
    /// プロファイルを開く。
    public var profilesNeedingCredentialMigration: [ConnectionProfile] {
        profiles.filter(\.needsCredentialMigration)
    }

    /// 画面に出す「未移行 N 件」の N。
    public var credentialMigrationCount: Int { profilesNeedingCredentialMigration.count }

    /// 移行導線が選んで開く「次の 1 件」。件数と同じ集合から取る
    /// （別々に導出すると、件数と対象が食い違う）。
    public var nextProfileNeedingCredentialMigration: ConnectionProfile? {
        profilesNeedingCredentialMigration.first
    }

    /// 追加または更新。id が一致するものがあれば**その場で置き換える**
    /// （更新を追加として扱うと同じ接続先が 2 つ並ぶ）。
    public mutating func upsert(_ profile: ConnectionProfile) throws {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            guard profiles.count < Self.maxProfiles else {
                throw ProfileError.tooMany(limit: Self.maxProfiles)
            }
            profiles.append(profile)
        }
        // 1 件目は自動的に選択する（1 件あるのに「未設定」と出さない）。
        // 2 件目以降では利用者の選択を動かさない。
        if selected == nil { selectedID = profiles.first?.id }
    }

    /// 削除。選択されていたものを消したら、**残っているものへ選択を移す**。
    public mutating func remove(id: UUID) {
        profiles.removeAll { $0.id == id }
        if selected == nil { selectedID = profiles.first?.id }
    }

    /// 選択。実在しない id は**拒否**して選択を動かさない（false を返す）。
    public mutating func select(id: UUID) -> Bool {
        guard profiles.contains(where: { $0.id == id }) else { return false }
        selectedID = id
        return true
    }

    // MARK: - 保存と復元

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// 復元。**壊れた保存データを黙って空集合にしない**（throw する）。
    /// 選択が実在しない id を指していたら、そこだけ修復して残りは通す。
    public static func decode(_ data: Data) throws -> ProfileSet {
        guard !data.isEmpty else { throw ProfileError.decode("空のデータ") }
        let raw: ProfileSet
        do {
            raw = try JSONDecoder().decode(ProfileSet.self, from: data)
        } catch {
            throw ProfileError.decode("\(error)")
        }
        guard raw.profiles.count <= maxProfiles else {
            throw ProfileError.tooMany(limit: maxProfiles)
        }
        var set = ProfileSet(profiles: try raw.profiles.map { try $0.revalidated() },
                             selectedID: raw.selectedID)
        // dangling な選択の修復。ここを通さないと、起動直後に宛先の無い接続を試す。
        if set.selected == nil { set.selectedID = set.profiles.first?.id }
        return set
    }

    /// 復元できるプロファイルは残し、個別に壊れたものだけを落とす復元経路。
    ///
    /// トップレベルの構造（`profiles` が無い、配列でない、件数超過など）は
    /// 保存全体の破損なので throw する。一方、配列内の 1 件が壊れていても
    /// 残りは返し、`dropCount` で保存側に通知する。保存側はこの値が 0 でない
    /// 限り read-only として、元のバイト列を変更しない。
    public static func decodeTolerant(_ data: Data) throws -> DecodeResult {
        guard !data.isEmpty else { throw ProfileError.decode("空のデータ") }

        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ProfileError.decode("\(error)")
        }
        guard let root = object as? [String: Any] else {
            throw ProfileError.decode("保存形式がオブジェクトではありません")
        }
        guard let rawProfiles = root["profiles"] as? [Any] else {
            throw ProfileError.decode("profiles が配列ではありません")
        }
        guard rawProfiles.count <= maxProfiles else {
            throw ProfileError.tooMany(limit: maxProfiles)
        }

        var profiles: [ConnectionProfile] = []
        profiles.reserveCapacity(rawProfiles.count)
        var dropCount = 0
        for rawProfile in rawProfiles {
            do {
                let profileData = try JSONSerialization.data(withJSONObject: rawProfile,
                                                               options: [.sortedKeys])
                let profile = try JSONDecoder().decode(ConnectionProfile.self, from: profileData)
                profiles.append(try profile.revalidated())
            } catch {
                dropCount += 1
            }
        }

        let selectedID: UUID?
        switch root["selectedID"] {
        case nil, is NSNull:
            selectedID = nil
        case let value as String:
            guard let id = UUID(uuidString: value) else {
                throw ProfileError.decode("selectedID が UUID ではありません")
            }
            selectedID = id
        default:
            throw ProfileError.decode("selectedID の形式が不正です")
        }

        var set = ProfileSet(profiles: profiles, selectedID: selectedID)
        // dangling な選択の修復。ここを通さないと、起動直後に宛先の無い接続を試す。
        if set.selected == nil { set.selectedID = set.profiles.first?.id }
        return DecodeResult(profileSet: set, dropCount: dropCount)
    }
}
