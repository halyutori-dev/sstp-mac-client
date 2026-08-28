// MenuBarContentView.swift — メニューバー側のサーフェス。
//
// ★ ウインドウと**同じ store インスタンス**の `presentation` を読む。
//   ここで文言やアイコンを別に組み立てないので、2 つのサーフェスが食い違えない。

import AppKit
import SSTPUI
import SwiftUI

struct MenuBarContentView: View {

    @ObservedObject var store: AppTunnelStore
    @ObservedObject var coordinator: SessionCoordinator

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let presentation = store.presentation

        // メニュー内の `Text` は無効化された項目として出る（= 読み物）。
        Text(presentation.title)
        if !presentation.detail.isEmpty {
            // メニュー幅に収めるため 1 行目だけ出す。未ルーティングの説明は
            // 改行の後ろにあるので、詳細はウインドウ側で読む。
            Text(firstLine(of: presentation.detail))
        }

        Divider()

        Button(presentation.actionTitle) { coordinator.primaryAction() }
            .disabled(!presentation.actionEnabled)

        Divider()

        Button("ウインドウを開く") {
            openWindow(id: SSTPClientApp.mainWindowID)
            // メニューバーから開いたときは前面に出す（他アプリが前面のままだと
            // 「押したのに何も起きない」に見える）。
            NSApp.activate()
        }
        Button("終了") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func firstLine(of text: String) -> String {
        text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
    }
}
