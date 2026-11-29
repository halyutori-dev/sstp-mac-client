// CredentialJournal.swift — 障害後の永続的な復旧と孤児回収（V3 WP-A）。
//
// ★ 何を直すのか（docs/appstore-credential-implementation.md「未完了」）:
//   `CredentialGenerationTransaction` は正常順序（prepare → publish → retireOld）を
//   守るが、**失敗した後に何も残らない**。
//     * `publicationUncertain`（参照切替の読み戻し不一致）の後、再起動をまたいで
//       「実際にどちらの世代が永続化されたか」を照合する経路が無い。
//     * `retirementFailed` の後、旧世代の ID を残して削除を再試行する経路が無い。
//     * prepare 途中・publish 前に落ちると、どの profile からも参照されない項目
//       （孤児）がキーチェーンに残り、**誰も気づけない**。
//   「両方を保持してエラーを表示する」は、その画面を閉じた瞬間に消える。
//   ⇒ 進行中の世代交代を**ディスクへ**記録し、起動時と各コミット後に照合する。
//
// ★ ジャーナルに入れてよいもの: profile の id、世代（credentialID）、旧世代の id、
//   状態、更新時刻。**入れてはならないもの: パスワード・ユーザーID**。
//   ジャーナルは App Group コンテナの平文 JSON なので、秘密を入れたら
//   「プロファイル JSON から username を外した」対処をジャーナルで台無しにする
//   （`CredentialJournalTests` が JSON のキー集合を固定している）。
//
// ★ 削除の規律（この WP の一番重要な性質）:
//   「成否不明」を推測で削除しない。削除のアクションを出すのは
//     (1) 永続化済みの参照（`ProfileStorage` から読み直した `ProfileSet`）で
//         不一致を**再確認**できたとき、かつ
//     (2) 利用者が GUI の削除ボタンを押したとき
//   の 2 条件がそろったときだけ。`credentialExists` の throw は
//   「確認不能」であって「不在」ではない（fail-closed）。

import Foundation
import SSTPCore

// MARK: - 状態

/// 世代交代のどこまで進んだか。**`retired` という状態は持たない** —
/// 旧世代の削除まで終わった項目は「エントリを消す」ことで表す
/// （残せば「もう何もすることがない行」を画面に描き続けることになる）。
enum CredentialJournalState: String, Codable, Sendable, CaseIterable {
    /// 新世代をキーチェーンへ作る**前**。ここで落ちると項目は無いか、壊れている。
    case preparing
    /// 新世代を作り、読み戻しまで済んだ。まだプロファイルは旧世代を指している。
    case prepared
    /// プロファイルの参照切替（`onCommit`）が成功した。
    case published
    /// 参照切替の成否が**不明**（書き込みがディスクへ届いてから読み戻しが失敗した
    /// 可能性がある）。両世代を残したまま照合に回す。
    case publicationUncertain
    /// 新世代は公開できたが、旧世代を消せたか確認できなかった。
    case retireFailed
    /// どの永続化済みプロファイルからも参照されていない疑い。
    /// **自動削除の対象にしない**（利用者操作だけが削除する）。
    case orphanSuspected

    /// 画面に出す状態名。**どの状態にも必ず文がある**
    /// （文の無い状態は「何も起きていない」と読まれる）。
    var displayName: String {
        switch self {
        case .preparing:            return "作成中"
        case .prepared:             return "作成済み（参照切替前）"
        case .published:            return "公開済み（旧世代の削除待ち）"
        case .publicationUncertain: return "参照切替の成否が不明"
        case .retireFailed:         return "旧世代の削除に失敗"
        case .orphanSuspected:      return "参照されていない疑い"
        }
    }

    /// 利用者が次に何をすればよいか。
    var explanation: String {
        switch self {
        case .preparing, .prepared:
            return "保存の途中で中断した可能性があります。「再処理」で照合してください。"
        case .published:
            return "旧世代の削除がまだ済んでいません。「再処理」で削除を試します。"
        case .publicationUncertain:
            return "どちらの世代が保存されたか不明です。「再処理」で保存済みの設定と照合します。"
        case .retireFailed:
            return "旧世代の資格情報が残っています。「再処理」で削除を試します。"
        case .orphanSuspected:
            return "どの接続先からも参照されていない資格情報です。内容を確認して削除できます。"
        }
    }
}

/// 状態が `from` から `to` へ変わる 1 本の辺。`from == nil` は「エントリが無かった」
/// （新しく作られる）。自己ループ（同じ状態への再記録）は遷移ではないので持たない。
struct CredentialJournalTransition: Hashable, Sendable {
    var from: CredentialJournalState?
    var to: CredentialJournalState

    init(_ from: CredentialJournalState?, _ to: CredentialJournalState) {
        self.from = from
        self.to = to
    }
}

extension CredentialJournalState {

    /// いまのコードが**実際に取る**状態遷移（計画 B WP17）。
    ///
    /// ★ これは**記述**であって強制ではない。`CredentialJournalStore.record` は任意の
    ///   状態から任意の状態への書き換えを受け付け、既存エントリでは旧世代の値を残したまま
    ///   状態だけを上書きする（そのため `retireFailed → orphanSuspected` のような辺も
    ///   `SessionCoordinator.removeSelectedProfile` から到達する。このとき旧世代の値は
    ///   残るので、後の照合が旧世代を追跡し続けられる）。計画 C C2（§5 S7）は辺を
    ///   塞がず、旧世代を忘れる経路と `retireFailed` の上書きだけを直した。
    ///   `CredentialJournalTests` の表テストが、実経路で観測した辺とこの集合の一致を見る
    ///   （辺が増減すると、どの辺かを名指しして赤になる）。
    ///
    /// ★ `updatedAt` の非対称: `record` は毎回 `updatedAt` を更新するが、`CredentialReconciler`
    ///   の昇格（`published` / `orphanSuspected` への書き換え）と
    ///   `CredentialIntegrityModel.reconcile` の `retireFailed` への書き換えは更新しない。
    ///   同じ辺でも、どの経路で通ったかで `updatedAt` が変わるかどうかが違う。
    ///
    /// 辺の根拠（経路ごと）:
    ///   * `JournaledSecureCommit.run`: 新規 `preparing`、`preparing → prepared`、
    ///     `prepared → published`、`prepared → publicationUncertain`、
    ///     `published → retireFailed`、破棄を確認できない失敗の `preparing → orphanSuspected`。
    ///     `prepared` / `published` の記録だけが失敗した縮退（記録失敗は黙って続行する）では、
    ///     `preparing` から直接 `published` / `publicationUncertain` / `retireFailed` へ、
    ///     `prepared` から `retireFailed` へ進む。
    ///   * `CredentialReconciler.reconcile`: 参照ありで項目も実在し旧世代を消す段と、
    ///     参照ありで項目が無い段は、どちらも `retireFailed` 以外を `published` に昇格する
    ///     （計画 C C2 で後者の `retireFailed → published` を消した）。
    ///     参照されていなくて項目が実在する段は、どの状態からも `orphanSuspected` にする。
    ///     参照も項目も無くて記録を消す段は、旧世代がまだ誰からも参照されていなければ
    ///     旧世代を新規の `orphanSuspected` として残す（`nil → orphanSuspected`）。
    ///   * `CredentialIntegrityModel.reconcile`: 旧世代の削除に失敗した `published` を
    ///     `retireFailed` に書き換える。
    ///   * `CredentialIntegrityModel.deleteOrphan`: 孤児を消したあと、まだ誰からも
    ///     参照されていない旧世代を新規の `orphanSuspected` として残す（`nil → orphanSuspected`）。
    ///   * `SessionCoordinator.removeSelectedProfile`: 削除前の記録で、エントリが無ければ
    ///     新規に、あれば**どの状態からでも** `orphanSuspected` へ重ねる。
    static let transitionsInUse: Set<CredentialJournalTransition> = [
        // 新規エントリ（`nil → orphanSuspected` は削除前の記録・照合の旧世代の付け替え・
        // 孤児削除後の旧世代の付け替えのいずれでも通る）
        CredentialJournalTransition(nil, .preparing),
        CredentialJournalTransition(nil, .orphanSuspected),
        // 保存の正常な進行
        CredentialJournalTransition(.preparing, .prepared),
        CredentialJournalTransition(.prepared, .published),
        CredentialJournalTransition(.prepared, .publicationUncertain),
        CredentialJournalTransition(.published, .retireFailed),
        // 記録失敗の縮退（record(prepared) / record(published) が書けなかったとき）
        // ※ preparing → published は照合の昇格（次の節）でも通る。集合なので 1 本だけ書く。
        CredentialJournalTransition(.preparing, .published),
        CredentialJournalTransition(.preparing, .publicationUncertain),
        CredentialJournalTransition(.preparing, .retireFailed),
        CredentialJournalTransition(.prepared, .retireFailed),
        // 照合による昇格（updatedAt を更新しない）
        CredentialJournalTransition(.prepared, .published),
        CredentialJournalTransition(.publicationUncertain, .published),
        CredentialJournalTransition(.orphanSuspected, .published),
        // 参照されていない疑い（照合・保存失敗・削除前の記録のいずれでも）
        CredentialJournalTransition(.preparing, .orphanSuspected),
        CredentialJournalTransition(.prepared, .orphanSuspected),
        CredentialJournalTransition(.published, .orphanSuspected),
        CredentialJournalTransition(.publicationUncertain, .orphanSuspected),
        CredentialJournalTransition(.retireFailed, .orphanSuspected),
    ]
}

// MARK: - エントリとジャーナル

/// 進行中（または失敗して残った）世代交代 1 件。**秘密もユーザーIDも持たない。**
///
/// ★ フィールドを足すときは `ConnectionProfile` と同じ規律に従う:
///   合成 `Decodable` は足したキーが無い JSON を**拒否する**ので、既存の
///   ジャーナルが decode に失敗して read-only へ落ちる（＝進行中の世代交代の
///   記録が読めなくなり、復旧できない）。新しいキーは `init(from:)` を書いて
///   `decodeIfPresent` + 既定値にし、旧形式の実バイト列で昇格テストを書くこと。
struct CredentialJournalEntry: Codable, Sendable, Equatable, Identifiable {

    /// どのプロファイルの世代交代か。
    var profileID: UUID
    /// 新しい世代（キーチェーン項目の account）。
    var generation: UUID
    /// 置き換えられる旧世代。**`nil` は「消すべき旧世代が無い」**（新規プロファイル）。
    ///
    /// ★ 値は最初の記録（`preparing`）で確定する。`SecureProfileCommit` が
    ///   実際に retire する式（`isNew ? nil : profile.credentialAccount`）と
    ///   同じ値をそのまま持つ — 照合のときに再導出すると、導出式が 2 つに増える。
    var previousGeneration: UUID?
    var state: CredentialJournalState
    var updatedAt: Date

    /// `ForEach` の識別子。profile と世代の対で一意。
    var id: String { "\(profileID.uuidString)+\(generation.uuidString)" }
}

enum CredentialJournalError: CaseNamedError, CustomStringConvertible, Equatable {
    /// 読めない（あるか無いかも決まらない）。
    case unreadable(String)
    /// 壊れているので**上書きしない**。
    case readOnly
    /// 書いた直後の読み戻しが一致しない（保存先が書き込みを受け付けていない）。
    case writeNotVerified
    case tooManyEntries(limit: Int)
    case unsupportedVersion(Int)

    var caseName: String {
        switch self {
        case .unreadable:         return "unreadable"
        case .readOnly:           return "readOnly"
        case .writeNotVerified:   return "writeNotVerified"
        case .tooManyEntries:     return "tooManyEntries"
        case .unsupportedVersion: return "unsupportedVersion"
        }
    }

    var description: String {
        switch self {
        case .unreadable(let why):   return "資格情報ジャーナルを読めません: \(why)"
        case .readOnly:              return "資格情報ジャーナルが壊れているため、記録できません"
        case .writeNotVerified:      return "資格情報ジャーナルを書いた直後の読み戻しが一致しません"
        case .tooManyEntries(let l): return "資格情報ジャーナルの上限 \(l) 件を超えました"
        case .unsupportedVersion(let v): return "資格情報ジャーナルの版 \(v) を読めません"
        }
    }
}

struct CredentialJournal: Codable, Sendable, Equatable {

    /// 書き出す版。**読めない版は上書きしない**（新しいアプリが書いた記録を
    /// 古いアプリが消すと、復旧の手がかりが消える）。
    static let currentVersion = 1
    /// 件数の上限。手で編集されうるファイルなので parse 側でも拒否する。
    static let maxEntries = 256

    var version: Int
    var entries: [CredentialJournalEntry]

    init(version: Int = CredentialJournal.currentVersion,
         entries: [CredentialJournalEntry] = []) {
        self.version = version
        self.entries = entries
    }

    func entry(profile: UUID, generation: UUID) -> CredentialJournalEntry? {
        entries.first { $0.profileID == profile && $0.generation == generation }
    }

    mutating func upsert(_ entry: CredentialJournalEntry) {
        if let index = entries.firstIndex(where: {
            $0.profileID == entry.profileID && $0.generation == entry.generation
        }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
    }

    mutating func forget(profile: UUID, generation: UUID) {
        entries.removeAll { $0.profileID == profile && $0.generation == generation }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> CredentialJournal {
        guard !data.isEmpty else { throw CredentialJournalError.unreadable("空のデータ") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let raw: CredentialJournal
        do {
            raw = try decoder.decode(CredentialJournal.self, from: data)
        } catch {
            throw CredentialJournalError.unreadable(ErrorDiagnostics.errorCaseName(error))
        }
        guard raw.version <= currentVersion else {
            throw CredentialJournalError.unsupportedVersion(raw.version)
        }
        guard raw.entries.count <= maxEntries else {
            throw CredentialJournalError.tooManyEntries(limit: maxEntries)
        }
        return raw
    }
}

// MARK: - 照合（純粋関数）

/// ジャーナル + **永続化済み** ProfileSet + キーチェーンの存在確認から、
/// 「次にすべきこと」と「次のジャーナル」を決める。**副作用は一切持たない。**
///
/// ★ `persistedProfiles` は `ProfileStorage.read()` から復号したもの**だけ**を渡す。
///   メモリ上の `profileSet` を渡すと、ディスクへ届いていない参照を根拠に
///   資格情報を削除しうる（それがまさに直したい壊れ方）。
enum CredentialReconciler {

    enum Action: Equatable {
        /// 旧世代 `old` を削除する。`generation` はエントリの鍵（新世代）。
        case retireOldGeneration(profileID: UUID, generation: UUID, old: UUID)
        /// 参照先の項目が無い。**再入力が必要**（削除はしない）。
        case requireReentry(profileID: UUID, generation: UUID)
        /// 存在確認そのものが失敗した。状態は変えない（推測で削除しない）。
        case unverifiable(profileID: UUID, generation: UUID)
    }

    struct Outcome: Equatable {
        var actions: [Action]
        var journal: CredentialJournal
    }

    /// 利用者が押した「削除」への回答。**削除は再確認できたときだけ。**
    enum OrphanDeletionDecision: Equatable {
        case delete(generation: UUID)
        case refuse(reason: String)
    }

    static let refuseStillReferenced =
        "この資格情報は保存された接続先から参照されています。削除しません。"
    static let refuseNotOrphan =
        "この項目は「参照されていない疑い」ではありません。削除しません。"

    /// - Parameters:
    ///   - journal: ディスクから読んだジャーナル。
    ///   - persistedProfiles: **永続化済み**のプロファイル（`ProfileStorage.read()` 由来）。
    ///   - exists: キーチェーンに項目があるか。**確認できなければ throw する**
    ///     （`credentialExists`。`hasCredential` の `try?` を渡してはならない）。
    static func reconcile(journal: CredentialJournal,
                          persistedProfiles: [ConnectionProfile],
                          exists: (UUID) throws -> Bool) -> Outcome {
        var actions: [Action] = []
        var next = CredentialJournal(version: CredentialJournal.currentVersion, entries: [])

        for entry in journal.entries {
            // 「この profile が、この世代を指している」— 永続化済みの事実だけを見る。
            let referenced = persistedProfiles.contains {
                $0.id == entry.profileID && $0.credentialAccount == entry.generation
            }

            // ★ 存在確認は状態を変える**前**に行う。確認不能（throw）は「不在」では
            //   ないので、状態を一切変えずに「確認できませんでした」として返す。
            let present: Bool
            do {
                present = try exists(entry.generation)
            } catch {
                actions.append(.unverifiable(profileID: entry.profileID,
                                             generation: entry.generation))
                next.entries.append(entry)
                continue
            }

            guard referenced else {
                guard present else {
                    // キーチェーンにも項目が無く、どの永続化済み参照も指していない。
                    // この世代について残っているものが**何も無い**ので記録を消す（消す
                    // 対象が無いので破壊的ではない）。残すと、押しても何も消えない行が
                    // 永久に居座る。
                    // ★ 計画 C C2（§5 S7）: ただし旧世代はまだ消せていないかもしれない。
                    //   記録ごと忘れると、誰も知らない項目がキーチェーンに残る。
                    //   `successorTrackingPreviousGeneration` が旧世代を孤児の疑いとして残す。
                    if let successor = successorTrackingPreviousGeneration(
                        of: entry, in: journal, persistedProfiles: persistedProfiles),
                       next.entry(profile: successor.profileID,
                                  generation: successor.generation) == nil {
                        next.entries.append(successor)
                    }
                    continue
                }
                // 永続化済みの参照がこの世代を指していない（別世代を指す / profile 不在）。
                // **自動削除しない** — 削除は利用者操作だけが起こす（`confirmOrphanDeletion`）。
                var orphan = entry
                orphan.state = .orphanSuspected
                next.entries.append(orphan)
                continue
            }

            guard present else {
                // 参照はあるのに項目が無い = この接続先では認証できない。
                // ★ 旧世代の削除アクションは出さない。不整合な状態で不可逆な操作を
                //   重ねると、残っているかもしれない復旧材料まで失う。
                var broken = entry
                // 参照切替そのものは起きている。ただし `retireFailed` は**そのまま残す**
                // （下の昇格と同じ規則。計画 C C2 / §5 S7 で揃えた）。
                if broken.state != .retireFailed { broken.state = .published }
                next.entries.append(broken)
                actions.append(.requireReentry(profileID: entry.profileID,
                                               generation: entry.generation))
                continue
            }

            guard let old = entry.previousGeneration else {
                // 消すべき旧世代が無い（新規プロファイル）。整合しているので
                // 記録を残さない — 残すと「することの無い行」が画面に居座る。
                continue
            }

            // ★ 旧世代が**別の**永続化済みプロファイルから参照されているなら削除しない
            //   （その接続先の生きている資格情報を消すことになる）。孤児は残らない
            //   ので記録も残さない。`confirmOrphanDeletion` と同じ判定を、自動経路
            //   にも置く — 片方だけ守ると、もう片方から同じ事故が起きる。
            guard !persistedProfiles.contains(where: { $0.credentialAccount == old }) else {
                continue
            }

            var promoted = entry
            // `retireFailed` は**そのまま残す**。「削除できていない」という事実を
            // `published` で上書きしない。
            if promoted.state != .retireFailed { promoted.state = .published }
            next.entries.append(promoted)
            actions.append(.retireOldGeneration(profileID: entry.profileID,
                                                generation: entry.generation, old: old))
        }
        return Outcome(actions: actions, journal: next)
    }

    /// 記録 `entry` を消すとき、その旧世代を追跡し続けるための後継エントリ。
    /// 旧世代が無い・旧世代が新世代と同じ（壊れた記録。`deleteOrphan` は記録を消してから
    /// これを呼ぶので、いま消した項目を追跡し直してしまう）・永続化済みのどれかが参照して
    /// いる（生きている）・`journal` が既に旧世代のエントリを持つ（そちらが旧世代を
    /// 受け持つ）ときは `nil`。
    ///
    /// ★ 計画 C C2（§5 S7）。照合の drop と利用者操作の削除（`deleteOrphan`）の
    ///   両方がこれを使う — 判定を 2 か所に書くと片方だけ直る形になる。
    ///   旧世代は**自動削除しない**（新世代が参照されていないので、削除の根拠が無い）。
    ///   孤児の疑いとして残し、削除は利用者操作だけが起こす。項目がもう無ければ、
    ///   次の照合で「参照も項目も無い」として記録が消える。
    static func successorTrackingPreviousGeneration(
        of entry: CredentialJournalEntry,
        in journal: CredentialJournal,
        persistedProfiles: [ConnectionProfile]) -> CredentialJournalEntry? {
        guard let old = entry.previousGeneration,
              old != entry.generation,
              !persistedProfiles.contains(where: { $0.credentialAccount == old }),
              journal.entry(profile: entry.profileID, generation: old) == nil
        else { return nil }
        return CredentialJournalEntry(profileID: entry.profileID, generation: old,
                                      previousGeneration: nil, state: .orphanSuspected,
                                      updatedAt: entry.updatedAt)
    }

    /// 利用者が「削除」を押したときの再確認。
    ///
    /// ★ `profileID` が一致するかではなく、**どの永続化済みプロファイルからも
    ///   参照されていない**ことを確かめる。参照の付け替え後に、生きている項目を
    ///   「別の profile の孤児」として消せてしまう穴を塞ぐ。
    static func confirmOrphanDeletion(entry: CredentialJournalEntry,
                                      persistedProfiles: [ConnectionProfile])
        -> OrphanDeletionDecision {
        guard entry.state == .orphanSuspected else { return .refuse(reason: refuseNotOrphan) }
        guard !persistedProfiles.contains(where: { $0.credentialAccount == entry.generation }) else {
            return .refuse(reason: refuseStillReferenced)
        }
        return .delete(generation: entry.generation)
    }
}

// MARK: - 保存（ProfileStorage の抽象をそのまま再利用する）

/// ジャーナルの保存先。`ProfileStoreObject` と**同じ 3 値の `read()`**
/// （あり / 無い / 読めない）を使う。「読めない」を「無い」と読み替えると、
/// 進行中の世代交代の記録を黙って空にして上書きする。
@MainActor
final class CredentialJournalStore {

    static let fileName = "credential-journal.v1.json"

    private let storage: ProfileStorage
    private let now: () -> Date

    private(set) var journal = CredentialJournal()
    /// 読めない / 壊れている。**元のファイルを上書きしない。**
    private(set) var isReadOnly = false
    private(set) var lastError: String?

    init(storage: ProfileStorage
            = GroupContainerFileStorage(fileName: CredentialJournalStore.fileName),
         now: @escaping () -> Date = Date.init) {
        self.storage = storage
        self.now = now
        load()
    }

    private func load() {
        let stored: Data?
        do {
            stored = try storage.read()
        } catch {
            enterReadOnly("資格情報ジャーナルを読めませんでした",
                         detail: ErrorDiagnostics.errorCaseName(error))
            return
        }
        // 不在は初回。空のジャーナルで始める（read-only にはしない）。
        guard let data = stored else { return }
        do {
            journal = try CredentialJournal.decode(data)
        } catch {
            enterReadOnly("資格情報ジャーナルが壊れています",
                         detail: ErrorDiagnostics.errorCaseName(error))
        }
    }

    private func enterReadOnly(_ message: String, detail: String) {
        isReadOnly = true
        lastError = "\(message): \(detail)。元のファイルは保護しています。"
        // 壊れた中身を「エントリ 0 件」として扱うが、**書き戻さない**。
        journal = CredentialJournal()
    }

    /// 書いて、**読み戻して一致を確かめる**。失敗は throw（fail-closed）。
    func save(_ next: CredentialJournal) throws {
        guard !isReadOnly else { throw CredentialJournalError.readOnly }
        let encoded = try next.encoded()
        storage.write(encoded)
        let readBack: Data?
        do {
            readBack = try storage.read()
        } catch {
            throw CredentialJournalError.unreadable(ErrorDiagnostics.errorCaseName(error))
        }
        guard readBack == encoded else { throw CredentialJournalError.writeNotVerified }
        journal = next
        lastError = nil
    }

    /// 1 件の状態を記録する。旧世代の値は最初の記録で確定し、**後の段で上書きしない**
    /// （上書きすると、削除すべき旧世代を見失う）。
    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws {
        var next = journal
        var entry = next.entry(profile: profile, generation: generation)
            ?? CredentialJournalEntry(profileID: profile, generation: generation,
                                      previousGeneration: previousGeneration,
                                      state: state, updatedAt: now())
        entry.state = state
        entry.updatedAt = now()
        if entry.previousGeneration == nil { entry.previousGeneration = previousGeneration }
        next.upsert(entry)
        guard next.entries.count <= CredentialJournal.maxEntries else {
            throw CredentialJournalError.tooManyEntries(limit: CredentialJournal.maxEntries)
        }
        try save(next)
    }

    func forget(profile: UUID, generation: UUID) throws {
        var next = journal
        next.forget(profile: profile, generation: generation)
        guard next != journal else { return }
        try save(next)
    }
}

// MARK: - コミットの各段でジャーナルを進める配線

/// ジャーナルへ書く口。`ProfileEditorSheet` はこれ 1 つだけに依存する
/// （SwiftUI から切り離して実行できるようにするため）。
@MainActor
protocol CredentialJournalWriting: AnyObject {
    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws
    func forget(profile: UUID, generation: UUID) throws
    /// 記録できなかったことを**残して続行する**。
    func noteJournalFailure(_ message: String)
    /// コミット後の照合。
    func reconcileAfterCommit()
}

extension CredentialJournalWriting {
    /// 既に終わった資格情報操作を、ジャーナルの書けなさで**失敗と報告しない**。
    /// （`preparing` の記録だけは fail-closed で throw する。下の `JournaledSecureCommit`）
    func noting(_ body: () throws -> Void) {
        do { try body() } catch { noteJournalFailure(ErrorDiagnostics.errorCaseName(error)) }
    }
}

/// `SecureProfileCommit.run` の各段でジャーナルを進める。
///
/// ★ なぜ `ProfileEditorSheet` の中に書かないか: シートは `swift test` で
///   実行できない（SwiftUI を描けない）。中に書けば「各段で状態が進むこと」を
///   実際に走らせて確かめられず、ソース走査の pin しか残らない。
///   ここへ出すと、注入したクロージャで**本番と同じ配線を実行**できる。
///
/// パスワードの入力元は store へ渡すだけで、秘密をジャーナルへ載せない。
enum JournaledSecureCommit {

    struct Result {
        var outcome: SecureProfileCommit.Outcome
        /// ジャーナルへ書けなかったので**新世代を作らなかった**（fail-closed）。
        var journalBlocked: Bool
    }

    @MainActor
    static func run(profile: ConnectionProfile,
                    isNew: Bool,
                    hasStored: Bool,
                    passwordEmpty: Bool,
                    usernameChanged: Bool,
                    newGeneration: UUID,
                    journal: CredentialJournalWriting,
                    existingCredentialExists: (_ generation: UUID) throws -> Bool,
                    store: (_ generation: UUID, _ username: String,
                            _ source: SecureProfileCommit.PasswordSource) throws -> Data,
                    verify: (_ reference: Data, _ expectedUsername: String) throws -> Void,
                    discard: (_ generation: UUID) throws -> Void,
                    publish: (ConnectionProfile) throws -> Void,
                    retire: (_ old: UUID) throws -> Void) -> Result {

        // ★ 削除する旧世代は `SecureProfileCommit` と**同じ式**で決める。
        //   ここで再導出すると導出式が 2 つになり、片方だけ直る形になる。
        //   新規プロファイルは `nil`（消すべき旧世代が無い）。
        let previous: UUID? = isNew ? nil : profile.credentialAccount
        var blocked = false

        let outcome = SecureProfileCommit.run(
            profile: profile,
            isNew: isNew,
            hasStored: hasStored,
            passwordEmpty: passwordEmpty,
            usernameChanged: usernameChanged,
            newGeneration: newGeneration,
            existingCredentialExists: existingCredentialExists,
            store: { generation, username, source in
                // ★ fail-closed: ジャーナルへ書けないなら**新世代を作らない**。
                //   作ってから記録に失敗すると、誰も参照せず誰も知らない項目が
                //   キーチェーンに残る（＝この WP が直したい孤児そのもの）。
                do {
                    try journal.record(profile: profile.id, generation: generation,
                                       previousGeneration: previous, state: .preparing)
                } catch {
                    blocked = true
                    throw error
                }
                return try store(generation, username, source)
            },
            verify: { reference, expectedUsername in
                try verify(reference, expectedUsername)
                // ★ ここから先の記録失敗では throw しない。読み戻せた新世代を
                //   ジャーナルの都合で捨てない。`preparing` のままでも照合の結論は
                //   同じ（参照されていなければ `orphanSuspected`）。
                journal.noting {
                    try journal.record(profile: profile.id, generation: newGeneration,
                                       previousGeneration: previous, state: .prepared)
                }
            },
            discard: { generation in
                // ★ S8: `preparing` を記録できず止めたときは新世代を**作っていない**。
                //   作っていない項目へ削除を投げて失敗すると、何も残っていないのに
                //   `cleanupFailed` になり画面がロックされる。
                if blocked { return }
                try discard(generation)
            },
            publish: { next in
                try publish(next)
                journal.noting {
                    try journal.record(profile: profile.id, generation: newGeneration,
                                       previousGeneration: previous, state: .published)
                }
            },
            retire: retire)

        switch outcome {
        case .committed:
            // 全段成功。することが残っていないので記録を消す。
            journal.noting { try journal.forget(profile: profile.id, generation: newGeneration) }
        case .retirementFailed:
            journal.noting {
                try journal.record(profile: profile.id, generation: newGeneration,
                                   previousGeneration: previous, state: .retireFailed)
            }
        case .publicationUncertain:
            // どちらの世代が永続化されたか不明。次の照合が**ディスクの参照**で決める。
            journal.noting {
                try journal.record(profile: profile.id, generation: newGeneration,
                                   previousGeneration: previous, state: .publicationUncertain)
            }
        case .preparationFailed(let cleanupFailed):
            if blocked { break }          // エントリは作られていない
            if cleanupFailed {
                // 破棄を確認できなかった = 項目が残っているかもしれない。
                journal.noting {
                    try journal.record(profile: profile.id, generation: newGeneration,
                                       previousGeneration: previous, state: .orphanSuspected)
                }
            } else {
                journal.noting {
                    try journal.forget(profile: profile.id, generation: newGeneration)
                }
            }
        case .requireReentry, .savedProfileOnly, .profileSaveFailed:
            // 世代を作っていないので記録も無い。
            break
        }

        // ★ コミット後の照合（V3 WP-A 決定 2）。`publicationUncertain` /
        //   `retirementFailed` はここで**ディスクの事実**と突き合わせて復旧する。
        switch outcome {
        case .requireReentry:
            break
        default:
            journal.reconcileAfterCommit()
        }

        return Result(outcome: outcome, journalBlocked: blocked)
    }
}
