// SettingsView.swift — 設定画面。⌘, か「SSTP Client > 設定…」で開く。
//
// 要件（2026-08-29、利用者）: **システム拡張は別途設定画面で設定する。**
//
// なぜ主画面から出したか:
//   システム拡張の有効化は **一度きりの導入作業**で、日々の接続には出てこない。
//   主画面（接続名・接続先・接続ボタン）に常駐させると、毎回読む必要のない
//   文章とボタンが接続操作の周りを埋める。Windows の SSTP 設定が
//   「接続名と接続先だけ」なのと同じ理屈。
//
// 主画面には**状態の 1 行だけ**残す（有効かどうかは接続の前提条件なので、
// 無効なまま接続を押させないために見えている必要がある）。その行からここへ来る。

import AppKit
import SSTPCore
import SwiftUI

struct SettingsView: View {

    /// いま選ばれている資格情報の経路。変更したら即座に保存して結果を出す。
    @State private var strategy: CredentialStrategy = CredentialStrategyStore.current
    @State private var strategyError: String?
    @State private var strategySaved = false


    @ObservedObject var installer: SystemExtensionInstaller
    @ObservedObject var credentialAgent: CredentialAgentRegistration
    @ObservedObject var credentialAgentClient: CredentialAgentClient
    @ObservedObject var credentialBroker: CredentialBrokerRegistration

    var body: some View {
        // ★ 節が 1 つしか無いので `TabView` は使わない。
        //   単一タブの TabView は、タブのチップが信号機ボタンに被って
        //   「壊れた窓」に見える（実測のスクリーンショットで判明）。
        //   節が増えたらそのときに TabView へ戻す。
        systemExtension
        .frame(minWidth: 520, minHeight: 380)
        .navigationTitle("設定")
        .task {
            // 開いた時点の実インストール状態を問い合わせる。
            // やらないと、入っているのに「未インストール」と表示し続ける。
            installer.refreshInstalledState()
            credentialAgent.refresh()
            await refreshCredentialAgentClient()
            credentialBroker.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            credentialAgent.refresh()
            credentialBroker.refresh()
            Task { await refreshCredentialAgentClient() }
        }
    }

    private var systemExtension: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Spacer()
                    Button("状態を再確認") {
                        installer.refreshInstalledState()
                        credentialAgent.refresh()
                        credentialBroker.refresh()
                        Task { await refreshCredentialAgentClient() }
                    }
                    .disabled(credentialAgent.isBusy || credentialBroker.isBusy)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("NetworkExtension のシステム拡張").font(.headline)
                    Spacer()
                    ExtensionStatusChip(installer: installer)
                }

                Text(explanation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button("インストール / 有効化") { installer.activate() }
                        // 過渡状態だけを無効にする。失敗後は必ず再試行できる。
                        .disabled(installer.phase == .submitted)
                    Button("無効化") { installer.deactivate() }
                    Spacer()
                }

                // ★ /Applications 判定は OS のエラーを待たずに先に出す。
                //   ここが原因の失敗は、OS のメッセージだけ見ても分かりにくい。
                if !installer.isInInstallableLocation {
                    Label("この App は /Applications にありません。システム拡張は "
                          + "/Applications 配下の App からしか有効化できません。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().padding(.vertical, 6)
                credentialStrategySection
                credentialAgentSection
                credentialBrokerSection

                if !installer.log.isEmpty {
                    Text("ログ").font(.subheadline).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(installer.log.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.05)))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var credentialAgentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Credential Agent（Gate A準備）").font(.headline)
            Label(credentialAgentStatusText, systemImage: credentialAgentStatusSymbol)
                .font(.callout)
                .foregroundStyle(credentialAgent.state == .enabled ? .green : .secondary)
            Text("登録状態とAgent XPC到達性を別々に表示します。Gate Aは本番経路ではなく、明示的な測定用です。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label(credentialAgentClientStatusText, systemImage: "link")
                .font(.footnote).foregroundStyle(.secondary)
            if let error = credentialAgent.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button("登録") {
                    credentialAgent.register()
                    Task { await refreshCredentialAgentClient() }
                }
                    .disabled(credentialAgent.isBusy || credentialAgent.state == .enabled)
                Button("Agentを回復") {
                    credentialAgentClient.markNotConnected()
                    Task {
                        await credentialAgent.recover()
                        await refreshCredentialAgentClient()
                    }
                }
                    .disabled(credentialAgent.isBusy)
                Button("登録解除") {
                    Task {
                        await credentialAgent.unregister()
                        credentialAgentClient.markNotConnected()
                        await refreshCredentialAgentClient()
                    }
                }
                    .disabled(credentialAgent.isBusy || credentialAgent.state == .notRegistered || credentialAgent.state == .notFound)
                Spacer()
            }
        }
    }

    private func refreshCredentialAgentClient() async {
        guard !credentialAgent.isBusy else { return }
        if credentialAgent.state == .enabled {
            await credentialAgentClient.refreshAvailability()
        } else {
            credentialAgentClient.markNotConnected()
        }
    }

    private var credentialBrokerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Credential Broker（Gate B準備）").font(.headline)
            Label(credentialBrokerStatusText, systemImage: credentialBrokerStatusSymbol)
                .font(.callout)
                .foregroundStyle(credentialBroker.state == .enabled ? .green : .secondary)
            Text("Gate B専用のglobal brokerです。秘密・ユーザー名・Keychain参照は運びません。登録だけではVPN接続を開始しません。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = credentialBroker.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button("Brokerを登録") { credentialBroker.register() }
                    .disabled(credentialBroker.isBusy || credentialBroker.state == .enabled)
                Button("Brokerの登録解除") {
                    Task { await credentialBroker.unregister() }
                }
                    .disabled(credentialBroker.isBusy || credentialBroker.state == .notRegistered || credentialBroker.state == .notFound)
                Spacer()
            }
        }
    }

    private var credentialAgentClientStatusText: String {
        switch credentialAgentClient.availability {
        case .notConnected: return "XPC未接続"
        case .available: return "Agent XPC利用可能（Gate A専用・本番経路ではありません）"
        case .unavailable: return "Agent XPC利用不可"
        }
    }

    private var credentialAgentStatusText: String {
        switch credentialAgent.state {
        case .unknown: return "状態を確認できません"
        case .enabled: return "登録済み・有効"
        case .requiresApproval: return "登録済み・System Settingsで承認が必要です"
        case .notRegistered: return "未登録"
        case .notFound: return "Agentバンドルが見つかりません"
        case .failed: return "状態変更に失敗しました"
        }
    }

    private var credentialAgentStatusSymbol: String {
        switch credentialAgent.state {
        case .enabled: return "checkmark.circle"
        case .requiresApproval: return "hand.raised"
        case .notRegistered: return "circle"
        case .notFound, .failed: return "exclamationmark.triangle"
        case .unknown: return "questionmark.circle"
        }
    }

    private var credentialBrokerStatusText: String {
        switch credentialBroker.state {
        case .unknown: return "状態を確認できません"
        case .enabled: return "登録済み・有効"
        case .requiresApproval: return "登録済み・System Settingsで承認が必要です"
        case .notRegistered: return "未登録"
        case .notFound: return "Brokerバンドルが見つかりません"
        case .failed: return "状態変更に失敗しました"
        }
    }

    private var credentialBrokerStatusSymbol: String {
        switch credentialBroker.state {
        case .enabled: return "checkmark.circle"
        case .requiresApproval: return "hand.raised"
        case .notRegistered: return "circle"
        case .notFound, .failed: return "exclamationmark.triangle"
        case .unknown: return "questionmark.circle"
        }
    }

    /// 状態に応じた説明。**入っているなら「必要です」と言わない**
    /// （2026-08-29 に直した誤り。入っているのに未導入に見えると、
    ///   利用者は要らない作業に時間を使う）。
    private var explanation: String {
        switch installer.phase {
        case .alreadyInstalled(let version, let enabled):
            return enabled
                ? "システム拡張 \(version) が有効です。"
                  + "この Mac の通信をトンネルに通す実体はこれです。ここでの作業はもうありません。"
                : "システム拡張 \(version) は入っていますが無効です。"
                  + "System Settings > 一般 > ログイン項目と機能拡張 で有効にしてください。"
        case .activated:
            return "システム拡張が有効になりました。"
        case .awaitingUserApproval:
            return "有効化の要求は OS に受理されました。"
                 + "System Settings > 一般 > ログイン項目と機能拡張 で承認してください。"
        case .failed:
            return "システム拡張の有効化に失敗しました。下のログを確認してください。"
        case .idle, .submitted:
            return "この Mac の通信をトンネルに通すには、NetworkExtension のシステム拡張を"
                 + "一度インストールする必要があります。有効化には macOS の承認が要ります。"
        }
    }

    /// 資格情報の経路の選択。
    ///
    /// ★ System キーチェーンは全 OS ユーザーから読め、appSupplied の provider-message
    ///   は実機で届かなかったため、v22 の production 選択肢は rootFile だけに固定する。
    @ViewBuilder
    private var credentialStrategySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("パスワードの保管場所").font(.headline)

            Picker("経路", selection: $strategy) {
                ForEach(CredentialStrategy.availableCases, id: \.self) { s in
                    Text(s.displayName).tag(s)
                }
            }
            .pickerStyle(.radioGroup)
            .onChange(of: strategy) { _, newValue in
                strategySaved = false
                strategyError = CredentialStrategyStore.save(newValue)
                if strategyError == nil { strategySaved = true }
            }

            // 選んだ経路の性質を**そのまま**出す。良く見せない。
            VStack(alignment: .leading, spacing: 4) {
                Label(strategy.closesCrossUserBoundary
                      ? "この Mac の他の OS ユーザーからは読めません"
                      : "この Mac のすべての OS ユーザーから読めます（実測済み）",
                      systemImage: strategy.closesCrossUserBoundary
                      ? "lock.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(strategy.closesCrossUserBoundary ? .green : .orange)
                Label(strategy.worksWithoutLoggedInUser
                      ? "サインインしていなくても接続できます"
                      : "接続にはこの App が動いている必要があります",
                      systemImage: strategy.worksWithoutLoggedInUser
                      ? "power" : "person.crop.circle")
                    .foregroundStyle(.secondary)
                if strategy == .rootFile {
                    Label("保存時の暗号化はありません（FileVault が全体を守ります）。"
                          + "設定はターミナルから: sudo sstpcred --install-file --user <名前>",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

            if let strategyError {
                Label(strategyError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if strategySaved {
                Label("保存しました。次の接続から反映されます。", systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(.green)
            }
        }
    }

}

/// 拡張の状態を 1 行で示すチップ。設定画面と主画面の**両方が同じものを読む**
/// （文言を 2 箇所で組み立てると必ず食い違う）。
struct ExtensionStatusChip: View {

    @ObservedObject var installer: SystemExtensionInstaller

    var body: some View {
        switch installer.phase {
        case .idle:
            Text("未インストール").font(.caption).foregroundStyle(.secondary)
        case .submitted:
            Text("要求中…").font(.caption).foregroundStyle(.secondary)
        case .awaitingUserApproval:
            // ★「送信した」を「有効になった」と表示しない。人の承認が必要。
            Label("System Settings で承認してください", systemImage: "hand.raised.fill")
                .font(.caption).foregroundStyle(.orange)
        case .activated:
            Label("有効", systemImage: "checkmark.seal.fill")
                .font(.caption).foregroundStyle(.green)
        case .alreadyInstalled(let version, let enabled):
            Label(enabled ? "有効 \(version)" : "無効 \(version)",
                  systemImage: enabled ? "checkmark.seal.fill" : "pause.circle")
                .font(.caption).foregroundStyle(enabled ? .green : .orange)
        case .failed(let code, _):
            Label(code, systemImage: "xmark.octagon.fill")
                .font(.caption).foregroundStyle(.red)
        }
    }
}
