// SessionCoordinator.swift — 画面と `TunnelController`（NE トンネル）の間。MainActor 上に住む。
//
// 役割:
//   * 保存された接続先（プロファイル）の集合を持ち、選ばれた 1 件から接続する
//     （接続設定そのものは `ProfileStoreObject` / `SSTPCore.ProfileSet` が持つ）
//   * 「主アクション」1 つを状態から解釈する（ボタンの**文言**は契約が決める。
//     ここが決めるのは押されたときの**意味**だけ）
//   * NE の状態を**毎秒読み直して** store のミューテータへ写す（通知に頼らない）
//   * ラダーのログ行を持つ（store は凍結面なのでログを持たない）
//
// ★ store はこのクラスが 1 個だけ持ち、ウインドウとメニューバーの両方がその
//   同じインスタンスを読む。両サーフェスが食い違う余地を構造的に消すのが目的。

import AppKit
import Foundation
@preconcurrency import NetworkExtension
import SSTPCore
import SSTPMacIdentity
import SSTPKeychain
import SSTPUI

/// 既定の接続先。`scripts/live-session.sh` の既定値と同じ（実測済みの endpoint）。
/// パスワードは**ここには無い**。lane 側（root 専用ファイル、または
/// Data Protection キーチェーンの項目）だけが持つ。
enum DefaultEndpoint {
    static let host = "vpn624027891.vpnazure.net"
    static let port = 443
    static let user = "test"
}

/// `SessionCoordinator.commitProfile` が投げる、`ProfileStoreObject.save` 自体は
/// throw しなかった失敗（`persist()` の読み戻し不一致など）。
enum ProfileCommitFailure: Error, CustomStringConvertible {
    case persistedButUnreadable(String)

    var description: String {
        switch self {
        case .persistedButUnreadable(let reason): return reason
        }
    }
}

struct LadderLine: Identifiable, Sendable {
    let id = UUID()
    let at: Date
    let text: String
}

/// `SessionCoordinator` がキーチェーンの資格情報項目を削除する経路。
/// **注入可能にする**（round-2 self-audit 指摘 3）: 既定実装は本番の
/// `KeychainCredentialStore.delete(profileID:scope: .production)` を呼ぶが、
/// テストは fake を注入して実行時に利用者の本物のキーチェーンへ
/// `SecItemDelete` を投げないようにする。
protocol CredentialItemRemoving {
    func delete(generation: UUID) throws
}

/// 本番既定実装。
struct ProductionCredentialItemRemover: CredentialItemRemoving {
    func delete(generation: UUID) throws {
        try KeychainCredentialStore.delete(profileID: generation, scope: .production)
    }
}

/// `SessionCoordinator` が NE トンネルについて触るものの**すべて**（計画 B WP10）。
/// 本番は `TunnelController`。テストは偽の NE を注入して tick を手で進める。
///
/// ★ ここに足すのは SC（と `coordinator.tunnel` 経由の呼び出し側）が実際に使う
///   メンバだけ。使わないものを足すと、偽物が本物の振る舞いを装う範囲が広がる。
@MainActor
protocol TunnelDriving: AnyObject {
    var status: NEVPNStatus { get }
    var statusText: String { get }
    var configuredRoutes: String { get }
    var assignedAddress: String? { get }
    var routeScope: RouteScope { get }
    var providerFailureCode: ProviderFailureCode? { get }
    var providerFailureReason: String? { get }
    var configuredProfileID: UUID? { get }
    var lastErrorText: String? { get }
    func startPolling()
    func pollOnce() async
    func clearProviderStatus()
    func connect(_ endpoint: TunnelController.Endpoint,
                 credentialStrategy: CredentialStrategy?) async throws
    func disconnect() async
}

/// `SessionCoordinator` がこの Mac の経路状態について触るもの（計画 B WP10）。
/// 本番は `NetworkPathWatcher`。
@MainActor
protocol NetworkReachability: AnyObject {
    var isSatisfied: Bool? { get }
    var onChange: ((Bool?) -> Void)? { get set }
    func start()
}

@MainActor
final class SessionCoordinator: ObservableObject {

    /// ログの上限。長時間セッションで無限に伸びないようにする。
    private static let ladderCapacity = 300

    let store: AppTunnelStore

    /// キーチェーンの資格情報項目を削除する経路。既定は本番実装
    /// （`ProductionCredentialItemRemover`）。テストは fake を注入する。
    private let credentialRemover: CredentialItemRemoving

    /// 資格情報ジャーナルへの書き口（V8 WP-2, F7-02）。既定 nil。
    ///
    /// ★ `removeSelectedProfile` で `profiles.remove(id:)` が false を返したが、
    ///   実際には書き込みが届いていた（読み戻しだけが失敗した）場合に、消えた
    ///   プロファイルの資格情報を `orphanSuspected` としてここへ記録する
    ///   （F7-02: ジャーナル外の孤児として誰にも見えなくなるのを防ぐ）。
    ///   `SSTPClientApp.init` は `CredentialIntegrityModel`（`CredentialJournalWriting`
    ///   準拠）を先に作ってここへ渡す。
    private let journal: CredentialJournalWriting?

    // MARK: 接続設定（保存された接続先から選ぶ）

    /// 保存された接続先。画面の一覧もここを読む。
    let profiles: ProfileStoreObject

    /// 編集中の下書き（nil ならシートは閉じている）。
    @Published var editingProfile: ProfileDraft?
    /// 次に開くシートを 2 ページ目から出す指定。**出荷経路でも使う**:
    /// 「パスワードが保存されていません」で接続が止まったとき、直せる画面を
    /// 開いた状態で見せる（`beginEditingSelectedProfile(startingAt:)`）。
    @Published var sheetPageOverride: ProfileEditorSheet.Page?
    /// シートを開いたときに最初に出すページ。指定が無ければ 1 ページ目
    /// （検証用の CLI フラグは 2 ページ目を目で見るための穴。実装者は
    /// UI をクリックできないので、それが無いと 2 ページ目は一度も見られない）。
    var sheetInitialPage: ProfileEditorSheet.Page {
        if let sheetPageOverride { return sheetPageOverride }
        return DevSwitches.opensCredentialSheet ? .credential : .form
    }
    /// プロファイルの保存に失敗した理由。**黙って捨てない。**
    @Published var profileError: String?

    /// 主画面の接続先一覧の上に出す警告の 1 行（計画 B WP19 段 4）。
    ///
    /// ★ SC の文言が優先。SC は store の文言を `profileError` へ写してから自分の文言で
    ///   上書きするので、順序を逆にすると store 側の古い文言が復活する。
    var profileBanner: String? { profileError ?? profiles.lastError }

    /// 主画面の接続先一覧の操作（追加・編集・削除・移行）を塞ぐか（計画 B WP19 段 4）。
    /// セッション中、または保存の一部を読めなかった（read-only）とき。
    var profileListLocked: Bool { isBusy || profiles.isReadOnly }

    /// 経路の広さ。`all` は全通信をトンネルへ（DNS も奪う）。既定は VPN 内部レンジのみ。
    ///
    /// ★ プロファイルには入れない。接続先ごとに固定したい設定ではなく、
    ///   「今この接続をどこまで通すか」という**その場の判断**だから
    ///   （利用者が挙げたプロファイルの項目にも入っていない）。
    @Published var routesMode: String = RoutePlan.Mode.vpnSubnet.rawValue

    /// いま選ばれている接続先。無ければ「未設定」。
    var selectedProfile: ConnectionProfile? { profiles.selected }

    // MARK: 表示

    @Published private(set) var ladder: [LadderLine] = []

    /// ★ NE トンネルの単一の駆動点。UI と CLI が同じコードを通る
    ///   （`--ui-connect` がこれを叩くので、CLI での検証が UI の検証になる）。
    ///   型は継ぎ目（`TunnelDriving`）。本番の既定は `init` の既定引数が入れる。
    let tunnel: any TunnelDriving
    let network: any NetworkReachability
    /// 単調時計。**直読みしない**（テストが経過を手で進めるため。計画 B WP10）。
    private let now: () -> ContinuousClock.Instant
    /// 資格情報の経路の選択を読む口。本番の既定は `CredentialStrategyStore.current`。
    /// ★ テストは必ず差し替える: 本物は利用者の App Group コンテナのファイルを読み
    ///   （legacy 値の書き戻しは起動時の 1 回だけ。計画 C C16）、テストのプロセスから開くと OS の許可待ちで
    ///   止まる。テストはこのプロセスの外（App Group コンテナ・キーチェーン）に触れない。
    private let credentialStrategy: () -> CredentialStrategy
    private var statusSync: Task<Void, Never>?
    private var lastSyncedStatus: NEVPNStatus?
    /// ★ 計画 C C10: 最後にラダーへ出した `tunnel.lastErrorText`。同じ文言の連続は 1 回だけ出し、
    ///   nil に戻ったら捨てる（後でまた同じ文言が来たら出す）。
    private var lastWarnedErrorText: String?
    /// この試行で一度でも connected に到達したか。
    /// **到達せずに disconnected へ戻ったら「失敗」**であって「未接続」ではない。
    private var reachedConnected = false

    // MARK: 自動再接続
    //
    // ★ 設計の要点（Fable のレビューを受けて確定）:
    //   * **アプリ側**に置く。拡張に置くと、試行回数・諦め・ガードをアプリへ伝える
    //     経路が無いので（4 通り実測で全滅）、画面が嘘をつくしかなくなる。
    //   * `isOnDemandEnabled` は使わない。あれは自動**接続**（要求で起動）であって
    //     自動**再**接続ではなく、利用者の切断と戦う。
    //   * 再試行するのは **一度 connected に到達したセッション**が落ちたときだけ。
    //     手動接続の失敗は再試行しない（初回の失敗は資格情報や宛先の誤りが多く、
    //     繰り返すとアカウントをロックしうる。691（認証拒否）以外の理由は分類に使わないので
    //     構造で縛る）。
    //   * フラグは**キャッシュしない**。判断のたびにプロファイルから読み直す。
    /// 決定の算術だけを持つ純粋な型（時計は渡す）。
    private var reconnect = ReconnectPolicy()
    /// 自動再接続のエピソードがいまどの段にいるか。**待機タスクは `.scheduled` の中に 1 本だけ**
    /// （下の epoch と対で保証する）。
    private var reconnectEpisode: ReconnectEpisode = .idle
    /// 世代番号（単調）。cancel 済みのタスクが後から再開しても、epoch が古ければ何もしない。
    private var reconnectEpoch = 0
    /// いま再接続の対象になっているプロファイル。**選択とは独立**
    /// （利用者が別の接続先を選んでも、落ちた方のはしごは落ちた方に紐づく）。
    private var reconnectingProfileID: UUID? { reconnectEpisode.profileID }

    /// 自動再接続の 1 エピソードの段（計画 B WP12）。
    ///
    /// ★ 以前は 4 つのフィールド（待機タスク・対象 id・飛んでいる回数目・ネットワーク待ち）に
    ///   散っていて、「ネットワーク待ちなのに試行が飛んでいる」のような起こりえない組合せも
    ///   表現できた。段ごとに持つ値だけを持たせる。
    private enum ReconnectEpisode {
        /// 再接続していない。
        case idle
        /// 待ってから `attempt` 回目を試す（待機タスクが飛んでいる）。
        case scheduled(profile: UUID, attempt: Int, epoch: Int, task: Task<Void, Never>)
        /// 発火したがネットワークが無いので、復帰まで `attempt` 回目を保留している（回数は消費しない）。
        case deferredForNetwork(profile: UUID, attempt: Int, epoch: Int)
        /// `attempt` 回目の試行が飛んでいる（開始要求を出した）。
        case attempting(profile: UUID, attempt: Int, epoch: Int)

        var profileID: UUID? {
            switch self {
            case .idle: return nil
            case .scheduled(let profile, _, _, _),
                 .deferredForNetwork(let profile, _, _),
                 .attempting(let profile, _, _):
                return profile
            }
        }

        /// いま何回目の試行が飛んでいるか（飛んでいなければ nil）。
        var attemptInFlight: Int? {
            if case .attempting(_, let attempt, _) = self { return attempt }
            return nil
        }
    }
    /// 利用者が切断を要求したか。要求後に届く `disconnected` を「切断」と誤読しない。
    /// ★ 正は `currentStart.aborted` の 1 か所（計画 B WP12）。ここは読み口だけ。
    ///   中止の印は開始ごとに作り直されるので、次の `startSession` で自然に下りる。
    private var userRequestedStop: Bool { currentStart?.aborted ?? false }

    init(store: AppTunnelStore, profiles: ProfileStoreObject = ProfileStoreObject(),
         credentialRemover: CredentialItemRemoving = ProductionCredentialItemRemover(),
         journal: CredentialJournalWriting? = nil,
         tunnel: any TunnelDriving = TunnelController(),
         network: any NetworkReachability = NetworkPathWatcher(),
         now: @escaping () -> ContinuousClock.Instant = { .now },
         credentialStrategy: @escaping () -> CredentialStrategy = { CredentialStrategyStore.current }) {
        self.store = store
        self.tunnel = tunnel
        self.network = network
        self.now = now
        self.credentialStrategy = credentialStrategy
        self.profiles = profiles
        self.credentialRemover = credentialRemover
        self.journal = journal
        // 契約の `loading` は「構成を読む前に off を描いてしまわない」ための段。
        // 保存された接続先はここで読み終わっているので、この時点で先へ進める。
        //
        // ★ 接続先が 1 件も無いなら `.notConfigured`（未設定）へ。**`.off`（未接続）に
        //   しない。** 未接続として描くと「接続」ボタンが出て、押すと宛先の無い接続を
        //   試し、画面は理由も出さずに戻る（このリポジトリで何度も踏んだ黙った失敗）。
        applyIdleState()
        network.onChange = { [weak self] satisfied in self?.networkDidChange(satisfied) }
        if let error = profiles.lastError { profileError = error; appendWarning(error) }
        if let p = profiles.selected {
            append("接続先: \(p.name) — \(p.destinationLabel)")
        } else {
            append("接続先が登録されていません。「追加」から登録してください。")
        }
    }

    // ★ 同期ループを止める。本番の SC はアプリと同じ寿命なので何も変えない（テストが作る SC の
    //   1 秒ループを後に残さないため）。
    deinit { statusSync?.cancel() }

    /// セッションが動いていないときの表示を、接続先の有無に合わせる。
    /// **動いている間は触らない**（接続中に一覧を編集しても表示が飛ばない）。
    func applyIdleState() {
        switch store.state {
        case .off, .notConfigured, .failed, .loading:
            if profiles.selected == nil { store.noProfiles() } else { store.finished() }
        default:
            break
        }
    }

    // MARK: - プロファイルの編集

    func beginAddingProfile() {
        guard !profiles.hasUnverifiedWrite else {
            profileError = profiles.lastError
            return
        }
        profileError = nil
        sheetPageOverride = nil
        editingProfile = .new()
    }

    /// - Parameter page: 開くページ。`nil` は「指定しない」（1 ページ目 = 通常の編集）。
    ///   資格情報の不足で接続が止まったときだけ `.credential` を渡す。
    func beginEditingSelectedProfile(startingAt page: ProfileEditorSheet.Page? = nil) {
        guard !profiles.hasUnverifiedWrite else {
            profileError = profiles.lastError
            return
        }
        guard let p = profiles.selected else { return beginAddingProfile() }
        profileError = nil
        sheetPageOverride = page
        editingProfile = ProfileDraft(editing: p)
    }

    /// id で指定した接続先の資格情報ページを開く（V3 WP-A の「再入力が必要」導線）。
    ///
    /// ★ 選択が動かなければシートを**開かない**（`beginMigratingNextProfile` と
    ///   同じ理由）。read-only の保存では `select` が何もしないので、そのまま開くと
    ///   **別の接続先を編集する画面**になる。
    func beginEditingProfile(id: UUID, startingAt page: ProfileEditorSheet.Page) {
        guard let target = profiles.profileSet.profiles.first(where: { $0.id == id }) else {
            profileError = "この資格情報に対応する接続先が見つかりません。"
            return
        }
        if profiles.selected?.id != target.id {
            select(target)
            guard profiles.selected?.id == target.id else { return }
        }
        beginEditingSelectedProfile(startingAt: page)
    }

    /// 未移行（平文 username）の**次の 1 件**を選んで、資格情報ページを開く
    /// （V3 WP-B 決定 3）。
    ///
    /// ★ 一括では移行しない: 移行にはパスワードの再入力が要る
    ///   （`SecureCommitPlan.plan` は `hasCredentialID == false` を
    ///   `requireReentry` に倒す）。自動で回すと入力する人が居ない。
    ///
    /// ★ 選択が動かなければシートを**開かない**。read-only の保存では `select` が
    ///   何もしないので、そのまま開くと別の接続先を編集する画面になる
    ///   （「移行したつもり」を作らない）。
    func beginMigratingNextProfile() {
        guard let target = profiles.profileSet.nextProfileNeedingCredentialMigration else {
            return
        }
        if profiles.selected?.id != target.id {
            select(target)
            guard profiles.selected?.id == target.id else { return }
        }
        beginEditingSelectedProfile(startingAt: .credential)
    }

    /// シートの確認を通った値を保存する。
    ///
    /// ★ 失敗したら **throw する**（WP2 self-audit 指摘 1）。呼び出し側
    ///   （`ProfileEditorSheet.commit`）はこれが `Void` で失敗が見えないまま
    ///   `KeychainCredentialStore.store` していたので、保存に失敗した接続先の
    ///   profileID で「本物の秘密を持つ孤児項目」が永久に残っていた。
    ///   `profiles.save` の throw だけでなく、`persist()` が読み戻し不一致を
    ///   検出して `lastError` へ書くだけの経路（throw しない）も失敗として拾う。
    ///
    /// ★ V3 WP-D: `asRollback` を削除した。旧 `ProfileCommitTransaction` が
    ///   「キーチェーン操作の失敗を編集前の値で巻き戻す」ために使っていた引数だが、
    ///   その機構は現行の保存経路（`SecureProfileCommit`）から到達不能だったので
    ///   まとめて削除した。新方式は世代を分けて作る（旧世代を消すのは公開が
    ///   成功した後だけ）ので、プロファイルを編集前の値へ書き戻す経路が無い。
    func commitProfile(_ profile: ConnectionProfile) throws {
        do {
            try profiles.save(profile)
        } catch {
            // ★ `save` 自体が throw した経路は**何も書いていない**（read-only・検査
            //   失敗）。ここで「反映されている可能性があります」と言うのは嘘になる
            //   （書いていないものは反映されない）。確認不能の文言は下の
            //   読み戻し不一致の経路（書き込みは届いたかもしれない）だけに限る。
            let message = "接続先を保存できませんでした: \(error)"
            profileError = message
            append("FAILED \(message)")
            applyIdleState()
            throw error
        }
        if let readBackMismatch = profiles.lastError {
            // `save` は throw しなかったが、`persist()` が書いた直後の読み戻しで
            // 不一致を検出した（黙って捨てない）。呼び出し側にも失敗として伝える。
            //
            // ★ F7-03: 「保存できませんでした」と断定しない。書き込みは実際には
            //   届いていることがある（S1 と同型の一過性故障）。reconcile が後で
            //   新世代を確定させても、この時点の文言が「失敗」を断定していると
            //   矛盾したままになる（V6-09 の残り）。事実として言えるのは
            //   「確認できなかった」だけ。
            let message = Self.unverifiedSaveMessage(reason: readBackMismatch)
            profileError = message
            append("FAILED \(message)")
            applyIdleState()
            throw ProfileCommitFailure.persistedButUnreadable(readBackMismatch)
        }
        append("接続先を保存しました: \(profile.name) — \(profile.destinationLabel)")
        profileError = nil
        applyIdleState()
    }

    /// F7-03: 保存が「確認できなかった」ときの文言。事実として言えるのは
    /// 「確認できなかった」だけで、「保存できませんでした」と断定しない
    /// （書き込みは実際には届いていることがある — S1 と同型の一過性故障。
    /// reconcile が後で新世代を確定させても、断定した文言だけが訂正されずに
    /// 残ると矛盾する。V6-09 の残り）。`FAILED` 接頭辞は ladder 検索用に残す
    /// （`append` 呼び出し側で付ける）。
    private static func unverifiedSaveMessage(reason: String) -> String {
        "接続先の保存を確認できませんでした。保存は反映されている可能性があります。"
        + "編集を開き直して現在の内容を確認してください（理由: \(reason)）。"
    }

    /// ★ 戻り値を必ず見る。read-only の保存では削除が起きないので、
    ///   見ないと**起きていない成功を画面へ報告する**（ladder は描画される）。
    func removeSelectedProfile() {
        guard let p = profiles.selected else { return }
        // ★ 案内に出す account は**削除に使ったキーと同じ値**にする（V3 WP-A）。
        //   削除は `credentialAccount`（`credentialID ?? id`）で行うのに案内が `id` を指していると、
        //   利用者は Keychain Access に存在しない account を探すことになる。
        //   F7-02 の孤児検知でも同じキーを使うため、失敗経路に入る前に確定する。
        let deletionKey = p.credentialAccount
        guard !profiles.hasUnverifiedWrite, !profiles.isReadOnly else {
            handleRemovalNotConfirmed(target: p)
            return
        }
        // 削除後に記録すると、記録の保存失敗で資格情報を追跡できなくなる。
        // 先に復旧用の記録を永続化・読み戻し検証し、失敗なら何も削除しない。
        if let journal {
            do {
                try journal.record(profile: p.id, generation: deletionKey,
                                   previousGeneration: nil, state: .orphanSuspected)
            } catch {
                journal.noteJournalFailure("\(error)")
                let why = "資格情報の復旧用記録を保存できなかったため、削除を中止しました。"
                    + "接続先と保存したパスワードは変更していません。再度削除をお試しください。"
                profileError = why
                append("FAILED \(why)")
                return
            }
        }
        // 確認できたディスク状態で記録を整理する。確認不能・資格情報の残存時は
        // 記録を残すため、再起動しても対象を追跡できる。
        defer { journal?.reconcileAfterCommit() }
        guard profiles.remove(id: p.id) else {
            handleRemovalNotConfirmed(target: p)
            return
        }
        // ★ プロファイルを消したら、その profileID で保存したパスワードも消す。
        //   残すと Keychain Access に孤児が残り、利用者から見て削除が効いていない
        //   （同じ id は二度と作られないので、自分では気づけない）。
        //   `delete` は「無ければ何もしない」。keychainReference lane を使っていない
        //   ビルドでも安全に呼べるので、lane で分岐しない（分岐すると、lane を
        //   切り替えた後の削除で取りこぼす）。
        profileError = nil
        append("接続先を削除しました: \(p.name)")
        // ★ `delete` の結果を確かめずに済ませない（WP2 self-audit 指摘 3、
        //   Codex 第三者監査 round 2 指摘 2）。`delete` は throws になった
        //   （`SecItemDelete` の status と削除後の残存を自分で確認する）。
        //   「削除できませんでした」（delete/残存そのものの失敗）と
        //   「確認できませんでした」（残存確認が throw して不明のまま）を
        //   区別して ladder へ出す。

        // ★ Codex 第三者監査 round 1 指摘 1: `profiles.remove(id:)` が `true` を
        //   返すのは「このプロファイルの削除が persist() で確認できたとき」だけに
        //   なった（`ProfileStoreObject.remove` 参照）。それでもう一段、削除の
        //   直前に**ディスクを再確認**する: read → 判断 → write の間に他の書き込みが
        //   介入していないか、あるいは別のプロファイルが同じ資格情報 ID を
        //   まだ参照していないかを、`persistedProfiles()`（strict decode, throws）
        //   で確かめてから初めてキーチェーンを消す。`profileSet`（メモリ上の値）を
        //   根拠にすると、ディスクへ届いていない状態を「確認済み」と誤読しうる。
        //   読めなければ「確認できない」を「参照が無い」に読み替えず、削除しない
        //   （fail-closed）。
        let persisted: [ConnectionProfile]
        do {
            persisted = try profiles.persistedProfiles()
        } catch {
            append("保存済みの接続先を確認できなかったため保存したパスワードは残しています（\(ErrorDiagnostics.errorCaseName(error))）。")
            applyIdleState()
            return
        }
        if persisted.contains(where: { $0.credentialAccount == deletionKey }) {
            append("この資格情報は他の保存された接続先からまだ参照されているため、"
                   + "保存したパスワードは残しています。")
            applyIdleState()
            return
        }

        do {
            try credentialRemover.delete(generation: deletionKey)
        } catch KeychainCredentialError.notDeleted {
            append("接続先は削除しましたが、保存したパスワードを削除できませんでした"
                   + "（削除後も項目が残っています。Keychain Access で "
                   + "service=com.ratrun.sstpclient.vpn / account=\(deletionKey.uuidString) を確認してください）。")
        } catch let KeychainCredentialError.status(status, operation: op) where op == "SecItemDelete" {
            append("接続先は削除しましたが、保存したパスワードを削除できませんでした"
                   + "（status=\(status)）。")
        } catch {
            append("接続先は削除しましたが、保存したパスワードを削除できたか確認できませんでした"
                   + "（\(error)）。")
        }
        applyIdleState()
    }

    /// F7-02: `profiles.remove(id:)` が false のときの分岐。
    ///
    /// ★ `hasUnverifiedWrite`（保存全体が確認不能で停止中）と `isReadOnly`
    ///   （個別プロファイルを落として復元済み、または壊れていて読めない）は
    ///   従来どおり停止文言のまま return する — この 2 つの状態では
    ///   `persistedProfiles()` を読み直しても「読めない」以外の結論を出せない
    ///   （前者はストア全体が読めない前提、後者は元のバイト列自体が壊れている）。
    ///   ここで re-read を試みると、既存の read-only 回帰テストが期待する
    ///   「FAILED 接続先を削除できませんでした」を「確認できません」に変えてしまう。
    ///
    /// ★ そうでなければ `persistedProfiles()` を strict に読み直し、ディスクの
    ///   実状態で 3 通りに分ける（「確認できない」を「無い」と読み替えない）:
    ///     - 読めない → fail-closed。Keychain には触らない。
    ///     - 対象 id がまだディスクにある → 削除は起きていない。従来の FAILED。
    ///     - 対象 id がディスクから消えている → `remove(id:)` 自身の直後の読み戻し
    ///       だけが失敗した（`persist()` の catch は無条件に false を返す）ケース。
    ///       書き込みは届いているので、プロファイルは実質削除済み。しかし
    ///       Keychain は消さない。削除前に書いた復旧記録を呼び出し元で照合し、
    ///       利用者が整合性画面から確認・削除できるようにする。
    private func handleRemovalNotConfirmed(target p: ConnectionProfile) {
        guard !profiles.hasUnverifiedWrite, !profiles.isReadOnly else {
            let why = profiles.lastError ?? "保存が read-only のため変更できません。"
            profileError = why
            append("FAILED 接続先を削除できませんでした: \(why)")
            applyIdleState()
            return
        }

        let persisted: [ConnectionProfile]
        do {
            persisted = try profiles.persistedProfiles()
        } catch {
            let why = "削除結果を確認できません。保存したパスワードは残しています。"
            profileError = why
            append("\(why)（\(ErrorDiagnostics.errorCaseName(error))）")
            applyIdleState()
            return
        }

        if persisted.contains(where: { $0.id == p.id }) {
            // ディスクにまだ存在する = 削除は起きていない。従来どおりの失敗文言。
            let why = profiles.lastError ?? "保存が read-only のため変更できません。"
            profileError = why
            append("FAILED 接続先を削除できませんでした: \(why)")
            applyIdleState()
            return
        }

        // ディスクからは消えているのに remove(id:) は false（読み戻し失敗）。
        // 本番では削除前の復旧記録がある。journal 非注入の検証用経路では
        // 存在しない整合性画面の候補へ案内しない。
        profileError = nil
        append("接続先はディスクから削除されていますが、確認に失敗したため保存したパスワードは残しています。"
               + (journal != nil ? "設定画面の「資格情報の整合性」で状態を確認してください。" : ""))
        applyIdleState()
    }

    func select(_ profile: ConnectionProfile) {
        guard profiles.select(id: profile.id) else {
            let why = profiles.lastError ?? "この接続先を選択できません。"
            profileError = why
            append("FAILED 接続先を選択できませんでした: \(why)")
            applyIdleState()
            return
        }
        profileError = nil
        append("接続先を選択: \(profile.name) — \(profile.destinationLabel)")
        applyIdleState()
    }

    // MARK: - 主アクション

    /// ボタンの文言は `presentation.actionTitle` が決める。ここが決めるのは意味だけ。
    /// **文言で分岐しない**（文言を変えた瞬間に意味が壊れる）。
    func primaryAction() {
        switch store.state {
        case .off, .failed:
            requestConnect()
        case .connecting, .sessionEstablished:
            // ★ 開始が一瞬で消えた直後などは NE が既に落ちている。`.reconnecting` と同じく
            //   切断しに行かない — 行くと「切断中」から抜ける変化が来ず固まる。
            if Self.isTunnelDown(tunnel.status) {
                abandonStartAlreadyDown(log: "接続を中止しました。")
            } else {
                disconnect()
            }
        case .loading, .disconnecting:
            // `presentation.actionEnabled == false` の過渡状態。押せない。
            break
        case .notConfigured:
            // ★ 2026-08-29 に**到達可能になった**（接続先が保存制になったので、
            //   一覧が空になりうる）。契約の `actionTitle` は「セットアップ」なので、
            //   意味は「接続先を登録する画面を開く」。
            beginAddingProfile()
        case .reconnecting:
            // 契約の `actionTitle` は「中止」。自動再接続を止めて未接続へ戻す。
            //
            // ★ 実測した不具合: ここで無条件に `disconnect()` を呼ぶと画面が
            //   **「切断中」で固まる**。再接続の待機中はトンネルが既に落ちているので、
            //   NE の状態は最初から `disconnected` で、`syncFromTunnel` の
            //   「変化したときだけ」ガードに阻まれて `finished()` に到達しない。
            //   「切断中」は `actionEnabled == false` なので、利用者は何も押せなくなる
            //   （解除条件を取りこぼす状態で disabled にしてはならない）。
            if Self.isTunnelDown(tunnel.status) {
                // 落ちているものを切断しに行かない。そのまま未接続へ。
                // ★ ただし再試行の開始要求が途中なら、戻ったときに張られる。中止扱いにして
                //   startSession に止めさせ、読み直しが古い場合に備えて停止も送る
                //   （`.connecting` と同じ規律。再レビュー P2）。
                abandonStartAlreadyDown(log: "自動再接続を中止しました。")
            } else {
                // 自動再接続の片付け（`cancelReconnect(userInitiated: true)`）は `disconnect()` が先頭で行う。
                disconnect()
            }
        case .autoConnectDisabledByLoopGuard:
            // 契約の `actionTitle` は「自動接続を再開」。ガードの履歴を消して接続し直す。
            // ★ 接続を始められなかった（接続先が無い・名前が不正）ときは履歴を消さない。
            //   消すと、何も再開していないのにループガードの記憶だけが失われる。
            //   行の出し方は従来のまま（接続が始まれば startSession のログ消去で消える）。
            append("自動再接続を再開します。")
            if requestConnect() {
                reconnect.clearGuardHistoryAndResume()
            }
        case .configBlocked, .armed:
            // NetworkExtension が無いこのビルドでは到達しない
            // （`TunnelUIState.reachableWithoutNetworkExtension` が false の集合）。
            break
        }
    }

    /// NE が既に落ちているか（構成が無い `.invalid` も含む）。落ちているものは切断しに行かない。
    nonisolated static func isTunnelDown(_ status: NEVPNStatus) -> Bool {
        status == .disconnected || status == .invalid
    }

    /// NE が既に落ちている開始（手動の接続中・自動再接続の待機中や試行中）を、切断を経ずに
    /// 中止して未接続へ戻す。`.connecting` と `.reconnecting` の中止が共有する（計画 B WP12）。
    /// - Parameter log: ラダーに出す 1 行（どちらを中止したかで文言が違う）。
    private func abandonStartAlreadyDown(log: String) {
        cancelReconnect(userInitiated: true)
        abortStart()
        append(log)
        store.finished()
        applyIdleState()
        // ★ 状態の読み直しは 1 秒ごとなので、実は張られかけていることがある。
        //   落ちていれば何も起きない停止を送っておく（裏の開始要求が戻った
        //   ときの停止は startSession が受け持つ）。
        Task { [weak self] in await self?.tunnel.disconnect() }
    }

    var isBusy: Bool {
        switch store.state {
        case .connecting, .sessionEstablished, .disconnecting, .reconnecting: return true
        default: return false
        }
    }

    // MARK: - 接続

    /// - Returns: 接続を始めた（`startSession` を呼んだ）とき true。接続先が無い・名前が不正で
    ///   早期に戻ったとき false。
    @discardableResult
    func requestConnect() -> Bool {
        guard let profile = profiles.selected else {
            // 一覧が空 = 未設定。**失敗として描かない**（壊れてはいない）。
            store.noProfiles()
            append("接続先が登録されていません。")
            return false
        }
        guard effectiveServerName(of: profile) != nil else {
            failConnect(.cannotReachServer(detail: "接続先の名前が不正です"))
            return false
        }
        // ★ 同意フローは無くなった（2026-08-29）。PAP を型から消したので、
        //   平文を送る可能性が無く、人に同意を求める理由も無い。
        startSession(profile)
        return true
    }

    /// 接続を始められなかった失敗を、画面（失敗表示）とラダーの両方へ出す。
    /// ★ ラダーの文言をここ 1 か所に置く（呼び出し元ごとに同じ行を書き分けない）。
    ///   （引数名は既存のラダー文言リテラルを変えないため `offline` のまま。）
    private func failConnect(_ offline: TunnelUIError) {
        store.failed(offline)
        append("接続できませんでした: \(offline.message)")
    }

    func disconnect() {
        // ★ 利用者が押した切断のあとに届く `disconnected` を「予期しない切断」と
        //   読み違えないための印。これが無いと、切断ボタンが再接続を起動する。
        cancelReconnect(userInitiated: true)
        // 開始要求がまだ戻っていなければ、戻った時点で startSession が止める。
        abortStart()
        store.beginDisconnecting()
        append("切断します。")
        Task { [weak self] in
            await self?.tunnel.disconnect()
        }
    }

    /// TLS で実際に検証される名前（= `TLSEndpoint.serverName`）。
    /// 画面の「接続先」に出しているのと**同じ値**でなければならない。
    func effectiveServerName(of profile: ConnectionProfile) -> String? {
        try? TLSEndpoint.resolveServerName(
            host: profile.host,
            sniOverride: profile.sni.isEmpty ? nil : profile.sni)
    }

    /// `startSession` の失敗経路で資格情報シートを自動的に開くべきかの判定
    /// （round-2 self-audit 指摘 1）。純粋関数として切り出す — `SessionCoordinator`
    /// は NE に触るので直接テストできないが、この判定だけは状態を持たない表なので
    /// unit test できる。
    ///
    /// - `isRetry`（自動再接続の試行）では**開かない**。利用者が見ていない場面で
    ///   割り込んでシートを開くと、手動で操作している別の画面の上に予期せず
    ///   割り込む。
    /// - `isEditing`（すでに編集シートが開いている）でも**開かない**。draft を
    ///   作り直すと、利用者が編集中の値を黙って巻き戻してしまう。
    nonisolated static func shouldOpenCredentialSheet(isRetry: Bool, isEditing: Bool) -> Bool {
        !isRetry && !isEditing
    }

    /// 自動再接続の試行中に届いた `.disconnected` が認証拒否（691）によるものなら、
    /// 試行回数を残していても即座にエンジンを止めるべきか（V3 WP-C2）。
    ///
    /// ★ 誤ったパスワードのままサーバへ繰り返し試行すると、アカウントロックを
    ///   招きうる（`ReconnectPolicy` の設計コメントが元々恐れていた形。当時は
    ///   拡張からアプリへ理由を渡す経路が無かったので、回数で緩和していた）。
    ///   `TunnelController.providerFailureCode`（V3 WP-C）で理由が取れるようになった
    ///   ので、691 だけは回数を待たずに止める。
    /// - 理由が取れない（`nil`）／691 以外なら **false**（従来どおり回数で有界）。
    nonisolated static func shouldAbortReconnect(code: ProviderFailureCode?) -> Bool {
        code == .authenticationRejected
    }

    /// 開始要求が戻ってから、進捗を見ないまま待つ上限。NE は startVPNTunnel の
    /// 直後に connecting へ入るので、毎秒の読み直しを数回またぐ長さで足りる。
    nonisolated static let startVanishGrace: Duration = .seconds(5)

    /// 接続の開始（手動・自動再接続とも）が、状態の変化を 1 度も見せずに終わったか。
    ///
    /// ★ 実測（2026-10-01）: ネットワークが無いとき、NE は開始要求から 2 ms で
    ///   connecting → disconnected にする。毎秒の読み直しではこの connecting を
    ///   見られず、`.disconnected` のエッジも来ない。自動再接続では試行が失敗と
    ///   数えられずエンジンが止まり（Wi-Fi が戻っても再試行しない）、手動では
    ///   画面が「接続中」のまま止まる。
    /// - 猶予は**開始要求が戻った時刻**から数える（`startReturnedAt`）。発火時刻から
    ///   数えると、構成の保存が遅いだけの健全な試行を失敗と数える。
    /// - 進捗を見ておらず、開始要求が戻ってから猶予を**超えた**なら true。
    /// - 判定の本体は `StartAttempt.vanished(now:)`。これは純粋関数のテスト用の口。
    nonisolated static func startVanished(sawActivity: Bool,
                                          startReturnedAt: ContinuousClock.Instant?,
                                          now: ContinuousClock.Instant) -> Bool {
        StartAttempt(serial: 0, retryAttempt: nil,
                     returnedAt: startReturnedAt, sawActivity: sawActivity).vanished(now: now)
    }

    /// 1 回の接続開始（手動・自動再接続とも）の帳簿。`startSession` が開始ごとに作り直す。
    ///
    /// ★ 計画 B WP12: 以前は 6 つのフィールドに散っていた（開始の番号・判定用の番号・
    ///   戻った時刻・進捗の印・中止した開始の番号・中止の印）。「判定用の番号が一致」は
    ///   「同じ開始で、判定がまだ閉じていない」と同じ意味だったので `judgementOpen` にした。
    struct StartAttempt {
        /// `startSession` が呼ばれるたびにだけ増える番号（中止の対象を名指しするため）。
        let serial: Int
        /// この開始が自動再接続の何回目の試行か（手動なら nil）。
        let retryAttempt: Int?
        /// 開始要求が戻った時刻。`vanished` の起点。判定したら nil に戻す。
        var returnedAt: ContinuousClock.Instant?
        /// この開始のあと、進捗（connecting など）を観測したか。
        var sawActivity = false
        /// 利用者がこの開始を中止したか。開始要求が戻ったら、トンネルを止める。
        var aborted = false
        /// この開始の成否をまだ出していないか。閉じた後に戻った開始要求は時刻を書かない
        /// （`vanished` がもう一度失敗を出さないため）。
        var judgementOpen = true
        /// この開始の開始要求を運ぶ Task。中止（`abortStart`）で cancel する（計画 C C8 / §5 S21a）。
        /// ★ cancel が `startVPNTunnel` より前に届けば `TunnelController.connect` が
        ///   `CancellationError` で戻り、トンネルは張られない（後で止めに行かない）。
        var task: Task<Void, Never>?

        /// 進捗を見ておらず、開始要求が戻ってから猶予を**超えた**なら true。
        func vanished(now: ContinuousClock.Instant) -> Bool {
            guard !sawActivity, let returnedAt else { return false }
            return returnedAt.duration(to: now) > SessionCoordinator.startVanishGrace
        }
    }

    /// 自動再接続の試行を、ネットワークの復帰まで保留するか。
    ///
    /// ★ 実測（2026-10-03）: 無ネットワークの試行は NE が 2 ms で打ち切り、5 回の上限を
    ///   約 90 秒で使い切って、Wi-Fi が戻っても自動で戻らなかった。
    /// - 無いと**分かっている**（false）ときだけ保留する。分からない（nil）ときは
    ///   従来どおり試行する — 監視の不調で永久に待たないため（回数で有界に戻る）。
    nonisolated static func shouldDeferReconnect(networkSatisfied: Bool?) -> Bool {
        networkSatisfied == false
    }

    /// 状態の変化なく消えた手動の開始を、どのエラーとして出すか。
    /// ネットワークが無いと分かっているときだけ `.offline`（SSTP-101）。それ以外は
    /// nil（従来の分岐へ）— 分からないのに offline と言うと直す場所を間違わせる。
    nonisolated static func vanishedStartError(networkSatisfied: Bool?) -> TunnelUIError? {
        networkSatisfied == false ? .offline : nil
    }

    /// 開始が進んでいる証拠になる状態か。`.invalid`（構成が無い）は進捗ではない。
    nonisolated static func isStartActivity(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .connecting, .connected, .reasserting, .disconnecting: return true
        case .disconnected, .invalid: return false
        @unknown default: return false
        }
    }

    /// 接続を始める。
    /// - Parameter retryAttempt: 自動再接続の何回目の試行か（手動なら nil）。
    ///   **手動のときはエンジンをリセットする**（休眠を解き、試行回数を戻す）。再試行のときは回数を保つ。
    private func startSession(_ profile: ConnectionProfile, retryAttempt: Int? = nil) {
        let isRetry = retryAttempt != nil
        guard !profiles.hasUnverifiedWrite else {
            cancelReconnect(userInitiated: false)
            let reason = "保存結果を確認できないため接続しません。アプリを再起動して読み直してください。"
            store.failed(.unexpected(detail: reason))
            append(reason)
            return
        }
        if !isRetry {
            reconnect.resetForManualConnect()
            cancelReconnect(userInitiated: false)
        }
        // ★ 秘密そのものはここを通らない。`CredentialStrategyStore.current` が選ぶ
        //   lane が「拡張がどこから読むか」を決める: rootFile なら root 専用ファイル、
        //   keychainReference なら Data Protection キーチェーンの**永続参照だけ**を構成に載せる
        //   （保存は編集シートの 2 ページ目。この関数はパスワードを見ない）。
        // ★ 自動再接続の試行ではログを消さない。
        //   消すと「切れました → 2 秒待って再接続します（1/5）」という**経緯が消え**、
        //   利用者から見ると勝手に繋ぎ直されただけになる。理由を渡す経路が無い以上、
        //   このログが唯一の窓なので、再試行の系列は 1 本に繋げて残す。
        if !isRetry { ladder = [] }
        // ★ 自動再接続の試行は「再接続中 n/5」のまま始める。「接続中」に上書きすると、
        //   開始が一瞬で消えたとき約 5 秒「接続中／中止」が出て、そこで中止を押すと
        //   「切断中」で固まる（self-audit P1）。進捗が出れば syncFromTunnel が描き直す。
        if let attempt = retryAttempt {
            store.beginReconnecting(attempt: attempt, of: ReconnectPolicy.maxAttempts)
        } else {
            store.beginConnecting(stage: .tls)
        }
        // ★ ネットワーク監視は接続を始めるときに起動する（起動済みなら何もしない）。
        //   init で起動するとアプリ起動・単体テストで常駐する。
        network.start()
        append("接続開始 \(profile.name) — \(profile.destinationLabel) "
               + "auth=\(profile.auth.rawValue) routes=\(routesMode)")
        let selectedStrategy = credentialStrategy()
        append(CredentialSetupInstructions.logLine(for: selectedStrategy))

        let endpoint = TunnelController.Endpoint(
            host: profile.host,
            port: profile.port,
            sni: profile.sni,
            username: profile.username,
            auth: profile.auth,
            routes: routesMode,
            profileID: profile.id, credentialID: profile.credentialID)

        reachedConnected = false
        // ★ 開始の帳簿は開始ごとに作り直す（前の開始の時刻・進捗の印・中止の印を持ち越さない）。
        let serial = (currentStart?.serial ?? 0) + 1
        currentStart = StartAttempt(serial: serial, retryAttempt: retryAttempt)
        tunnel.clearProviderStatus()
        startStatusSync()
        // ★ Task は帳簿へ同期的に結び付ける（本体は最初の await より前には走らないので、
        //   中止が来る前に必ず `currentStart.task` が埋まっている）。
        let startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.tunnel.connect(endpoint, credentialStrategy: selectedStrategy)
                // ★ 開始要求の途中（構成の保存待ちなど）で利用者が中止していたら、
                //   いま張られたトンネルを止める。止めないと「未接続」を出したあとで
                //   VPN がつながる（self-audit 再レビュー P2）。止めるのは中止された当の
                //   開始で、その後に新しい開始が無いときだけ（新しい接続を止めない）。
                if let start = self.currentStart, start.serial == serial, start.aborted {
                    self.append("中止のあとに開始要求が戻ったため、トンネルを止めます。")
                    // ★ この Task は `abortStart()` で cancel 済み。止める処理が動くのは
                    //   `tunnel.disconnect()`（と中の `pollOnce`）が取り消しを見ないから。
                    //   そこへ `checkCancellation` を足すと、中止後に張られた VPN が残る（計画 C C8）。
                    await self.tunnel.disconnect()
                    return
                }
                // ★ 「消えた開始」の猶予はここから数える（保存待ちを失敗と数えない）。
                self.markStartReturned(serial: serial)
                self.append("トンネルの開始を要求しました。状態は毎秒読み直します。")
            } catch {
                let detail = String(describing: error)
                // ★ 中止済み、または既に新しい開始が始まっている開始要求の失敗は、画面もシートも
                //   触らない（中止後の許可拒否で「未接続」が「失敗」に変わる／古い開始の失敗が
                //   新しい「接続中」を上書きするのを防ぐ）。ラダーには残す。`CancellationError` は
                //   中止が間に合った開始が投げるもので、利用者が中止したときの表示は
                //   「接続を中止しました。」だけにする。
                let isCurrent: Bool = {
                    guard let start = self.currentStart else { return false }
                    return start.serial == serial && !start.aborted
                }()
                if isCurrent || !(error is CancellationError) {
                    self.append("FAILED \(detail)")
                }
                guard isCurrent else { return }
                // ★ 自動再接続の試行で開始要求そのものが失敗したら、その試行を
                //   失敗として数えられるよう同じ判定に載せる（載せないとエンジンが止まる）。
                //   手動はここで失敗を表示し終えるので載せない（二重表示を避ける）。
                if isRetry { self.markStartReturned(serial: serial) }
                // ★ 自動再接続の試行では失敗を表示しない。試行は `startVanished` が
                //   失敗として数え、次の待機（「再接続中」）へ進む。ここで表示すると
                //   約 5 秒「失敗」が出てから「再接続中」へ戻り、ちらつく。
                if !isRetry {
                    self.store.failed(.unexpected(detail: detail))
                }
                // ★ 「パスワードが保存されていません」だけは**直せる画面へ案内する**。
                //   理由だけ出して終わると、利用者はどこで直すのか分からない
                //   （keychainReference lane の入力欄はシートの 2 ページ目にしか無い）。
                //   ただし自動再接続（isRetry）では開かない。手動編集中
                //   （editingProfile != nil）なら draft を作り直して編集中の値を
                //   黙って巻き戻さない（round-2 self-audit 指摘 1）。
                if case TunnelController.Failure.credentialNotStored = error,
                   Self.shouldOpenCredentialSheet(isRetry: isRetry,
                                                  isEditing: self.editingProfile != nil) {
                    self.beginEditingSelectedProfile(startingAt: .credential)
                }
            }
        }
        currentStart?.task = startTask
    }

    /// NE の状態を毎秒読み直して store に写す。
    ///
    /// ★ 通知には頼らない。実測で 2 回外した（manager をローカル変数にして解放された /
    ///   `object:` に自分の connection を指定したが NE は別インスタンスで通知する）。
    ///   どちらも「トンネルは動いているのに UI が沈黙する」壊れ方だった。
    private func startStatusSync() {
        guard statusSync == nil else { return }
        tunnel.startPolling()
        statusSync = Task { [weak self] in
            while !Task.isCancelled {
                await self?.syncFromTunnel()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// ★ `internal`: テストが tick を 1 回ずつ手で呼ぶため（計画 B WP10）。
    func syncFromTunnel() {
        let status = tunnel.status
        defer { lastSyncedStatus = status }
        // ★ 計画 C C10: TC の `lastErrorText`（状態の読み出し・切断要求の失敗）は画面に出ない。
        //   fire-and-forget の `tunnel.disconnect()`（`disconnect()`・`abandonStartAlreadyDown` の
        //   Task、`startSession` の中止後）の失敗も、次の tick のこの比較で拾えるので個別の処理は要らない。
        let tunnelError = tunnel.lastErrorText
        if tunnelError != lastWarnedErrorText {
            lastWarnedErrorText = tunnelError
            if let error = tunnelError { appendWarning(error) }
        }
        // 変化したときだけログに出す（毎秒書くと読めなくなる）。
        if lastSyncedStatus != status {
            append("状態: \(tunnel.statusText) routes=\(tunnel.configuredRoutes)")
        }
        if Self.isStartActivity(status) {
            currentStart?.sawActivity = true
        }
        switch status {
        case .connecting, .reasserting:
            // ★ 利用者が中止した後に届いた connecting（裏の開始要求の名残）で
            //   「接続中」を描き直さない。停止は既に送ってある。
            guard !userRequestedStop else { break }
            // 再接続中は「接続中」ではなく「再接続中 n 回目」と描く
            // （勝手に始まった再試行と、利用者が押した接続は区別できなければならない）。
            if let attempt = reconnectEpisode.attemptInFlight {
                store.beginReconnecting(attempt: attempt, of: ReconnectPolicy.maxAttempts)
            } else {
                store.advance(to: .finalizing)
            }
        case .connected:
            reachedConnected = true
            // ★ 再起動前から張られていたトンネルは `startSession` を経ずにここへ来る。
            //   落ちた後の最初の自動再接続で経路が未取得（nil）にならないよう、
            //   接続済みを観測した時点で監視を起動する（`NetworkPathWatcher.start()` は冪等）。
            network.start()
            // 到達したので試行回数を戻す（エピソードの履歴は残す = flap を数えるため）。
            reconnect.registerConnected()
            finishReconnectAttempt(succeeded: true)
            // ★ アドレスと実際に入った経路は拡張の内部状態ではなく、
            //   `TunnelController` が utun を独立観測した値だけを使う。
            //   provider-message の実機配送は成立しないため、届かない報告を待たない。
            store.established(address: tunnel.assignedAddress ?? "不明（拡張から未受信）",
                              dns: [],
                              scope: tunnel.routeScope)
        case .disconnecting:
            // ★ 再試行が飛んでいる間の disconnecting（失敗していく途中の名残）で、
            //   「再接続中 n/5」を「切断中」に一瞬上書きしない。`.connecting` 分岐と同じ形。
            //   利用者が止めた後は従来どおり「切断中」。
            if !userRequestedStop, let attempt = reconnectEpisode.attemptInFlight {
                store.beginReconnecting(attempt: attempt, of: ReconnectPolicy.maxAttempts)
            } else {
                store.beginDisconnecting()
            }
        case .disconnected:
            // ★ 状態の変化を見せずに終わった開始（ネットワークが無いとき NE は 2 ms で
            //   disconnected に戻す）は、エッジが来なくても既存の分岐で扱う。
            //   自動再接続なら試行の失敗、手動なら「接続できなかった」になる。
            //   利用者が止めた開始は対象外（止めた結果であって失敗ではない）。
            let startVanished = !userRequestedStop && (currentStart?.vanished(now: now()) ?? false)
            if startVanished {
                currentStart?.returnedAt = nil
                append("接続の開始が状態を変えないまま終わりました（ネットワーク未接続など）。")
            }
            guard startVanished || (lastSyncedStatus != nil && lastSyncedStatus != .disconnected)
            else { break }
            // ★ 計画 C C7 / §5 S9: ここを通ったら、この開始の成否は以下のどの出口でも出し終える。
            //   691 の停止・再試行の失敗・自動再接続の引き受け・未接続への復帰も判定を閉じないと、
            //   猶予が過ぎた tick の `startVanished` が同じ試行をもう一度失敗に数える（冪等）。
            closeStartJudgement()
            // 自動再接続の試行中に届いた `disconnected` は「その試行の失敗」であって
            // 新しいエピソードではない（poll のエッジで区別する）。
            if reconnectingProfileID != nil, !userRequestedStop {
                // ★ V3 WP-C2: 691（認証拒否）だけは回数を待たず即時停止する。
                //   誤ったパスワードのままサーバへ繰り返し試行すると、アカウントロックを
                //   招きうる（`ReconnectPolicy` の設計コメントが元々恐れていた形）。
                if Self.shouldAbortReconnect(code: tunnel.providerFailureCode) {
                    abortReconnectForAuthenticationRejection()
                    break
                }
                finishReconnectAttempt(succeeded: false)
                break
            }
            if reachedConnected, !userRequestedStop, considerAutoReconnect() { break }
            if reachedConnected {
                // 接続していたものが切れた/切った → 未接続へ戻るのが正しい。
                // ただし接続先が消えていたら「未設定」（`applyIdleState` が判断する）。
                store.finished()
                applyIdleState()
                append("未接続に戻りました。")
            } else if userRequestedStop {
                // ★ 利用者が止めた開始は失敗ではない（中止の直後に名残の状態が届く場合）。
                closeStartJudgement()
                store.finished()
                applyIdleState()
            } else if let offline = Self.vanishedStartError(networkSatisfied: network.isSatisfied) {
                // ★ Wi-Fi が無いときの手動接続（NE が 2 ms で打ち切る）。汎用の
                //   「予期しない停止」（SSTP-999）ではなく、直す場所を示す SSTP-101 にする。
                //   起動後最初の接続は `.invalid → .disconnected` のエッジで先にここへ来る
                //   （startVanished はまだ false）ので、消えた開始に限らず優先する。
                closeStartJudgement()
                failConnect(offline)
            } else {
                closeStartJudgement()
                // ★ 一度も connected に到達せずに戻った = **失敗**。
                //   ここで `finished()`（未接続）にすると、原因も出さずに
                //   「押したけど何も起きなかった」ように見える。それは黙った失敗。
                //   理由は拡張のプロセス内にしかないので、読み方を文言で示す。
                // ★ 理由は拡張のプロセス内にしかない。共有報告経路は実機で
                //   成立しなかったため、読めなければ**知らないと言う**。
                //   適当なエラーコードで埋めると誤誘導する
                //   （実測: 「サーバ側で SSTP が有効か確認してください」と出た）。
                if let reason = tunnel.providerFailureReason {
                    store.failed(.unexpected(detail: reason))
                    append("接続に失敗しました: \(reason)")
                    // ★ 691（認証拒否）だけは**直せる画面へ案内する**
                    //   （V3 WP-C 決定 3）。理由だけ出して終わると、利用者は
                    //   どこで直すのか分からない（keychainReference lane の
                    //   入力欄はシートの 2 ページ目にしか無い）。この分岐に
                    //   到達するのは自動再接続の試行中ではない（`reconnectingProfileID`
                    //   が nil のときだけこの else-if へ来る）ので `retryAttempt` は常に nil、
                    //   つまり `shouldOpenCredentialSheet` へ渡す isRetry は false。
                    //   編集中（`editingProfile != nil`）なら draft を作り直さない
                    //   （`shouldOpenCredentialSheet` が既に守っている規律をそのまま使う）。
                    if tunnel.providerFailureCode == .authenticationRejected,
                       Self.shouldOpenCredentialSheet(isRetry: false, isEditing: editingProfile != nil) {
                        beginEditingSelectedProfile(startingAt: .credential)
                    }
                } else {
                    store.failed(.unexpected(detail:
                        "connected に到達せず切断されました。理由は拡張のログにあります"))
                    append("接続に失敗しました（理由を受け取れませんでした）。")
                    append("  log show --last 5m --predicate 'subsystem == \"com.ratrun.sstpclient.tunnel\"' --style compact")
                }
            }
        case .invalid:
            break
        @unknown default:
            break
        }
    }

    // MARK: - 自動再接続のエンジン

    /// 直近の接続開始の帳簿（まだ一度も始めていなければ nil）。
    /// ★ 状態の同期ループは `startSession` が帳簿を作った後にしか回らないので、
    ///   同期が nil を読むのはテストが手で tick を呼ぶときだけ。
    private var currentStart: StartAttempt?

    /// 待ち時間を人が読む形にする。`Duration` の既定の説明は "2.0 seconds" で、
    /// 画面に出す語ではない。
    private func humanReadable(_ duration: Duration) -> String {
        "\(duration.components.seconds) 秒"
    }

    /// 利用者が接続（または自動再接続）を止めた。いまの開始を中止扱いにする:
    /// 「予期しない切断」と読まない印を立て、開始要求がまだ戻っていなければ
    /// 戻った時点で `startSession` がトンネルを止める（その後に新しい開始が無い場合）。
    /// ★ 計画 C C8 / §5 S21a: 開始要求の Task もここで cancel する。中止の入口
    ///   （`disconnect()` と `abandonStartAlreadyDown`）はどちらもここを通る — 入口ごとに
    ///   cancel を書き足さない。cancel が間に合わず `startVPNTunnel` まで進んだ開始は、
    ///   従来どおり戻った時点で止める。
    private func abortStart() {
        currentStart?.aborted = true
        currentStart?.task?.cancel()
        closeStartJudgement()
    }

    /// この接続開始の成否は出し終えた。遅れて戻る開始要求が時刻を書き戻して
    /// `startVanished` がもう一度失敗を出さないよう、判定を閉じる
    /// （初めての手動接続は `.invalid` → `.disconnected` のエッジで先に失敗を出す）。
    private func closeStartJudgement() {
        currentStart?.judgementOpen = false
        currentStart?.returnedAt = nil
    }

    /// 開始要求が戻った。その開始の判定がまだ開いていれば「消えた開始」の猶予の起点を刻む
    /// （古い開始要求の戻りが、新しい開始や閉じた判定に時刻を書かない）。
    private func markStartReturned(serial: Int) {
        guard currentStart?.serial == serial, currentStart?.judgementOpen == true else { return }
        currentStart?.returnedAt = now()
    }

    /// 予期しない切断を受けて、再接続するかを決める。
    /// - Returns: エンジンが引き受けたら true（呼び出し側は通常の失敗処理をしない）。
    private func considerAutoReconnect() -> Bool {
        // ★ どのプロファイルで張っていたかは **NE の構成から**読む。
        //   構成は NE が保持しているのでアプリを再起動していても読めるが、この関数を呼ぶ
        //   `syncFromTunnel()` は `startSession` が始める `startStatusSync()` でしか回らない。
        //   つまり再起動後は「接続」を押すまで、落ちたトンネルをここで拾うことはない。
        let id = tunnel.configuredProfileID ?? profiles.selected?.id
        guard let id, let profile = profiles.profileSet.profiles.first(where: { $0.id == id })
        else {
            // どのプロファイルか特定できない → **再接続しない**（fail-closed）。
            append("切断されましたが、どの接続先のものか特定できないため再接続しません。")
            return false
        }

        // ★ フラグはここで**読み直す**（キャッシュしない）。利用者が編集したら即効く。
        switch reconnect.registerDropAndDecide(autoReconnectEnabled: profile.autoReconnect,
                                               now: now()) {
        case .doNotReconnect:
            return false
        case .wait(let delay, let attempt, let total):
            append("接続が切れました。\(humanReadable(delay)) 待って再接続します（\(attempt)/\(total)）。")
            armReconnect(profile: profile, delay: delay, attempt: attempt, of: total)
            return true
        case .loopGuardTripped:
            append("短時間に切断が繰り返されたため、自動再接続を止めました。")
            store.autoConnectPaused()
            return true
        }
    }

    /// 待ってから 1 回試す。**タスクは常に 1 本**（epoch で古い実行を無効化する）。
    private func armReconnect(profile: ConnectionProfile, delay: Duration,
                              attempt: Int, of total: Int) {
        // ★ 単一実行のガードは最初の await より**前に同期的に**張る。
        if case .scheduled(_, _, _, let task) = reconnectEpisode { task.cancel() }
        reconnectEpoch += 1
        let epoch = reconnectEpoch
        store.beginReconnecting(attempt: attempt, of: total)

        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, epoch == self.reconnectEpoch else { return }
            self.fireReconnect(profileID: profile.id, attempt: attempt, epoch: epoch)
        }
        reconnectEpisode = .scheduled(profile: profile.id, attempt: attempt, epoch: epoch, task: task)
    }

    /// 再接続エンジンを（失敗扱いにせず）止め、画面を「未接続」へ戻す。
    /// ★ `applyIdleState` は `.reconnecting` を素通しするので、先に `finished()` で
    ///   待機表示を落とす。`applyIdleState` の本体は変えない（691 経路の `cancelReconnect` 直後の
    ///   no-op 前提が依存している）。接続先が 0 件なら `applyIdleState` が `noProfiles` に直す。
    private func endReconnectEpisode() {
        cancelReconnect(userInitiated: false)
        store.finished()
        applyIdleState()
    }

    private func fireReconnect(profileID: UUID, attempt: Int, epoch: Int) {
        guard epoch == reconnectEpoch else { return }
        // ★ 発火の瞬間にもう一度プロファイルを引き直す。
        //   待っている間に消された／OFF にされた／ホストを直された可能性がある。
        guard let profile = profiles.profileSet.profiles.first(where: { $0.id == profileID })
        else {
            append("接続先が無くなったため、自動再接続をやめます。")
            endReconnectEpisode()
            return
        }
        guard profile.autoReconnect else {
            append("自動再接続が OFF に変更されたため、やめます。")
            endReconnectEpisode()
            return
        }
        // ★ ネットワークが無いと分かっている間は試行を出さない（回数も消費しない）。
        //   復帰したら `networkDidChange` が同じ回数目をこのエピソードで再開する。
        if Self.shouldDeferReconnect(networkSatisfied: network.isSatisfied) {
            append("ネットワークが無いため、復帰を待って再接続します（\(attempt)/\(ReconnectPolicy.maxAttempts)、回数は消費しません）。")
            reconnectEpisode = .deferredForNetwork(profile: profileID, attempt: attempt, epoch: epoch)
            return
        }
        reconnectEpisode = .attempting(profile: profileID, attempt: attempt, epoch: epoch)
        append("再接続を試みます（\(attempt)/\(ReconnectPolicy.maxAttempts)）: \(profile.name)")
        startSession(profile, retryAttempt: attempt)
    }

    /// ネットワークの有無が変わった。復帰を待っていた試行があれば、同じエピソードの
    /// 同じ回数目として再開する（中止・手動接続で `cancelReconnect` が待機を消す）。
    private func networkDidChange(_ satisfied: Bool?) {
        guard satisfied == true else { return }
        switch reconnectEpisode {
        case .deferredForNetwork(let profileID, let attempt, let epoch):
            // 保留は `armReconnect` / `cancelReconnect` が必ず上書きするので epoch は常に現在のもの。
            // 古い保留で再開しない規律を、念のため 1 行で残す。
            guard epoch == reconnectEpoch else { return }
            append("ネットワークが戻りました。再接続を再開します。")
            fireReconnect(profileID: profileID, attempt: attempt, epoch: epoch)
        case .idle, .scheduled, .attempting:
            break
        }
    }

    /// 試行が決着した。成功なら片付け、失敗なら次を判断する。
    private func finishReconnectAttempt(succeeded: Bool) {
        guard reconnectingProfileID != nil else { return }
        if succeeded {
            append("再接続できました。")
            cancelReconnect(userInitiated: false)
            return
        }
        // 飛んでいた試行は終わった。以下のどの分岐も `armReconnect` か `cancelReconnect` で
        // エピソードを上書きする。
        let profileID = reconnectingProfileID
        switch reconnect.registerAttemptFailureAndDecide(now: now()) {
        case .wait(let delay, let attempt, let total):
            guard let profileID,
                  let profile = profiles.profileSet.profiles.first(where: { $0.id == profileID })
            else {
                endReconnectEpisode()
                return
            }
            append("再接続に失敗しました。\(humanReadable(delay)) 待って再試行します（\(attempt)/\(total)）。")
            armReconnect(profile: profile, delay: delay, attempt: attempt, of: total)
        case .giveUp:
            append("自動再接続を \(ReconnectPolicy.maxAttempts) 回試して諦めました。")
            append("理由は拡張のログにあります:")
            append("  log show --last 5m --predicate 'subsystem == \"com.ratrun.sstpclient.tunnel\"' --style compact")
            cancelReconnect(userInitiated: false)
            store.failed(.reconnectGaveUp)
        case .doNotReconnect:
            endReconnectEpisode()
        }
    }

    /// 自動再接続の試行中に認証拒否（691）を受けたら、回数を残していても即座に
    /// エンジンを止める（V3 WP-C2）。`finishReconnectAttempt` の回数ベースの判断
    /// （`registerAttemptFailureAndDecide`）を通さない — giveUp 相当（休眠し、
    /// 手動接続まで動かない）。
    private func abortReconnectForAuthenticationRejection() {
        append("認証が拒否されたため自動再接続を停止しました（コード 691）。"
               + "接続先を編集してパスワードを再入力してください。")
        reconnect.forceGiveUpForAuthenticationRejection()
        // ★ V3 WP-C3 self-audit 指摘: 開くべきは**再接続していたプロファイル**
        //   （`reconnectingProfileID`）であって、いま画面で選ばれている接続先
        //   ではない。待ち時間中に利用者が別の接続先を選んでいると、
        //   `beginEditingSelectedProfile` は**別の接続先の編集シート**を開いて
        //   しまう。`cancelReconnect` は `reconnectingProfileID` を nil に戻すので、
        //   それより前に捕まえておく。
        let target = reconnectingProfileID
        cancelReconnect(userInitiated: false)
        // ★ このエッジに来るのは自動再接続の試行が終わった後（`retryAttempt` を
        //   持つ試行はもう走っていない）なので、`shouldOpenCredentialSheet` に渡す
        //   isRetry は false。編集中（`editingProfile != nil`）なら draft を
        //   作り直さない（既存の規律をそのまま使う）。
        //
        // ★ `store.failed(.reconnectGaveUp)` より**前**に開く: `target` が現在の
        //   選択と違えば `beginEditingProfile` は内部で `select()` を呼び、その
        //   成功経路が `applyIdleState()` を副作用として走らせる。いまの
        //   `store.state` はまだ `.reconnecting` なので `applyIdleState()` は
        //   何もしない（`.off/.notConfigured/.failed/.loading` 以外は default）。
        //   これを `store.failed(...)` の**後**にすると、`applyIdleState()` が
        //   直後に書いた `.failed` を `finished()`/`noProfiles()` へ巻き戻してしまう。
        if let target,
           Self.shouldOpenCredentialSheet(isRetry: false, isEditing: editingProfile != nil) {
            beginEditingProfile(id: target, startingAt: .credential)
        }
        store.failed(.reconnectGaveUp)
    }

    /// はしごを畳む。**タスクと epoch と対象 id を必ず一緒に片付ける**
    /// （片方だけ残すと、次の drop が古い文脈で走る）。
    private func cancelReconnect(userInitiated: Bool) {
        if case .scheduled(_, _, _, let task) = reconnectEpisode { task.cancel() }
        reconnectEpisode = .idle
        reconnectEpoch += 1
        if userInitiated { reconnect.cancel() }
    }

    // MARK: - ログ

    /// 「WARN …」の 1 行（init の `profiles.lastError` と tick の `tunnel.lastErrorText` が共有する）。
    private func appendWarning(_ error: String) {
        append("WARN \(error)")
    }

    private func append(_ text: String) {
        ladder.append(LadderLine(at: Date(), text: text))
        if ladder.count > Self.ladderCapacity {
            ladder.removeFirst(ladder.count - Self.ladderCapacity)
        }
    }
}
