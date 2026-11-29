// SSTPClientApp.swift — アプリ本体（`@main`）。
//
// ユーザーの要求は「ウインドウがあり、かつメニューバーにも居られること」。なので
// `LSUIElement` は立てない（= Dock にも出る普通のアプリ）。ウインドウを閉じても
// 終了しないのは `AppDelegate` の
// `applicationShouldTerminateAfterLastWindowClosed -> false` が担う。
//
// ★ store は**このスコープに 1 個だけ**作り、ウインドウとメニューバーの両方に
//   同じインスタンスを渡す。2 つの store を持てば必ずいつか食い違うので、
//   その可能性を最初から作らない。

import AppKit
import SSTPUI
import SwiftUI

// 入口は `main.swift`（`--verify-symbols` のゲートを挟むため `@main` は付けない）。
struct SSTPClientApp: App {

    /// `openWindow(id:)` の宛先。メニューバーから開き直すために必要。
    static let mainWindowID = "sstp.main"
    /// 設定画面。
    ///
    /// ★ SwiftUI の `Settings { }` シーンを一度使ったが**やめた**。
    ///   `showSettingsWindow:` を送ると `sendAction` は true を返すのに、
    ///   窓が 1 つも増えなかった（実測）。「効いた」と嘘の成功が返る面は、
    ///   実装者が画面を一度も見られないまま出荷する経路になる。
    ///   自分で開ける `WindowGroup` にして、⌘, と「設定…」メニューは
    ///   `CommandGroup(replacing: .appSettings)` で自分で用意する。
    static let settingsWindowID = "sstp.settings"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @StateObject private var store: AppTunnelStore
    @StateObject private var coordinator: SessionCoordinator
    @StateObject private var installer = SystemExtensionInstaller()
    /// 資格情報の整合性（V3 WP-A）。`ProfileStoreObject` を coordinator と**共有する**
    /// （別インスタンスを作れば、照合が読む保存と画面が描く保存が食い違う）。
    @StateObject private var integrity: CredentialIntegrityModel

    init() {
        // ★ 計画 C C16: 保存済みの legacy lane（systemKeychain / appSupplied）の書き戻しは
        //   起動時のここで 1 回だけ。以後の `CredentialStrategyStore.current` は読むだけ。
        CredentialStrategyStore.migrateLegacyIfNeeded()
        let store = AppTunnelStore()
        let profiles = ProfileStoreObject()
        // ★ V8 WP-2 (F7-02): `CredentialIntegrityModel` を先に作り、
        //   `SessionCoordinator` の `journal` 注入点へ渡す。`removeSelectedProfile`
        //   が削除前に復旧用の記録を保存できるようにする。削除が届いた後に
        //   読み戻しや資格情報の削除に失敗しても、残存項目を追跡できる。
        let integrity = CredentialIntegrityModel(profiles: profiles)
        _store = StateObject(wrappedValue: store)
        _coordinator = StateObject(wrappedValue: SessionCoordinator(store: store,
                                                                    profiles: profiles,
                                                                    journal: integrity))
        _integrity = StateObject(wrappedValue: integrity)
    }

    var body: some Scene {
        WindowGroup(Text(AppBuildIdentity.current.windowTitle), id: Self.mainWindowID) {
            MainWindowView(store: store, coordinator: coordinator,
                           installer: installer, profiles: coordinator.profiles,
                           integrity: integrity)
                    .task {
                        // ★ 起動時の照合（V3 WP-A 決定 2）。前回の実行が
                        //   「参照切替の成否不明」「旧世代を消せない」「孤児が残った」
                        //   のどれかで終わっていたら、ここで**ディスクの事実**と
                        //   突き合わせて復旧する。やらないと、記録があっても
                        //   誰も読まないので障害は永久に残る。
                        integrity.reconcile()
                        // ★ 起動時に実インストール状態を問い合わせる。
                        //   やらないと入っているのに「未インストール」と表示し続ける。
                        //   appex 版（App Store）には導入すべきシステム拡張が無いので
                        //   ゲートが問い合わせを止める（問い合わせれば必ず
                        //   「未インストール」になり、画面が実態と食い違う）。
                        installer.refreshInstalledStateIfManaged()
                        // 検証用: 設定画面を開いた状態で起動する。
                        //   `SettingsLink` はクリックしないと開かず、実装者は
                        //   クリックできない（Accessibility 権限が無い）。開ける穴が
                        //   無いと**設定画面は一度も見られないまま出荷される**。
                        // 検証用: シートを開いた状態で起動する（クリックできないため）。
                        if DevSwitches.opensProfileSheet {
                            coordinator.beginAddingProfile()
                            if var draft = coordinator.editingProfile {
                                draft.name = "社内 VPN"
                                draft.host = "vpn.example.com"
                                draft.username = "test"
                                coordinator.editingProfile = draft
                            }
                        }
                        coordinator.tunnel.startPolling()
                        await coordinator.tunnel.pollOnce()
                    }
        }
        .defaultSize(width: 560, height: 700)
        .windowResizability(.contentMinSize)

        // ★ システム拡張の設定はここ（⌘, か「SSTP Client > 設定…」）。
        //   主画面には状態の 1 行だけ残す。一度きりの導入作業を接続操作の周りに
        //   常駐させない（利用者の要求）。
        WindowGroup(Text(AppBuildIdentity.current.settingsTitle), id: Self.settingsWindowID) {
            SettingsView(installer: installer, integrity: integrity,
                         coordinator: coordinator)
        }
        .defaultSize(width: 560, height: 440)
        .windowResizability(.contentMinSize)
        .commands { SettingsCommand() }

        MenuBarExtra {
            MenuBarContentView(store: store, coordinator: coordinator)
        } label: {
            // アイコンは契約が状態ごとに単射で決めている（`presentation.symbol`）。
            // NOTE: macOS はステータス項目のラベル画像を template として描くので、
            //       ここで付けた色は出ないことがある。色が落ちても symbol 自体が
            //       状態ごとに違うので、状態は依然として見分けられる。
            Image(systemName: store.presentation.symbol)
                .foregroundStyle(store.presentation.warns ? Color.orange : Color.primary)
        }
    }
}

/// 「設定…」メニュー項目と ⌘, を自分で用意する。
/// `CommandGroup(replacing: .appSettings)` なので、位置は macOS の標準どおり
/// （アプリメニューの中）になる。
struct SettingsCommand: Commands {

    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("設定…") { openWindow(id: SSTPClientApp.settingsWindowID) }
                .keyboardShortcut(",", modifiers: .command)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// ★ ウインドウを閉じてもアプリは終了しない（メニューバーに常駐し続ける）。
    ///   終了はメニューバーの「終了」か ⌘Q から。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
