// TunnelStoreSurface.swift — SSTPApp が `SSTPUI.TunnelStore` に依存している面の pin。
//
// ── これは何か ─────────────────────────────────────────────────────────────
// `TunnelStore` は別レーン（U1）の所有物で、SSTPUI はこちらから見て凍結 territory。
// GUI はその 10 のミューテータと 3 つの読み出しにだけ依存している。その「面」を
// ここに 1 箇所だけ書き出し、下の retroactive conformance でコンパイル時に照合する。
//
// なぜ conformance を残すのか:
//   U1 が `TunnelStore` の面を変えた（名前を変えた・引数を増やした・`snapshot` を
//   private にした）とき、**壊れる場所がこのファイル 1 箇所になる**。
//   これが無いと、破断は View と SessionCoordinator に散らばって出る。
//   契約は散文ではなくコンパイラに守らせる。
//
// GUI 側の規律:
//   * View / SessionCoordinator は `AppTunnelStore`（下の typealias）越しにしか
//     store を触らない。
//   * ここに無いメンバに依存したくなったら、**まず U1 と面を合わせてから**
//     この protocol に足す。黙って `TunnelStore` の別のメンバを掴まない。

import Combine
import Foundation
import SSTPCore
import SSTPUI

/// SSTPApp が必要とする store の面。**ここに無いものは GUI から使わない。**
@MainActor
protocol TunnelStoreSurface: ObservableObject {

    /// セッション側が測った生の観測。表示用の派生値は含まない（D9）。
    var snapshot: TunnelSnapshot { get }
    /// 読み出し時に `f(snapshot, now)` で導出される 11 状態。
    var state: TunnelUIState { get }
    /// 状態から一意に決まる表示語彙。**GUI 側で再導出してはならない。**
    var presentation: TunnelPresentation { get }

    func beginConnecting(stage: ConnectingStage)
    func advance(to stage: ConnectingStage)
    func established(address: String, dns: [String], scope: RouteScope)
    func updateLiveness(_ sample: LivenessSample)
    func beginDisconnecting()
    func finished()
    /// 接続先が 1 件も保存されていない（`finished()` = 未接続とは**別**）。
    func noProfiles()
    /// 自動再接続の待ち／試行中（`beginConnecting` = 利用者が押した接続とは**別**）。
    func beginReconnecting(attempt: Int, of total: Int)
    /// 自動再接続を止めた（短時間に多すぎた）。
    func autoConnectPaused()
    func failed(_ error: TunnelUIError)
}

/// 面の一致をコンパイル時に確認する。**ここが落ちたら U1 の面が動いた。**
extension TunnelStore: TunnelStoreSurface {}

/// GUI が使う store の型。U1 の実装をそのまま使う。
typealias AppTunnelStore = TunnelStore
