// MainWindowView.swift — ウインドウ側のサーフェス。
//
// ★ 表示語彙はすべて `store.presentation` から取る。タイトル・詳細・アイコン・
//   ボタン文言・警告色を**ここで導出しない**。導出をここに書いた瞬間に
//   メニューバー側と食い違うので、それを構造的に禁じている。
//
// 契約に無い文言はこのファイルにあるものだけ（フォームのラベルと、下部の恒常的な
// 注意書き 1 文）。恒常的な注意書きは「セッション状態に依らないビルドの制約」なので
// presentation には載らない — 報告に明記してある。

import AppKit
import SSTPCore
import SSTPUI
import SwiftUI

struct MainWindowView: View {

    @ObservedObject var store: AppTunnelStore
    @ObservedObject var coordinator: SessionCoordinator
    @ObservedObject var installer: SystemExtensionInstaller

    var body: some View {
        let presentation = store.presentation
        // ★ ScrollView で包む。節を 1 つ足したときに、内容が枠を超えて
        //   **ヘッダ（状態表示と主ボタン）が枠外へ押し出されて消えた**（実測）。
        //   画面外に描かれたボタンは「無反応」と区別できない。ウインドウを
        //   小さくしても主ボタンに到達できることを、レイアウトで保証する。
        //   ヘッダは `.safeAreaInset` で**常に上に固定**し、スクロールしても消えない。
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                endpointForm
                Divider().padding(.vertical, 14)
                systemExtensionSection
                Divider().padding(.vertical, 14)
                ladderLog
                buildLimitationNotice
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header(presentation)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 14)
                Divider()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial)
        }
        .frame(minWidth: 520, minHeight: 480)
        .sheet(isPresented: $coordinator.disclosureIsPresented) {
            PlaintextDisclosureSheet(
                serverName: coordinator.effectiveServerName() ?? coordinator.host,
                username: coordinator.username,
                toggleIsOn: $coordinator.disclosureToggleIsOn,
                onConfirm: { coordinator.confirmDisclosure() },
                onCancel: { coordinator.cancelDisclosure() })
        }
    }

    // MARK: - 状態

    private func header(_ presentation: TunnelPresentation) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: presentation.symbol)
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(presentation.warns ? Color.orange : Color.accentColor)
                .frame(width: 46, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(presentation.title)
                    .font(.system(size: 22, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if !presentation.detail.isEmpty {
                    Text(presentation.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 12)

            Button(presentation.actionTitle) { coordinator.primaryAction() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!presentation.actionEnabled)
        }
    }

    // MARK: - 接続先

    private var endpointForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("接続先").font(.headline)

            labelled("ホスト") {
                TextField("host", text: $coordinator.host)
            }
            labelled("ポート") {
                TextField("443", text: $coordinator.port)
                    .frame(width: 90)
            }
            labelled("SNI") {
                TextField("空欄ならホスト名を使用", text: $coordinator.sni)
            }
            labelled("ユーザー") {
                TextField("user", text: $coordinator.username)
            }
            labelled("認証") {
                Picker("", selection: $coordinator.auth) {
                    ForEach(RequestedAuthMethod.allCases, id: \.self) { method in
                        Text(method.rawValue).tag(method)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            Text(coordinator.auth == .pap
                 ? "⚠️ PAP はパスワードを平文で送ります。リレーが TLS を終端するため、"
                   + "運営者に平文が渡ります。接続の前に同意を求めます。"
                   + "このサーバは MS-CHAPv2 に対応しているので、通常はそちらを使ってください。"
                 : "MS-CHAPv2 で認証します。パスワードは平文で流れません。"
                   + "サーバは最初に PAP を提案しますが、こちらが Configure-Nak で"
                   + "MS-CHAPv2 を要求します（RFC 1661 §5.3）。")
                .font(.footnote)
                .foregroundStyle(coordinator.auth == .pap ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)

            // ★ 経路の広さ。`all` は全通信をトンネルへ通し DNS も奪う。
            //   既定は VPN 内部レンジのみ（データプレーンに不具合があっても
            //   通常の通信が死なない）。
            labelled("経路") {
                Picker("", selection: $coordinator.routesMode) {
                    Text("VPN 内部のみ").tag("vpn-subnet")
                    Text("すべて").tag("all")
                    Text("張らない").tag("none")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 280)
            }
            Text(routeExplanation)
                .font(.footnote)
                .foregroundStyle(coordinator.routesMode == "all" ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().padding(.vertical, 6)

            // ★ パスワードはこのアプリでは扱えない。実測で確定した制約:
            //   システム拡張は root (euid=0) で動くので **System キーチェーン**を読み、
            //   アプリはサンドボックス下の非 root なのでそこに書けない。
            //   だから「入力欄を出して受け取る」のは嘘になる。手順を出す。
            VStack(alignment: .leading, spacing: 6) {
                Label("資格情報は System キーチェーンに置きます（一度だけ）",
                      systemImage: "key.fill")
                    .font(.footnote.weight(.medium))
                Text("システム拡張は root で動くため、この App（サンドボックス下の非 root）"
                     + "からは書き込めません。ターミナルで次を 1 度実行してください。"
                     + "パスワードは対話で聞かれ、argv にも履歴にも残りません。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("sudo build/sstpcred --install --user \(coordinator.username)")
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
            }
        }
        .disabled(coordinator.isBusy)
        .textFieldStyle(.roundedBorder)
    }

    private var routeExplanation: String {
        switch coordinator.routesMode {
        case "all":
            return "⚠️ この Mac の通信すべてがトンネルを通り、DNS もトンネル側になります。"
        case "none":
            return "経路を張りません。トンネルは上がりますが通信は通りません（配線の確認用）。"
        default:
            return "VPN 内部レンジ（払い出しアドレスの /16）だけがトンネルを通ります。"
                 + "通常の通信は今までどおりです。"
        }
    }

    private func labelled<Content: View>(_ title: String,
                                         @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
            content()
            Spacer(minLength: 0)
        }
    }

    // MARK: - システム拡張（これが有効になるまで経路は張れない）

    private var systemExtensionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("システム拡張").font(.headline)
            Text("この Mac の通信をトンネルに通すには NetworkExtension のシステム拡張が"
                 + "必要です。有効化には macOS の承認が要ります。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button("システム拡張をインストール") { installer.activate() }
                    // 過渡状態だけを無効にする。失敗後は必ず再試行できる。
                    .disabled(installer.phase == .submitted)
                Button("無効化") { installer.deactivate() }
                Spacer()
                statusChip
            }

            // ★ /Applications 判定は OS のエラーを待たずに先に出す。
            //   ここが原因の失敗はメッセージだけ見ても分かりにくい。
            if !installer.isInInstallableLocation {
                Label("この App は /Applications にありません。システム拡張は "
                      + "/Applications 配下の App からしか有効化できません。",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !installer.log.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(installer.log.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: 76)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }
        }
    }

    @ViewBuilder
    private var statusChip: some View {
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

    // MARK: - ラダーのログ

    private var ladderLog: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("セッションログ").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(coordinator.ladder) { line in
                        Text("\(Self.stamp.string(from: line.at))  \(line.text)")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 150)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .textBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .separatorColor)))
        }
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: - このビルドの恒常的な制約

    /// 契約（`TunnelCopy`）に無い文言。`presentation.detail` の未ルーティング説明は
    /// **セッション確立中だけ**出るが、この 1 文は「このビルドは何をやっても経路を
    /// 張らない」という常に真の事実なので、未接続のうちから出しておく。
    private var buildLimitationNotice: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("このビルドには NetworkExtension プロバイダも utun もありません。"
                 + "接続してもこの Mac の通信はトンネルを通らず、経路も DNS も変わりません。")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.top, 14)
    }
}
