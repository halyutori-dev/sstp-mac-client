// ProbeSymbolPinTests.swift — WP5 probe-symbol contract.
//
// The build gate has two deliberately opposite modes: a normal release must
// contain none of the diagnostic probe types, while a probe build must contain
// at least one (and, in practice, all currently declared probes).  Keep the
// type-name collection here, in the test target, as the one declaration that
// both mode checks follow.  A probe can be renamed, merged, or removed by
// changing this list and its source declaration together; the invariant is not
// duplicated between two checks.

import Foundation
import XCTest

final class ProbeSymbolPinTests: XCTestCase {

    /// The diagnostic probe types that are intentionally absent from a shipped
    /// app and present in an opt-in `SSTP_PROBES` build.
    ///
    /// ★ 一覧の実体は `probe-type-names.txt`（1 行 1 名）。**Swift とシェルの両方が
    ///   同じファイルを読む。** 以前は build-app.sh が Swift 宣言を
    ///   `sed -n '/static let probeTypeNames/,/]/p'` で切り出していたが、宣言を 1 行に
    ///   書き直すと範囲が 9 行 → 55 行に膨らみ（実測）、散文中の 1 語の文字列
    ///   リテラルが 1 つ入るだけで偽の probe 名が混じる形だった。
    ///   シェルに Swift を解釈させるのをやめ、単一の正をテキストに置いた。
    static let probeTypeNames: [String] = {
        guard let text = try? String(contentsOf: probeNameListURL, encoding: .utf8) else {
            return []      // 空なら下の非空 assert とシェル側の die が両方落ちる
        }
        return text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }()

    /// 一覧ファイルの場所。`build-app.sh` も同じパスを読む。
    static var probeNameListURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("probe-type-names.txt")
    }

    /// 一覧ファイルが実在し、読めていること。
    /// 読めないまま空リストで走ると、双方向検査が 0 件で「緑」になる。
    func testTheProbeNameListFileIsReadable() throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.probeNameListURL.path),
                      "probe 型名の一覧ファイルが無い: \(Self.probeNameListURL.path)")
        XCTAssertGreaterThanOrEqual(Self.probeTypeNames.count, 1,
                                    "一覧ファイルから 1 件も読めていない（検査が空振りする）")
        // コメント行と空行が名前として混ざっていないこと。
        for name in Self.probeTypeNames {
            XCTAssertFalse(name.hasPrefix("#"), "コメント行を名前として読んでいる: \(name)")
            XCTAssertFalse(name.contains(" "), "名前に空白が混ざっている: \(name)")
        }
    }

    func testProbeTypeDeclarationIsNonEmptyAndUnique() {
        XCTAssertFalse(Self.probeTypeNames.isEmpty,
                       "a probe build must retain at least one measurable probe")
        XCTAssertEqual(Set(Self.probeTypeNames).count, Self.probeTypeNames.count,
                       "probe type names must not be duplicated")
    }

    func testEveryDeclaredProbeTypeHasExactlyOneProductionDeclaration() throws {
        let sourceRoot = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp",
                                                                     isDirectory: true)
        let files = try Self.swiftFiles(under: sourceRoot)
        XCTAssertGreaterThanOrEqual(files.count, 8,
                                    "SSTPApp scan found too few files to be meaningful")

        let source = files
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map(Self.codeWithoutLineComments)
            .joined(separator: "\n")

        for name in Self.probeTypeNames {
            // All current probes are enums.  Counting the declaration token,
            // rather than the name alone, avoids matching comments and uses.
            let declaration = "enum \(name)"
            let occurrences = source.components(separatedBy: declaration).count - 1
            XCTAssertEqual(occurrences, 1,
                           "declared probe \(name) must have exactly one enum declaration")
        }
    }

    /// ★ 逆方向（ソース → 一覧）。これが無いと一覧を削っても緑のまま通る。
    ///
    ///   既存の 2 本は「一覧に載っている名前が、宣言 1 つで、ゲートされている」しか
    ///   見ていない。だから `probe-type-names.txt` を 7 行 → 6 行に削っても
    ///   `swift test` は緑で、`build-app.sh` の nm 検査も残った 6 件しか見ない ⇒
    ///   **削られた probe が出荷版に残っていても誰も気づかない。**
    ///   （一覧が Swift 配列だった頃から同じ穴。ここで閉じる。）
    ///
    ///   `#if SSTP_PROBES` で丸ごと囲まれたファイルのトップレベル `enum` 宣言が
    ///   「probe 型の全部」である。その集合が一覧と一致することを固定する。
    func testEveryGatedSourceFileIsListedInTheProbeNameList() throws {
        let sourceRoot = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp",
                                                                     isDirectory: true)
        let files = try Self.swiftFiles(under: sourceRoot)
        XCTAssertGreaterThanOrEqual(files.count, 8,
                                    "SSTPApp scan found too few files to be meaningful")

        var declaredInGatedFiles: Set<String> = []
        var gatedFileCount = 0
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.trimmingCharacters(in: .whitespacesAndNewlines)
                .hasPrefix("#if SSTP_PROBES") else { continue }
            gatedFileCount += 1
            // トップレベル宣言だけを見る（入れ子の enum はインデントされている）。
            for line in Self.codeWithoutLineComments(text)
                .split(separator: "\n", omittingEmptySubsequences: false)
                where line.hasPrefix("enum ") {
                let name = line.dropFirst("enum ".count)
                    .prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                if !name.isEmpty { declaredInGatedFiles.insert(String(name)) }
            }
        }

        // 観測床: ゲート済みファイルを実際に見つけていること。
        XCTAssertGreaterThanOrEqual(gatedFileCount, 1,
                                    "#if SSTP_PROBES で囲まれたファイルを 1 つも見つけられない")
        XCTAssertEqual(declaredInGatedFiles, Set(Self.probeTypeNames),
                       "ゲート済みソースの probe 型と probe-type-names.txt が食い違う"
                       + "（一覧から漏れた型は不在検査を受けない）")
    }

    func testEveryDeclaredProbeIsGatedAsAWhole() throws {
        let sourceRoot = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp",
                                                                     isDirectory: true)
        for name in Self.probeTypeNames {
            let file = sourceRoot.appendingPathComponent("\(name).swift")
            let text = try String(contentsOf: file, encoding: .utf8)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(trimmed.hasPrefix("#if SSTP_PROBES"),
                          "\(name) must be gated from the first source token")
            XCTAssertTrue(trimmed.hasSuffix("#endif"),
                          "\(name) must be gated through the final source token")
        }
    }

    func testLaunchArgumentsAreReadOnlyByMain() throws {
        // ★ 走査範囲は SSTPApp だけでは足りない。SSTPUI / SSTPCore も同じ
        //   実行ファイルにリンクされるので、そこに読取を足されたら同じ穴が空く。
        let scanned = try Self.scannedAppSources()
        XCTAssertGreaterThanOrEqual(scanned.count, 30,
                                    "観測床: 走査対象が少なすぎる（pin が空振りする）")

        let offenders = Self.filesContaining("CommandLine.arguments", in: scanned)
        XCTAssertEqual(offenders, ["Sources/SSTPApp/main.swift"],
                       "launch arguments must be read once and passed into probes/views")

        // Decoy: adding the same read to a second source file must make this
        // pin red.  This keeps the check from silently becoming a no-op or
        // accidentally accepting multiple argument readers.
        let decoy = scanned + [("Sources/SSTPApp/Decoy.swift",
                                "let decoy = CommandLine.arguments")]
        XCTAssertEqual(Self.filesContaining("CommandLine.arguments", in: decoy),
                       ["Sources/SSTPApp/Decoy.swift", "Sources/SSTPApp/main.swift"],
                       "the single-reader pin must detect a second reader")
    }

    /// ★ main.swift のトップレベル global を、他のファイルから参照してはならない。
    ///
    ///   main.swift のトップレベル変数は**遅延初期化されない**（実行ファイルの `main`
    ///   が走るときに順番に初期化される）。だから実行ファイルの main を通らない文脈
    ///   （テストホスト）ではゼロ初期化のまま読まれ、**中身に触ると SIGSEGV** になる
    ///   （実測: `unexpected signal code 11`）。
    ///   参照が 0 件なら、この危険は構造的に踏めない。
    ///
    ///   識別子を `arguments` ではなく `commandLineArguments` にしてあるのは、
    ///   probe 側の**引数名** `arguments` と字面で衝突しないようにするため
    ///   （衝突すると、この pin が引数名を誤検出して常に赤くなる）。
    func testTheMainSwiftGlobalIsNotReferencedByAnyOtherFile() throws {
        let scanned = try Self.scannedAppSources()
        let offenders = Self.filesContaining("commandLineArguments", in: scanned)
        XCTAssertEqual(offenders, ["Sources/SSTPApp/main.swift"],
                       "main.swift のトップレベル global を他ファイルが参照している"
                       + "（テストホストでは未初期化のまま読まれる）")

        let decoy = scanned + [("Sources/SSTPApp/Decoy.swift",
                                "let n = commandLineArguments.count")]
        XCTAssertEqual(Self.filesContaining("commandLineArguments", in: decoy),
                       ["Sources/SSTPApp/Decoy.swift", "Sources/SSTPApp/main.swift"],
                       "global 参照の pin が第 2 の参照者を検出できない")
    }

    /// ★ 起動引数を**読める場所**を 2 ファイルに閉じる。
    ///
    ///   通常版が probe フラグを拒否できるのは、`ProbeFlags.all` が
    ///   「実際に dispatch されているフラグ」と一致しているからである
    ///   （`LaunchSwitchTests.testProbeFlagListMatchesWhatTheSourcesActuallyReference`）。
    ///   その突き合わせは main.swift と DevSwitches.swift だけを走査するので、
    ///   **第 3 のファイルが起動引数を読んで分岐できてしまうと、その突き合わせは
    ///   空振りする**（一覧から漏れたフラグは拒否もされず、無言ハングが戻る）。
    ///
    ///   起動引数へ到達する経路は 2 つしかない:
    ///     * main.swift のトップレベル global（他ファイルからの参照は上の pin が禁止）
    ///     * `DevSwitches.launchArguments`（ここで DevSwitches.swift 内に限定する）
    ///   probe 型は main.swift から**引数で受け取る**だけなので、通常版には残らない。
    ///   ⇒ この 2 つを閉じれば、走査対象 2 ファイルで全域被覆になる。
    func testLaunchArgumentsAreOnlyReachableFromTheTwoScannedFiles() throws {
        let scanned = try Self.scannedAppSources()
        XCTAssertEqual(Self.launchArgumentReaders(scanned),
                       ["Sources/SSTPApp/DevSwitches.swift"],
                       "起動引数を DevSwitches.swift 以外が読んでいる"
                       + "（フラグ突き合わせの走査対象から漏れる）")

        // Decoy: 第 3 のファイルが読んだら赤になること。**判定は実チェックと同じ
        // ヘルパを通す** — 別の条件で書くと、実チェックが空振りしていても decoy だけ
        // 通ってしまう（最初にそう書いて赤にした）。
        let decoy = scanned + [("Sources/SSTPApp/Decoy.swift",
                                "if DevSwitches.launchArguments.contains(\"--x\") { }")]
        XCTAssertEqual(Self.launchArgumentReaders(decoy),
                       ["Sources/SSTPApp/DevSwitches.swift", "Sources/SSTPApp/Decoy.swift"],
                       "第 3 の読取者を検出できない")
    }

    /// 起動引数へ到達しているファイル。`DevSwitches` 内は非修飾（`launchArguments`）、
    /// 外からは修飾（`DevSwitches.launchArguments`）で書かれるので両方を見る。
    private static func launchArgumentReaders(_ files: [(String, String)]) -> Set<String> {
        Set(filesContaining("DevSwitches.launchArguments", in: files)
            + filesContaining("launchArguments.contains", in: files))
    }

    /// 開発用スイッチへ起動引数を渡す地点は 1 つだけ。
    /// 複数あると「どちらが最後に書いたか」で挙動が変わる。
    func testTheDevSwitchConfigurationHappensOnlyInMain() throws {
        let scanned = try Self.scannedAppSources()
        let offenders = Self.filesContaining("DevSwitches.configure(", in: scanned)
        XCTAssertEqual(offenders, ["Sources/SSTPApp/main.swift"],
                       "DevSwitches.configure を main.swift 以外が呼んでいる")

        let decoy = scanned + [("Sources/SSTPApp/Decoy.swift",
                                "DevSwitches.configure(launchArguments: [])")]
        XCTAssertEqual(Self.filesContaining("DevSwitches.configure(", in: decoy),
                       ["Sources/SSTPApp/Decoy.swift", "Sources/SSTPApp/main.swift"],
                       "設定点の pin が第 2 の呼び出しを検出できない")
    }

    // MARK: - Helpers

    private static var repositoryRoot: URL {
        // .../Tests/SSTPCoreTests/Diagnostics/ProbeSymbolPinTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Diagnostics/
            .deletingLastPathComponent() // SSTPCoreTests/
            .deletingLastPathComponent() // Tests/
            .deletingLastPathComponent() // repository root
    }

    private static func swiftFiles(under root: URL) throws -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path,
                                              isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw NSError(domain: "ProbeSymbolPinTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "probe source root is missing: \(root.path)",
            ])
        }

        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        let files = enumerator
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        return files.sorted { $0.path < $1.path }
    }

    /// アプリの実行ファイルにリンクされる全ターゲットの Swift ソース。
    /// SSTPApp だけを見ると、SSTPUI / SSTPCore 側に足された読取を見落とす。
    private static func scannedAppSources() throws -> [(String, String)] {
        var scanned: [(String, String)] = []
        for module in ["Sources/SSTPApp", "Sources/SSTPUI", "Sources/SSTPCore"] {
            let root = repositoryRoot.appendingPathComponent(module, isDirectory: true)
            for file in try swiftFiles(under: root) {
                scanned.append((
                    file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: ""),
                    try String(contentsOf: file, encoding: .utf8)))
            }
        }
        return scanned
    }

    private static func filesContaining(_ needle: String,
                                        in files: [(String, String)]) -> [String] {
        files.filter { _, text in
            codeWithoutLineComments(text).contains(needle)
        }.map(\.0).sorted()
    }

    /// A type name may be mentioned in a file header or explanatory prose.
    /// Those mentions are not production declarations and must not affect the
    /// one-definition pin.
    private static func codeWithoutLineComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let range = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<range.lowerBound])
            }
            .joined(separator: "\n")
    }
}
