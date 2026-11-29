// SessionCoordinatorBehaviorTests.swift — SC の挙動テスト（計画 B WP10 / WP11）。
//
// ★ 偽の NE（`FakeTunnel`）・偽の経路監視（`FakeNetwork`）・手で進める時計を
//   注入した SC を構築し、tick（`syncFromTunnel()`）を手で 1 回ずつ呼んで
//   `store.state` とラダーを assert する。ソースの字面ではなく出力を見るので、
//   SC の構造を変えても意味が保たれているかを確かめられる（WP12 のオラクル）。
//
// ★ WP11 のテストは**特徴づけ**: 現コードの振る舞いをそのまま固定する。
//   直すべき振る舞い（§5）も、ここでは現状を固定してコメントで § を指す。
//
// ★ 実時間に依存する部分が 2 つある（どちらも SC の外から注入できない）:
//   * `startSession` が始める 1 秒の状態同期ループ。テストの await 中に裏で
//     `syncFromTunnel()` を呼ぶ。状態を変える操作と手動 tick の間に await を
//     挟まないので、エッジは必ず手動 tick が処理する（裏の tick は空振りする）。
//   * 自動再接続の待機（`Task.sleep(for: backoff[0])` = 2 秒）。発火は条件待ち
//     （`waitUntil`）で待つ。assert は時間ではなく状態とラダーに対して行う。
//
// ★ このプロセスの外に触れない（App Group コンテナ・キーチェーン）:
//   資格情報の経路は `credentialStrategy:` で固定値を渡す（本物の
//   `CredentialStrategyStore.current` はコンテナのファイルを開き、OS の許可待ちで止まる）。
//   削除の口は呼ばれたら失敗する偽物を渡す（どのシナリオも削除に到達しない）。

import Foundation
@preconcurrency import NetworkExtension
import XCTest
@testable import SSTPApp
@testable import SSTPCore
import SSTPUI

final class SessionCoordinatorBehaviorTests: XCTestCase {

    /// WP10 の継ぎ目の最小確認: 偽 NE の状態が tick ごとに store へ写り、
    /// 注入した時計が読まれる。
    @MainActor
    func testInjectedTunnelStatusDrivesTheStoreOnEachTick() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "P0", host: "h0.example",
                                                   port: 443, sni: "", username: "u0"))
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try set.encoded()),
                                          seedIfEmpty: false)
        XCTAssertNotNil(profiles.selected, "前提: 接続先が 1 件ある")
        XCTAssertEqual(profiles.selected?.autoReconnect, false, "前提: 自動再接続は無効（待機タスクを作らない）")

        let store = AppTunnelStore()
        let tunnel = FakeTunnel()
        tunnel.assignedAddress = "10.255.0.2"
        let clock = ManualClock()
        let coordinator = SessionCoordinator(store: store, profiles: profiles,
                                             tunnel: tunnel, network: FakeNetwork(),
                                             now: { clock.read() })
        XCTAssertEqual(store.state, .off, "前提: 接続先があれば未接続から始まる")

        tunnel.status = .connected
        coordinator.syncFromTunnel()
        guard case .sessionEstablished(let address, _, _, _) = store.state else {
            return XCTFail("connected の tick で確立にならない: \(store.state)")
        }
        XCTAssertEqual(address, "10.255.0.2", "偽 NE が観測したアドレスを使っていない")

        tunnel.status = .disconnected
        coordinator.syncFromTunnel()
        XCTAssertEqual(store.state, .off, "接続していたものが切れたら未接続へ戻る")
        XCTAssertGreaterThan(clock.reads, 0, "注入した時計を読んでいない（直読みの時計が残っている）")
    }

    // MARK: - 計画 C C10（S16）

    /// ★ 計画 C C10: TC が書いた `lastErrorText`（状態の読み出し・切断要求の失敗）は
    ///   ラダーに「WARN …」として 1 行出る。同じ文言の連続は 1 回、nil を挟んだら再び出す。
    @MainActor
    func testTunnelErrorTextReachesTheLadderOncePerChange() throws {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "P0", host: "h0.example",
                                                   port: 443, sni: "", username: "u0"))
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try set.encoded()),
                                          seedIfEmpty: false)
        let tunnel = FakeTunnel()
        let clock = ManualClock()
        let coordinator = SessionCoordinator(store: AppTunnelStore(), profiles: profiles,
                                             tunnel: tunnel, network: FakeNetwork(),
                                             now: { clock.read() })
        func warns() -> [String] { coordinator.ladder.map(\.text).filter { $0.hasPrefix("WARN ") } }

        coordinator.syncFromTunnel()
        XCTAssertEqual(warns(), [], "前提: 失敗が無ければ WARN は出ない")
        tunnel.lastErrorText = "切断要求に失敗: x"
        coordinator.syncFromTunnel()
        XCTAssertEqual(warns(), ["WARN 切断要求に失敗: x"])
        coordinator.syncFromTunnel()
        XCTAssertEqual(warns().count, 1, "同じ文言の連続は 1 回")
        tunnel.lastErrorText = "状態の読み出しに失敗: y"
        coordinator.syncFromTunnel()
        XCTAssertEqual(warns().last, "WARN 状態の読み出しに失敗: y", "別の文言は出す")
        tunnel.lastErrorText = nil
        coordinator.syncFromTunnel()
        tunnel.lastErrorText = "状態の読み出しに失敗: y"
        coordinator.syncFromTunnel()
        XCTAssertEqual(warns().count, 3, "nil に戻ったら記憶を捨て、同じ文言でも再び出す")
    }

    // MARK: - WP11 1. 短い断（約 15 秒の Wi-Fi 断）

    /// connected → 断 →「2 秒待って再接続します（1/5）」→ 待機中にネットワーク喪失 →
    /// 発火時は保留 → 復帰で同じ 1 回目を試行 → 再接続中のまま connecting → connected。
    @MainActor
    func testShortOutageDefersTheFirstAttemptAndReconnectsWhenTheNetworkReturns() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()

        h.drop()
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))
        // `humanReadable` は「2 秒」を返し、文言は「\(…) 待って」なので空白が入る。
        XCTAssertEqual(h.lastLine, "接続が切れました。2 秒 待って再接続します（1/5）。")

        h.network.set(false)
        try await h.waitForLine(Harness.deferredLine)
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5), "保留中も再接続中 1/5 のまま")
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "ネットワークが無いのに試行を出した")

        h.network.set(true)
        XCTAssertTrue(h.lines.contains("ネットワークが戻りました。再接続を再開します。"))
        XCTAssertTrue(h.lines.contains("再接続を試みます（1/5）: P0"))
        // WP11 9: 再試行の開始は「接続中」でなく「再接続中 n/5」のまま始める。
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5),
                       "再試行の開始が「接続中」に上書きした")
        try await h.waitForStartRequestReturned(count: 2)
        XCTAssertEqual(h.tunnel.connectCalls.count, 2)

        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        // WP11 9: 再試行中の connecting も「再接続中 n/5」と描く。
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))

        h.tunnel.status = .connected
        h.coordinator.syncFromTunnel()
        guard case .sessionEstablished = h.store.state else {
            return XCTFail("再接続後に確立にならない: \(h.store.state)")
        }
        XCTAssertTrue(h.lines.contains("再接続できました。"))
    }

    // MARK: - 計画 C C4: 再接続エンジンを止めたら「未接続」へ

    /// §5 S2 で修正済み（計画 C C4）: 待機中に autoReconnect が OFF にされて発火すると、
    /// 「再接続中 n/5」のまま残らず「未接続」へ戻る。
    @MainActor
    func testReconnectStoppedByAutoReconnectTurnedOffDuringTheWaitReturnsToDisconnected() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))

        var edited = h.profile
        edited.autoReconnect = false
        try h.coordinator.profiles.save(edited)

        try await h.waitForLine("自動再接続が OFF に変更されたため、やめます。")
        XCTAssertEqual(h.store.state, .off, "エンジンを止めたのに「再接続中」のまま残った")
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "止めたのに試行を出した")
    }

    /// §5 S2 で修正済み（計画 C C4）: 待機中に再接続先が消えて発火しても「未接続」へ戻る。
    @MainActor
    func testReconnectStoppedByTheProfileVanishingDuringTheWaitReturnsToDisconnected() async throws {
        let h = try Harness(autoReconnect: true, withSecondProfile: true)
        try await h.connectAndEstablish()
        h.drop()
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))

        XCTAssertTrue(h.coordinator.profiles.remove(id: h.profile.id))

        try await h.waitForLine("接続先が無くなったため、自動再接続をやめます。")
        XCTAssertEqual(h.store.state, .off, "エンジンを止めたのに「再接続中」のまま残った")
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "止めたのに試行を出した")
    }

    // MARK: - WP11 2. 長い断（約 2 分）

    /// 保留中は何分経っても試行回数を消費しない（諦めない）。復帰で 1 回目を試す。
    @MainActor
    func testLongOutageDoesNotConsumeAttemptsWhileWaitingForTheNetwork() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        h.network.set(false)
        try await h.waitForLine(Harness.deferredLine)

        // 時計を 120 秒進めても保留そのものには効かない（保留は時刻を見ない）。判別するのは
        // 下の「回数が進んでいない」と、復帰後に 1 回目を試す assert。
        for _ in 0 ..< 12 {
            h.clock.advance(by: .seconds(10))
            h.coordinator.syncFromTunnel()
        }
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5), "保留中に回数が進んだ／諦めた")
        XCTAssertFalse(h.lines.contains { $0.hasPrefix("再接続に失敗しました") })
        XCTAssertFalse(h.lines.contains { $0.contains("諦めました") })
        XCTAssertEqual(h.lines.filter { $0 == Harness.deferredLine }.count, 1, "保留の行を繰り返し出した")
        XCTAssertEqual(h.tunnel.connectCalls.count, 1)

        h.network.set(true)
        XCTAssertTrue(h.lines.contains("ネットワークが戻りました。再接続を再開します。"))
        XCTAssertTrue(h.lines.contains("再接続を試みます（1/5）: P0"), "復帰後の試行が 1 回目でない")
        try await h.waitForStartRequestReturned(count: 2)
        XCTAssertEqual(h.tunnel.connectCalls.count, 2)
    }

    // MARK: - WP11 3. 待機中に中止

    /// 保留中に「中止」→ 未接続。その後ネットワークが戻っても試行しない
    /// （WP11 9: `cancelReconnect` がネットワーク待ちの保留（`.deferredForNetwork`）を消す）。
    @MainActor
    func testAbortWhileWaitingForTheNetworkStopsTheEngineForGood() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        h.network.set(false)
        try await h.waitForLine(Harness.deferredLine)

        h.coordinator.primaryAction()
        XCTAssertEqual(h.lastLine, "自動再接続を中止しました。")
        XCTAssertEqual(h.store.state, .off)
        try await h.waitUntil("中止で停止を送る") { h.tunnel.disconnectCalls == 1 }

        h.network.set(true)
        XCTAssertFalse(h.lines.contains("ネットワークが戻りました。再接続を再開します。"))
        h.coordinator.syncFromTunnel()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "中止したのにネットワーク復帰で再接続した")
        XCTAssertEqual(h.store.state, .off)
    }

    // MARK: - WP11 4. Wi-Fi なしで手動接続

    /// 開始要求は戻るが NE は disconnected のまま（エッジ無し）。猶予 5 秒を超えたら
    /// 「消えた開始」として SSTP-101（offline）を出す。1 回だけ。
    @MainActor
    func testManualConnectWithoutNetworkFailsAsOfflineAfterTheGrace() async throws {
        let h = try Harness(autoReconnect: false)
        h.network.set(false)
        h.tunnel.status = .disconnected
        h.coordinator.primaryAction()
        try await h.waitForStartRequestReturned(count: 1)
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .connecting(stage: .tls), "猶予内に失敗を出した")

        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .failed(.offline))
        XCTAssertTrue(h.lines.contains("接続の開始が状態を変えないまま終わりました（ネットワーク未接続など）。"))
        XCTAssertEqual(h.lastLine, "接続できませんでした: \(TunnelUIError.offline.message)")

        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.lines.filter { $0.hasPrefix("接続できませんでした") }.count, 1, "失敗を 2 回出した")
        XCTAssertEqual(h.store.state, .failed(.offline))
    }

    // MARK: - WP11 5. 利用者の切断

    /// 自動再接続 ON でも、利用者が押した切断のあとの disconnected では再接続しない。
    @MainActor
    func testUserDisconnectDoesNotTriggerAutoReconnect() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()

        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .disconnecting)
        XCTAssertEqual(h.lastLine, "切断します。")
        // この await の間に裏の tick が connected のままの NE を読み、一時的に確立を描き直しうる
        // （次の手動 tick が disconnecting で上書きする）。
        try await h.waitUntil("切断を NE へ送る") { h.tunnel.disconnectCalls == 1 }

        h.tunnel.status = .disconnecting
        h.coordinator.syncFromTunnel()
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .off)
        XCTAssertEqual(h.lastLine, "未接続に戻りました。")
        XCTAssertFalse(h.lines.contains { $0.hasPrefix("接続が切れました。") }, "利用者の切断で再接続を始めた")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(h.tunnel.connectCalls.count, 1)
    }

    // MARK: - WP11 6. 691（認証拒否）

    /// 再接続の試行中に 691 で落ちたら、回数を待たずに止めて対象 profile の
    /// 資格情報ページを開く。
    @MainActor
    func testAuthenticationRejectionDuringARetryGivesUpAndOpensTheProfile() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        try await h.waitForLine("再接続を試みます（1/5）: P0")
        try await h.waitForStartRequestReturned(count: 2)

        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        h.tunnel.providerFailureCode = .authenticationRejected
        h.tunnel.providerFailureReason = "synthetic-auth-rejected"
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()

        XCTAssertEqual(h.store.state, .failed(.reconnectGaveUp))
        XCTAssertEqual(h.coordinator.editingProfile?.id, h.profile.id, "対象 profile の編集を開いていない")
        XCTAssertEqual(h.coordinator.sheetPageOverride, .credential)
        XCTAssertTrue(h.lines.contains {
            $0.hasPrefix("認証が拒否されたため自動再接続を停止しました（コード 691）。")
        })
        XCTAssertFalse(h.lines.contains { $0.hasPrefix("再接続に失敗しました") }, "回数ベースの処理へ進んだ")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(h.tunnel.connectCalls.count, 2, "691 の後に次の試行を出した")
    }

    // MARK: - WP11 7. 初回接続の `.invalid → .disconnected` エッジ

    /// 開始要求が戻る前に `.invalid → .disconnected` が見えると、オンラインでも失敗を出す。
    // §5 S4: 現状の振る舞い（直すと変わる。ここでは現状を固定する）。
    @MainActor
    func testFirstConnectInvalidToDisconnectedEdgeOnlineIsReadAsAFailure() async throws {
        let h = try Harness(autoReconnect: false)
        h.network.set(true)
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        h.coordinator.syncFromTunnel()

        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()
        // §5 S4: 現状の振る舞い — 汎用の「connected に到達せず」の失敗になる。
        XCTAssertEqual(h.store.state, .failed(.unexpected(detail:
            "connected に到達せず切断されました。理由は拡張のログにあります")))
        XCTAssertTrue(h.lines.contains("接続に失敗しました（理由を受け取れませんでした）。"))

        h.tunnel.resumeConnect()
        try await h.waitForStartRequestReturned(count: 1)
        // 判定は閉じてある: 遅れて戻った開始要求が猶予の起点を書かず、失敗は 2 回出ない。
        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertFalse(h.lines.contains("接続の開始が状態を変えないまま終わりました（ネットワーク未接続など）。"))
        XCTAssertEqual(h.lines.filter { $0.hasPrefix("接続に失敗しました") }.count, 1, "失敗を 2 回出した")

        // §5 S4: 現状の振る舞い — 次 tick の connecting が失敗表示を上書きする。
        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .connecting(stage: .finalizing))
    }

    /// 同じエッジがオフラインなら SSTP-101（offline）になる。
    // §5 S4: 現状の振る舞い（オフライン判定はこのエッジの経路でもある）。
    @MainActor
    func testFirstConnectInvalidToDisconnectedEdgeOfflineIsReportedAsOffline() async throws {
        let h = try Harness(autoReconnect: false)
        h.network.set(false)
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        h.coordinator.syncFromTunnel()

        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .failed(.offline))
        XCTAssertEqual(h.lastLine, "接続できませんでした: \(TunnelUIError.offline.message)")

        h.tunnel.resumeConnect()
        try await h.waitForStartRequestReturned(count: 1)
        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.lines.filter { $0.hasPrefix("接続できませんでした") }.count, 1, "失敗を 2 回出した")
    }

    // MARK: - WP11 8. 開始要求の途中で中止

    /// 開始要求が戻る前に中止 → 未接続。戻った開始要求は張られたトンネルを止める。
    @MainActor
    func testAbortWhileTheStartRequestIsPendingStopsTheTunnelWhenItReturns() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.status = .disconnected
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        XCTAssertEqual(h.store.state, .connecting(stage: .tls))

        h.coordinator.primaryAction()
        XCTAssertEqual(h.lastLine, "接続を中止しました。")
        XCTAssertEqual(h.store.state, .off)
        try await h.waitUntil("中止で停止を送る") { h.tunnel.disconnectCalls == 1 }

        h.tunnel.resumeConnect()
        try await h.waitForLine("中止のあとに開始要求が戻ったため、トンネルを止めます。")
        try await h.waitUntil("戻った開始要求が停止を送る") { h.tunnel.disconnectCalls == 2 }
        XCTAssertFalse(h.lines.contains("トンネルの開始を要求しました。状態は毎秒読み直します。"))
        XCTAssertEqual(h.store.state, .off)
    }

    // MARK: - 計画 C C5 / S3. 中止済み・古い開始要求の失敗

    /// §5 S3 で修正済み（計画 C C5）: 中止した開始要求が後から throw しても、画面は「未接続」のまま。
    /// 失敗の画面・シートは出さず、ラダーに `FAILED …` だけ残す。
    @MainActor
    func testAbortedStartRequestThatThrowsLaterDoesNotOverwriteTheScreen() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.status = .disconnected
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .off)

        struct Denied: Error {}
        h.tunnel.resumeConnect(throwing: Denied())
        try await h.waitUntil("FAILED がラダーに残る") { h.lines.contains { $0.hasPrefix("FAILED ") } }
        XCTAssertEqual(h.store.state, .off, "中止済みの開始の失敗で画面を「失敗」にした")
        XCTAssertNil(h.coordinator.editingProfile)
    }

    /// §5 S3 で修正済み（計画 C C5）: 古い開始 A の失敗が、新しい開始 B の「接続中」を上書きしない。
    @MainActor
    func testStaleStartRequestFailureDoesNotOverwriteNewerStart() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.allowsOverlappingConnect = true
        h.tunnel.status = .disconnected
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始 A が NE に届く") { h.tunnel.isConnectSuspended }
        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .off)

        h.tunnel.suspendConnect = false
        h.coordinator.primaryAction()
        try await h.waitUntil("開始 B が NE に届く") { h.tunnel.connectCalls.count == 2 }
        XCTAssertEqual(h.store.state, .connecting(stage: .tls))

        struct Denied: Error {}
        h.tunnel.resumeConnect(throwing: Denied())
        try await h.waitUntil("A の FAILED がラダーに残る") { h.lines.contains { $0.hasPrefix("FAILED ") } }
        XCTAssertEqual(h.store.state, .connecting(stage: .tls), "古い開始の失敗が新しい開始の「接続中」を上書きした")
    }

    // MARK: - 計画 C C9 / S21b. 接続済みを観測したら経路監視を起動

    /// 再起動前から張られていたトンネルは `startSession` を経ずに `.connected` として観測される。
    /// その時点で経路監視を起動しておく（落ちた後の最初の自動再接続で値が nil のままにならない）。
    /// 実物の `NetworkPathWatcher.start()` は `started` フラグで冪等なので、2 回目の tick で
    /// 偽物の数が 2 になっても害は無い（ここでは「呼ばれる」ことと「壊れない」ことだけを pin する）。
    @MainActor
    func testObservingConnectedStartsThePathWatcherWithoutStartSession() throws {
        let h = try Harness(autoReconnect: false)
        XCTAssertEqual(h.network.startCalls, 0, "前提: init では監視を起動しない")

        h.tunnel.status = .connected
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.network.startCalls, 1, "接続済みを観測しても経路監視を起動していない")

        h.coordinator.syncFromTunnel()
        guard case .sessionEstablished = h.store.state else {
            return XCTFail("2 回目の connected tick で確立が崩れた: \(h.store.state)")
        }
        XCTAssertGreaterThanOrEqual(h.network.startCalls, 1,
                                    "偽物は数えるだけ（実物は冪等）。2 回目の tick で増えても可")
    }

    // MARK: - 計画 C C8 / S21a. 中止した開始を取り消す

    /// 中止した開始 A が構成の保存待ちから戻ったら、`startVPNTunnel` に進まず `CancellationError` で
    /// 終わる。後から始めた開始 B に、A の戻りが何も足さない（停止も「開始を要求しました」も出さない）。
    @MainActor
    func testAbortCancelsThePendingStartSoItDoesNotRunToCompletionAfterANewerStart() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.allowsOverlappingConnect = true
        h.tunnel.checksCancellationOnResume = true
        h.tunnel.status = .disconnected
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始 A が NE に届く") { h.tunnel.isConnectSuspended }
        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .off)
        try await h.waitUntil("中止で停止を送る") { h.tunnel.disconnectCalls == 1 }

        h.tunnel.suspendConnect = false
        h.coordinator.primaryAction()
        try await h.waitForStartRequestReturned(count: 1)
        XCTAssertEqual(h.store.state, .connecting(stage: .tls))

        h.tunnel.resumeConnect()
        try await h.waitUntil("開始 A が取り消しで終わる") { h.tunnel.cancelledConnects == 1 }
        XCTAssertEqual(h.lines.filter { $0 == Harness.startReturnedLine }.count, 1,
                       "中止した開始 A が最後まで進んだ")
        XCTAssertEqual(h.tunnel.disconnectCalls, 1)
        XCTAssertFalse(h.lines.contains("中止のあとに開始要求が戻ったため、トンネルを止めます。"))
        XCTAssertFalse(h.lines.contains { $0.hasPrefix("FAILED ") })
        XCTAssertEqual(h.store.state, .connecting(stage: .tls))
    }

    // MARK: - WP11 9. 既存 pin が固定していた細部

    /// 中止の後に届いた connecting（裏の開始要求の名残）で「接続中」を描き直さない。
    @MainActor
    func testLateConnectingAfterAnAbortDoesNotRedrawConnecting() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.status = .disconnected
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .off)

        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .off, "中止後の connecting で「接続中」を描き直した")

        h.tunnel.resumeConnect()
        try await h.waitForLine("中止のあとに開始要求が戻ったため、トンネルを止めます。")
    }

    // MARK: - WP12 で引退した字面 pin の意味（WP11 の 1〜9 に無かったもの）
    //
    // ★ どれも**現コードで緑**の特徴づけ（WP12 の構造変更の前に足した）。

    /// 手動接続が 691 で落ちたら、理由を出して資格情報ページを開く（自動再接続ではない経路）。
    /// 引き受ける pin: `ProviderFailureWiringPinTests` の SC 走査（`syncFromTunnel` の 691 分岐）。
    @MainActor
    func testManualConnectRejectedWith691ReportsTheReasonAndOpensTheCredentialPage() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.status = .disconnected
        h.coordinator.primaryAction()
        try await h.waitForStartRequestReturned(count: 1)
        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        h.tunnel.providerFailureCode = .authenticationRejected
        h.tunnel.providerFailureReason = "synthetic-auth-rejected"
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()

        XCTAssertEqual(h.store.state, .failed(.unexpected(detail: "synthetic-auth-rejected")))
        XCTAssertEqual(h.lastLine, "接続に失敗しました: synthetic-auth-rejected")
        XCTAssertEqual(h.coordinator.editingProfile?.id, h.profile.id, "資格情報ページを開いていない")
        XCTAssertEqual(h.coordinator.sheetPageOverride, .credential)
    }

    /// 再試行の開始要求が戻る前に「中止」→ 未接続。戻った開始要求は張られたトンネルを止める。
    /// 引き受ける pin: `ReconnectNetworkWaitTests` の `.reconnecting` 分岐の走査（再レビュー P2）。
    @MainActor
    func testAbortWhileARetryStartIsPendingStopsTheTunnelWhenItReturns() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.tunnel.suspendConnect = true
        h.drop()
        try await h.waitUntil("再試行の開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))

        h.coordinator.primaryAction()
        XCTAssertEqual(h.lastLine, "自動再接続を中止しました。")
        XCTAssertEqual(h.store.state, .off)
        try await h.waitUntil("中止で停止を送る") { h.tunnel.disconnectCalls == 1 }

        h.tunnel.resumeConnect()
        try await h.waitForLine("中止のあとに開始要求が戻ったため、トンネルを止めます。")
        try await h.waitUntil("戻った開始要求が停止を送る") { h.tunnel.disconnectCalls == 2 }
        XCTAssertEqual(h.lines.filter { $0 == Harness.startReturnedLine }.count, 1,
                       "中止した再試行の開始要求を通した")
        XCTAssertEqual(h.store.state, .off)
    }

    /// NE が落ちていない「接続中」で押したら切断しに行き、裏の開始要求が戻ったら止める。
    /// 引き受ける pin: `ReconnectNetworkWaitTests` の `disconnect()` → `abortStart()` の走査。
    @MainActor
    func testDisconnectWhileTheStartRequestIsPendingStopsTheTunnelWhenItReturns() async throws {
        let h = try Harness(autoReconnect: false)
        h.tunnel.status = .disconnected
        h.tunnel.suspendConnect = true
        h.coordinator.primaryAction()
        try await h.waitUntil("開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .connecting(stage: .finalizing))

        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .disconnecting, "落ちていない NE を切断しに行っていない")
        XCTAssertEqual(h.lastLine, "切断します。")
        try await h.waitUntil("切断を NE へ送る") { h.tunnel.disconnectCalls == 1 }

        h.tunnel.resumeConnect()
        try await h.waitForLine("中止のあとに開始要求が戻ったため、トンネルを止めます。")
        try await h.waitUntil("戻った開始要求が停止を送る") { h.tunnel.disconnectCalls == 2 }
        XCTAssertFalse(h.lines.contains(Harness.startReturnedLine))
    }

    /// 再試行の開始が状態を変えないまま消えたら、その試行の失敗として 1 回だけ数えて次へ進む。
    /// 猶予は開始要求が**戻った**時刻から数え、前の開始の時刻・進捗の印は持ち越さない。
    /// 引き受ける pin: `ReconnectAttemptVanishedTests` の配線の走査。
    @MainActor
    func testARetryStartThatVanishesCountsOnceAsAFailedAttemptAfterTheGraceFromItsReturn() async throws {
        let vanishLine = "接続の開始が状態を変えないまま終わりました（ネットワーク未接続など）。"
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.tunnel.suspendConnect = true
        h.drop()
        try await h.waitUntil("再試行の開始要求が NE に届く") { h.tunnel.isConnectSuspended }
        // 開始要求の保存待ちの間の経過。前の開始（connected まで行った）の印を持ち越すと、ここで消えたと数える。
        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertFalse(h.lines.contains(vanishLine), "開始要求が戻る前に消えたと数えた")

        h.tunnel.resumeConnect()
        try await h.waitForStartRequestReturned(count: 2)
        h.coordinator.syncFromTunnel()
        XCTAssertFalse(h.lines.contains(vanishLine), "開始要求が戻る前の経過を猶予に数えた")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))

        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertTrue(h.lines.contains(vanishLine))
        XCTAssertEqual(h.lastLine, "再接続に失敗しました。4 秒 待って再試行します（2/5）。")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5))

        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.lines.filter { $0 == vanishLine }.count, 1, "同じ消えた開始を 2 回数えた")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5))
    }

    /// §5 S9 で修正済み（計画 C C7）: 再試行中に `.invalid → .disconnected` のエッジで試行を
    /// 失敗に数えたら、その開始の判定を閉じる。猶予が過ぎても `startVanished` で同じ試行を
    /// もう一度数えない（試行回数は 1 回だけ進む）。
    @MainActor
    func testInvalidToDisconnectedEdgeDuringARetryCountsTheAttemptOnlyOnce() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        try await h.waitForStartRequestReturned(count: 2)
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))

        h.tunnel.status = .invalid
        h.coordinator.syncFromTunnel()
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.lastLine, "再接続に失敗しました。4 秒 待って再試行します（2/5）。")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5))

        h.clock.advance(by: .seconds(6))
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.lines.filter { $0.hasPrefix("再接続に失敗しました") }.count, 1,
                       "同じ試行を 2 回失敗に数えた")
        XCTAssertFalse(h.lines.contains("接続の開始が状態を変えないまま終わりました（ネットワーク未接続など）。"))
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5))
    }

    /// 再試行中の 691 は、待機中に利用者が別の接続先を選んでいても**再接続していた方**を開き、
    /// シートを開く副作用（選択の切り替え）で失敗表示を巻き戻さない。
    /// 引き受ける pin: `ReconnectAbortOnAuthenticationRejectionTests` の停止処理の走査
    /// （対象の捕まえ方・`store.failed` との順序）。
    @MainActor
    func testAuthenticationRejectionOpensTheReconnectingProfileEvenWhenAnotherIsSelected() async throws {
        let h = try Harness(autoReconnect: true, withSecondProfile: true)
        try await h.connectAndEstablish()
        h.drop()
        let other = try XCTUnwrap(h.secondProfile)
        h.coordinator.select(other)
        XCTAssertEqual(h.coordinator.selectedProfile?.id, other.id, "前提: 待機中に別の接続先を選んだ")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5))
        try await h.waitForLine("再接続を試みます（1/5）: P0")
        try await h.waitForStartRequestReturned(count: 2)

        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        h.tunnel.providerFailureCode = .authenticationRejected
        h.tunnel.providerFailureReason = "synthetic-auth-rejected"
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()

        XCTAssertEqual(h.store.state, .failed(.reconnectGaveUp), "シートを開く副作用が失敗表示を巻き戻した")
        XCTAssertEqual(h.coordinator.editingProfile?.id, h.profile.id, "選択中の別の接続先を開いた")
        XCTAssertEqual(h.coordinator.selectedProfile?.id, h.profile.id)
        XCTAssertEqual(h.coordinator.sheetPageOverride, .credential)
    }

    /// 保留中に切断のエッジ（構成の読み直しで `.invalid` を挟むなど）が来ると、試行の失敗として
    /// 数えて次の回数を待つ。その回数目も保留になったとき、保留の行を**もう一度出す**
    /// （回数 n が更新されているので、行は別の内容になる）。
    // §5 S24 で修正済み（計画 C C6）: 再 arm されたあとの 2 回目の保留でも通知行を出す。
    @MainActor
    func testAnEdgeDuringTheNetworkWaitRearmsAndRepeatsTheWaitingNotice() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        h.network.set(false)
        try await h.waitForLine(Harness.deferredLine)

        h.tunnel.status = .invalid
        h.coordinator.syncFromTunnel()
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.lastLine, "再接続に失敗しました。4 秒 待って再試行します（2/5）。")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5))

        // 2 回目の待機（4 秒）が明けて発火し、ネットワークが無いので保留になるまで待つ。
        // 発火が経路監視を引いた（`shouldDeferReconnect` の入力）ことで観測する。
        // 固定の sleep と違い、待機の実時間（4 秒）と競わない。
        // 引きは発火のたびに 1 回で、同じ MainActor の同期区間のうちに保留の行まで書き終える。
        let readsBeforeFire = h.network.satisfiedReads
        try await h.waitUntil("2 回目の発火が経路を見る", timeout: .seconds(8)) {
            h.network.satisfiedReads > readsBeforeFire
        }
        XCTAssertEqual(h.lines.filter { $0.hasPrefix("ネットワークが無いため") }.count, 2,
                       "2 回目の保留の行を出さなかった")
        XCTAssertEqual(h.lastLine,
                       "ネットワークが無いため、復帰を待って再接続します（2/5、回数は消費しません）。")
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "ネットワークが無いのに試行を出した")

        h.network.set(true)
        XCTAssertTrue(h.lines.contains("ネットワークが戻りました。再接続を再開します。"),
                      "2 回目の保留を覚えていない")
        XCTAssertTrue(h.lines.contains("再接続を試みます（2/5）: P0"), "復帰後の試行が 2 回目でない")
    }

    /// 再 arm された回数目の待機中にネットワークが一度戻ると、前の保留の告知は無効になる。
    /// そのあと再び無くなって発火したら、保留の行をもう一度出す。
    // 現状の振る舞いを固定する（S24 で告知の印を消したあとも、結果は変わらない）。
    @MainActor
    func testANetworkBlipDuringTheBackoffAfterAnEdgeAnnouncesTheWaitAgain() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        h.network.set(false)
        try await h.waitForLine(Harness.deferredLine)

        h.tunnel.status = .invalid
        h.coordinator.syncFromTunnel()
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5), "前提: 2 回目の待機に入った")

        // 2 回目の待機（4 秒）の最中にネットワークが一瞬戻る。待機中なので試行は出さず、
        // 「ネットワークが戻りました」も出さない（保留は無い）。
        h.network.set(true)
        XCTAssertFalse(h.lines.contains("ネットワークが戻りました。再接続を再開します。"),
                       "待機中の復帰を保留の再開と読んだ")
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "待機中の復帰で試行を出した")
        h.network.set(false)

        try await h.waitUntil("2 回目の発火が保留の行をもう一度出す", timeout: .seconds(8)) {
            h.lines.filter { $0.hasPrefix("ネットワークが無いため") }.count == 2
        }
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 2, of: 5))
        XCTAssertEqual(h.tunnel.connectCalls.count, 1, "ネットワークが無いのに試行を出した")
        XCTAssertTrue(h.lines.contains(
            "ネットワークが無いため、復帰を待って再接続します（2/5、回数は消費しません）。"))
    }

    /// 再試行中の 691 でも、利用者がすでに別の編集シート（新規追加）を開いていたら、
    /// 対象 profile の資格情報ページで draft を作り直さない（`shouldOpenCredentialSheet` の
    /// `isEditing` 抑止）。止めること自体は変わらない。
    @MainActor
    func testAuthenticationRejectionDuringARetryDoesNotReplaceAnOpenEditingDraft() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        try await h.waitForLine("再接続を試みます（1/5）: P0")
        try await h.waitForStartRequestReturned(count: 2)

        h.tunnel.status = .connecting
        h.coordinator.syncFromTunnel()
        h.coordinator.beginAddingProfile()
        let draft = try XCTUnwrap(h.coordinator.editingProfile, "前提: 新規追加の draft を開いている")
        XCTAssertNotEqual(draft.id, h.profile.id, "前提: draft は再接続中の接続先ではない")
        let pageBefore = h.coordinator.sheetPageOverride

        h.tunnel.providerFailureCode = .authenticationRejected
        h.tunnel.providerFailureReason = "synthetic-auth-rejected"
        h.tunnel.status = .disconnected
        h.coordinator.syncFromTunnel()

        XCTAssertEqual(h.store.state, .failed(.reconnectGaveUp))
        XCTAssertTrue(h.lines.contains {
            $0.hasPrefix("認証が拒否されたため自動再接続を停止しました（コード 691）。")
        })
        XCTAssertFalse(h.lines.contains { $0.hasPrefix("再接続に失敗しました") }, "回数ベースの処理へ進んだ")
        XCTAssertEqual(h.coordinator.editingProfile?.id, draft.id, "開いていた draft を対象 profile で置き換えた")
        XCTAssertEqual(h.coordinator.sheetPageOverride, pageBefore, "開いていたシートのページを書き換えた")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(h.tunnel.connectCalls.count, 2, "691 の後に次の試行を出した")
    }

    // MARK: - 計画 C C6: 小物（S22 / S23 / S24）

    /// §5 S22 で修正済み（計画 C C6）: 再試行が飛んでいる間に NE が `.disconnecting` を出しても、
    /// 画面は「再接続中 n/5」のまま（「切断中」で一瞬上書きしない）。
    @MainActor
    func testDisconnectingTickDuringARetryKeepsTheReconnectingState() async throws {
        let h = try Harness(autoReconnect: true)
        try await h.connectAndEstablish()
        h.drop()
        try await h.waitForLine("再接続を試みます（1/5）: P0")
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5), "前提: 再試行が飛んでいる")

        h.tunnel.status = .disconnecting
        h.coordinator.syncFromTunnel()
        XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5),
                       "再試行中の disconnecting で「切断中」に上書きした")
    }

    /// §5 S23 で修正済み（計画 C C6）: 接続先の名前が不正で接続できないとき、画面だけでなく
    /// ラダーにも「接続できませんでした: …」が出る。
    @MainActor
    func testAnInvalidServerNameLeavesAFailureLineOnTheLadder() throws {
        let h = try Harness(autoReconnect: false)
        // IP リテラルは SNI の上書き無しでは TLS の名前にできない。
        var edited = h.profile
        edited.host = "192.0.2.1"
        try h.coordinator.profiles.save(edited)
        XCTAssertNil(h.coordinator.effectiveServerName(of: edited), "前提: 名前が解決できない")

        h.coordinator.requestConnect()

        let detail = TunnelUIError.cannotReachServer(detail: "接続先の名前が不正です")
        XCTAssertEqual(h.store.state, .failed(detail))
        XCTAssertEqual(h.lastLine, "接続できませんでした: \(detail.message)", "ラダーに失敗の行が出ない")
        XCTAssertTrue(h.tunnel.connectCalls.isEmpty, "名前が不正なのに開始要求を出した")
    }

    /// §5 S23 で修正済み（計画 C C6）: 「自動接続を再開」で `requestConnect` が接続を始めなかった
    /// （接続先が無い）ときは、ガードの履歴を消さない。履歴が残っていれば、接続先を戻して
    /// 手動接続したあとの次の切断は、またループガードに掛かる。
    @MainActor
    func testResumeWithoutAProfileKeepsTheLoopGuardHistory() async throws {
        let h = try Harness(autoReconnect: true)
        // 接続 → 切断 → 中止、を 3 回（エピソード 3 件。時計は進めないので窓の中）。
        for n in 1...3 {
            try await h.connectAndEstablish()
            h.drop()
            XCTAssertEqual(h.store.state, .reconnecting(attempt: 1, of: 5), "前提: \(n) 回目のエピソード")
            h.coordinator.primaryAction()
            XCTAssertEqual(h.store.state, .off, "前提: 中止で未接続へ")
        }
        // 4 回目の切断でループガードが掛かる。
        try await h.connectAndEstablish()
        h.drop()
        XCTAssertEqual(h.store.state, .autoConnectDisabledByLoopGuard, "前提: ループガード")

        // 接続先が無いまま「自動接続を再開」。
        XCTAssertTrue(h.coordinator.profiles.remove(id: h.profile.id))
        XCTAssertNil(h.coordinator.profiles.selected, "前提: 接続先が無い")
        XCTAssertEqual(h.store.state, .autoConnectDisabledByLoopGuard, "前提: 接続先の削除で状態は動かない")
        h.coordinator.primaryAction()
        XCTAssertEqual(h.store.state, .notConfigured, "前提: 接続は始まらず、未設定の表示になる")

        // 接続先を戻して手動接続 → 切断。履歴が残っていれば、また窓の中に 3 件あるのでガードが掛かる。
        try h.coordinator.profiles.save(h.profile)
        h.store.finished()
        XCTAssertEqual(h.store.state, .off, "前提: 未接続から手動接続する")
        try await h.connectAndEstablish()
        h.drop()
        XCTAssertEqual(h.store.state, .autoConnectDisabledByLoopGuard,
                       "接続が始まらなかったのにガードの履歴を消した")
    }
}

// MARK: - 足場

/// 1 本のテストの SC と偽物一式。接続先は 1 件（"P0"）。
@MainActor
private final class Harness {
    static let deferredLine = "ネットワークが無いため、復帰を待って再接続します（1/5、回数は消費しません）。"
    static let startReturnedLine = "トンネルの開始を要求しました。状態は毎秒読み直します。"
    /// 何も保存されていない appex の既定（= keychainReference）。I/O の無い純粋な判定で求める。
    nonisolated static let strategy = CredentialStrategyStore.resolveCurrent(storedRawValue: nil, packaging: .appex)

    let store: AppTunnelStore
    let tunnel: FakeTunnel
    let network: FakeNetwork
    let clock: ManualClock
    let profile: ConnectionProfile
    /// 2 件目の接続先（"P1"。`withSecondProfile: true` のときだけ）。選択は P0 のまま。
    let secondProfile: ConnectionProfile?
    let coordinator: SessionCoordinator

    init(autoReconnect: Bool, withSecondProfile: Bool = false) throws {
        var set = ProfileSet()
        let profile = try ConnectionProfile.make(name: "P0", host: "h0.example", port: 443,
                                                 sni: "", username: "u0",
                                                 autoReconnect: autoReconnect)
        try set.upsert(profile)
        let second = withSecondProfile
            ? try ConnectionProfile.make(name: "P1", host: "h1.example", port: 443,
                                         sni: "", username: "u1")
            : nil
        if let second { try set.upsert(second) }
        let profiles = ProfileStoreObject(storage: InMemoryProfileStorage(try set.encoded()),
                                          seedIfEmpty: false)
        XCTAssertEqual(profiles.selected?.id, profile.id, "前提: P0 が選ばれている")
        let store = AppTunnelStore()
        let tunnel = FakeTunnel()
        let network = FakeNetwork()
        let clock = ManualClock()
        tunnel.configuredProfileID = profile.id
        self.store = store
        self.tunnel = tunnel
        self.network = network
        self.clock = clock
        self.profile = profile
        self.secondProfile = second
        coordinator = SessionCoordinator(store: store, profiles: profiles,
                                         credentialRemover: ForbiddenCredentialRemover(),
                                         tunnel: tunnel, network: network,
                                         now: { clock.read() },
                                         credentialStrategy: { Harness.strategy })
        XCTAssertEqual(store.state, .off, "前提: 未接続から始まる")
    }

    var lines: [String] { coordinator.ladder.map(\.text) }
    var lastLine: String? { lines.last }

    /// 手動接続 → 開始要求が戻る → connecting → connected。
    func connectAndEstablish(file: StaticString = #filePath, line: UInt = #line) async throws {
        tunnel.status = .disconnected
        coordinator.primaryAction()
        XCTAssertEqual(store.state, .connecting(stage: .tls), file: file, line: line)
        try await waitForStartRequestReturned(count: 1)
        XCTAssertEqual(tunnel.connectStrategies.last, Harness.strategy,
                       "注入した経路が開始要求に渡っていない", file: file, line: line)
        tunnel.assignedAddress = "10.255.0.2"
        tunnel.status = .connecting
        coordinator.syncFromTunnel()
        XCTAssertEqual(store.state, .connecting(stage: .finalizing), file: file, line: line)
        tunnel.status = .connected
        coordinator.syncFromTunnel()
        guard case .sessionEstablished = store.state else {
            return XCTFail("確立にならない: \(store.state)", file: file, line: line)
        }
    }

    /// 確立したセッションが予期せず落ちる（エッジを手動 tick で処理する）。
    func drop() {
        tunnel.status = .disconnected
        coordinator.syncFromTunnel()
    }

    func waitForStartRequestReturned(count: Int) async throws {
        try await waitUntil("開始要求が \(count) 回戻る") {
            self.lines.filter { $0 == Self.startReturnedLine }.count >= count
        }
    }

    func waitForLine(_ text: String) async throws {
        try await waitUntil("ラダーに「\(text)」") { self.lines.contains(text) }
    }

    /// 条件が真になるまで待つ（上限 4 秒。自動再接続の初回待機 2 秒を含めて足りる）。
    /// 待ちきれなければ失敗を記録して投げる（最初に満たされなかった待ちでテストを止める）。
    func waitUntil(_ what: String, timeout: Duration = .seconds(4),
                   _ condition: () -> Bool) async throws {
        let wall = ContinuousClock()
        let deadline = wall.now.advanced(by: timeout)
        while !condition() {
            guard wall.now < deadline else {
                XCTFail("待ちきれなかった: \(what)。ラダー末尾: \(lastLine ?? "なし")")
                throw WaitTimedOut()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// `waitUntil` が待ちきれなかった（失敗は記録済み）。
private struct WaitTimedOut: Error {}

// MARK: - 偽物

/// 呼ばれたら失敗する削除の口（本物はキーチェーンへ `SecItemDelete` を投げる）。
private struct ForbiddenCredentialRemover: CredentialItemRemoving {
    func delete(generation: UUID) throws {
        XCTFail("挙動テストが資格情報の削除に到達した（キーチェーンに触れてはならない）")
    }
}

/// 手で進める時計。`advance(by:)` で経過を作る。
final class ManualClock {
    private(set) var current = ContinuousClock.now
    private(set) var reads = 0
    func read() -> ContinuousClock.Instant {
        reads += 1
        return current
    }
    func advance(by duration: Duration) { current += duration }
}

/// 偽の NE。状態はテストが直接書き、呼び出しは記録する。
@MainActor
final class FakeTunnel: TunnelDriving {
    var status: NEVPNStatus = .invalid
    var statusText: String { "fake(\(status.rawValue))" }
    var configuredRoutes: String = RoutePlan.Mode.vpnSubnet.rawValue
    var assignedAddress: String?
    var routeScope: RouteScope = .noRoutes
    var providerFailureCode: ProviderFailureCode?
    var providerFailureReason: String?
    var configuredProfileID: UUID?
    var lastErrorText: String?

    private(set) var startPollingCalls = 0
    private(set) var pollOnceCalls = 0
    private(set) var clearProviderStatusCalls = 0
    private(set) var connectCalls: [TunnelController.Endpoint] = []
    private(set) var connectStrategies: [CredentialStrategy?] = []
    private(set) var disconnectCalls = 0
    /// `connect` が投げる誤り（nil なら成功で戻る）。
    var connectError: Error?
    /// true なら `connect` は `resumeConnect()` まで戻らない（構成の保存待ちを模す）。
    var suspendConnect = false
    /// true なら止まったままの開始要求があっても次の開始要求を受ける（古い開始と新しい開始の重なりを作る）。
    var allowsOverlappingConnect = false
    /// ★ 計画 C C8: 止める位置をどちらと見なすか。既定（false）は「`startVPNTunnel` の後で
    ///   止まっている」= 中止の cancel が間に合わなかった開始で、再開すると成功で戻る。
    ///   true は「`saveToPreferences` で止まっている」= 再開後に `TunnelController.connect` の
    ///   `Task.checkCancellation()` に当たる開始で、cancel 済みなら `CancellationError` を投げる。
    ///   `resumeConnect(throwing:)` に渡した誤りはこれより先に投げる（保存の失敗が先に出るのと同じ）。
    var checksCancellationOnResume = false
    /// `connect` が `CancellationError` を投げた回数（中止が間に合った開始は何も残さないので、これで待つ）。
    private(set) var cancelledConnects = 0
    private var pendingConnect: CheckedContinuation<Error?, Never>?
    var isConnectSuspended: Bool { pendingConnect != nil }

    func startPolling() { startPollingCalls += 1 }
    func pollOnce() async { pollOnceCalls += 1 }
    func clearProviderStatus() {
        clearProviderStatusCalls += 1
        assignedAddress = nil
        providerFailureReason = nil
        providerFailureCode = nil
    }
    func connect(_ endpoint: TunnelController.Endpoint,
                 credentialStrategy: CredentialStrategy?) async throws {
        if pendingConnect != nil, !allowsOverlappingConnect {
            XCTFail("前の開始要求が止まったまま次の開始要求が来た（偽 NE は 1 本しか止めておけない）")
        }
        connectCalls.append(endpoint)
        connectStrategies.append(credentialStrategy)
        if suspendConnect {
            let resumed: Error? = await withCheckedContinuation { pendingConnect = $0 }
            if let resumed { throw resumed }
            if checksCancellationOnResume, Task.isCancelled {
                cancelledConnects += 1
                throw CancellationError()
            }
        }
        if let connectError { throw connectError }
    }
    func resumeConnect(throwing error: Error? = nil) {
        let pending = pendingConnect
        pendingConnect = nil
        pending?.resume(returning: error)
    }
    func disconnect() async { disconnectCalls += 1 }
}

/// 偽の経路監視。`set(_:)` で値を変え、本物と同じく変化したときだけ通知する。
@MainActor
final class FakeNetwork: NetworkReachability {
    private var satisfied: Bool?
    /// `isSatisfied` を読まれた回数。保留は何も出さないので、発火が経路を引いたことを待つのに使う。
    private(set) var satisfiedReads = 0
    var isSatisfied: Bool? {
        satisfiedReads += 1
        return satisfied
    }
    var onChange: ((Bool?) -> Void)?
    private(set) var startCalls = 0

    func start() { startCalls += 1 }
    func set(_ value: Bool?) {
        guard satisfied != value else { return }
        satisfied = value
        onChange?(value)
    }
}
