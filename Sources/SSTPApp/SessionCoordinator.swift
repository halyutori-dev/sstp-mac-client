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
import SSTPUI

/// 既定の接続先。`scripts/live-session.sh` の既定値と同じ（実測済みの endpoint）。
/// パスワードは**ここには無い**。login Keychain の項目だけが持つ。
enum DefaultEndpoint {
    static let host = "vpn624027891.vpnazure.net"
    static let port = 443
    static let user = "test"
    static let keychainService = "sstp-live"
}

struct LadderLine: Identifiable, Sendable {
    let id = UUID()
    let at: Date
    let text: String
}

@MainActor
final class SessionCoordinator: ObservableObject {

    /// ログの上限。長時間セッションで無限に伸びないようにする。
    private static let ladderCapacity = 300

    let store: AppTunnelStore

    // MARK: 接続設定（保存された接続先から選ぶ）

    /// 保存された接続先。画面の一覧もここを読む。
    let profiles: ProfileStoreObject

    /// 編集中の下書き（nil ならシートは閉じている）。
    @Published var editingProfile: ProfileDraft?
    /// シートを開いたときに最初に出すページ。検証用の CLI フラグでだけ動く
    /// （実装者は UI をクリックできないので、2 ページ目を目で見る手段が必要）。
    var sheetInitialPage: ProfileEditorSheet.Page {
        DevSwitches.opensCredentialSheet ? .credential : .form
    }
    /// プロファイルの保存に失敗した理由。**黙って捨てない。**
    @Published var profileError: String?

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
    let tunnel = TunnelController()
    private var statusSync: Task<Void, Never>?
    private var lastSyncedStatus: NEVPNStatus?
    /// この試行で一度でも connected に到達したか。
    /// **到達せずに disconnected へ戻ったら「失敗」**であって「未接続」ではない。
    private var reachedConnected = false
    private var consumer: Task<Void, Never>?
    private var establishedAt: ContinuousClock.Instant?
    private var echoCount = 0

    // MARK: 自動再接続
    //
    // ★ 設計の要点（Fable のレビューを受けて確定）:
    //   * **アプリ側**に置く。拡張に置くと、試行回数・諦め・ガードをアプリへ伝える
    //     経路が無いので（4 通り実測で全滅）、画面が嘘をつくしかなくなる。
    //   * `isOnDemandEnabled` は使わない。あれは自動**接続**（要求で起動）であって
    //     自動**再**接続ではなく、利用者の切断と戦う。
    //   * 再試行するのは **一度 connected に到達したセッション**が落ちたときだけ。
    //     手動接続の失敗は再試行しない（初回の失敗は資格情報や宛先の誤りが多く、
    //     繰り返すとアカウントをロックしうる。理由は分類できないので構造で縛る）。
    //   * フラグは**キャッシュしない**。判断のたびにプロファイルから読み直す。
    /// 決定の算術だけを持つ純粋な型（時計は渡す）。
    private var reconnect = ReconnectPolicy()
    /// 待ち→試行の 1 本だけ。**armed は必ず 1 つ**（下の epoch と対で保証する）。
    private var reconnectTask: Task<Void, Never>?
    /// 世代番号。cancel 済みのタスクが後から再開しても、epoch が古ければ何もしない。
    private var reconnectEpoch = 0
    /// いま再接続の対象になっているプロファイル。**選択とは独立**
    /// （利用者が別の接続先を選んでも、落ちた方のはしごは落ちた方に紐づく）。
    private var reconnectingProfileID: UUID?
    /// 利用者が切断を要求したか。要求後に届く `disconnected` を「切断」と誤読しない。
    private var userRequestedStop = false

    init(store: AppTunnelStore, profiles: ProfileStoreObject = ProfileStoreObject()) {
        self.store = store
        self.profiles = profiles
        // 契約の `loading` は「構成を読む前に off を描いてしまわない」ための段。
        // 保存された接続先はここで読み終わっているので、この時点で先へ進める。
        //
        // ★ 接続先が 1 件も無いなら `.notConfigured`（未設定）へ。**`.off`（未接続）に
        //   しない。** 未接続として描くと「接続」ボタンが出て、押すと宛先の無い接続を
        //   試し、画面は理由も出さずに戻る（このリポジトリで何度も踏んだ黙った失敗）。
        applyIdleState()
        if let error = profiles.lastError { profileError = error; append("WARN \(error)") }
        if let p = profiles.selected {
            append("接続先: \(p.name) — \(p.destinationLabel)")
        } else {
            append("接続先が登録されていません。「追加」から登録してください。")
        }
    }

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
        profileError = nil
        editingProfile = .new()
    }

    func beginEditingSelectedProfile() {
        guard let p = profiles.selected else { return beginAddingProfile() }
        profileError = nil
        editingProfile = ProfileDraft(editing: p)
    }

    /// シートの確認を通った値を保存する。
    func commitProfile(_ profile: ConnectionProfile) {
        do {
            try profiles.save(profile)
            append("接続先を保存しました: \(profile.name) — \(profile.destinationLabel)")
            profileError = nil
        } catch {
            profileError = "\(error)"
            append("FAILED 接続先を保存できませんでした: \(error)")
        }
        applyIdleState()
    }

    /// ★ 戻り値を必ず見る。read-only の保存では削除が起きないので、
    ///   見ないと**起きていない成功を画面へ報告する**（ladder は描画される）。
    func removeSelectedProfile() {
        guard let p = profiles.selected else { return }
        guard profiles.remove(id: p.id) else {
            let why = profiles.lastError ?? "保存が read-only のため変更できません。"
            profileError = why
            append("FAILED 接続先を削除できませんでした: \(why)")
            applyIdleState()
            return
        }
        profileError = nil
        append("接続先を削除しました: \(p.name)")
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
            disconnect()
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
            cancelReconnect(userInitiated: true)
            if tunnel.status == .disconnected || tunnel.status == .invalid {
                // 落ちているものを切断しに行かない。そのまま未接続へ。
                append("自動再接続を中止しました。")
                store.finished()
                applyIdleState()
            } else {
                disconnect()
            }
        case .autoConnectDisabledByLoopGuard:
            // 契約の `actionTitle` は「自動接続を再開」。ガードの履歴を消して接続し直す。
            reconnect.clearGuardHistoryAndResume()
            append("自動再接続を再開します。")
            requestConnect()
        case .configBlocked, .armed:
            // NetworkExtension が無いこのビルドでは到達しない
            // （`TunnelUIState.reachableWithoutNetworkExtension` が false の集合）。
            break
        }
    }

    var isBusy: Bool {
        switch store.state {
        case .connecting, .sessionEstablished, .disconnecting, .reconnecting: return true
        default: return false
        }
    }

    // MARK: - 接続

    func requestConnect() {
        guard let profile = profiles.selected else {
            // 一覧が空 = 未設定。**失敗として描かない**（壊れてはいない）。
            store.noProfiles()
            append("接続先が登録されていません。")
            return
        }
        guard effectiveServerName(of: profile) != nil else {
            store.failed(.cannotReachServer(detail: "接続先の名前が不正です"))
            return
        }
        // ★ 同意フローは無くなった（2026-08-29）。PAP を型から消したので、
        //   平文を送る可能性が無く、人に同意を求める理由も無い。
        startSession(profile)
    }

    func disconnect() {
        // ★ 利用者が押した切断のあとに届く `disconnected` を「予期しない切断」と
        //   読み違えないための印。これが無いと、切断ボタンが再接続を起動する。
        userRequestedStop = true
        cancelReconnect(userInitiated: true)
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

    /// 接続を始める。
    /// - Parameter isRetry: 自動再接続の試行か。**手動のときはエンジンをリセットする**
    ///   （休眠を解き、試行回数を戻す）。再試行のときは回数を保つ。
    private func startSession(_ profile: ConnectionProfile, isRetry: Bool = false) {
        if !isRetry {
            reconnect.resetForManualConnect()
            cancelReconnect(userInitiated: false)
        }
        // ★ パスワードはこのアプリでは扱えない。拡張は root で動くので System
        //   キーチェーンを読み、アプリはサンドボックス下の非 root なのでそこに書けない。
        //   導入は一度だけ `sudo ./build/sstpcred --install --user <name>`
        //   （プロファイル登録時のダイアログがこのコマンドを出す）。
        // ★ 自動再接続の試行ではログを消さない。
        //   消すと「切れました → 2 秒待って再接続します（1/5）」という**経緯が消え**、
        //   利用者から見ると勝手に繋ぎ直されただけになる。理由を渡す経路が無い以上、
        //   このログが唯一の窓なので、再試行の系列は 1 本に繋げて残す。
        if !isRetry { ladder = [] }
        establishedAt = nil
        echoCount = 0
        store.beginConnecting(stage: .tls)
        append("接続開始 \(profile.name) — \(profile.destinationLabel) "
               + "auth=\(profile.auth.rawValue) routes=\(routesMode)")
        append("資格情報は System キーチェーン (\(VPNCredentialStore.service)) から拡張が読みます。")

        let endpoint = TunnelController.Endpoint(
            host: profile.host,
            port: profile.port,
            sni: profile.sni,
            username: profile.username,
            auth: profile.auth,
            routes: routesMode,
            profileID: profile.id)

        reachedConnected = false
        userRequestedStop = false
        tunnel.clearProviderStatus()
        startStatusSync()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.tunnel.connect(endpoint)
                self.append("トンネルの開始を要求しました。状態は毎秒読み直します。")
            } catch {
                self.append("FAILED \(error)")
                self.store.failed(.unexpected(detail: String(describing: error)))
            }
        }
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

    private func syncFromTunnel() {
        let status = tunnel.status
        defer { lastSyncedStatus = status }
        // 変化したときだけログに出す（毎秒書くと読めなくなる）。
        if lastSyncedStatus != status {
            append("状態: \(tunnel.statusText) routes=\(tunnel.configuredRoutes)")
        }
        switch status {
        case .connecting, .reasserting:
            // 再接続中は「接続中」ではなく「再接続中 n 回目」と描く
            // （勝手に始まった再試行と、利用者が押した接続は区別できなければならない）。
            if let attempt = reconnectAttemptInFlight {
                store.beginReconnecting(attempt: attempt, of: ReconnectPolicy.maxAttempts)
            } else {
                store.advance(to: .finalizing)
            }
        case .connected:
            reachedConnected = true
            // 到達したので試行回数を戻す（エピソードの履歴は残す = flap を数えるため）。
            reconnect.registerConnected()
            finishReconnectAttempt(succeeded: true)
            if establishedAt == nil { establishedAt = .now }
            // ★ アドレスと実際に入った経路は**拡張のプロセス内にしかない**ので、
            //   `sendProviderMessage` で問い合わせた実測値を使う（`TunnelController`）。
            //   届いていなければ「不明」と言う — 範囲を捏造しない
            //   （画面に出した範囲を利用者は確かめる手段を持たない）。
            store.established(address: tunnel.assignedAddress ?? "不明（拡張から未受信）",
                              dns: [],
                              scope: tunnel.routeScope)
        case .disconnecting:
            store.beginDisconnecting()
        case .disconnected:
            guard lastSyncedStatus != nil, lastSyncedStatus != .disconnected else { break }
            // 自動再接続の試行中に届いた `disconnected` は「その試行の失敗」であって
            // 新しいエピソードではない（poll のエッジで区別する）。
            if reconnectingProfileID != nil, !userRequestedStop {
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
            } else {
                // ★ 一度も connected に到達せずに戻った = **失敗**。
                //   ここで `finished()`（未接続）にすると、原因も出さずに
                //   「押したけど何も起きなかった」ように見える。それは黙った失敗。
                //   理由は拡張のプロセス内にしかないので、読み方を文言で示す。
                // ★ 理由は拡張のプロセス内にしかない。渡す経路は 2 つ潰したうえで
                //   「root が group container 内のファイルへ書く」に落ち着いた
                //   （UserDefaults は /var/root 配下・`sendProviderMessage` は未達。
                //   どちらも実測）。読めなければ**知らないと言う**。
                //   適当なエラーコードで埋めると誤誘導する
                //   （実測: 「サーバ側で SSTP が有効か確認してください」と出た）。
                if let reason = tunnel.providerFailureReason {
                    store.failed(.unexpected(detail: reason))
                    append("接続に失敗しました: \(reason)")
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

    /// いま何回目の試行が飛んでいるか（飛んでいなければ nil）。
    private var reconnectAttemptInFlight: Int?

    /// 待ち時間を人が読む形にする。`Duration` の既定の説明は "2.0 seconds" で、
    /// 画面に出す語ではない。
    private func humanReadable(_ duration: Duration) -> String {
        "\(duration.components.seconds) 秒"
    }

    /// 予期しない切断を受けて、再接続するかを決める。
    /// - Returns: エンジンが引き受けたら true（呼び出し側は通常の失敗処理をしない）。
    private func considerAutoReconnect() -> Bool {
        // ★ どのプロファイルで張っていたかは **NE の構成から**読む。
        //   アプリを再起動していても読めるので、再起動後に落ちた場合も
        //   接続先ごとの設定を守れる。
        let id = tunnel.configuredProfileID ?? profiles.selected?.id
        guard let id, let profile = profiles.profileSet.profiles.first(where: { $0.id == id })
        else {
            // どのプロファイルか特定できない → **再接続しない**（fail-closed）。
            append("切断されましたが、どの接続先のものか特定できないため再接続しません。")
            return false
        }

        // ★ フラグはここで**読み直す**（キャッシュしない）。利用者が編集したら即効く。
        switch reconnect.registerDropAndDecide(autoReconnectEnabled: profile.autoReconnect,
                                               now: .now) {
        case .doNotReconnect:
            return false
        case .wait(let delay, let attempt, let total):
            append("接続が切れました。\(humanReadable(delay)) 待って再接続します（\(attempt)/\(total)）。")
            armReconnect(profile: profile, delay: delay, attempt: attempt, of: total)
            return true
        case .giveUp:
            // ここには来ない（drop の判断で giveUp は返らない）が、契約上は扱う。
            store.failed(.reconnectGaveUp)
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
        reconnectTask?.cancel()
        reconnectEpoch += 1
        let epoch = reconnectEpoch
        reconnectingProfileID = profile.id
        reconnectAttemptInFlight = nil
        store.beginReconnecting(attempt: attempt, of: total)

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, epoch == self.reconnectEpoch else { return }
            self.fireReconnect(profileID: profile.id, attempt: attempt, epoch: epoch)
        }
    }

    private func fireReconnect(profileID: UUID, attempt: Int, epoch: Int) {
        guard epoch == reconnectEpoch else { return }
        // ★ 発火の瞬間にもう一度プロファイルを引き直す。
        //   待っている間に消された／OFF にされた／ホストを直された可能性がある。
        guard let profile = profiles.profileSet.profiles.first(where: { $0.id == profileID })
        else {
            append("接続先が無くなったため、自動再接続をやめます。")
            cancelReconnect(userInitiated: false)
            applyIdleState()
            return
        }
        guard profile.autoReconnect else {
            append("自動再接続が OFF に変更されたため、やめます。")
            cancelReconnect(userInitiated: false)
            applyIdleState()
            return
        }
        reconnectAttemptInFlight = attempt
        append("再接続を試みます（\(attempt)/\(ReconnectPolicy.maxAttempts)）: \(profile.name)")
        startSession(profile, isRetry: true)
    }

    /// 試行が決着した。成功なら片付け、失敗なら次を判断する。
    private func finishReconnectAttempt(succeeded: Bool) {
        guard reconnectingProfileID != nil else { return }
        if succeeded {
            append("再接続できました。")
            cancelReconnect(userInitiated: false)
            return
        }
        let profileID = reconnectingProfileID
        reconnectAttemptInFlight = nil
        switch reconnect.registerAttemptFailureAndDecide(now: .now) {
        case .wait(let delay, let attempt, let total):
            guard let profileID,
                  let profile = profiles.profileSet.profiles.first(where: { $0.id == profileID })
            else {
                cancelReconnect(userInitiated: false)
                applyIdleState()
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
        case .loopGuardTripped:
            append("短時間に切断が繰り返されたため、自動再接続を止めました。")
            cancelReconnect(userInitiated: false)
            store.autoConnectPaused()
        case .doNotReconnect:
            cancelReconnect(userInitiated: false)
            applyIdleState()
        }
    }

    /// はしごを畳む。**タスクと epoch と対象 id を必ず一緒に片付ける**
    /// （片方だけ残すと、次の drop が古い文脈で走る）。
    private func cancelReconnect(userInitiated: Bool) {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectEpoch += 1
        reconnectingProfileID = nil
        reconnectAttemptInFlight = nil
        if userInitiated { reconnect.cancel() }
    }

    private func applyLadder(_ event: SSTPSessionEvent) {
        switch event {
        case .ack:
            advanceIfConnecting(.sstpControl)
        case .lcpOpened:
            advanceIfConnecting(.auth)
        case .authOK:
            advanceIfConnecting(.ipcp)
        case .ipcpOpened(let address, let dns):
            establishedAt = ContinuousClock.now
            // ★ 経路の範囲は**いま選ばれているモードと払い出しアドレス**から組む。
            //   ここは driver を直に回す経路（現在の GUI は NE 経由なので通らない）。
            //   固定値を書き込むと、経路を変えても表示が変わらない嘘になる。
            store.established(address: address, dns: dns,
                              scope: RouteScope(mode: routesMode, assignedAddress: address))
            store.updateLiveness(livenessSample())
        case .callConnectedSent:
            store.updateLiveness(livenessSample())
        case .echoOK(let count):
            echoCount = count
            store.updateLiveness(livenessSample())
        }
    }

    /// `TunnelStore.advance(to:)` は phase を見ずに `.connecting` へ書き換える
    /// （U1 の設計。段を戻さないのは呼び出し側の責任）。中止した直後にバッファ済みの
    /// ラダーイベントが 1 つ届くと `disconnecting` / `idle` が `connecting` に
    /// 引き戻されるので、ここで接続中に限定する。
    private func advanceIfConnecting(_ stage: ConnectingStage) {
        guard case .connecting = store.state else { return }
        store.advance(to: stage)
    }

    /// driver のイベント面から **実際に観測できるものだけ** で `LivenessSample` を組む。
    ///
    /// * `lcpEchoEverAnswered` … `ECHO ok n=` が来たかどうかで直接わかる。
    /// * `lcpEchoConsecutiveMisses` … driver は miss を外へ出さないので**数えられない**。
    /// * `lastRecvAt` … 同上。SSTP 層の freshness も外に出ていない。
    ///
    /// 観測していない値を埋めると、reducer は 15 秒後に `dead`（= 画面上は
    /// 「接続できませんでした」）を宣告する。それは測っていない死なので、
    /// D10 の fail-open をそのまま使う: `sstpFreshnessEnabled = false` にして
    /// 「死活を確認できません」（echo 到着後は「応答あり」）を出す。
    private func livenessSample() -> LivenessSample {
        LivenessSample(lastRecvAt: nil,
                       lastSendAt: nil,
                       establishedAt: establishedAt,
                       lcpEchoConsecutiveMisses: 0,
                       lcpEchoEverAnswered: echoCount > 0,
                       sstpFreshnessEnabled: false)
    }

    // MARK: - ログ

    private func append(_ text: String) {
        ladder.append(LadderLine(at: Date(), text: text))
        if ladder.count > Self.ladderCapacity {
            ladder.removeFirst(ladder.count - Self.ladderCapacity)
        }
    }
}
