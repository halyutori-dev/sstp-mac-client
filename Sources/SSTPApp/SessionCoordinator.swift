// SessionCoordinator.swift — 画面と `TunnelController`（NE トンネル）の間。MainActor 上に住む。
//
// 役割:
//   * ユーザーが編集する接続設定を持つ（host / port / SNI / user / 認証方式 / 秘密の由来）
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

/// 秘密の由来の選択。**この 2 つ以外の経路は存在しない。**
enum PasswordSourceChoice: String, CaseIterable, Identifiable {
    case keychain
    case typed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keychain: return "Keychain"
        case .typed:    return "この場で入力"
        }
    }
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

    // MARK: 接続設定（ユーザーが編集する面）

    @Published var host: String = DefaultEndpoint.host
    @Published var port: String = String(DefaultEndpoint.port)
    /// 空なら host をそのまま SNI に使う。IP リテラルを host にした場合は必須。
    @Published var sni: String = DefaultEndpoint.host
    @Published var username: String = DefaultEndpoint.user
    /// ★ 既定は **MS-CHAPv2**。
    ///
    /// 訂正（2026-08-29）: 以前ここには「この live サーバは PAP しか提供しない」と
    /// 書いてあったが**誤りだった**。PPP では認証方式はサーバが提案し、クライアントは
    /// Configure-Nak で対案を出せる（RFC 1661 §5.3）。実装が提案された PAP を無条件に
    /// Ack していたので PAP になっていただけで、Nak して対案すると
    /// `AUTH ok method=mschapv2` まで通る（実測）。
    /// PAP は平文なので、明示的に選び同意した場合だけ使う。
    /// ★ MS-CHAPv2 固定。PAP は型から消してあるので選択肢が 1 つしかない。
    ///   EAP を実装したら選べるようになる。
    let auth: RequestedAuthMethod = .msChapV2
    @Published var passwordSource: PasswordSourceChoice = .keychain
    /// 経路の広さ。`all` は全通信をトンネルへ（DNS も奪う）。既定は VPN 内部レンジのみ。
    @Published var routesMode: String = "vpn-subnet"
    /// `SecureField` の入力。接続に使った直後に空へ戻す（画面にも残さない）。
    @Published var typedPassword: String = ""

    // MARK: 表示

    @Published private(set) var ladder: [LadderLine] = []
    /// 平文送信の開示シート。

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

    init(store: AppTunnelStore) {
        self.store = store
        // 契約の `loading` は「構成を読む前に off を描いてしまわない」ための段。
        // このアプリの構成は定数なので、初期化のこの時点で読み終わっている。
        // 凍結面に `configLoaded()` は無く、`.idle` へ落ちるミューテータは
        // `finished()` だけなのでそれを使う（面が増えたら差し替える）。
        store.finished()
        append("SSTP Client — セッションは張れますが、この Mac の経路は変わりません。")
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
            // 契約上は NE の有無と無関係に到達しうる状態（`reachableWithoutNetworkExtension`
            // は true）。ただし**このアプリでは到達しない**: 接続先は `DefaultEndpoint` の
            // 定数で常に埋まっており、凍結面のミューテータに `.notConfigured` を作るものが
            // 1 つも無い。接続先を登録する画面が生えたらここがその入口になる。
            break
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
        guard effectiveServerName() != nil else {
            store.failed(.cannotReachServer(detail: "ホスト名か SNI が不正です"))
            return
        }
        // ★ 同意フローは無くなった（2026-08-29）。PAP を型から消したので、
        //   平文を送る可能性が無く、人に同意を求める理由も無い。
        startSession()
    }

    func disconnect() {
        store.beginDisconnecting()
        append("切断します。")
        Task { [weak self] in
            await self?.tunnel.disconnect()
        }
    }

    /// SNI（= `TLSEndpoint.serverName`）。同意はこの名前に紐づく。
    func effectiveServerName() -> String? {
        let override = sni.trimmingCharacters(in: .whitespaces)
        return try? TLSEndpoint.resolveServerName(
            host: host.trimmingCharacters(in: .whitespaces),
            sniOverride: override.isEmpty ? nil : override)
    }

    private func startSession() {
        guard let portNumber = Int(port.trimmingCharacters(in: .whitespaces)),
              portNumber > 0, portNumber <= 65_535 else {
            store.failed(.cannotReachServer(detail: "ポート番号が不正です"))
            return
        }
        let user = username.trimmingCharacters(in: .whitespaces)
        guard !user.isEmpty else {
            store.failed(.unexpected(detail: "ユーザー名が空です"))
            return
        }
        // ★ パスワードはこのアプリでは扱えない。拡張は root で動くので System
        //   キーチェーンを読み、アプリはサンドボックス下の非 root なのでそこに書けない。
        //   導入は一度だけ `sudo build/sstpcred --install --user <name>`。
        //   だから passwordSource の選択はここでは使わない（UI 側に注意書きを出す）。
        typedPassword = ""

        ladder = []
        establishedAt = nil
        echoCount = 0
        store.beginConnecting(stage: .tls)
        let sniOverride = sni.trimmingCharacters(in: .whitespaces)
        append("接続開始 \(host):\(portNumber) auth=\(auth.rawValue) routes=\(routesMode)")
        append("資格情報は System キーチェーン (\(VPNCredentialStore.service)) から拡張が読みます。")

        let endpoint = TunnelController.Endpoint(
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNumber,
            sni: sniOverride,
            username: user,
            auth: auth,
            routes: routesMode)

        reachedConnected = false
        // ★ 前回の理由を消す。消さないと古い失敗が今回の理由として出る。
        ProviderStatusChannel.clear()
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
            // ★ `routed` は `routes == "all"` のときだけ true。`vpn-subnet` では
            //   VPN 内部レンジしか通らないので、見出しで「接続済み」と言い切ると
            //   過大主張になる。詳細行に実際の経路モードが出る。
            store.established(address: "—（拡張が保持）",
                              dns: [],
                              routed: tunnel.isRouted)
        case .disconnecting:
            store.beginDisconnecting()
        case .disconnected:
            guard lastSyncedStatus != nil, lastSyncedStatus != .disconnected else { break }
            if reachedConnected {
                // 接続していたものが切れた/切った → 未接続へ戻るのが正しい。
                store.finished()
                append("未接続に戻りました。")
            } else {
                // ★ 一度も connected に到達せずに戻った = **失敗**。
                //   ここで `finished()`（未接続）にすると、原因も出さずに
                //   「押したけど何も起きなかった」ように見える。それは黙った失敗。
                //   理由は拡張のプロセス内にしかないので、読み方を文言で示す。
                // ★ 理由は拡張のプロセス内にしかないので、共有 App Group 経由で受け取る。
                //   受け取れなければ**知らないと言う**。適当なエラーコードで埋めると
                //   誤誘導する（実測: 「サーバ側で SSTP が有効か確認してください」と出た）。
                if let f = ProviderStatusChannel.lastFailure() {
                    store.failed(.unexpected(detail: f.reason))
                    append("接続に失敗しました: \(f.reason)")
                } else {
                    store.failed(.unexpected(detail:
                        "connected に到達せず切断されました。理由は拡張のログにあります"))
                    append("接続に失敗しました（理由を取得できませんでした）。")
                    append("拡張側の理由は次で読めます:")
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
            // ★ routed: false を固定する。このビルドには NetworkExtension の
            //   packet tunnel provider も utun も無いので、システムのトラフィックは
            //   このセッションを通らない。true になる条件はただ 1 つ:
            //   **NE プロバイダが utun を上げ、そこへ既定経路を差すこと**。
            //   トグルは作らない（嘘をつける余地を UI に残さないため）。
            store.established(address: address, dns: dns, routed: false)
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
