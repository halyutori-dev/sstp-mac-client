#if SSTP_PROBES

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

    /// - Parameter useSavedProfiles: `true` なら**保存済みの接続先と選択**を使う。
    ///
    /// ★ 既定は false。プローブは利用者の実データに触らない（検証のたびに保存を
    ///   読み書きすると、本番状態を汚す検証になる）。
    ///   ただし「保存した接続先を選んで接続できるか」は**保存側を通らないと確かめられない**
    ///   ので、明示的に頼まれたときだけ実データを使う（`--ui-walk-selected`）。
    static func run(useSavedProfiles: Bool = false) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        Task { @MainActor in
            let store = TunnelStore()
            let profiles = useSavedProfiles
                ? ProfileStoreObject()
                : ProfileStoreObject(storage: InMemoryProfileStorage())
            let coordinator = SessionCoordinator(store: store, profiles: profiles)
            say("保存済みを使う: \(useSavedProfiles)")
            say("接続先: \(profiles.selected?.name ?? "（無し）") "
                + "— \(profiles.selected?.destinationLabel ?? "-")")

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
                    // ★ ここで即 exit していたせいで、**製品ではなくハーネスが**
                    //   「範囲不明」を報告していた。アドレスの観測は別の 1 秒周期の
                    //   ループなので、確立を見た直後にはまだ入っていないことがある。
                    //   数周期待って、**最終的な表示**を出す。
                    for _ in 0 ..< 8 {
                        try? await Task.sleep(for: .milliseconds(500))
                        if case .sessionEstablished(_, _, _, let scope) = store.state,
                           scope != .subnet(cidr: RouteScope.unknownRange) { break }
                    }
                    let final = store.presentation
                    say("最終表示: \(final.title)")
                    say("  詳細: \(final.detail.replacingOccurrences(of: "\n", with: " / "))")
                    say("  警告色: \(final.warns)  アイコン: \(final.symbol)")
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

#endif
