// MainWindowView.swift — ウインドウ側のサーフェス。
//
// ★ 表示語彙はすべて `store.presentation` から取る。タイトル・詳細・アイコン・
//   ボタン文言・警告色を**ここで導出しない**。導出をここに書いた瞬間に
//   メニューバー側と食い違うので、それを構造的に禁じている。
//
// ── 2026-08-29 の改訂（利用者の指摘）───────────────────────────────────────
//  1. 一覧に出すのは **接続名と接続先だけ**（Windows の SSTP 設定に合わせる）。
//     ホストと SNI を両方並べない。SNI は編集シートの「詳細」にだけ置く。
//  2. 接続先は**保存されたプロファイル**から選ぶ。
//  3. 「MS-CHAPv2 で認証します…」の説明文を**削除**した。
//     受理される認証方式は 1 つで、利用者に判断の余地が無い。判断に使えない説明は
//     画面を読む時間だけ増やす。認証名はプロファイルの行と編集シートに出る。
//  4. 「資格情報は System キーチェーンに置きます（一度だけ）」の常設ブロックも**削除**。
//     一度きりの導入作業なので、**プロファイル登録時のダイアログ**で確認する
//     （`ProfileEditorSheet` の 2 ページ目）。
//  5. システム拡張の**設定は設定画面へ移した**（⌘,）。ここには状態の 1 行だけ残す —
//     有効かどうかは接続の前提条件なので、無効なまま接続を押させないために見える必要がある。

import AppKit
import SSTPCore
import SSTPUI
import SwiftUI

struct MainWindowView: View {

    @ObservedObject var store: AppTunnelStore
    @ObservedObject var coordinator: SessionCoordinator
    @ObservedObject var installer: SystemExtensionInstaller
    @ObservedObject var profiles: ProfileStoreObject
    /// 世代交代の記録（V3 WP-A）。編集シートがこれを通して各段を記録する。
    @ObservedObject var integrity: CredentialIntegrityModel

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let presentation = store.presentation
        // ★ ScrollView で包む。節を 1 つ足したときに、内容が枠を超えて
        //   **ヘッダ（状態表示と主ボタン）が枠外へ押し出されて消えた**（実測）。
        //   画面外に描かれたボタンは「無反応」と区別できない。ヘッダは
        //   `.safeAreaInset` で**常に上に固定**し、スクロールしても消えない。
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                profileSection
                Divider().padding(.vertical, 14)
                routeSection
                Divider().padding(.vertical, 14)
                // ★ appex 版（App Store）ではこの行を出さない。導入すべき
                //   システム拡張が存在しないので、状態チップは永遠に
                //   「未インストール」になり、接続の前提条件を誤って伝える。
                if AppPackaging.managesSystemExtension {
                    extensionStatusRow
                    Divider().padding(.vertical, 14)
                }
                ladderLog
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
        .navigationTitle(AppBuildIdentity.current.windowTitle)
        .task {
            // 検証用: 設定画面を開いた状態にする（実装者はクリックできない）。
            // **製品の操作面は増えない**（メニューと主画面のボタンが正規の入口）。
            if DevSwitches.opensSettings {
                openWindow(id: SSTPClientApp.settingsWindowID)
            }
        }
        .sheet(item: $coordinator.editingProfile) {
            ProfileEditorSheet(draft: $coordinator.editingProfile,
                               onCommit: { profile in try coordinator.commitProfile(profile) },
                               journal: integrity,
                               initialPage: coordinator.sheetInitialPage)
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

    // MARK: - 接続先（接続名と接続先だけ）

    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("接続先").font(.headline)
                Spacer()
                Text("\(profiles.profileSet.profiles.count) 件")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if profiles.profileSet.profiles.isEmpty {
                Text("接続先が登録されていません。「追加」から登録してください。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(profiles.profileSet.profiles) { profile in
                        profileRow(profile)
                        if profile.id != profiles.profileSet.profiles.last?.id {
                            Divider().padding(.leading, 30)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .separatorColor)))
            }

            // ★ 未移行（平文 username）が残っているなら件数と導線を出す。
            //   出さないと「移行が止まっている」ことに気づく手段が無い
            //   （実測: 5 件中 4 件が旧形式のまま残っていた）。
            if profiles.profileSet.credentialMigrationCount > 0 {
                migrationRow(profiles.profileSet.credentialMigrationCount)
            }

            // ★ 資格情報の整合性の未処理を主画面にも出す（V3 WP-C2 追加 A）。
            //   設定画面（⌘,）を開いていないと `integrity` の状態が見えなくなる —
            //   「参照切替の成否不明」「旧世代を消せない」が起きていても、
            //   利用者が偶然設定を開かない限り一生気づけない。0 件なら描かない
            //   （他の件数系の行と同じ規律。`integrity.summary` は 0 件でも
            //   文を持つが、それは設定画面側の話でここには出さない）。
            if integrity.entries.count > 0 {
                credentialIntegrityRow(integrity.entries.count)
            }

            if let error = coordinator.profileBanner {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("追加") { coordinator.beginAddingProfile() }
                Button("編集") { coordinator.beginEditingSelectedProfile() }
                    .disabled(profiles.selected == nil)
                Button("削除") { coordinator.removeSelectedProfile() }
                    .disabled(profiles.selected == nil)
                Spacer()
            }
            // ★ セッション中は一覧をいじれない。いじれると「接続中の接続先」と
            //   「画面に選ばれている接続先」が食い違い、どちらが真か分からなくなる。
            //   read-only（保存の一部を読めなかった）ときも同じ理由で塞ぐ:
            //   押しても書けないので、押せる見た目のままにすると「押しても何も
            //   起きない画面」になる。保護メッセージは上の Label に出ている。
            .disabled(coordinator.profileListLocked)
        }
    }

    /// 未移行の件数と、次の 1 件を開く導線（V3 WP-B 決定 3）。
    ///
    /// ★ 一括では移行しない: 移行にはパスワードの再入力が要るので、
    ///   1 件ずつ人が通す（ボタンは「次の 1 件」だけを開く）。
    ///
    /// ★ read-only（保存の一部が読めない）では押せない。押しても保存できないので、
    ///   押せる見た目のままにすると「押しても何も起きない画面」になる。
    private func migrationRow(_ count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label(CredentialMigrationCopy.pendingCount(count),
                  systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(CredentialMigrationCopy.migrateNextButton) {
                coordinator.beginMigratingNextProfile()
            }
            .disabled(coordinator.profileListLocked)
        }
    }

    /// 資格情報の整合性の未処理件数と、設定画面を開く導線（V3 WP-C2 追加 A）。
    /// 削除・再入力そのものは設定画面でしか行わない（このボタンは開くだけ）。
    private func credentialIntegrityRow(_ count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label(CredentialMigrationCopy.pendingIntegrityCount(count),
                  systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("設定を開く") { openWindow(id: SSTPClientApp.settingsWindowID) }
        }
    }

    /// 1 行 = 接続名 + 接続先。**それ以外は出さない**（要件）。
    /// ホスト・ポート・ユーザー・認証名は編集シートで見る。
    private func profileRow(_ profile: ConnectionProfile) -> some View {
        let isSelected = profiles.selected?.id == profile.id
        return HStack(spacing: 10) {
            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            Text(profile.name)
                .font(.body.weight(isSelected ? .semibold : .regular))
            // ★ 自動再接続が入っている接続先は一覧で分かるようにする。
            //   設定したのに見えないと、入っているかどうかを編集画面を開くまで
            //   確認できない（「設定したつもり」を作らない）。
            if profile.autoReconnect {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .foregroundStyle(.secondary)
                    .help("自動再接続: オン")
                    .accessibilityLabel("自動再接続オン")
            }
            // ★ 旧形式（ユーザーID が平文）の行に印を付ける。件数だけでは
            //   「どれが未移行か」が分からず、利用者は編集画面を全件開くしかない。
            if profile.needsCredentialMigration {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(CredentialMigrationCopy.rowBadge)
                    .accessibilityLabel(CredentialMigrationCopy.rowBadge)
            }
            Spacer(minLength: 12)
            Text(profile.destinationLabel)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { coordinator.select(profile) }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityLabel("\(profile.name) \(profile.destinationLabel)")
    }

    // MARK: - 経路（どこまでトンネルを通すか）

    private var routeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("経路").font(.headline)
            Picker("", selection: $coordinator.routesMode) {
                ForEach(RoutePlan.Mode.allCases, id: \.rawValue) { mode in
                    Text(mode.pickerLabel).tag(mode.rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 300)
            .disabled(coordinator.isBusy)

            // ★ WP19: 文言と警告色は `RouteExplanation` が resolve 後の値 1 つから決める
            //   （表は `PresentationRouteExplanationTests`）。色の三項は残す — この形は
            //   `Color.secondary` に推論される（`PresentationTint.secondary` の階層スタイルとは別物）。
            let route = RouteExplanation(mode: RoutePlan.Mode.resolve(coordinator.routesMode))
            Text(route.text)
                .font(.footnote)
                .foregroundStyle(route.warns ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - システム拡張（状態の 1 行だけ。設定は設定画面）

    /// ★ 設定は `SettingsView`（⌘,）へ移した。ここに残すのは**状態**だけ。
    ///   有効でなければ接続できないので、無効なまま接続を押させないために見せる。
    private var extensionStatusRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("システム拡張").font(.headline)
            Spacer(minLength: 12)
            ExtensionStatusChip(installer: installer)
            Button("設定を開く") { openWindow(id: SSTPClientApp.settingsWindowID) }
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
}

/// `Identifiable` な `Binding<T?>` からシートを出す。SwiftUI の
/// `sheet(item:content:)` は `Binding<Item?>` を要求するが、こちらは
/// **内容側にも同じ binding を渡したい**（2 ページ目から 1 ページ目へ戻れるように）。
private extension View {
    func sheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: Binding(get: { item.wrappedValue != nil },
                                   set: { if !$0 { item.wrappedValue = nil } })) {
            content()
        }
    }
}
