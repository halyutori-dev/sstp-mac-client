// HonestyInvariantTests.swift — ★このレーンで最も価値の高いテスト。
//
// 守るもの（PLAN W4-1 の拒否権）:
//   **表示は、実際に守られている範囲より広い保護を主張してはならない。**
//
// この不変条件の書き方は 2026-08-29 に一度**間違えた**ので、その経緯を残す:
//
//   旧版は `routed: Bool` を前提に「routed == false の見出しには必ず
//   『未ルーティング』を付け、警告色を出す」を pin していた。逆向きの嘘
//   （通っていないのに接続済み）は確かに止まったが、行き過ぎだった:
//   経路を「VPN 内部のみ」にした**健全なセッション**まで、警告色と破損アイコンで
//   「壊れている」ように描いていた。利用者の報告で判明した。
//   全通信をトンネルへ通さない構成は、利用者が望んで選ぶ**正常な構成**である。
//
//   → 不変条件を「範囲を隠さない・広く主張しない」に**書き直した**。
//     `未ルーティング` という語自体を契約から削除し、その語が復活しないことも pin する。
//
// このファイルは**契約全体（13 の代表表示）**を横に掃く。個々の範囲の描き方は
// `RouteScopePresentationTests` が縦に見る。役割が違うので両方要る。
//
// assertion は「文言の好み」ではなく**嘘の検出器**なので、decoy を同梱して
// 検出器自身の検出力を常設で確認する。

import XCTest
import SSTPCore
@testable import SSTPUI

final class HonestyInvariantTests: XCTestCase {

    /// 「全通信が守られている」を意味する語。契約から**実際に取り出す**
    /// （テストにリテラルを書くと、契約側の語が変わったとき検出器が空振りする）。
    static var allTrafficWord: String { RouteScope.all.label }

    // MARK: - 嘘の検出器

    /// 表示が「実際より広い保護」を主張していないか。破っている条件を返す（空なら正直）。
    ///
    /// `scope == nil` は「確立状態ではない」= 保護されている通信が無い状態。
    /// その場合、全通信の語が見出しに出てはならない。
    static func overclaimViolations(_ p: TunnelPresentation, scope: RouteScope?) -> [String] {
        var v: [String] = []
        let claimsAll = p.title.contains(allTrafficWord)
        // ★ Optional を直に switch しない。`RouteScope` の case を `.none` と
        //   名付けていた頃、`case .none` が `Optional.none`（nil）として解決され、
        //   「何も通らない」の枝が黙って死んでいた（コンパイラの警告で発覚）。
        //   case は `.noRoutes` へ改名したが、アンラップを先に済ませる形も残す。
        guard let scope else {
            if claimsAll { v.append("確立していないのに見出しが『\(allTrafficWord)』と読める") }
            return v
        }
        switch scope {
        case .all:
            if !claimsAll { v.append("全通信が通っているのに範囲が見出しに無い") }
        case .subnet(let cidr):
            if claimsAll {
                v.append("範囲は \(cidr) だけなのに見出しが『\(allTrafficWord)』と読める")
            }
            if !p.title.contains(cidr) { v.append("見出しに実際の範囲 \(cidr) が無い") }
        case .noRoutes:
            if claimsAll { v.append("何も通らないのに見出しが『\(allTrafficWord)』と読める") }
        }
        return v
    }

    /// 表示から経路の範囲を取り出す（確立状態でなければ nil）。
    static func scope(of state: TunnelUIState) -> RouteScope? {
        if case .sessionEstablished(_, _, _, let scope) = state { return scope }
        return nil
    }

    // MARK: - 1. ★本体: 契約の全代表表示を掃く

    /// 13 の代表表示（11 case + 経路 3 範囲）のどれも過大主張しない。
    /// 確立以外の状態（未接続・失敗・接続中…）も含める — そこに「すべて」が
    /// 紛れ込む形の嘘も止めたいので、掃く範囲を確立状態に絞らない。
    func testNoStateInTheWholeContractClaimsWiderProtectionThanItHas() {
        XCTAssertEqual(UIFixtures.all.count, 13,
                       "代表表示の数が変わった（case か経路範囲が増減した）")
        for fixture in UIFixtures.all {
            let p = TunnelCopy.present(fixture.state)
            XCTAssertEqual(Self.overclaimViolations(p, scope: Self.scope(of: fixture.state)), [],
                           "\(fixture.label) の表示が実際より広い保護を主張している: "
                           + "title=\(p.title)")
        }
    }

    /// 死活の 4 値すべてで、3 範囲すべてが過大主張しない。
    /// 死活バッジの値で見出しの範囲が変わってしまう実装を止める。
    func testTheRouteScopeInTheTitleDoesNotDependOnTheLivenessBadge() {
        XCTAssertEqual(LivenessBadge.allCases.count, 4, "死活バッジの数が変わった")
        for scope in [RouteScope.all, UIFixtures.subnetScope, .noRoutes] {
            let titles = LivenessBadge.allCases.map {
                TunnelCopy.present(UIFixtures.established(scope: scope, liveness: $0)).title
            }
            XCTAssertEqual(Set(titles).count, 1,
                           "死活で見出しの範囲が変わっている scope=\(scope): \(titles)")
            for badge in LivenessBadge.allCases {
                let p = TunnelCopy.present(UIFixtures.established(scope: scope, liveness: badge))
                XCTAssertEqual(Self.overclaimViolations(p, scope: scope), [],
                               "scope=\(scope) / liveness=\(badge): \(p.title)")
            }
        }
    }

    // MARK: - 2. ★旧欠陥の再発防止（語そのものを契約から消したことの pin）

    /// `未ルーティング` は正常な構成を故障に見せていた語。**契約のソースから消えたこと**を
    /// 固定する。表示だけ直してもシンボルが残っていれば、別の面で復活しうる。
    func testTheUnroutedVocabularyIsGoneFromTheContractSourceItself() throws {
        let source = try ContractSource.text(of: "Sources/SSTPUI/UIState.swift")
        // 観測床: 走査対象が本物であること（landmark）。
        XCTAssertTrue(source.contains("public enum RouteScope"),
                      "契約のソースを読めていない（pin が空振りする）")

        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
        for token in ["unroutedMarker", "unroutedExplanation", "未ルーティング"] {
            XCTAssertFalse(code.contains(token),
                           "旧語彙 \(token) が契約に残っている（正常な構成を故障に見せる語）")
        }
        // ★ 走査の検出力の自己確認: 合成行が実際に一致すること。
        let synthetic = "    public static let unroutedMarker = \"未ルーティング\""
        XCTAssertTrue(["unroutedMarker", "未ルーティング"].contains { synthetic.contains($0) },
                      "検査トークンが合成入力に一致しない（空振り）")
    }

    /// 「経路が狭い」ことを理由に警告色を出す実装が戻っていないこと。
    /// **利用者が報告した欠陥そのもの**なので、独立した名前で常設する。
    func testAHealthySubnetSessionRaisesNoWarning() {
        for badge in LivenessBadge.allCases where badge != .noResponse {
            let p = TunnelCopy.present(
                UIFixtures.established(scope: UIFixtures.subnetScope, liveness: badge))
            XCTAssertFalse(p.warns,
                           "VPN 内部のみの健全なセッションに警告色が出ている（liveness=\(badge)）")
            XCTAssertNotEqual(p.symbol, "lock.trianglebadge.exclamationmark",
                              "健全なセッションが破損を示すアイコンで描かれている")
        }
    }

    // MARK: - 3. 警告色の理由は 2 つだけ

    /// 警告するのは (a) 応答途絶 (b) 経路なし の 2 つだけ。
    /// 表を明示して固定する（条件が増えたらここが落ちる）。
    func testWarningIsRaisedOnlyForNoResponseOrForTheNoRouteScope() {
        let scopes: [(String, RouteScope)] = [
            ("all", .all), ("subnet", UIFixtures.subnetScope), ("none", .noRoutes),
        ]
        for (name, scope) in scopes {
            for badge in LivenessBadge.allCases {
                let expected = badge == .noResponse || scope == RouteScope.noRoutes
                let p = TunnelCopy.present(UIFixtures.established(scope: scope, liveness: badge))
                XCTAssertEqual(p.warns, expected,
                               "scope=\(name) / liveness=\(badge) の警告色が期待と違う "
                               + "(expected \(expected), got \(p.warns))")
            }
        }
    }

    /// どの範囲でも操作は必ず可能。切断できない画面に閉じ込めない。
    func testASessionCanAlwaysBeDisconnectedWhateverTheScope() {
        for scope in [RouteScope.all, UIFixtures.subnetScope, .noRoutes] {
            let p = TunnelCopy.present(UIFixtures.established(scope: scope))
            XCTAssertTrue(p.actionEnabled, "scope=\(scope) で切断できない")
            XCTAssertFalse(p.actionTitle.isEmpty)
        }
    }

    // MARK: - 4. decoy（検出器が本当に嘘を落とせることの常設確認）

    /// subnet 構成を「すべて」と読める見出しで描く = 過大主張。
    /// これが緑のままになる実装は、検出器が定数 `[]` を返している。
    func testTheDetectorRejectsASubnetSessionTitledAsIfEverythingWereProtected() {
        let liar = TunnelPresentation(title: "セッション確立（\(Self.allTrafficWord)）",
                                      detail: "アドレス \(UIFixtures.address)",
                                      symbol: "lock.fill", actionTitle: "切断",
                                      actionEnabled: true, warns: false)
        let v = Self.overclaimViolations(liar, scope: UIFixtures.subnetScope)
        XCTAssertEqual(v.count, 2, "\(v)")
        XCTAssertTrue(v.contains { $0.contains("と読める") }, "\(v)")
        XCTAssertTrue(v.contains { $0.contains("実際の範囲") }, "\(v)")
    }

    /// 確立していない状態の見出しに全通信の語を混ぜる = 嘘。
    func testTheDetectorRejectsTheAllTrafficWordOnANonEstablishedState() {
        let liar = TunnelPresentation(title: "未接続（\(Self.allTrafficWord)）",
                                      detail: "", symbol: "lock.open",
                                      actionTitle: "接続", actionEnabled: true, warns: false)
        XCTAssertEqual(Self.overclaimViolations(liar, scope: nil).count, 1)
    }

    /// 逆向きの抜け道: 全部の見出しから範囲を消せば「過大主張」は起きない。
    /// **範囲が無い見出しも嘘**（どこまで守られているか分からない）ことを固定する。
    func testTheDetectorRejectsATitleThatHidesTheScopeEntirely() {
        let vague = TunnelPresentation(title: "接続済み", detail: "", symbol: "lock.fill",
                                       actionTitle: "切断", actionEnabled: true, warns: false)
        XCTAssertEqual(Self.overclaimViolations(vague, scope: .all),
                       ["全通信が通っているのに範囲が見出しに無い"])
        XCTAssertEqual(Self.overclaimViolations(vague, scope: UIFixtures.subnetScope),
                       ["見出しに実際の範囲 10.255.0.0/16 が無い"])
    }

    /// 検出器が参照している語が、契約側から本当に取れていること。
    /// 空文字になると `contains("")` が常に true になり、検出器が壊れる。
    func testTheWordUsedByTheDetectorIsANonEmptyStringTakenFromTheContract() {
        XCTAssertFalse(Self.allTrafficWord.isEmpty)
        XCTAssertEqual(Self.allTrafficWord, RouteScope.all.label)
        // 範囲のラベルが互いに部分文字列になっていたら、検出器の条件が矛盾する。
        let subnetLabel = UIFixtures.subnetScope.label
        XCTAssertFalse(subnetLabel.contains(Self.allTrafficWord),
                       "subnet のラベルが『\(Self.allTrafficWord)』を含んでいる（条件が成立不能）")
        XCTAssertFalse(RouteScope.noRoutes.label.contains(Self.allTrafficWord))
    }

    // MARK: - 5. 説明文が「ある」と「どこまで通る」の両方を書いているか

    /// 説明文は範囲ごとに違う事実を書く。同じ文言で 3 範囲を説明していたら、
    /// どれかが嘘になっている。
    func testEachScopeGetsItsOwnExplanationAndTheyAreAllDistinct() {
        let texts = [RouteScope.all, UIFixtures.subnetScope, .noRoutes]
            .map(TunnelCopy.scopeExplanation)
        for t in texts { XCTAssertFalse(t.isEmpty) }
        XCTAssertEqual(Set(texts).count, 3, "範囲ごとの説明が同じ文言になっている: \(texts)")
    }

    /// ★ 原因を **NetworkExtension の不在に帰してはならない**（2026-08-29 に直した誤り）。
    ///
    /// 以前この説明文は「経路を張るには NetworkExtension が必要です」と書いていた。
    /// 拡張が存在しなかった時代は正しかったが、いまは**入って動いている**
    /// （`systemextensionsctl` が `[activated enabled]`、utun 経由で ping が往復する）。
    /// 原因を取り違えた文言は、利用者を**間違った対処**へ誘導する。
    func testNoScopeExplanationBlamesAMissingNetworkExtension() {
        for scope in [RouteScope.all, UIFixtures.subnetScope, .noRoutes] {
            let text = TunnelCopy.scopeExplanation(scope)
            XCTAssertFalse(text.contains("NetworkExtension"),
                           "拡張は存在するのに、原因を拡張の不在に帰している: \(text)")
            for phrase in ["ありません", "必要です", "未インストール"] {
                XCTAssertFalse(text.contains(phrase),
                               "「\(phrase)」は拡張が無い時代の言い回し: \(text)")
            }
        }
    }
}

// MARK: - 6. 実行時 String に Markdown 記法を混ぜない（2026-08-29 実測の欠陥）

extension HonestyInvariantTests {

    /// SwiftUI の `Text` が Markdown を解釈するのは**コンパイル時の文字列リテラル**の
    /// ときだけ。`+` で連結した実行時の String では記号がそのまま描かれる。
    ///
    /// 実測: 資格情報ダイアログに `**System キーチェーン**` と、記号ごと表示された。
    /// 「見た目の細部」ではなく**画面に意図しない文字が出る**欠陥なので常設で塞ぐ。
    ///
    /// 検査はソース走査。`Text(` を含む行のうち、`+` で連結している（= 実行時 String）
    /// ものに `**` や backtick が入っていないことを見る。
    func testNoViewConcatenatesAStringWithMarkdownMarkupIntoAText() throws {
        let files = try ContractSource.swiftFiles(under: "Sources/SSTPApp")
        XCTAssertGreaterThanOrEqual(files.count, 10, "走査したファイルが少なすぎる")

        var offenders: [String] = []
        var textLines = 0
        for file in files {
            let lines = file.code.split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                guard line.contains("Text(") || line.contains("Label(") else { continue }
                textLines += 1
                // 連結の続き行も含めて見たいので、その行から 4 行を 1 つの塊として見る。
                let chunk = lines[index ..< min(index + 4, lines.count)].joined(separator: " ")
                guard chunk.contains("+") else { continue }
                for markup in ["**", "`"] where chunk.contains(markup) {
                    offenders.append("\(file.relativePath):\(index + 1) \(markup)")
                }
            }
        }
        // 観測床: `Text(` / `Label(` の行を実際に見ていること。
        XCTAssertGreaterThanOrEqual(textLines, 15,
                                    "Text/Label の行を \(textLines) 行しか見ていない（空振り）")
        XCTAssertEqual(offenders, [],
                       "実行時 String に Markdown 記法が混ざっている（記号がそのまま描かれる）:\n"
                       + offenders.joined(separator: "\n"))

        // ★ 検査の検出力の自己確認: 合成入力が実際に一致すること。
        let synthetic = "Text(\"パスワードは **System キーチェーン**に置きます\"\n + \"続き\")"
        let chunk = synthetic.replacingOccurrences(of: "\n", with: " ")
        XCTAssertTrue(chunk.contains("Text(") && chunk.contains("+") && chunk.contains("**"),
                      "検査条件が合成入力に一致しない（空振り）")
    }
}
