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
        CommandLine.arguments.contains("--ui-sheet-credential") ? .credential : .form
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

    func removeSelectedProfile() {
        guard let p = profiles.selected else { return }
        profiles.remove(id: p.id)
        append("接続先を削除しました: \(p.name)")
        applyIdleState()
    }

    func select(_ profile: ConnectionProfile) {
        profiles.select(id: profile.id)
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
        case .configBlocked, .armed, .reconnecting, .autoConnectDisabledByLoopGuard:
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

    private func startSession(_ profile: ConnectionProfile) {
        // ★ パスワードはこのアプリでは扱えない。拡張は root で動くので System
        //   キーチェーンを読み、アプリはサンドボックス下の非 root なのでそこに書けない。
        //   導入は一度だけ `sudo ./build/sstpcred --install --user <name>`
        //   （プロファイル登録時のダイアログがこのコマンドを出す）。
        ladder = []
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
            routes: routesMode)

        reachedConnected = false
        // ★ 前回のセッションの記録を消す。消さないと古いアドレス／古い失敗理由が
        //   今回のものとして画面に出る。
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
            store.advance(to: .finalizing)
        case .connected:
            reachedConnected = true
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
