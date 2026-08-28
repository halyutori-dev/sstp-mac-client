// SessionCoordinator.swift — 画面と `LiveSessionRunner` の間。MainActor 上に住む。
//
// 役割:
//   * ユーザーが編集する接続設定を持つ（host / port / SNI / user / 認証方式 / 秘密の由来）
//   * 「主アクション」1 つを状態から解釈する（ボタンの**文言**は契約が決める。
//     ここが決めるのは押されたときの**意味**だけ）
//   * runner から流れてくる `SessionSignal` を store のミューテータへ写す
//   * ラダーのログ行を持つ（store は凍結面なのでログを持たない）
//
// ★ store はこのクラスが 1 個だけ持ち、ウインドウとメニューバーの両方がその
//   同じインスタンスを読む。両サーフェスが食い違う余地を構造的に消すのが目的。

import AppKit
import Foundation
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
    /// 既定は PAP。**実測: この live サーバは PAP しか提供しない**
    /// （MS-CHAPv2 を要求すると `peer_requires_pap_but_mschapv2_was_requested`）。
    @Published var auth: RequestedAuthMethod = .pap
    @Published var passwordSource: PasswordSourceChoice = .keychain
    /// `SecureField` の入力。接続に使った直後に空へ戻す（画面にも残さない）。
    @Published var typedPassword: String = ""

    // MARK: 表示

    @Published private(set) var ladder: [LadderLine] = []
    /// 平文送信の開示シート。
    @Published var disclosureIsPresented = false
    /// 開示シートのトグル。**必ず false から始まる。pre-tick しない。**
    @Published var disclosureToggleIsOn = false

    private let runner = LiveSessionRunner()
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
        guard let serverName = effectiveServerName() else {
            store.failed(.cannotReachServer(detail: "ホスト名か SNI が不正です"))
            return
        }
        guard auth == .pap else {
            startSession(consent: nil)
            return
        }
        // ★ PAP は平文。**最初の接続の前に**開示する。毎回トグルを倒してから出す
        //   ので、前回の同意が今回に持ち越されることはない。
        disclosureToggleIsOn = false
        disclosureIsPresented = true
        append("PAP（平文）の同意を求めています: \(serverName)")
    }

    /// 開示シートの「PAP で接続」。トグルが on でなければ `accepted` が nil を返すので
    /// ここから先へは進めない（ボタン側でも disabled にしてある = 二重の錠）。
    func confirmDisclosure() {
        defer {
            disclosureIsPresented = false
            disclosureToggleIsOn = false      // 同意を残さない
        }
        guard let serverName = effectiveServerName(),
              let acceptance = PlaintextDisclosureAcceptance.accepted(
                server: serverName, toggleIsOn: disclosureToggleIsOn) else {
            append("同意が得られなかったので接続しません。")
            return
        }
        startSession(consent: acceptance)
    }

    func cancelDisclosure() {
        disclosureIsPresented = false
        disclosureToggleIsOn = false
        append("平文送信に同意しなかったため接続を中止しました。")
    }

    func disconnect() {
        store.beginDisconnecting()
        append("切断します。")
        Task { await runner.stop() }
    }

    /// SNI（= `TLSEndpoint.serverName`）。同意はこの名前に紐づく。
    func effectiveServerName() -> String? {
        let override = sni.trimmingCharacters(in: .whitespaces)
        return try? TLSEndpoint.resolveServerName(
            host: host.trimmingCharacters(in: .whitespaces),
            sniOverride: override.isEmpty ? nil : override)
    }

    private func startSession(consent: PlaintextDisclosureAcceptance?) {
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

        let credential: CredentialSource
        switch passwordSource {
        case .keychain:
            credential = .keychain(service: DefaultEndpoint.keychainService, account: user)
        case .typed:
            guard !typedPassword.isEmpty else {
                store.failed(.unexpected(detail: "パスワードが入力されていません"))
                return
            }
            credential = .typed(username: user, secret: Array(typedPassword.utf8))
            typedPassword = ""       // 画面にも残さない
        }

        ladder = []
        establishedAt = nil
        echoCount = 0
        store.beginConnecting(stage: .tls)
        let sniOverride = sni.trimmingCharacters(in: .whitespaces)
        append("接続開始 \(host):\(portNumber) auth=\(auth.rawValue) "
               + "secret=\(passwordSource == .keychain ? "keychain" : "入力値")")

        let (stream, continuation) =
            AsyncStream<SessionSignal>.makeStream(bufferingPolicy: .bufferingNewest(512))
        consumer?.cancel()
        consumer = Task { [weak self] in
            // MainActor を継承した 1 本の consumer。ここが順序の唯一の担保。
            for await signal in stream { self?.apply(signal) }
        }

        let config = SessionConfig(host: host.trimmingCharacters(in: .whitespaces),
                                   port: portNumber,
                                   sniOverride: sniOverride.isEmpty ? nil : sniOverride,
                                   auth: auth)
        Task {
            await runner.start(config: config, credential: credential,
                               consent: consent, into: continuation)
        }
    }

    // MARK: - runner からの観測を store へ

    private func apply(_ signal: SessionSignal) {
        switch signal {
        case .ladder(let event):
            // 文言は凍結面の 1 箇所から。ここで別の書式を作らない。
            append(SSTPLadder.line(for: event))
            applyLadder(event)
        case .failed(let error):
            append("FAILED \(error.code) \(error.message)")
            store.failed(error)
        case .stopped:
            store.finished()
            append("未接続に戻りました。")
        case .note(let text):
            append(text)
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
