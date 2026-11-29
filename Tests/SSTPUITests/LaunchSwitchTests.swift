// LaunchSwitchTests.swift — 起動引数（開発用スイッチ）の読み方を固定する。
//
// ★ なぜ必要か（実測した失敗の形、2026-08-30）:
//
//   `CommandLine.arguments` の読取を 1 箇所に集めるため、`main.swift` の
//   トップレベルに `let arguments = CommandLine.arguments` を置き、
//   `MainWindowView` / `SSTPClientApp` / `SessionCoordinator` がその global を
//   直接参照していた。
//
//   **main.swift のトップレベル変数は遅延初期化されない。** 実行ファイルの `main` が
//   走るときに順番に初期化されるので、テストホストではゼロ初期化のまま読まれ、
//   **中身に触ると SIGSEGV で落ちる**
//   （実測: テストから `commandLineArguments.count` を読むと
//   `exited with unexpected signal code 11`）。
//
//   ★ 正確に書く: 当時の coordinator 経路は**落ちなかった**。通常版の分岐が
//     `#else` で `false` を返し、配列に一度も触らなかったからである。
//     つまり「たまたま踏んでいなかった」だけで、probe 版では触るし、通常版でも
//     引数を 1 つ読むコードを足せば落ちる。しかも同じ変更で `SSTPApp` を
//     `SSTPUITests` の依存に足したので、踏む距離は 1 行だった。
//
//   ⇒ 開発用スイッチは `DevSwitches` の静的プロパティ（**遅延初期化される**ので
//     どこから読んでも安全）に集約し、`main.swift` が起動時に一度だけ値を入れる。
//     「他のファイルが global を参照していないこと」は
//     `ProbeSymbolPinTests.testTheMainSwiftGlobalIsNotReferencedByAnyOtherFile`
//     が decoy 付きで固定する。ここでは**実際に読んで落ちないこと**を固定する。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
@testable import SSTPUI

final class LaunchSwitchTests: XCTestCase {

    /// テストホストで coordinator を作り、起動スイッチを読めること。
    /// （global 参照へ戻しても probe define なしのビルドでは落ちないので、
    ///   ここは「落ちない」ことより「通常版で off」を見る回帰として置いている。
    ///   参照そのものの禁止は ProbeSymbolPinTests 側が固定する。）
    @MainActor
    func testTheCoordinatorLaunchSwitchIsReadableFromATestHost() throws {
        let store = AppTunnelStore()
        let coordinator = SessionCoordinator(
            store: store,
            profiles: ProfileStoreObject(storage: InMemoryProfileStorage(),
                                         seedIfEmpty: false))
        // 通常版（テストは probe define なしで走る）では開発用スイッチは常に off。
        XCTAssertEqual(coordinator.sheetInitialPage, .form,
                       "通常版で資格情報ページが初期表示になっている")
    }

    /// スイッチそのものも、値を入れていない状態（テストホスト・通常起動）で
    /// 落ちずに false を返すこと。
    @MainActor
    func testDevSwitchesAreOffWhenNothingWasConfigured() {
        DevSwitches.configure(launchArguments: [])
        XCTAssertFalse(DevSwitches.opensSettings)
        XCTAssertFalse(DevSwitches.opensProfileSheet)
        XCTAssertFalse(DevSwitches.opensCredentialSheet)
    }

    /// ★ 通常版では、probe 用の引数を渡しても**必ず off** であること。
    ///   `#if SSTP_PROBES` が外れると（= 通常版に開発用の操作面が生える）ここが赤くなる。
    ///   テストは probe define なしでビルドされるので、この期待は通常版の期待である。
    @MainActor
    func testDevSwitchesStayOffInAShippingBuildEvenWithTheFlags() {
        DevSwitches.configure(launchArguments: [
            "/path/to/SSTPApp", "--ui-settings", "--ui-sheet", "--ui-sheet-credential",
        ])
        XCTAssertFalse(DevSwitches.opensSettings,
                       "通常版で --ui-settings が効いている（製品の操作面が増えている）")
        XCTAssertFalse(DevSwitches.opensProfileSheet,
                       "通常版で --ui-sheet が効いている")
        XCTAssertFalse(DevSwitches.opensCredentialSheet,
                       "通常版で --ui-sheet-credential が効いている")
        DevSwitches.configure(launchArguments: [])
    }

    /// ★ `ProbeFlags.all` は、実際に dispatch / 参照されているフラグと一致すること。
    ///
    ///   通常版はこの一覧に載っているフラグを名指しで拒否する。一覧から漏れたフラグは
    ///   **拒否されず、素通りして GUI を立てる**（= 無言ハングが戻る）。
    ///   逆に載っているのに誰も見ていないフラグは、拒否だけされる幽霊になる。
    ///   一覧はテストではなく `ProbeFlags` の 1 箇所で宣言し、ここで実ソースと突き合わせる
    ///   （フラグを増減させたら宣言 1 箇所を直せば両側が追従する）。
    func testProbeFlagListMatchesWhatTheSourcesActuallyReference() throws {
        let sources = try Self.flagBearingSources()
        // 観測床: 走査対象が実在すること（空振りだと集合が空同士で一致してしまう）。
        XCTAssertEqual(sources.count, 2, "走査対象が揃っていない: \(sources.map(\.0))")

        let referenced = Self.flagLiterals(in: sources.map(\.1).joined(separator: "\n"))
        XCTAssertGreaterThanOrEqual(referenced.count, 10,
                                    "観測床: 抽出できたフラグが少なすぎる \(referenced)")

        XCTAssertEqual(referenced, Set(ProbeFlags.all),
                       "ProbeFlags.all と実ソースのフラグが食い違う（拒否漏れか幽霊）")

        // 出荷版に残る診断入口は拒否対象にしてはならない（入れると診断が死ぬ）。
        for shipped in Self.shippingDiagnosticFlags {
            XCTAssertFalse(ProbeFlags.all.contains(shipped),
                           "\(shipped) を拒否対象に入れている（出荷版の診断が死ぬ）")
        }
        XCTAssertEqual(Set(ProbeFlags.all).count, ProbeFlags.all.count,
                       "ProbeFlags.all に重複がある")

        // Decoy: 実ソース側にフラグが 1 つ増えたら赤になること。
        let decoy = sources.map(\.1).joined(separator: "\n")
            + "\nif commandLineArguments.contains(\"--brand-new-probe\") { }\n"
        XCTAssertNotEqual(Self.flagLiterals(in: decoy), Set(ProbeFlags.all),
                          "フラグ突き合わせが空振りしている（増えたフラグを検出できない）")
    }

    /// ★ 出荷版に残る診断入口が実際に main.swift から dispatch されていること。
    ///   一覧（下の `shippingDiagnosticFlags`）だけを増やしても、`main.swift` に
    ///   分岐が無ければ通常起動で GUI が立ち上がり、CLI から呼ぶ検証は
    ///   **無言でハングする**（probe フラグで実測した壊れ方と同じ）。
    func testEveryShippingDiagnosticFlagIsActuallyDispatchedByMainSwift() throws {
        let sources = try Self.flagBearingSources()
        let main = try XCTUnwrap(sources.first { $0.0.hasSuffix("main.swift") }?.1,
                                 "main.swift を読めていない（pin が空振りする）")
        for shipped in Self.shippingDiagnosticFlags {
            XCTAssertTrue(main.contains("\"\(shipped)\""),
                          "\(shipped) を main.swift が dispatch していない（無言ハングに戻る）")
        }
    }

    // MARK: - Helpers

    /// probe ビルド専用ではなく**出荷版に残る**起動引数。
    /// ここと `flagLiterals` の除外を 1 箇所で宣言する（2 箇所に書くとドリフトする）。
    private static let shippingDiagnosticFlags = [
        "--verify-symbols",          // 出荷版に残る唯一の入口（12 symbol の実在検査）
        "--keychain-selftest",       // 診断入口その 2（計画 A WP5）
        "--profile-store-inspect",   // 診断入口その 3（V3 WP-B 決定 4・5）
    ]

    private static var repositoryRoot: URL {
        // .../Tests/SSTPUITests/LaunchSwitchTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // SSTPUITests/
            .deletingLastPathComponent()   // Tests/
            .deletingLastPathComponent()   // repository root
    }

    /// フラグ文字列を実際に見ているソース。`ProbeFlags.swift` は宣言側なので含めない。
    private static func flagBearingSources() throws -> [(String, String)] {
        try ["Sources/SSTPApp/main.swift", "Sources/SSTPApp/DevSwitches.swift"].map { path in
            let url = repositoryRoot.appendingPathComponent(path)
            let text = try String(contentsOf: url, encoding: .utf8)
            // 行コメント内のフラグ言及は dispatch ではないので落とす。
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    guard let r = line.range(of: "//") else { return String(line) }
                    return String(line[line.startIndex..<r.lowerBound])
                }
                .joined(separator: "\n")
            return (path, code)
        }
    }

    private static func flagLiterals(in code: String) -> Set<String> {
        var found: Set<String> = []
        var searchStart = code.startIndex
        while let open = code.range(of: "\"--", range: searchStart..<code.endIndex) {
            guard let close = code.range(of: "\"", range: open.upperBound..<code.endIndex) else {
                break
            }
            let flag = "--" + String(code[open.upperBound..<close.lowerBound])
            // フラグ名として妥当なものだけ（説明文や複合文字列を拾わない）。
            if flag.count > 2, !flag.contains(" "), !flag.contains("\\") {
                found.insert(flag)
            }
            searchStart = close.upperBound
        }
        for shipped in shippingDiagnosticFlags { found.remove(shipped) }
        return found
    }
}
