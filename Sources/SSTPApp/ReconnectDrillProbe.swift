#if SSTP_PROBES

// ReconnectDrillProbe.swift — `--reconnect-drill <mode>`。自動再接続の実測。
//
// ★ なぜこの形か（何を測れて、何を測れないか）
//
//   自動再接続を試すには「予期しない切断」が要る。実測でわかった制約:
//     * 拡張は **root** で動くので、非 root のシェルからは殺せない（EPERM）。
//       しかもシェルは rc=0 を返しうるので、殺せていないことに気づかない。
//     * サーバ側を落とす手段は、この live endpoint には無い。
//     * ローカルの Docker オラクルは落とせるが、拡張がそこへ繋ぐには
//       オラクルの資格情報を **System キーチェーン**に入れる必要があり、それは root。
//
//   ⇒ ここでは `TunnelController.disconnect()` を**直接**呼ぶ。
//     `SessionCoordinator.disconnect()` を通らないので `userRequestedStop` は立たず、
//     coordinator から見れば「自分が要求していない `connected → disconnected`」
//     = **予期しない切断とまったく同じ入力**になる。
//
//   ★ 正直な限界: これは切断の**観測される形**（状態のエッジ）を再現しているだけで、
//     原因（サーバ died / 拡張クラッシュ / 経路消失）そのものではない。
//     ただしアプリの観測経路は状態のエッジ**しかない**（拡張から理由は届かない）ので、
//     エンジンへの入力は本物と同一である。原因側の再現には root 操作が必要で、
//     それは `docs/known-issues.md` に hand-off として明記してある。

import Foundation
import SSTPCore
import SSTPUI

enum ReconnectDrillProbe {

    private static func say(_ s: String) { print(s); fflush(stdout) }

    private static func arg(_ flag: String, in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    /// 状態が変わるまで待ち、変わった題名を返す。timeout なら nil。
    @MainActor
    private static func waitForChange(_ store: TunnelStore, from previous: String,
                                      seconds: Int) async -> String? {
        for _ in 0 ..< (seconds * 4) {
            try? await Task.sleep(for: .milliseconds(250))
            let title = store.presentation.title
            if title != previous { return title }
        }
        return nil
    }

    @MainActor
    private static func waitUntil(_ store: TunnelStore, titleContains needle: String,
                                  seconds: Int) async -> Bool {
        for _ in 0 ..< (seconds * 4) {
            if store.presentation.title.contains(needle) { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    static func run(arguments: [String]) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        let mode = arg("--reconnect-drill", in: arguments) ?? "recover"
        Task { @MainActor in
            let store = TunnelStore()
            // 保存済みの接続先と選択をそのまま使う（製品と同じ経路）。
            let profiles = ProfileStoreObject()
            let coordinator = SessionCoordinator(store: store, profiles: profiles)
            guard let profile = profiles.selected else {
                say("FAIL 接続先が選ばれていない")
                exit(1)
            }
            say("drill=\(mode) profile=\(profile.name) reconnect=\(profile.autoReconnect)")

            var seen: [String] = [store.presentation.title]
            func note(_ title: String) {
                seen.append(title)
                say("  状態: \(title)")
            }

            // 1) 接続する（利用者がボタンを押したのと同じ入口）。
            coordinator.primaryAction()
            guard await waitUntil(store, titleContains: "セッション確立", seconds: 60) else {
                // ★ 理由を出す。出さないと「接続できなかった」だけが残り、
                //   drill の欠陥なのかサーバ側なのか切り分けられない
                //   （実際に切り分けられず時間を使った: 連続実行で切断が
                //    落ち着く前に次を始めていた）。
                say("FAIL 接続できなかった: \(store.presentation.title)")
                say("  詳細: \(store.presentation.detail)")
                for line in coordinator.ladder.suffix(8) { say("  | \(line.text)") }
                exit(1)
            }
            note(store.presentation.title)

            switch mode {
            case "userstop":
                // ★ 利用者が押した切断。**自動再接続は発火してはならない。**
                say("→ 利用者による切断（coordinator.disconnect）")
                coordinator.disconnect()
                _ = await waitUntil(store, titleContains: "未接続", seconds: 40)
                note(store.presentation.title)
                // 以降 45 秒、再接続が始まらないこと（最初の待ちは 2 秒なので十分）。
                for _ in 0 ..< 45 {
                    try? await Task.sleep(for: .seconds(1))
                    if store.presentation.title.contains("再接続") {
                        say("FAIL 利用者が切断したのに再接続が始まった")
                        exit(1)
                    }
                }
                say("PASS 利用者の切断では再接続しなかった seen=\(seen.joined(separator: " -> "))")
                exit(0)

            case "external":
                // ★ 外部から起こされた切断を待つモード。
                //   「切断が起きなかった」と「切断は起きたが再接続しなかった」を
                //   **区別して報告する**。区別しないと、殺せていないだけなのに
                //   「再接続が動かない」と誤診する（実際に一度誤診した）。
                say("READY 外部から切断を起こしてください（このまま待ちます）")
                let established = "セッション確立"
                var sawDrop = false
                var sawReconnecting = false
                for tick in 0 ..< (180 * 4) {
                    try? await Task.sleep(for: .milliseconds(250))
                    let title = store.presentation.title
                    if !sawDrop, !title.contains(established) {
                        sawDrop = true
                        say("  切断を観測: \(title)")
                    }
                    if title.contains("再接続") { sawReconnecting = true }
                    if sawDrop, title.contains(established) {
                        await coordinator.tunnel.pollOnce()
                        let address = coordinator.tunnel.assignedAddress ?? "不明"
                        say("PASS 切断のあと自動で回復した"
                            + "（再接続中を観測: \(sawReconnecting)） address=\(address)")
                        for line in coordinator.ladder.suffix(10) { say("  | \(line.text)") }
                        exit(0)
                    }
                    // 切断を観測してから 90 秒（はしご 62 秒 + 余裕）で決着しなければ失敗。
                    if sawDrop, tick % 4 == 0 {
                        // 何もしない。下の判定で打ち切る。
                    }
                }
                if !sawDrop {
                    say("INCONCLUSIVE 切断が一度も観測されなかった"
                        + "（= 外部の操作でトンネルは落ちていない）")
                    say("  いまの状態: \(store.presentation.title)")
                    exit(2)
                }
                say("FAIL 切断は観測したが回復しなかった（再接続中を観測: \(sawReconnecting)）")
                say("  いまの状態: \(store.presentation.title)")
                for line in coordinator.ladder.suffix(12) { say("  | \(line.text)") }
                exit(1)

            case "off", "recover", "cancel":
                // ★ coordinator を通さずに落とす = 予期しない切断と同じ入力。
                say("→ 予期しない切断をシミュレート（TunnelController を直接停止）")
                await coordinator.tunnel.disconnect()

                if mode == "off" {
                    // フラグ OFF なら 45 秒待っても再接続しない。
                    for _ in 0 ..< 45 {
                        try? await Task.sleep(for: .seconds(1))
                        if store.presentation.title.contains("再接続") {
                            say("FAIL 自動再接続 OFF なのに再接続が始まった")
                            exit(1)
                        }
                    }
                    note(store.presentation.title)
                    say("PASS OFF では再接続しなかった seen=\(seen.joined(separator: " -> "))")
                    exit(0)
                }

                // ON: 再接続が始まること。
                guard await waitUntil(store, titleContains: "再接続", seconds: 30) else {
                    say("FAIL 再接続が始まらなかった: \(store.presentation.title)")
                    say("ラダー:")
                    for line in coordinator.ladder.suffix(8) { say("  | \(line.text)") }
                    exit(1)
                }
                note(store.presentation.title)

                if mode == "cancel" {
                    // 待っている最中に中止 → 未接続へ戻り、以降始まらないこと。
                    say("→ 待機中に中止（primaryAction）")
                    coordinator.primaryAction()
                    // ★ 「未接続」に**到達すること**を要求する。到達しないまま
                    //   「再接続していない」だけを見て PASS にすると、
                    //   「切断中で固まっている」不具合を緑で通す（実際に通した）。
                    guard await waitUntil(store, titleContains: "未接続", seconds: 20) else {
                        say("FAIL 中止したのに未接続へ戻らない: \(store.presentation.title)")
                        say("  （この状態は actionEnabled=\(store.presentation.actionEnabled)）")
                        for line in coordinator.ladder.suffix(6) { say("  | \(line.text)") }
                        exit(1)
                    }
                    note(store.presentation.title)
                    // 操作可能であること（閉じ込められていない）。
                    guard store.presentation.actionEnabled else {
                        say("FAIL 中止後の画面で何も押せない: \(store.presentation.title)")
                        exit(1)
                    }
                    for _ in 0 ..< 45 {
                        try? await Task.sleep(for: .seconds(1))
                        if store.presentation.title.contains("再接続") {
                            say("FAIL 中止したのに再接続が再開した")
                            exit(1)
                        }
                    }
                    say("PASS 中止で止まった seen=\(seen.joined(separator: " -> "))")
                    exit(0)
                }

                // recover: 再接続して確立まで戻ること。
                guard await waitUntil(store, titleContains: "セッション確立", seconds: 120) else {
                    say("FAIL 再接続で確立まで戻らなかった: \(store.presentation.title)")
                    for line in coordinator.ladder.suffix(10) { say("  | \(line.text)") }
                    exit(1)
                }
                note(store.presentation.title)
                // ★ 状態だけを信じない。**utun に実アドレスが載っていること**を確かめる。
                await coordinator.tunnel.pollOnce()
                guard let address = coordinator.tunnel.assignedAddress else {
                    say("FAIL 確立と表示されたが utun にアドレスが載っていない")
                    exit(1)
                }
                say("PASS 再接続で回復した address=\(address) "
                    + "seen=\(seen.joined(separator: " -> "))")
                say("ラダー:")
                for line in coordinator.ladder.suffix(10) { say("  | \(line.text)") }
                exit(0)

            default:
                say("FAIL 不明な drill: \(mode)")
                exit(2)
            }
        }
        dispatchMain()
    }
}

#endif
