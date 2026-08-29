// PresentationContractTests.swift — U1。表示語彙の「機械的に検査できる性質」を固定する。
//
// ここで守るのは文言の好みではなく、次の 4 つの嘘の形:
//   * アイコンが 2 つの状態を同じ絵で描く（メニューバーではアイコンだけが見える）
//   * 抜け方を UI が観測し損ねうる状態でボタンを disabled にする（詰みの画面）
//   * NE が無いビルドで到達しない状態を出す／到達する状態を出さない
//   * エラーコードの衝突（サポート問い合わせで別の障害を同じ番号で読み上げる）
//
// すべての走査は「件数の床」を先に置く。空配列や打ち切られた列挙が緑に見えるのを禁止する。

import XCTest
import SSTPCore
@testable import SSTPUI

final class PresentationContractTests: XCTestCase {

    // MARK: - 1. アイコンの単射性

    /// **11 の状態 case** のアイコンが互いに異なること。
    /// 防ぐ失敗: 「未接続」と「セッション確立」が同じ絵になり、
    /// メニューバーだけを見ているユーザーが状態を区別できなくなる。
    ///
    /// ★ 2026-08-29 に主張の単位を **fixture ごと → case ごと** に直した。
    ///   旧版は 12 fixture すべてに異なるアイコンを要求していた。当時の 12 個目は
    ///   「同じ状態の routed 反転」だったので妥当だったが、経路が 3 範囲になった今は
    ///   `sessionEstablished` の `all` と `subnet` が**どちらも正常**で、
    ///   別のアイコンを与えると「健全さに差がある」という嘘になる
    ///   （利用者が報告した欠陥がまさにそれ）。
    ///   同じ case 内で守るべき区別は次のテストが別に固定する。
    func testEveryPresentableStateCaseHasADistinctSymbol() {
        let representatives = UIFixtures.oneRepresentativePerCase
        // 観測の床を先に。列挙が縮んでいたら以降の「重複なし」は無意味。
        XCTAssertEqual(representatives.count, 11,
                       "case ごとの代表が 11 個ない — 列挙が縮むと単射性の主張が空疎になる")
        XCTAssertEqual(Set(representatives.map(\.caseName)).count, 11,
                       "case 名が重複している（射影が壊れている）")

        let symbols = representatives.map { TunnelCopy.present($0.state).symbol }
        XCTAssertEqual(duplicatedValues(symbols), [],
                       "同じアイコンで複数の状態を描いている: "
                       + "\(zip(representatives.map(\.label), symbols).map { "\($0)=\($1)" })")
        XCTAssertTrue(symbols.allSatisfy { !$0.isEmpty }, "空のアイコン名がある")
        // SF Symbols 名に空白は入らない。入っていたら描画が黙って失敗する。
        XCTAssertTrue(symbols.allSatisfy { !$0.contains(" ") }, "\(symbols)")
    }

    /// 同じ `sessionEstablished` の中で守るべき区別:
    /// **通信が通る範囲と、何も通らない範囲は同じアイコンで描かない。**
    /// 経路が広いか狭いかは健全さの差ではないが、「1 バイトも通らない」は差である。
    func testWithinAnEstablishedSessionOnlyTheNoRouteScopeGetsADifferentIcon() {
        let all = TunnelCopy.present(UIFixtures.established(scope: .all)).symbol
        let subnet = TunnelCopy.present(UIFixtures.established(scope: UIFixtures.subnetScope))
            .symbol
        let noRoutes = TunnelCopy.present(UIFixtures.established(scope: .noRoutes)).symbol
        XCTAssertEqual(all, subnet,
                       "どちらも正常なのに別のアイコンで描いている（健全さの差を捏造している）")
        XCTAssertNotEqual(all, noRoutes,
                          "何も通らない構成が、通る構成と同じアイコンで描かれている")
        for s in [all, subnet, noRoutes] { XCTAssertFalse(s.isEmpty) }
    }

    /// 13 の代表表示すべてでアイコン名が実在しうる形（空でない・空白なし）であること。
    /// 上の 2 つが case / 範囲の**関係**を見るのに対し、こちらは全 fixture の**形**を見る。
    func testEveryFixtureYieldsAWellFormedSymbolName() {
        XCTAssertEqual(UIFixtures.all.count, 13, "代表値が 13 個ない")
        for f in UIFixtures.all {
            let symbol = TunnelCopy.present(f.state).symbol
            XCTAssertFalse(symbol.isEmpty, f.label)
            XCTAssertFalse(symbol.contains(" "), "\(f.label): \(symbol)")
        }
    }

    /// 重複検出器そのものの decoy。`duplicatedValues` が定数 `[]` を返す実装なら
    /// 上のテストは何をしても緑になる。
    func testTheDuplicateDetectorActuallyReportsDuplicates() {
        XCTAssertEqual(duplicatedValues(["a", "b", "c"]), [])
        XCTAssertEqual(duplicatedValues(["a", "b", "a"]), ["a"])
        XCTAssertEqual(duplicatedValues(["x", "x", "y", "y"]), ["x", "y"])
    }

    /// タイトルも状態ごとに異なること（アイコンが違ってもタイトルが同じなら、
    /// ウインドウ側の表示では区別がつかない）。
    func testEveryPresentableStateHasADistinctTitle() {
        let titles = UIFixtures.all.map { TunnelCopy.present($0.state).title }
        XCTAssertEqual(titles.count, 13)
        XCTAssertEqual(duplicatedValues(titles), [], "同じタイトルの状態がある: \(titles)")
        XCTAssertTrue(titles.allSatisfy { !$0.isEmpty }, "空のタイトルがある")
        // タイトルは 1 行に描かれる。改行が入ると menu bar のレイアウトが壊れる。
        XCTAssertTrue(titles.allSatisfy { !$0.contains("\n") }, "\(titles)")
    }

    /// 操作ボタンの文言は必ず入っている（空ラベルのボタンは押せるかどうか分からない）。
    func testEveryPresentableStateHasANonEmptyActionTitle() {
        for f in UIFixtures.all {
            XCTAssertFalse(TunnelCopy.present(f.state).actionTitle.isEmpty, f.label)
        }
    }

    // MARK: - 2. 操作可能性

    /// disabled にしてよいのは「必ず自分で抜ける過渡状態」だけ:
    ///   * `loading`（構成の読み込みは必ず終わる）
    ///   * `disconnecting`（切断は必ず終わる）
    /// それ以外を disabled にすると、抜ける条件を UI が観測し損ねた瞬間に
    /// ユーザーが操作不能の画面に閉じ込められる（過去に実際に起きた形）。
    func testTheActionIsDisabledOnlyInTheTwoTransientStatesThatAlwaysExitByThemselves() {
        let expectedDisabled: Set<String> = ["loading", "disconnecting"]

        var actualDisabled: Set<String> = []
        for f in UIFixtures.all where !TunnelCopy.present(f.state).actionEnabled {
            actualDisabled.insert(f.caseName)
        }
        XCTAssertEqual(actualDisabled, expectedDisabled,
                       "disabled の集合が変わった。抜ける条件を UI が観測できる状態か、"
                       + "ここで説明してから追加すること")

        // 補集合が空でないこと（全部 disabled でも上の等号だけなら気付けるが、
        // 「全部 enabled」の退行は集合が空になるので床を置く）。
        let enabled = UIFixtures.all.filter { TunnelCopy.present($0.state).actionEnabled }
        XCTAssertEqual(enabled.count, UIFixtures.all.count - 2)
        XCTAssertGreaterThan(enabled.count, 0)
    }

    /// 失敗状態は必ず操作可能。ここが disabled だと、失敗したまま再接続できない。
    func testEveryFailureIsRecoverableFromTheUI() {
        for f in UIFixtures.allErrors() {
            let p = TunnelCopy.present(.failed(f.error))
            XCTAssertTrue(p.actionEnabled, "\(f.caseName) から再接続できない")
            XCTAssertTrue(p.warns, "\(f.caseName) が警告色でない")
        }
    }

    // MARK: - 3. NE 無しで到達する状態の宣言

    /// NE が無い現在のビルドで到達しうる状態の集合を、実装から独立に書き下して固定する。
    /// これは**将来のための pin**: NE が入った日に `armed` / `reconnecting` を
    /// true にする人は、必ずここへ来て集合を書き換えることになる。
    func testTheSetOfStatesReachableWithoutNetworkExtensionIsExactlyPinned() {
        // `notConfigured`（接続先が未登録）は NE の有無と無関係なアプリ層の状態なので
        // 到達側。残る 4 つは NE 固有の機構（構成承認・on-demand・再接続ループ・
        // ループガード）がなければ入りようがない。
        let expectedReachable: Set<String> = [
            "loading", "notConfigured", "off", "connecting", "sessionEstablished",
            "disconnecting", "failed",
        ]
        let expectedNEOnly: Set<String> = [
            "configBlocked", "armed", "reconnecting", "autoConnectDisabledByLoopGuard",
        ]

        // 分割になっていること（重なりも漏れもない）を先に確かめる。
        XCTAssertTrue(expectedReachable.isDisjoint(with: expectedNEOnly))
        XCTAssertEqual(expectedReachable.count + expectedNEOnly.count,
                       Set(UIFixtures.all.map(\.caseName)).count,
                       "宣言した 2 集合が 11 case を覆っていない")

        var reachable: Set<String> = []
        var neOnly: Set<String> = []
        for f in UIFixtures.all {
            if f.state.reachableWithoutNetworkExtension {
                reachable.insert(f.caseName)
            } else {
                neOnly.insert(f.caseName)
            }
        }
        XCTAssertEqual(reachable, expectedReachable)
        XCTAssertEqual(neOnly, expectedNEOnly,
                       "NE 専用の集合が変わった。NE を実装したなら、ここも同時に直すこと")

        // routed の両方が同じ答えになること（経路の有無は到達性の話ではない）。
        for f in UIFixtures.all where f.caseName == "sessionEstablished" {
            XCTAssertTrue(f.state.reachableWithoutNetworkExtension, f.label)
        }
    }

    /// 現在のビルドで到達する `sessionEstablished` は routed == false の方だけ。
    /// この事実（＝まだ誰も routed: true を作れない）を明示的に残す。
    func testInThisBuildTheOnlyEstablishedStateAnyoneCanHonestlyProduceIsUnrouted() {
        // `TunnelSnapshot.scope` の既定は **`.none`**（= 何も通らない）でなければならない。
        // fail-closed。既定が `.all` だと、範囲を渡し忘れた経路が「全通信が守られている」
        // と主張してしまう。
        XCTAssertEqual(TunnelSnapshot().scope, RouteScope.noRoutes,
                       "snapshot の既定の経路範囲が none でない — 渡し忘れが過大主張になる")
    }

    // MARK: - 4. ConnectingStage の全射性・網羅性

    /// プロトコル側の段すべてが `from(_:)` を通ること（default の穴もクラッシュも無い）。
    /// 件数も固定する: プロトコルに段が増えたら、写像をどうするか**ここで決めさせる**。
    ///
    /// `from(_:)` は `ConnectingStage?` を返すようになった（リードが U1 の指摘を型へ昇格）。
    /// よって「全段が写る」の意味は「全段が nil か非 nil のどちらかに**決まっている**」であり、
    /// nil を返してよいのは進捗として描けない段だけ。その集合は次のテストで固定する。
    func testEveryProtocolStageMapsToADecidedOutcome() {
        XCTAssertEqual(SSTPSessionStage.allCases.count, 9,
                       "SSTPSessionStage が増減した。ConnectingStage.from の写像を決め直すこと")
        XCTAssertEqual(ConnectingStage.allCases.count, 6)

        var image: Set<ConnectingStage> = []
        var nonProgress: Set<SSTPSessionStage> = []
        for stage in SSTPSessionStage.allCases {
            if let mapped = ConnectingStage.from(stage) {
                XCTAssertTrue(ConnectingStage.allCases.contains(mapped), "\(stage)")
                image.insert(mapped)
            } else {
                nonProgress.insert(stage)
            }
        }
        // 観測の床: 進捗に写る段と写らない段の**両方**を実際に踏んだこと。
        XCTAssertFalse(image.isEmpty, "進捗に写る段が 1 つも無い（走査が空振り）")
        XCTAssertFalse(nonProgress.isEmpty, "nil を返す段が 1 つも無い（`.deadline` の扱いが消えた）")

        // 全射: UI 側に「どのプロトコル段からも到達しない死んだ語彙」を残さない。
        XCTAssertEqual(image, Set(ConnectingStage.allCases),
                       "どのプロトコル段からも到達しない UI 段がある: "
                       + "\(Set(ConnectingStage.allCases).subtracting(image))")
    }

    /// 写像の中身を明示的に固定する。
    ///
    /// ★`.deadline` は **`nil`**。あれは D5 の試行予算切れ＝失敗マーカーであって進捗ではない。
    /// 旧契約では `.finalizing` に写っており、失敗の段をそのまま `from(_:)` に流すと
    /// タイムアウトが「接続中 / 仕上げ中」と描かれる罠になっていた（U1 が指摘 → リードが
    /// 型で禁止）。**`.deadline` 以外は全部 non-nil** であることも同時に固定する:
    /// 「nil を返す段」が増えたら、それは進捗表示から落ちる段が増えたということなので、
    /// ここで意識的に決めさせる。
    func testTheStageMappingIsPinnedAndOnlyDeadlineHasNoProgressStage() {
        let expectedProgress: [SSTPSessionStage: ConnectingStage] = [
            .tls: .tls,
            .http: .sstpControl,
            .ack: .sstpControl,
            .lcp: .lcp,
            .auth: .auth,
            .ipcp: .ipcp,
            .callConnected: .finalizing,
            .echo: .finalizing,
        ]
        let expectedNonProgress: Set<SSTPSessionStage> = [.deadline]

        // 2 集合が全段を覆い、重なっていないこと（分割になっていること）を先に確かめる。
        XCTAssertTrue(Set(expectedProgress.keys).isDisjoint(with: expectedNonProgress))
        XCTAssertEqual(expectedProgress.count + expectedNonProgress.count,
                       SSTPSessionStage.allCases.count,
                       "期待値が SSTPSessionStage の全段を覆っていない")

        // `.deadline` は nil。ここが非 nil に戻ったら罠が復活したということ。
        XCTAssertNil(ConnectingStage.from(.deadline),
                     "`.deadline`（試行予算切れ）が進捗の段に写っている — "
                     + "タイムアウトが「接続中」と描かれる")

        for stage in SSTPSessionStage.allCases {
            if expectedNonProgress.contains(stage) {
                XCTAssertNil(ConnectingStage.from(stage), "\(stage) は nil のはず")
            } else {
                XCTAssertNotNil(ConnectingStage.from(stage),
                                "\(stage) が nil になった — 進捗表示から段が落ちた")
                XCTAssertEqual(ConnectingStage.from(stage), expectedProgress[stage], "\(stage)")
            }
        }
    }

    /// 段の説明文はすべて非空で、互いに異なる。同じ文言だと
    /// 「何を待っているのか」がユーザーに伝わらない。
    func testEveryConnectingStageHasADistinctNonEmptyLabel() {
        let labels = ConnectingStage.allCases.map(\.label)
        XCTAssertEqual(labels.count, 6)
        XCTAssertEqual(duplicatedValues(labels), [], "\(labels)")
        XCTAssertTrue(labels.allSatisfy { !$0.isEmpty })
        // 段はそのまま detail 行になるので、プロトコル名を並べただけの文言でないこと。
        for stage in ConnectingStage.allCases {
            XCTAssertEqual(TunnelCopy.present(.connecting(stage: stage)).detail, stage.label)
        }
    }

    // MARK: - 5. エラーコード

    /// 13 case が互いに異なる `SSTP-nnn` を持ち、文言が空でないこと。
    /// 防ぐ失敗: コードの衝突で、サポート窓口が別の障害を同じ番号で受け取る。
    func testEveryErrorHasADistinctStableCodeAndANonEmptyMessage() {
        let errors = UIFixtures.allErrors()
        XCTAssertEqual(errors.count, 13, "エラーの代表値が 13 個ない")

        let codes = errors.map(\.error.code)
        XCTAssertEqual(duplicatedValues(codes), [],
                       "エラーコードが衝突している: "
                       + "\(zip(errors.map(\.caseName), codes).map { "\($0)=\($1)" })")
        XCTAssertEqual(Set(codes).count, errors.count)

        for f in errors {
            XCTAssertTrue(f.error.code.hasPrefix("SSTP-"), f.caseName)
            XCTAssertEqual(f.error.code.count, "SSTP-".count + 3,
                           "\(f.caseName) のコードが SSTP-nnn 形式でない: \(f.error.code)")
            XCTAssertTrue(f.error.code.dropFirst("SSTP-".count).allSatisfy(\.isNumber),
                          f.error.code)
            XCTAssertFalse(f.error.message.isEmpty, "\(f.caseName) の文言が空")
            // コードは表示にも出る（人が読み上げる）。
            XCTAssertTrue(TunnelCopy.present(.failed(f.error)).detail.contains(f.error.code),
                          "\(f.caseName) のコードが画面に出ていない")
        }
    }

    /// 文言が互いに異なること。同じ文言の 2 case は、コードが違っても
    /// ユーザーには同じ障害に見える。
    func testErrorMessagesAreDistinct() {
        let messages = UIFixtures.allErrors().map(\.error.message)
        XCTAssertEqual(duplicatedValues(messages), [], "\(messages)")
    }

    /// 平文認証の拒否は「同意しない限り接続しない」と言い切る文言でなければならない。
    /// 実測: このサーバは PAP しか出してこない。ここが曖昧だと、
    /// ユーザーは平文送信に気付かないまま接続する。
    func testTheWeakerAuthErrorStatesThatNothingIsSentWithoutConsent() {
        let message = TunnelUIError.serverWantsWeakerAuth(method: "PAP").message
        XCTAssertTrue(message.contains("PAP"), message)
        XCTAssertTrue(message.contains("平文"), "平文であることが書かれていない: \(message)")
        XCTAssertTrue(message.contains("接続しません"),
                      "同意なしには接続しないと言い切っていない: \(message)")
    }
}
