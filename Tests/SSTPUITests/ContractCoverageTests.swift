// ContractCoverageTests.swift — U1。「代表値の書き忘れ」と「モジュール境界」を
// ソース走査で機械的に固定する。
//
// なぜソースを読むのか:
//   `TunnelUIState` / `TunnelUIError` は付随値を持つので `CaseIterable` になれない。
//   つまり「全 case を列挙した」ことをコンパイラは保証してくれない。手書きの一覧は
//   必ず腐る（case を足した人が一覧を更新しない）。だから宣言そのものを読んで、
//   **名前の集合**を突き合わせる。数の一致では、1 つ足して 1 つ書き忘れ別の case を
//   二重に書いた場合を検出できない。
//
// すべての走査は「読めなかったら throw」「0 件なら throw」で、
// 見つからなかったことが緑に見えないようにしてある。

import XCTest
import SSTPCore
@testable import SSTPUI

final class ContractCoverageTests: XCTestCase {

    private static let contractPath = "Sources/SSTPUI/UIState.swift"

    // MARK: - 1. 代表値がソースの全 case を覆っているか

    /// `TunnelUIState` の宣言 case 名 == 代表値の case 名。
    /// 新しい状態を足したら、アイコンの単射性・操作可能性・到達性のテストが
    /// **必ず**その状態を含むようになる。
    func testEveryDeclaredTunnelUIStateCaseHasARepresentativeFixture() throws {
        let source = try ContractSource.text(of: Self.contractPath)
        let declared = try ContractSource.declaredCaseNames(ofEnum: "TunnelUIState", in: source)

        XCTAssertEqual(declared.count, 11,
                       "TunnelUIState の case 数が変わった: \(declared)")
        XCTAssertEqual(Set(declared), Set(UIFixtures.all.map(\.caseName)),
                       "代表値がソースの case を覆っていない。差分: "
                       + "\(Set(declared).symmetricDifference(Set(UIFixtures.all.map(\.caseName))))")

        // 代表値は 13 個 = 11 case + `sessionEstablished` の経路 3 範囲（+2）。
        XCTAssertEqual(UIFixtures.all.count, declared.count + 2)
        XCTAssertEqual(UIFixtures.all.filter { $0.caseName == "sessionEstablished" }.count, 3,
                       "経路の 3 範囲（all / subnet / noRoutes）が並んでいない")
        // ラベルは一意（同じラベルが 2 つあると失敗メッセージで区別できない）。
        XCTAssertEqual(duplicatedValues(UIFixtures.all.map(\.label)), [])
    }

    /// `TunnelUIError` の宣言 case 名 == 代表値の case 名。
    func testEveryDeclaredTunnelUIErrorCaseHasARepresentativeFixture() throws {
        let source = try ContractSource.text(of: Self.contractPath)
        let declared = try ContractSource.declaredCaseNames(ofEnum: "TunnelUIError", in: source)

        XCTAssertEqual(declared.count, 13, "TunnelUIError の case 数が変わった: \(declared)")
        XCTAssertEqual(Set(declared), Set(UIFixtures.allErrors().map(\.caseName)),
                       "エラーの代表値がソースの case を覆っていない。差分: "
                       + "\(Set(declared).symmetricDifference(Set(UIFixtures.allErrors().map(\.caseName))))")

        // コードの数も case の数と一致（＝コードを書き忘れた case が無い）。
        XCTAssertEqual(Set(UIFixtures.allErrors().map(\.error.code)).count, declared.count)
    }

    /// `ConnectingStage` と `LivenessBadge` は `CaseIterable` なので
    /// `allCases` とソース宣言が一致することを確認するだけでよい
    /// （合成された `allCases` が手書きに置き換えられていたら落ちる）。
    func testCaseIterableEnumsAgreeWithTheirDeclarations() throws {
        let source = try ContractSource.text(of: Self.contractPath)

        let stages = try ContractSource.declaredCaseNames(ofEnum: "ConnectingStage", in: source)
        XCTAssertEqual(stages, ConnectingStage.allCases.map(\.rawValue))

        let badges = try ContractSource.declaredCaseNames(ofEnum: "LivenessBadge", in: source)
        XCTAssertEqual(badges.count, LivenessBadge.allCases.count)
        XCTAssertEqual(badges, ["unknown", "alive", "noResponse", "unverifiable"])
    }

    /// スキャナ自体の decoy。合成ソースを食わせて、
    /// (a) case 名を本当に読んでいる (b) switch の中の `case` を数えていない
    /// ことを確認する。定数を返す実装ならここで落ちる。
    func testTheEnumScannerReadsCaseNamesAndStopsAtTheFirstMember() throws {
        let synthetic = """
        public enum Decoy: Sendable {
            case alpha
            case bravo(detail: String)
            case charlie(a: Int,
                         b: Int)

            public var code: String {
                switch self {
                case .alpha:   return "1"
                case .bravo:   return "2"
                case .charlie: return "3"
                }
            }
        }
        """
        XCTAssertEqual(try ContractSource.declaredCaseNames(ofEnum: "Decoy", in: synthetic),
                       ["alpha", "bravo", "charlie"])

        // case を 1 つ増やした合成ソースでは、返る集合も増える（定数でない証拠）。
        let extended = synthetic.replacingOccurrences(
            of: "    case alpha\n", with: "    case alpha\n    case delta\n")
        XCTAssertEqual(try ContractSource.declaredCaseNames(ofEnum: "Decoy", in: extended),
                       ["alpha", "delta", "bravo", "charlie"])

        // 存在しない enum は「0 件で緑」ではなく throw。
        XCTAssertThrowsError(try ContractSource.declaredCaseNames(ofEnum: "NoSuchEnum",
                                                                  in: synthetic))
        // case を 1 つも持たない宣言も throw（観測の床）。
        XCTAssertThrowsError(try ContractSource.declaredCaseNames(
            ofEnum: "Empty", in: "public enum Empty {\n    public var x: Int { 0 }\n}"))
    }

    // MARK: - 1b. ★reducer は渡されていない時計を読めない（構造的な禁止）

    /// `TunnelUIReducer` の**本体**に時計を読む書き方が一切無いこと。
    ///
    /// なぜ必要か: 旧実装は `since: s.establishedAtWall ?? Date()` と書いており、
    /// reducer が内部で `Date()` を呼んでいた。同じ `(snapshot, now)` でも state の
    /// 等価性が壊れる（U1 実測: nil 経路で 1000 ペア中 110 ペア非等価）。
    /// **振る舞いのテストだけでは弱い**（当時の表示決定性テストは緑のまま通った）。
    /// だから「時計を読む構文がそこに書けない」ことを構造的に固定する。
    ///
    /// 走査の絞り方は 2 重:
    ///   (1) `enum TunnelUIReducer { … }` の brace 深度で範囲を括る
    ///   (2) その範囲の行コメントを落とす
    /// 契約側の散文（`TunnelUIState.sessionEstablished` の説明、および reducer 本体の
    /// 「Date() を呼ばない」というコメント）には禁止語がそのまま書かれているので、
    /// どちらか一方だけでは偽赤か偽緑になる。
    func testTheReducerBodyCannotReadAClockItWasNotHanded() throws {
        let source = try ContractSource.text(of: Self.contractPath)
        let body = try ContractSource.declarationBody(ofEnum: "TunnelUIReducer", in: source)

        // 走査が空振りしていないことの証明（landmark）: 本体に必ずあるシンボルが見えるか。
        for landmark in ["public static func state(from s: TunnelSnapshot",
                         "now: ContinuousClock.Instant",
                         "Liveness.verdict(s.liveness, now: now)",
                         ".sessionEstablished(address:",
                         "case .established:"] {
            XCTAssertTrue(body.contains(landmark),
                          "reducer 本体の抽出が壊れている（\(landmark) が見えない）")
        }
        // 抽出範囲が広がりすぎていないことの証明: 隣接する宣言が混ざっていない。
        XCTAssertFalse(body.contains("public enum TunnelCopy"),
                       "抽出範囲が reducer を超えて後続の宣言まで飲み込んでいる")
        XCTAssertFalse(body.contains("public var reachableWithoutNetworkExtension"),
                       "抽出範囲が reducer より前まで遡っている")

        XCTAssertEqual(ContractSource.clockReads(in: body), [],
                       "reducer が渡されていない時計を読んでいる。"
                       + "同じ (snapshot, now) で結果が変わり、D9 の純関数性が崩れる")
    }

    /// 上の pin の検出力を、合成入力で**両方向**確認する decoy。
    ///   * コメントに `Date()` と書いてあるだけの本体は検出しない（偽赤にならない）
    ///   * 本体に `Date()` が 1 つでもあれば検出する（偽緑にならない）
    func testTheClockReadPinFiresOnRealCodeAndIgnoresProse() throws {
        let clean = """
        public enum SyntheticReducer {
            // ここに Date() と書いてあってもコードではない（ContinuousClock.now も同様）。
            public static func state(from s: Int, now: Int) -> Int {
                return s + now
            }
        }
        """
        let cleanBody = try ContractSource.declarationBody(ofEnum: "SyntheticReducer", in: clean)
        XCTAssertFalse(cleanBody.isEmpty)
        XCTAssertTrue(cleanBody.contains("return s + now"), "本体を読めていない")
        XCTAssertEqual(ContractSource.clockReads(in: cleanBody), [],
                       "コメント内の禁止語で誤爆している（偽赤）")

        // 同じ本体に実コードとして 1 行入れると、必ず検出される。
        for injected in ["let t = Date()",
                         "let t = ContinuousClock.now",
                         "let t = Date(timeIntervalSince1970: 0)",
                         "let t = CFAbsoluteTimeGetCurrent()"] {
            let dirty = clean.replacingOccurrences(of: "        return s + now",
                                                   with: "        \(injected)\n        return s + now")
            let dirtyBody = try ContractSource.declarationBody(ofEnum: "SyntheticReducer",
                                                               in: dirty)
            XCTAssertFalse(ContractSource.clockReads(in: dirtyBody).isEmpty,
                           "「\(injected)」を検出できていない（偽緑）")
        }

        // 本体の抽出に失敗する入力は「0 件で緑」ではなく throw。
        XCTAssertThrowsError(try ContractSource.declarationBody(ofEnum: "NoSuchEnum", in: clean))
        XCTAssertThrowsError(try ContractSource.declarationBody(
            ofEnum: "OneLiner", in: "public enum OneLiner { }"))
    }

    // MARK: - 2. モジュール境界（Package.swift のコメントが約束していること）

    /// SSTPUI は AppKit / SwiftUI / NetworkExtension を import しない。
    /// これが破れると、UI 状態モデルが `swift test` で純関数として検証できなくなる
    /// （＝このレーンのテスト全部が実行環境に依存し始める）。
    func testTheUIModuleImportsNoUIOrNetworkExtensionFramework() throws {
        let files = try ContractSource.swiftFiles(under: "Sources/SSTPUI")

        // 観測の床: 走査対象が本当にあること。0 ファイル走査を緑にしない。
        XCTAssertGreaterThanOrEqual(files.count, 2,
                                    "SSTPUI の走査対象が \(files.count) 件 — 走査が空振りしている")
        XCTAssertTrue(files.contains { $0.relativePath.hasSuffix("UIState.swift") })
        XCTAssertTrue(files.contains { $0.relativePath.hasSuffix("TunnelStore.swift") })

        let forbidden = ["AppKit", "SwiftUI", "NetworkExtension", "UIKit"]
        for file in files {
            XCTAssertFalse(file.text.isEmpty, file.relativePath)
            for framework in forbidden {
                // コメントを落とした本文だけを見る（この理由を散文で説明できるように）。
                XCTAssertFalse(file.code.contains("import \(framework)"),
                               "\(file.relativePath) が \(framework) を import している — "
                               + "Package.swift が約束している分離が破れる")
            }
        }
    }

    /// 上の pin が実際に import を検出できることの decoy。
    /// 走査の要である「コメントを落とした本文」に、探している文字列が
    /// 本当に現れることを合成入力で確かめる。
    func testTheImportScannerWouldActuallyCatchAForbiddenImport() throws {
        let files = try ContractSource.swiftFiles(under: "Sources/SSTPUI")
        // 実在ファイルの本文に許可された import が見えている = 走査が本文を読めている証拠。
        XCTAssertTrue(files.contains { $0.code.contains("import SSTPCore") },
                      "走査した本文に import 行が 1 つも見えない — code 抽出が壊れている")
        XCTAssertTrue(files.contains { $0.code.contains("import Combine") },
                      "TunnelStore の import Combine が見えていない")

        // 逆向き: コメント行の中の禁止 import は無視される（誤爆しない）ことも確認。
        let onlyInComment = "// import AppKit と書いてはいけない\nimport Foundation\n"
        let stripped = onlyInComment.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
        XCTAssertFalse(stripped.contains("import AppKit"))
        XCTAssertTrue(stripped.contains("import Foundation"))
    }

    /// `TunnelStore` は導出をキャッシュしない（D9）。振る舞いのテストが本体だが、
    /// 「保存プロパティに戻す」変更が入ったら**理由を書かせる**ためのソース pin。
    func testTheStoreDerivesStateAndPresentationAsComputedProperties() throws {
        let source = try ContractSource.text(of: "Sources/SSTPUI/TunnelStore.swift")
        XCTAssertTrue(source.contains("public var state: TunnelUIState {"),
                      "state が計算プロパティでなくなった（D9 の要求）")
        XCTAssertTrue(source.contains("public var presentation: TunnelPresentation {"),
                      "presentation が計算プロパティでなくなった")
        // 導出結果を保存する形（@Published var state など）を禁止する。
        XCTAssertFalse(source.contains("@Published"),
                       "@Published で導出を保存すると、時計が進んでも判定が凍る")
        XCTAssertFalse(source.contains("private var cachedState"),
                       "導出をキャッシュしている")
    }

    /// ストアはネットワーク・タイマ・資格情報を持たない（責務の pin）。
    /// 持たせると UI のテストが実 I/O に依存し始める。
    func testTheStoreOwnsNoNetworkingTimersOrCredentials() throws {
        let source = try ContractSource.text(of: "Sources/SSTPUI/TunnelStore.swift")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
        XCTAssertFalse(code.isEmpty)
        for forbidden in ["Timer", "DispatchQueue", "URLSession", "NWConnection",
                          "CredentialProvider", "SecretBytes", "Keychain", "password"] {
            XCTAssertFalse(code.contains(forbidden),
                           "TunnelStore が \(forbidden) を持っている — 責務外")
        }
    }
}
