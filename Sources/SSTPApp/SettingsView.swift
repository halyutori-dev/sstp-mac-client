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
    /// 資格情報の整合性（V3 WP-A）。
    @ObservedObject var integrity: CredentialIntegrityModel
    /// 「再入力」の導線（編集シートをパスワード欄に焦点を置いて開く）。
    @ObservedObject var coordinator: SessionCoordinator

    /// 削除の確認待ちのエントリ。**確認を挟まずに不可逆な削除をしない。**
    @State private var pendingDeletion: CredentialJournalEntry?

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // ★ 節が 1 つしか無いので `TabView` は使わない。
        //   単一タブの TabView は、タブのチップが信号機ボタンに被って
        //   「壊れた窓」に見える（実測のスクリーンショットで判明）。
        //   節が増えたらそのときに TabView へ戻す。
        sections
        .frame(minWidth: 520, minHeight: 380)
        .navigationTitle(AppBuildIdentity.current.settingsTitle)
        .task {
            // 開いた時点の実インストール状態を問い合わせる。
            // やらないと、入っているのに「未インストール」と表示し続ける。
            // appex 版には導入すべき拡張が無いので、ゲートが問い合わせを止める。
            installer.refreshInstalledStateIfManaged()
        }
    }

    private var sections: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // ★ appex 版（App Store）ではこの節を**出さない**（§2.3）。
                //   導入すべきシステム拡張が存在しないので、「インストール / 有効化」を
                //   押しても何も起きず、状態チップは永遠に「未インストール」になる。
                if AppPackaging.managesSystemExtension {
                    systemExtension
                    Divider().padding(.vertical, 6)
                }

                credentialStrategySection

                Divider().padding(.vertical, 6)
                credentialIntegritySection

                if AppPackaging.managesSystemExtension, !installer.log.isEmpty {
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

    @ViewBuilder
    private var systemExtension: some View {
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 状態に応じた説明（文言の判断は `ExtensionPhasePresentation`。表は
    /// `PresentationExtensionPhaseTests`）。
    private var explanation: String {
        ExtensionPhasePresentation(phase: installer.phase).explanation
    }

    /// 資格情報の経路の選択。
    ///
    /// ★ System キーチェーンは全 OS ユーザーから読め、appSupplied の provider-message
    ///   は実機で届かなかったため、その 2 つは production の選択肢に出さない。
    ///
    /// ★ 残る 2 つ（rootFile / keychainReference）は**配布形態が 1 つに決める**
    ///   （`AppPackaging.selectableStrategies`）。両方を並べてはならない:
    ///   sysex 版（root で動く拡張）はアプリが保存したキーチェーン項目を解決できず
    ///   （旧方式のファイル型 login キーチェーンで F7 = −25300 実測。root と
    ///   利用者でキーチェーンの区画が違うため）、appex 版（利用者権限）は
    ///   root 専用ファイルを読めない。
    ///   並べると「選べるのに接続できない」状態を利用者が自分で作れてしまう。
    @ViewBuilder
    private var credentialStrategySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("パスワードの保管場所").font(.headline)

            Picker("経路", selection: $strategy) {
                ForEach(AppPackaging.current.selectableStrategies, id: \.self) { s in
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
            // ★ WP19: 文言・記号・色の判断は `LaneDescription`（表は
            //   `PresentationLaneDescriptionTests`）。ここは 1 対 1 で描くだけ。
            let lane = LaneDescription(strategy: strategy)
            VStack(alignment: .leading, spacing: 4) {
                laneLine(lane.boundary)
                laneLine(lane.session)
                if let note = lane.note {
                    laneLine(note)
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

    /// lane の説明の 1 行（`LaneDescription.Line`）。
    private func laneLine(_ line: LaneDescription.Line) -> some View {
        Label(line.text, systemImage: line.systemImage)
            .foregroundStyle(line.tint.style)
    }

    /// 資格情報の整合性（V3 WP-A）。
    ///
    /// ★ なぜ設定画面に常設するか: 「参照切替の成否が不明」「旧世代を消せない」
    ///   「誰も参照しない項目が残った」は、保存の画面を閉じた瞬間に見えなくなる。
    ///   見えない不整合は**存在しないものとして扱われる**（そして次の接続で
    ///   理由の出ない失敗になる）。だから状態を残す面をここに置く。
    ///
    /// ★ 0 件でも節ごと消さない（`integrity.summary` は常に文を持つ）。
    ///   「何も描かない」は利用者に「調べていない」と「問題ない」を区別させない。
    ///
    /// ★ 削除ボタンは `orphanSuspected` にだけ出す。押すと `deleteOrphan` が
    ///   **その時点で**永続化済みの参照を読み直し、まだ参照されていれば拒否する。
    @ViewBuilder
    private var credentialIntegritySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("資格情報の整合性").font(.headline)
                Spacer()
                Button("再処理") { integrity.reconcile() }
            }
            .task {
                // ★ 節が表示されるたびに 1 回照合する（V3 WP-C2 追加 C）。
                //   「再処理」ボタンは残す — 利用者が明示的にもう一度回せる手段は消さない。
                integrity.reconcile()
            }

            Text(integrity.summary)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(integrity.entries) { entry in
                // ★ WP19: 説明文・ボタンの可視・編集中の案内の判断は
                //   `IntegrityEntryPresentation`（表は `PresentationIntegrityEntryTests`）。
                let row = IntegrityEntryPresentation(entry: entry,
                                                     isUnverifiable: integrity.isUnverifiable(entry),
                                                     needsReentry: integrity.needsReentry(entry),
                                                     isEditing: coordinator.editingProfile != nil)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(integrity.profileName(for: entry)) — \(entry.state.displayName)")
                        .font(.callout)
                    Text(row.message)
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        if row.showsReentry {
                            Button("パスワードを再入力") {
                                // ★ このボタンは主ウインドウにシートを出す（V3 WP-C2
                                //   追加 B）。主ウインドウが閉じていても見えるように、
                                //   押した時点で開き直す。
                                openWindow(id: SSTPClientApp.mainWindowID)
                                coordinator.beginEditingProfile(id: entry.profileID,
                                                                startingAt: .credential)
                            }
                            // ★ F7-05(b): 編集シートが既に出ている間は、このボタンは
                            //   届かない。同じ接続先なら `draft?.id` が変わらず
                            //   `onChange` が発火せず、別の接続先でも
                            //   `sheet(isPresented:)` の自前実装は提示中のシートを
                            //   差し替えない。無反応のボタンを押させるより、
                            //   押せない理由を出して先に閉じてもらう。
                            .disabled(coordinator.editingProfile != nil)
                            if let hint = row.editingHint {
                                Text(hint)
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if row.showsDelete {
                            Button("削除") { pendingDeletion = entry }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.05)))
            }

            if let error = integrity.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .confirmationDialog("この資格情報を削除しますか？",
                            isPresented: Binding(get: { pendingDeletion != nil },
                                                 set: { if !$0 { pendingDeletion = nil } }),
                            presenting: pendingDeletion) { entry in
            Button("削除", role: .destructive) {
                integrity.deleteOrphan(entry)
                pendingDeletion = nil
            }
            Button("キャンセル", role: .cancel) { pendingDeletion = nil }
        } message: { _ in
            Text("削除すると元に戻せません。削除する前に、保存された接続先から"
                 + "参照されていないことをもう一度確認します。")
        }
    }
}

/// 拡張の状態を 1 行で示すチップ。設定画面と主画面の**両方が同じものを読む**
/// （文言を 2 箇所で組み立てると必ず食い違う）。
struct ExtensionStatusChip: View {

    @ObservedObject var installer: SystemExtensionInstaller

    var body: some View {
        // ★ WP19: 文言・記号・色の判断は `ExtensionPhasePresentation`（設定画面の説明文と
        //   同じ型。表は `PresentationExtensionPhaseTests`）。記号の無い段は `Text` で描く。
        let chip = ExtensionPhasePresentation(phase: installer.phase)
        if let symbol = chip.chipSymbol {
            Label(chip.chipText, systemImage: symbol)
                .font(.caption).foregroundStyle(chip.chipTint.style)
        } else {
            Text(chip.chipText).font(.caption).foregroundStyle(chip.chipTint.style)
        }
    }
}
