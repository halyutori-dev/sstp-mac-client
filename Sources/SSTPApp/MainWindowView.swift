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

    var body: some View {
        let presentation = store.presentation
        VStack(alignment: .leading, spacing: 0) {
            header(presentation)
            Divider().padding(.vertical, 14)
            endpointForm
            Divider().padding(.vertical, 14)
            ladderLog
            buildLimitationNotice
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 620)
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
            Text("実測: この接続先は PAP しか提供しません（MS-CHAPv2 を要求すると"
                 + "サーバ側の要求と噛み合わず失敗します）。PAP はパスワードを平文で"
                 + "送るため、接続の前に同意を求めます。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            labelled("パスワード") {
                Picker("", selection: $coordinator.passwordSource) {
                    ForEach(PasswordSourceChoice.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            switch coordinator.passwordSource {
            case .keychain:
                Text("login Keychain の項目（service=\(DefaultEndpoint.keychainService) / "
                     + "account=\(coordinator.username)）から読みます。"
                     + "初回は macOS の承認ダイアログが 1 度出ます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .typed:
                labelled("　") {
                    // 入力値はこのフィールドとこのプロセスのメモリにしか存在しない。
                    // 保存しない・ログに出さない・接続後は空へ戻す。
                    SecureField("パスワード（保存しません）", text: $coordinator.typedPassword)
                }
            }
        }
        .disabled(coordinator.isBusy)
        .textFieldStyle(.roundedBorder)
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
