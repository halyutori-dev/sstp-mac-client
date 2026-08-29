// TunnelStoreTests.swift — U1 / Task A の DoD。
//
// `TunnelStore` に求めるのは 2 つだけ:
//   1. 導出を**キャッシュしない**（D9）。時計を進めるだけで判定が歩く。
//   2. 各 mutator が自称するフェーズに本当に着地する。
//
// 1 は「テストが本当にキャッシュを検出できるのか」が最大の関心なので、
// **キャッシュする偽 store（decoy）を同梱**し、同じ歩みの検査を食わせて
// 落ちることを常設で確認する。これが無いと、実装が計算プロパティであろうと
// 保存プロパティであろうと緑になる検査を書いてしまう。

import XCTest
import Combine
import SSTPCore
@testable import SSTPUI

// MARK: - decoy: 導出を apply 時に 1 回だけ計算して保存する偽 store

/// **これは被検体ではない。** 「D9 の検査が本物か」を確かめるための偽物。
/// 時計を進めても状態が動かない = 実装が退行したときに起きること。
@MainActor
final class CachingDecoyStore {
    private let clock: () -> ContinuousClock.Instant
    private var cached: TunnelUIState

    init(snapshot: TunnelSnapshot, clock: @escaping () -> ContinuousClock.Instant) {
        self.clock = clock
        self.cached = TunnelUIReducer.state(from: snapshot, now: clock())
    }

    /// 保存された状態を返すだけ。now を見ない。
    var state: TunnelUIState { cached }
}

@MainActor
final class TunnelStoreTests: XCTestCase {

    let t0 = ContinuousClock.now

    private func establishedSnapshot(scope: RouteScope = .noRoutes) -> TunnelSnapshot {
        TunnelSnapshot(phase: .established,
                       address: UIFixtures.address,
                       dns: UIFixtures.dns,
                       establishedAtWall: UIFixtures.establishedAtWall,
                       liveness: LivenessSample(lastRecvAt: t0, establishedAt: t0),
                       scope: scope)
    }

    /// 時計を進めながら状態を読み、各段の判定を並べて返す。
    /// **`read` の中身が何であれ同じ手続きを踏む**ので、本物と decoy を同じ検査に掛けられる。
    private func walk(clock: MutableClock, read: () -> TunnelUIState) -> [String] {
        let offsets: [Duration] = [
            .zero,
            SSTPTiming.sstpFreshnessStale,
            SSTPTiming.ownTimeout,
        ]
        return offsets.map { offset in
            clock.set(t0.advanced(by: offset))
            return UIFixtures.rung(read())
        }
    }

    // MARK: - 1. D9: 時計を進めるだけで判定が歩く

    /// スナップショットは一度だけ渡し、以降 `apply` を呼ばない。
    /// 動かすのは注入した時計だけ。
    func testAdvancingOnlyTheInjectedClockWalksTheStoreFromAliveToNoResponseToFailed() {
        let clock = MutableClock(t0)
        let store = TunnelStore(snapshot: establishedSnapshot(), clock: { clock.instant })

        let walked = walk(clock: clock) { store.state }

        XCTAssertEqual(walked, [
            "established:\(LivenessBadge.alive.rawValue)",
            "established:\(LivenessBadge.noResponse.rawValue)",
            "failed:\(TunnelUIError.reconnectGaveUp.code)",
        ], "時計だけを進めた歩みが期待と違う")
        XCTAssertEqual(Set(walked).count, 3, "3 段すべてを踏んでいない（観測の床）")
    }

    /// decoy を同じ検査に掛ける。**落ちなければ上のテストは無意味**。
    func testTheD9WalkActuallyDetectsAStoreThatCachesItsDerivation() {
        let clock = MutableClock(t0)
        let decoy = CachingDecoyStore(snapshot: establishedSnapshot(), clock: { clock.instant })

        let walked = walk(clock: clock) { decoy.state }

        XCTAssertEqual(Set(walked).count, 1,
                       "キャッシュする偽 store が歩いてしまった — 偽物の作りが間違っている")
        XCTAssertNotEqual(walked, [
            "established:\(LivenessBadge.alive.rawValue)",
            "established:\(LivenessBadge.noResponse.rawValue)",
            "failed:\(TunnelUIError.reconnectGaveUp.code)",
        ], "キャッシュする実装が D9 の検査を通ってしまう")
    }

    /// `presentation` も読み取り時評価であること（状態だけ新しく表示が古いと、
    /// 「応答が途絶えています」を出しながらアイコンが lock.fill のままになる）。
    func testThePresentationIsAlsoDerivedAtReadTime() {
        let clock = MutableClock(t0)
        let store = TunnelStore(snapshot: establishedSnapshot(), clock: { clock.instant })

        let fresh = store.presentation
        clock.advance(by: SSTPTiming.ownTimeout)
        let late = store.presentation

        XCTAssertNotEqual(fresh, late, "表示が読み取り時に導出されていない")
        XCTAssertNotEqual(fresh.symbol, late.symbol)
        XCTAssertTrue(late.warns)
        // snapshot は一度も差し替えていない（歩みの原因が時計だけであることの確認）。
        XCTAssertEqual(store.snapshot, establishedSnapshot())
    }

    /// 既定の時計は実時計。注入し忘れた呼び出しが「時間が止まった store」に
    /// ならないことの確認（既定引数が固定値を返していない）。ここだけ実時計を使う。
    ///
    /// ★サンプルを `t0` から取ってはならない: `t0` はインスタンスの `let` なので
    /// **XCTest がスイートを構築した時点**（＝全テストの実行前）に確定する。
    /// スイート全体が stale 閾値（10 秒）より長く掛かると、`t0` を基準にした
    /// 「経過はマイクロ秒」という前提が崩れて落ちる。
    /// 実測: 単体フィルタ実行では緑、全件実行（16.7 秒）では赤になった。
    /// だからサンプルは**この場で**取る。
    func testTheDefaultClockIsTheRealContinuousClock() {
        let sampledAt = ContinuousClock.now
        var snapshot = establishedSnapshot()
        snapshot.liveness = LivenessSample(lastRecvAt: sampledAt, establishedAt: sampledAt)

        let store = TunnelStore(snapshot: snapshot)      // 時計を注入しない = 既定の実時計

        // 前提（このテスト自体が stale 閾値より速い）を先に確かめる。崩れたときは
        // 「判定の失敗」ではなく「前提の崩壊」として読めるようにしておく。
        XCTAssertLessThan(sampledAt.duration(to: ContinuousClock.now),
                          SSTPTiming.sstpFreshnessStale,
                          "このテスト自体が stale 閾値より遅い（前提の崩壊。判定の失敗ではない）")
        XCTAssertEqual(UIFixtures.badge(of: store.state), .alive,
                       "既定の時計が実時計になっていない（固定値を返している疑い）")
    }

    // MARK: - 2. mutator が自称するフェーズに着地する

    func testBeginConnectingLandsInConnectingAndDiscardsThePreviousSessionsRemains() {
        let clock = MutableClock(t0)
        let store = TunnelStore(snapshot: establishedSnapshot(), clock: { clock.instant })
        store.failed(.credentialsRejected)

        store.beginConnecting(stage: .tls)

        XCTAssertEqual(store.state, .connecting(stage: .tls))
        // 前回のアドレス・DNS・エラーが残っていない（残ると再接続中に古い値が表示される）。
        XCTAssertNil(store.snapshot.address)
        XCTAssertEqual(store.snapshot.dns, [])
        XCTAssertNil(store.snapshot.lastError)
        XCTAssertEqual(store.snapshot.scope, RouteScope.noRoutes)
    }

    func testAdvanceMovesTheStageWithoutLosingWhatWasAlreadyLearned() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })
        store.beginConnecting(stage: .tls)
        // IPCP でアドレスを得た体（snapshot 経由で入れる）。
        var s = store.snapshot
        s.address = UIFixtures.address
        store.apply(s)

        store.advance(to: .finalizing)

        XCTAssertEqual(store.state, .connecting(stage: .finalizing))
        XCTAssertEqual(store.snapshot.address, UIFixtures.address,
                       "段を進めただけでアドレスが消えた")
    }

    /// 全 6 段を通せること。段ごとに detail が変わることまで確認する
    /// （段を進めても画面が変わらないなら、進捗表示は存在しないのと同じ）。
    func testEveryConnectingStageIsReachableThroughTheStoreAndChangesTheDetailLine() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })
        var details: [String] = []
        for stage in ConnectingStage.allCases {
            store.advance(to: stage)
            XCTAssertEqual(store.state, .connecting(stage: stage))
            details.append(store.presentation.detail)
        }
        XCTAssertEqual(details.count, 6)
        XCTAssertEqual(duplicatedValues(details), [], "段が変わっても detail が同じ: \(details)")
    }

    /// `established` は `scope` に既定値を持たない（呼び出し側に毎回宣言させる）。
    /// 経路の有無という最も重要な事実が「渡し忘れ」で黙って決まるのを防ぐ。
    func testEstablishedRequiresTheCallerToDeclareWhetherTrafficIsRouted() throws {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })

        store.established(address: UIFixtures.address, dns: UIFixtures.dns,
                          scope: UIFixtures.subnetScope)

        guard case .sessionEstablished(let address, let dns, let badge, let scope) = store.state
        else { return XCTFail("established が確立状態に着地しなかった: \(store.state)") }
        XCTAssertEqual(address, UIFixtures.address)
        XCTAssertEqual(dns, UIFixtures.dns)
        XCTAssertEqual(scope, UIFixtures.subnetScope)
        // 確立直後はサンプルが無いので unknown。ここが alive だと、まだ 1 往復も
        // していないセッションを「応答あり」と主張することになる。
        XCTAssertEqual(badge, .unknown)
        XCTAssertEqual(store.snapshot.liveness.establishedAt, t0,
                       "確立時刻に注入した時計が使われていない")

        // `scope:` を省略できない = 呼び出し側が必ず宣言する。
        // これはソースで pin する（既定引数が後から付くと型では落ちない）。
        let source = try ContractSource.text(of: "Sources/SSTPUI/TunnelStore.swift")
        XCTAssertTrue(source.contains("scope: RouteScope)"),
                      "established の scope に既定値が付いた（渡し忘れが検出できなくなる）")
        XCTAssertFalse(source.contains("scope: RouteScope = "),
                       "established の scope に既定値が付いた")
    }

    func testUpdateLivenessOnlyReplacesTheSampleAndLeavesTheJudgementToTheReducer() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })
        store.established(address: UIFixtures.address, dns: [],
                          scope: UIFixtures.subnetScope)
        XCTAssertEqual(UIFixtures.badge(of: store.state), .unknown)

        store.updateLiveness(LivenessSample(lastRecvAt: t0, establishedAt: t0))
        XCTAssertEqual(UIFixtures.badge(of: store.state), .alive)

        // サンプルは差し替わっただけで、フェーズもアドレスも動いていない。
        XCTAssertEqual(store.snapshot.address, UIFixtures.address)
        XCTAssertEqual(store.snapshot.phase, .established)

        // 同じサンプルのまま時計を進めれば判定は進む（store が判定を持っていない証拠）。
        clock.advance(by: SSTPTiming.sstpFreshnessStale)
        XCTAssertEqual(UIFixtures.badge(of: store.state), .noResponse)
    }

    func testBeginDisconnectingLandsInDisconnectingAndKeepsTheAddressOnScreen() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })
        store.established(address: UIFixtures.address, dns: UIFixtures.dns,
                          scope: UIFixtures.subnetScope)

        store.beginDisconnecting()

        XCTAssertEqual(store.state, .disconnecting)
        XCTAssertFalse(store.presentation.actionEnabled, "切断中は操作を止める過渡状態")
        XCTAssertEqual(store.snapshot.address, UIFixtures.address)
    }

    func testFinishedLandsInIdleAndLeavesNoTraceOfTheSession() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })
        store.established(address: UIFixtures.address, dns: UIFixtures.dns,
                          scope: UIFixtures.subnetScope)
        store.beginDisconnecting()

        store.finished()

        XCTAssertEqual(store.state, .off)
        XCTAssertEqual(store.snapshot, TunnelSnapshot(phase: .idle),
                       "切断後に前回のセッションの痕跡が残っている")
        XCTAssertTrue(store.presentation.actionEnabled)
        XCTAssertFalse(store.presentation.warns)
    }

    /// `failed(_:)` は**その理由**を出す。generic な fallback に潰されない。
    /// 防ぐ失敗: 全部の失敗が「予期しない停止（SSTP-999）」になり、
    /// ユーザーがパスワード違いなのかサーバ不到達なのか判別できなくなる。
    func testFailedSurfacesTheSpecificErrorRatherThanTheGenericFallback() {
        let clock = MutableClock(t0)
        let fallbackCode = TunnelUIError.unexpected(detail: "").code

        for f in UIFixtures.allErrors() {
            let store = TunnelStore(clock: { clock.instant })
            store.failed(f.error)

            XCTAssertEqual(store.state, .failed(f.error), f.caseName)
            let detail = store.presentation.detail
            XCTAssertTrue(detail.contains(f.error.code),
                          "\(f.caseName) のコードが出ていない: \(detail)")
            if f.caseName != "unexpected" {
                XCTAssertFalse(detail.contains(fallbackCode),
                               "\(f.caseName) が fallback（\(fallbackCode)）に潰された: \(detail)")
            }
        }
    }

    /// 失敗したら経路の範囲は `none` に戻る。範囲が残ると「経路がある」嘘が残る。
    func testFailingClearsTheRouteScopeClaim() {
        let clock = MutableClock(t0)
        let store = TunnelStore(snapshot: establishedSnapshot(scope: .all),
                                clock: { clock.instant })
        XCTAssertEqual(store.snapshot.scope, RouteScope.all)

        store.failed(.reconnectGaveUp)

        XCTAssertEqual(store.snapshot.scope, RouteScope.noRoutes,
                       "失敗後も経路の範囲が残っている（経路があると主張し続ける）")
    }

    // MARK: - 3. 変更通知

    /// `apply` が変更通知を出すこと。出ないと SwiftUI 側が再描画せず、
    /// 「状態は正しいのに画面が古い」という最も気付きにくい形になる。
    func testApplyPublishesAChangeSoTheViewRedraws() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })

        var notifications = 0
        let cancellable = store.objectWillChange.sink { _ in notifications += 1 }
        defer { cancellable.cancel() }

        store.apply(establishedSnapshot())
        XCTAssertEqual(notifications, 1)

        // 各 mutator も apply を通るので必ず通知が出る。
        store.updateLiveness(LivenessSample(lastRecvAt: t0))
        store.beginDisconnecting()
        store.finished()
        store.beginConnecting()
        store.advance(to: .auth)
        store.established(address: "10.0.0.2", dns: [], scope: UIFixtures.subnetScope)
        store.failed(.offline)
        store.noProfiles()
        XCTAssertEqual(notifications, 9, "通知を出していない mutator がある")
    }

    /// 初期化では通知を出さない（購読者がまだ居ない時点の通知は無意味だが、
    /// 「init でも apply を呼ぶ」実装だと初回描画が二重になる）。
    func testInitDoesNotPublishAndSimplyHoldsTheGivenSnapshot() {
        let clock = MutableClock(t0)
        let store = TunnelStore(snapshot: establishedSnapshot(), clock: { clock.instant })
        XCTAssertEqual(store.snapshot, establishedSnapshot())

        var notifications = 0
        let cancellable = store.objectWillChange.sink { _ in notifications += 1 }
        defer { cancellable.cancel() }
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(store.state, TunnelUIReducer.state(from: establishedSnapshot(), now: t0))
    }

    /// 既定の snapshot は `loading`。**`off` を先に描いてしまわないため**の段。
    func testADefaultStoreStartsInLoadingNotInOff() {
        let clock = MutableClock(t0)
        let store = TunnelStore(clock: { clock.instant })
        XCTAssertEqual(store.state, .loading)
        XCTAssertNotEqual(store.state, .off,
                          "構成を読む前に「未接続」と描くと、設定済みの人に未設定だと誤解させる")
        XCTAssertFalse(store.presentation.actionEnabled)
    }
}
