// UIWalkProbe.swift — `--ui-walk`。**UI のボタンを押したのと同じ経路**を CLI から歩き、
// store（画面に出る状態）の遷移を印字する。
//
// ★ 存在理由: 実装者はボタンをクリックできない（Accessibility 権限が無く、
//   `CGEventPost` も使えない）。`--ui-connect` は `TunnelController` までは検証できるが、
//   **`SessionCoordinator` が NE の状態を store へどう写すか**は通らない。
//   「接続に失敗したのに画面が『未接続』に戻るだけ」という黙った失敗は、
//   まさにその写像の中で起きる。だからここを歩く経路が必要。
//
// ★ 見るのは `store.presentation.title` — **画面に実際に出る文言**。内部状態ではなく
//   利用者が読むものを観測する。

import Foundation
import SSTPUI

enum UIWalkProbe {

    private static func say(_ s: String) { print(s); fflush(stdout) }

    static func run() -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        Task { @MainActor in
            let store = TunnelStore()
            let coordinator = SessionCoordinator(store: store)

            say("初期状態: \(store.presentation.title)")

            // ★ ボタンを押したのと同じ入口。
            coordinator.primaryAction()
            say("primaryAction() を呼んだ（= 接続ボタン）")

            var seen: [String] = []
            for _ in 0 ..< 90 {
                try? await Task.sleep(for: .milliseconds(500))
                let p = store.presentation
                if seen.last != p.title {
                    seen.append(p.title)
                    say("画面: \(p.title)  詳細: \(p.detail.replacingOccurrences(of: "\n", with: " / "))")
                }
                // 決着したら終わる。
                if case .failed = store.state {
                    say("DONE 失敗として表示された seen=\(seen.joined(separator: " -> "))")
                    // ★ ここが本題: 失敗が「未接続」に化けていないこと。
                    if seen.contains("未接続"), !seen.contains(where: { $0.contains("できませんでした") }) {
                        say("★ 黙った失敗: 画面が未接続に戻っただけで理由が出ていない")
                        exit(1)
                    }
                    say("ラダーの最後の行:")
                    for line in coordinator.ladder.suffix(4) { say("  | \(line.text)") }
                    exit(0)
                }
                if case .sessionEstablished = store.state {
                    say("DONE 接続できた seen=\(seen.joined(separator: " -> "))")
                    exit(0)
                }
            }
            say("TIMEOUT seen=\(seen.joined(separator: " -> "))")
            exit(2)
        }
        dispatchMain()
    }
}
