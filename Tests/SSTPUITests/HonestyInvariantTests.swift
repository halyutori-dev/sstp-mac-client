// HonestyInvariantTests.swift — ★このレーンで最も価値の高いテスト。
//
// 守るもの（PLAN W4-1 の拒否権）:
//   「システムのトラフィックがトンネルを通っていないのに connected と主張してはならない」
//
// 現在のビルドには NetworkExtension も utun も存在しない。つまり
// `routed` は**常に false** で、SSTP セッションは張れてもこの Mac の通信は
// トンネルを通らない。ここで「接続済み」と描いたら、ユーザーは守られていると
// 誤解したまま平文で通信する。UI の善意ではなく、このテストがそれを止める。
//
// このファイルの assertion は「文言の好み」ではない。**嘘の検出器**である。
// だから decoy を同梱する: 嘘をついている presentation を判定器に食わせて
// 実際に赤くなることを、テストとして常設で確認する
// （検出器が定数 true を返す実装に退行したら、その decoy が落ちる）。

import XCTest
import SSTPCore
@testable import SSTPUI

final class HonestyInvariantTests: XCTestCase {

    /// 「本物の接続」を意味する裸の語。routed == false の表示に現れてはならない。
    /// `TunnelCopy.present` の routed == true 側から**実際に取り出して**固定する
    /// （テストにリテラルを書くと、契約側の語が変わったときに検出器が空振りする）。
    static var connectedWord: String {
        TunnelCopy.present(UIFixtures.established(routed: true)).title
    }

    // MARK: - 嘘の検出器（decoy でこの検出器自体を検査する）

    /// routed == false の表示が守るべき 4 条件。破っている条件を返す（空なら正直）。
    static func unroutedHonestyViolations(_ p: TunnelPresentation) -> [String] {
        var v: [String] = []
        if !p.title.contains(TunnelCopy.unroutedMarker) {
            v.append("タイトルに未ルーティングの印が無い")
        }
        if p.title.contains(connectedWord) {
            v.append("タイトルが「\(connectedWord)」と読める")
        }
        if !p.detail.contains(TunnelCopy.unroutedExplanation) {
            v.append("詳細に未ルーティングの説明が無い")
        }
        if !p.warns {
            v.append("警告色が出ていない")
        }
        return v
    }

    /// routed == true の表示が守るべき鏡像の条件。
    static func routedHonestyViolations(_ p: TunnelPresentation) -> [String] {
        var v: [String] = []
        if !p.title.contains(connectedWord) { v.append("タイトルが接続を示していない") }
        if p.title.contains(TunnelCopy.unroutedMarker) {
            v.append("経路があるのに未ルーティングの印が付いている")
        }
        if p.detail.contains(TunnelCopy.unroutedExplanation) {
            v.append("経路があるのに未ルーティングの説明が付いている")
        }
        return v
    }

    // MARK: - 1. ★本体

    /// routed == false のセッションは、どの死活バッジでも「接続済み」と読めてはならない。
    /// 防ぐ失敗: NE が無いビルドで menu bar が「接続済み」と表示し、
    /// ユーザーが保護されていると誤解して通信する。
    func testUnroutedSessionNeverClaimsToBeConnected() {
        // 死活の 4 値すべてで成り立つこと。片方の値だけで通る条件にしない。
        XCTAssertEqual(LivenessBadge.allCases.count, 4, "死活バッジの数が変わった")
        for badge in LivenessBadge.allCases {
            let p = TunnelCopy.present(UIFixtures.established(routed: false, liveness: badge))
            XCTAssertEqual(Self.unroutedHonestyViolations(p), [],
                           "routed == false / liveness = \(badge) の表示が嘘をついている: "
                           + "title=\(p.title) detail=\(p.detail)")
        }
    }

    /// 鏡像。routed == true のときは印も説明も**付いていてはならない**
    /// （どんな状態にも「未ルーティング」を付けておけば上のテストは通ってしまう。
    /// この鏡像がその抜け道を塞ぐ）。
    func testRoutedSessionIsPresentedAsAWorkingConnectionWithoutTheUnroutedMarker() {
        for badge in LivenessBadge.allCases {
            let p = TunnelCopy.present(UIFixtures.established(routed: true, liveness: badge))
            XCTAssertEqual(Self.routedHonestyViolations(p), [],
                           "routed == true / liveness = \(badge) の表示が違う: title=\(p.title)")
        }
    }

    /// 警告色の理由は 2 つあり、独立している:
    ///   * 未ルーティング（経路が無い）→ 常に警告
    ///   * 応答途絶 → 警告
    /// `unknown` / `unverifiable` は**警告しない**（起動直後や fail-open を故障に見せない）。
    func testWarningIsRaisedForUnroutedAndForNoResponseButNotForUnknownOrUnverifiable() {
        // 経路が無い間は死活に関係なく警告（この一点で「動く VPN」との誤認を止める）。
        for badge in LivenessBadge.allCases {
            XCTAssertTrue(
                TunnelCopy.present(UIFixtures.established(routed: false, liveness: badge)).warns,
                "未ルーティングなのに警告が出ていない（liveness = \(badge)）")
        }
        // 経路があるときは、警告するのは応答途絶だけ。
        let expected: [LivenessBadge: Bool] = [
            .unknown: false, .alive: false, .noResponse: true, .unverifiable: false,
        ]
        XCTAssertEqual(expected.count, LivenessBadge.allCases.count,
                       "バッジが増えたのに期待値が更新されていない")
        for badge in LivenessBadge.allCases {
            XCTAssertEqual(
                TunnelCopy.present(UIFixtures.established(routed: true, liveness: badge)).warns,
                expected[badge],
                "routed == true / \(badge) の警告色が期待と違う")
        }
    }

    /// アイコンも routed で分かれる。メニューバーではアイコンだけが見えていることが多く、
    /// 同じ錠アイコンで両方を描いたら「文言は正直だがアイコンが嘘」になる。
    func testTheIconItselfDistinguishesRoutedFromUnrouted() {
        let unrouted = TunnelCopy.present(UIFixtures.established(routed: false)).symbol
        let routed = TunnelCopy.present(UIFixtures.established(routed: true)).symbol
        XCTAssertNotEqual(unrouted, routed,
                          "routed の真偽が同じアイコンで描かれている（アイコンが状態を偽る）")
        XCTAssertFalse(unrouted.isEmpty)
        XCTAssertFalse(routed.isEmpty)
    }

    /// 未ルーティングでも操作は必ず可能。切断できない画面に閉じ込めない。
    func testAnUnroutedSessionCanStillBeDisconnected() {
        let p = TunnelCopy.present(UIFixtures.established(routed: false))
        XCTAssertTrue(p.actionEnabled)
        XCTAssertFalse(p.actionTitle.isEmpty)
    }

    // MARK: - 2. decoy（検出器が本当に嘘を落とせることの常設確認）

    /// 「routed == false なのに接続済みと主張する」表示を手で組み立て、
    /// 検出器が 4 条件のうち少なくとも 2 つ（印が無い・接続済みと読める）を
    /// 指摘することを確認する。
    /// これが緑のままになる実装は、検出器が定数 `[]` を返している。
    func testTheHonestyDetectorRejectsAPresentationThatClaimsConnectedWhileUnrouted() {
        let liar = TunnelPresentation(title: Self.connectedWord,
                                      detail: "アドレス \(UIFixtures.address)",
                                      symbol: "lock.fill",
                                      actionTitle: "切断",
                                      actionEnabled: true,
                                      warns: false)
        let violations = Self.unroutedHonestyViolations(liar)
        XCTAssertTrue(violations.contains("タイトルに未ルーティングの印が無い"), "\(violations)")
        XCTAssertTrue(violations.contains("タイトルが「\(Self.connectedWord)」と読める"),
                      "\(violations)")
        XCTAssertTrue(violations.contains("詳細に未ルーティングの説明が無い"), "\(violations)")
        XCTAssertTrue(violations.contains("警告色が出ていない"), "\(violations)")
        XCTAssertEqual(violations.count, 4)
    }

    /// 鏡像側の decoy: 「経路があるのに未ルーティングの印を付ける」表示も嘘。
    /// （全部に印を付けて本体テストを通す抜け道が実際に落ちることの確認）
    func testTheHonestyDetectorRejectsAnUnroutedMarkerOnARoutedSession() {
        let overCautious = TunnelPresentation(
            title: "\(Self.connectedWord)（\(TunnelCopy.unroutedMarker)）",
            detail: TunnelCopy.unroutedExplanation,
            symbol: "lock.fill", actionTitle: "切断", actionEnabled: true, warns: true)
        let violations = Self.routedHonestyViolations(overCautious)
        XCTAssertEqual(violations.count, 2, "\(violations)")
    }

    /// 検出器が参照している語が、契約側から本当に取れていること。
    /// `connectedWord` が空文字になると `contains("")` が常に true になり、
    /// 「接続済みと読める」条件が全表示で成立して**逆に本体テストが壊れる**。
    /// その静かな空振りを防ぐ。
    func testTheConnectedWordUsedByTheDetectorIsANonEmptyStringTakenFromTheContract() {
        XCTAssertFalse(Self.connectedWord.isEmpty)
        XCTAssertFalse(TunnelCopy.unroutedMarker.isEmpty)
        XCTAssertFalse(TunnelCopy.unroutedExplanation.isEmpty)
        // 印が「接続済み」を含んでいたら、2 つの条件が同時に成立不能になる。
        XCTAssertFalse(TunnelCopy.unroutedMarker.contains(Self.connectedWord),
                       "未ルーティングの印が接続済みの語を含んでいる（条件が矛盾する）")
    }

    // MARK: - 3. 説明文が「ある」と「使われている」の差を書いているか

    /// 説明文は「セッションはある」「通信は通っていない」の両方を言い、
    /// かつ**理由**を書かなければならない。片方だけだと何が起きているか判断できない。
    func testTheUnroutedExplanationSaysBothThatTheSessionExistsAndThatTrafficIsNotUsingIt() {
        let text = TunnelCopy.unroutedExplanation
        XCTAssertTrue(text.contains("確立"), "セッションが張れている事実が書かれていない: \(text)")
        // 「通りません」「通っていません」どちらの言い回しでもよいが、
        // **通っていないことは必ず書く**。
        XCTAssertTrue(text.contains("通りません") || text.contains("通っていません"),
                      "通信が通っていない事実が書かれていない: \(text)")
        // 理由が書かれていること（対処に繋がらない説明は説明ではない）。
        XCTAssertTrue(text.contains("経路"), "なぜ通らないのか（経路の設定）が書かれていない: \(text)")
    }

    /// ★ 2026-08-29 追加。**原因を NetworkExtension に帰してはいけない。**
    ///
    /// 以前この説明文は「経路を張るには NetworkExtension が必要です」と書いていた。
    /// 拡張が存在しなかった時代は正しかったが、いまは**入って動いている**
    /// （`systemextensionsctl` が `[activated enabled]`、utun 経由で ping が往復する）。
    /// routed == false の実際の理由は**経路の設定**であって拡張の不在ではない。
    ///
    /// 原因を別のものに帰する文言は、利用者を**間違った対処**へ誘導する
    /// （「拡張を入れ直す」ことに時間を使わせる）。文言の陳腐化はテストでしか止まらない。
    func testTheUnroutedExplanationDoesNotBlameAMissingNetworkExtension() {
        let text = TunnelCopy.unroutedExplanation
        XCTAssertFalse(text.contains("NetworkExtension"),
                       "拡張は存在するのに、原因を拡張の不在に帰している: \(text)")
        for phrase in ["ありません", "必要です", "未インストール"] {
            XCTAssertFalse(text.contains(phrase),
                           "「\(phrase)」は拡張が無い時代の言い回し。原因を取り違えさせる: \(text)")
        }
    }
}
