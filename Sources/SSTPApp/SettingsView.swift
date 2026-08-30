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

import SSTPCore
import SwiftUI

struct SettingsView: View {

    /// いま選ばれている資格情報の経路。変更したら即座に保存して結果を出す。
    @State private var strategy: CredentialStrategy = CredentialStrategyStore.current
    @State private var strategyError: String?
    @State private var strategySaved = false


    @ObservedObject var installer: SystemExtensionInstaller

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
        }
    }

    private var systemExtension: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
    /// ★ なぜ画面に出すか: M1 の実測で「System キーチェーンはこの Mac の全 OS
    ///   ユーザーから読める」ことが確定した。対処案は 2 つあり、**どちらが実機で
    ///   動くかは probe ビルドでは測れない**（notarize されていない拡張は有効化
    ///   できない。実測 2026-08-31）。だから両方を出荷版に入れ、ここで切り替えて
    ///   比べられるようにしてある。
    @ViewBuilder
    private var credentialStrategySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("パスワードの保管場所").font(.headline)

            Picker("経路", selection: $strategy) {
                ForEach(CredentialStrategy.allCases, id: \.self) { s in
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
                if strategy == .appSupplied {
                    Label("パスワードはあなたのログインキーチェーンから読みます。"
                          + "設定はターミナルから: security add-generic-password "
                          + "-a <名前> -s sstp-live -w",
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
