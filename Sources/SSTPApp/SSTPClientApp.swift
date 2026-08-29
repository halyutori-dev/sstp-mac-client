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

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @StateObject private var store: AppTunnelStore
    @StateObject private var coordinator: SessionCoordinator
    @StateObject private var installer = SystemExtensionInstaller()

    init() {
        let store = AppTunnelStore()
        _store = StateObject(wrappedValue: store)
        _coordinator = StateObject(wrappedValue: SessionCoordinator(store: store))
    }

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            MainWindowView(store: store, coordinator: coordinator, installer: installer)
                    .task {
                        // ★ 起動時に実インストール状態を問い合わせる。
                        //   やらないと入っているのに「未インストール」と表示し続ける。
                        installer.refreshInstalledState()
                        coordinator.tunnel.startPolling()
                        await coordinator.tunnel.pollOnce()
                    }
        }
        .defaultSize(width: 560, height: 700)
        .windowResizability(.contentMinSize)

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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// ★ ウインドウを閉じてもアプリは終了しない（メニューバーに常駐し続ける）。
    ///   終了はメニューバーの「終了」か ⌘Q から。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
