// KeychainSelfTestPinTests.swift — `SSTPApp --keychain-selftest`（計画 A WP5）の
// 「PASS は全段成功のときだけ」という不変条件を固定する。
//
// ★ なぜ必要か: `--keychain-selftest` は署名済み .app でしか意味のある結果を
//   返さない（署名なしでは entitlement が無く SKIPPED になる）。つまり
//   `swift test` 側では**実際に PASS が出る経路を実行できない** — L1 では
//   「PASS を印字する箇所が 1 つしかなく、それが全段成功の分岐にある」という
//   ソースの形だけを固定する。値そのものではなく、値を出す条件の形を pin する
//   （`CredentialPathPinTests.testTheRootFileReaderNeverLogsFileContents` と同じ流儀）。
//
//   もし誰かが「わかりやすくするため」に SKIPPED や FAILED の分岐にも
//   `print("PASS ...")` を足してしまうと、adhoc ビルドが「本番キーチェーンに
//   書けなかった」のに PASS を返す事故になる（F4 / F2 の向きを見誤る）。

import Foundation
import Security
import XCTest
@testable import SSTPApp
import SSTPKeychain

final class KeychainSelfTestPinTests: XCTestCase {

    /// `print("PASS")` はソース中に**ちょうど 1 箇所**しか無く、その直後で
    /// `exit(0)` していること。SKIPPED / FAILED の分岐からは `PASS` という
    /// 文字列そのものが（部分文字列としても）出ないこと。
    func testPassIsPrintedExactlyOnceAndOnlyOnTheAllStagesSucceededBranch() throws {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift")
        let text = try String(contentsOf: url, encoding: .utf8)

        // 観測床: 走査対象を読めていること（ファイルが無い/空ならこの pin は空振りする）。
        XCTAssertTrue(text.contains("enum KeychainSelfTest"),
                      "KeychainSelfTest.swift を読めていない（pin が空振りする）")

        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        // "PASS" という部分文字列を含む print(...) 呼び出しの出現回数を数える。
        // SKIPPED / FAILED はそれぞれ別の語幹なので、"PASS" の出現がそれらの
        // 分岐に紛れ込んでいないかも同時に確かめる。
        let passPrintOccurrences = code.components(separatedBy: "print(\"PASS\")").count - 1
        XCTAssertEqual(passPrintOccurrences, 1,
                       "print(\"PASS\") が \(passPrintOccurrences) 箇所にある（ちょうど 1 箇所であること）")

        guard let passRange = code.range(of: "print(\"PASS\")") else {
            XCTFail("print(\"PASS\") が見つからない")
            return
        }

        // "PASS" を含む行の直後に exit(0) があること（全段成功の分岐でだけ
        // 印字している証拠。SKIPPED は exit(3)、FAILED は exit(1) で終わる）。
        let after = code[passRange.upperBound...]
        let nextExitRange = after.range(of: "exit(")
        XCTAssertNotNil(nextExitRange, "print(\"PASS\") の後に exit(...) が続いていない")
        if let nextExitRange {
            let tail = after[nextExitRange.upperBound...]
            XCTAssertTrue(tail.hasPrefix("0)"),
                          "print(\"PASS\") の直後の exit が exit(0) ではない: exit(\(tail.prefix(4))")
        }

        // SKIPPED / FAILED の行そのものには "PASS" という字面を含めない
        // （grep で見分けるときに紛れないようにする）。
        for line in code.split(separator: "\n") {
            if line.contains("SKIPPED") || line.contains("FAILED") {
                XCTAssertFalse(line.contains("PASS"),
                               "SKIPPED/FAILED の行に PASS という字面が混ざっている: \(line)")
            }
        }

        // 観測床: SKIPPED と FAILED の両方の分岐が実在すること
        // （どちらか消えていたら分類が壊れている）。
        XCTAssertTrue(code.contains("SKIPPED"), "SKIPPED 分岐が無い")
        XCTAssertTrue(code.contains("FAILED"), "FAILED 分岐が無い")
    }

    /// 各段は status のみを印字し、秘密（synthetic であっても）や username を
    /// 文字列補間で出力していないこと。
    func testKeychainSelfTestNeverPrintsSecretOrUsernameValues() throws {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("KeychainCredentialStore.store("),
                      "store 呼び出しを読めていない（pin が空振りする）")

        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        for forbidden in ["\\(secret)", "\\(username)", "\\(resolved.secret)",
                          "\\(resolved.username)", "secret, privacy", "username, privacy"] {
            XCTAssertFalse(code.contains(forbidden),
                           "秘密/username をログ・print に載せている: \(forbidden)")
        }
    }

    /// `build-app.sh` の `--keychain-selftest` の期待値:
    ///   * dev / appstore … exit 0（属性付き往復で PASS）だけを受け、それ以外（SKIPPED の exit 3 を含む）は
    ///     `die` する。署名済みビルドで往復が成立しない（検証できていない）ものを出荷しない。
    ///     `die` の条件は `*)`（0 以外）であって、未検証の「exit 0 のはず」を `-eq 0 ]` で焼き込む形ではない（F12）。
    ///   * それ以外（sysex、appex+adhoc）… 段そのものを実行しない。`adhoc|devid)` の腕は存在しない:
    ///     appex+devid は先のモード検査で `die` し、adhoc は `appex && MODE != adhoc` のゲートで弾かれるので、
    ///     その腕は絶対に通らない死んだコードだった（計画 B WP21）。走らない理由は `対象外（…）` として印字する。
    func testBuildScriptAcceptsRoundTripWithOrWithoutAccessGroupForSignedModes() throws {
        let url = Self.repositoryRoot.appendingPathComponent("scripts/build-app.sh")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("--keychain-selftest"), "build-app.sh を読めていない（pin が空振りする）")

        // コメント行を落としてから、dev|appstore の arm を切り出す。
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .joined(separator: "\n")
        // ★ `dev|appstore)` は署名モード検査の case（`devid|adhoc|dev|appstore)`）にも部分文字列として
        //   現れる。セルフテストの分岐だけを見るため、`KEYCHAIN_SELFTEST_RC=$?` の後から探す。
        let selftestStart = try XCTUnwrap(code.range(of: "KEYCHAIN_SELFTEST_RC=$?"),
                                          "--keychain-selftest の rc 取得が無い")
        let armStart = try XCTUnwrap(code.range(of: "dev|appstore)", range: selftestStart.upperBound..<code.endIndex),
                                     "dev|appstore の arm が無い")
        // dev|appstore の腕の終端 = この段の `if` に対する `else`（対象外の印字側）の直前。
        let armEnd = try XCTUnwrap(code.range(of: "\nelse\n", range: armStart.upperBound..<code.endIndex),
                                   "keychain self-test 段の else（対象外の印字）が無い")
        let signedArm = String(code[armStart.upperBound..<armEnd.lowerBound])
        // この段の終端 = 次の段（probe フラグ拒否）の `if [ "$PROBES" = "0" ]`。
        let sectionEnd = try XCTUnwrap(code.range(of: "if [ \"$PROBES\" = \"0\" ]",
                                                  range: armEnd.upperBound..<code.endIndex),
                                       "keychain self-test 段の終端を読めていない")
        let selftestSection = String(code[selftestStart.upperBound..<sectionEnd.lowerBound])

        // 観測床: 切り出しが空振りしていないこと。
        XCTAssertGreaterThan(signedArm.count, 40, "dev|appstore arm の切り出しが空振り")

        XCTAssertTrue(signedArm.contains("0) ok"), "dev/appstore で exit 0 を PASS として受けていない")
        XCTAssertFalse(signedArm.contains("3) ok"), "signed builds must reject skipped verification")
        XCTAssertTrue(signedArm.contains("*) die"), "dev/appstore で 0 以外（SKIPPED の 3 を含む）を die にしていない")
        XCTAssertFalse(signedArm.contains("-eq 0 ]"), "dev/appstore が未検証の『exit 0 のはず』を die 条件に焼き込んでいる（F12）")

        // 死んだ腕は存在しない（appex+devid は先に die、adhoc は段ごと対象外）。
        XCTAssertFalse(selftestSection.contains("adhoc|devid)"), "絶対に通らない adhoc|devid の arm が残っている")
        XCTAssertFalse(selftestSection.contains("-eq 3 ]"), "exit 3 を受ける分岐が残っている（署名済みでは SKIPPED を受けない）")
        // sysex と appex+adhoc は、段見出しだけで黙らず理由を印字する（2 通り）。
        let skipEchoes = selftestSection.components(separatedBy: "echo \"  対象外（").count - 1
        XCTAssertEqual(skipEchoes, 2, "対象外の echo が \(skipEchoes) 個（sysex と appex+adhoc の 2 個であること）")
    }

    /// 残存確認（cleanup verification）は `hasCredential(` を経由してはならない。
    /// `hasCredential` は `try? persistentReference(...)` で throw を握り潰して
    /// `false`（無い）に読み替える実装なので、「確認できなかった」を「無い」と
    /// 誤読する fail-open になる。
    ///
    /// ★ Codex 第三者監査 round 2 指摘 2 で `delete` 自体が throws になり、
    ///   削除・残存確認（`persistentReference` での再確認）は
    ///   `KeychainCredentialStore.delete` の内部へ一本化された。このファイルは
    ///   その throwing `delete` を呼び、`.notDeleted`（残存）と、それ以外の throw
    ///   （`SecItemDelete` 自体の失敗、または再確認そのものの失敗 = 確認不能）を
    ///   区別する側だけを持つ。fail-open を経由しないという不変条件そのものは
    ///   `KeychainCredentialStoreTests`（`SSTPKeychainTests`）が
    ///   `delete`/`credentialExists` の実装として固定する。
    func testCleanupVerificationNeverGoesThroughHasCredential() throws {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("enum KeychainSelfTest"),
                      "KeychainSelfTest.swift を読めていない（pin が空振りする）")

        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        XCTAssertFalse(code.contains("hasCredential("),
                       "残存確認が hasCredential( を使っている（throw を無いと読み替える fail-open）")
        XCTAssertTrue(code.contains("try KeychainCredentialStore.delete(profileID:"),
                      "cleanup が throwing delete を呼んでいない")
        XCTAssertTrue(code.contains("KeychainCredentialError.notDeleted"),
                      "cleanup が delete の残存（.notDeleted）を区別していない")
        XCTAssertTrue(code.contains("cleanup-unverified"),
                      "delete/確認そのものの失敗が cleanup-unverified として fail-closed していない")

        // ★ 残存確認そのもの（`persistentReference` での再チェック）は、いまは
        //   `KeychainCredentialStore.delete` の内部にある。cleanup 区間
        //   （throwing delete の呼び出しから `run()` の switch まで）自身は
        //   `persistentReference(` を直接呼ばないこと（呼ぶと確認が二重管理になり、
        //   片方だけ直す drift が起きる）。performStages の 2 段目
        //   （store の往復確認）は別の目的なので対象外にする。
        let cleanupStart = try XCTUnwrap(code.range(of: "try KeychainCredentialStore.delete(profileID:"),
                                         "cleanup 区間の開始を読めていない")
        let cleanupEnd = try XCTUnwrap(code.range(of: "switch outcome {", range: cleanupStart.upperBound..<code.endIndex),
                                       "cleanup 区間の終端（switch outcome）を読めていない")
        let cleanupSection = String(code[cleanupStart.lowerBound..<cleanupEnd.lowerBound])
        XCTAssertFalse(cleanupSection.contains("persistentReference(profileID:"),
                       "残存確認をこのファイルでも直接行っている（KeychainCredentialStore.delete と二重管理になる）")

        let store = try Self.strippedKeychainStoreSource()
        let deleteBody = try XCTUnwrap(Self.functionBody(of: "public static func delete(", in: store),
                                       "delete( の実装を読めていない（pin が空振りする）")
        XCTAssertTrue(deleteBody.contains("persistentReference(profileID:"),
                      "delete が persistentReference で残存を再確認していない")
        XCTAssertFalse(deleteBody.contains("hasCredential("),
                       "delete の残存確認が hasCredential 経由（fail-open）になっている")
    }

    /// V3 WP-6: 複数項目下の参照解決を検証する新段（three-items / bogus-reference /
    /// deleted-reference）がソースに存在し、それぞれ `.failed(stage:` の分岐を持つこと。
    /// さらに、各段の近傍に `.skipped(` 分岐（unauthorizedStatuses 経路）も存在すること
    /// — 署名なし/entitlement 無しの実行でも「実失敗」と誤分類されないための不変条件。
    ///
    /// ★ なぜ単一項目・単一 decoy では足りないか
    ///   （docs/appstore-credential-implementation.md 2026-09-12「重要な訂正」）:
    ///   複数項目がキーチェーンに並存している状態で、対象と異なる属性が返っているのに
    ///   一致と読んでしまう誤りを、単一 decoy だけの自己検証では検出できなかった。
    func testNewMultiItemStagesArePresentWithFailedAndSkippedBranches() throws {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("enum KeychainSelfTest"),
                      "KeychainSelfTest.swift を読めていない（pin が空振りする）")

        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        for identifier in ["three-items", "bogus-reference", "deleted-reference"] {
            guard let occurrence = code.range(of: "stage: \"\(identifier)") else {
                XCTFail("\(identifier) が .failed(stage: の中に見つからない（新段が実在しない）")
                continue
            }
            // 同じ段のブロック内（前後 2000 文字の窓）に .skipped( 分岐も存在すること。
            let windowStart = code.index(occurrence.lowerBound, offsetBy: -2000, limitedBy: code.startIndex) ?? code.startIndex
            let windowEnd = code.index(occurrence.upperBound, offsetBy: 2000, limitedBy: code.endIndex) ?? code.endIndex
            let window = code[windowStart..<windowEnd]
            // ★ WP16: SKIPPED への分類は共通の `classify(`（と `unsignedSkip`）へ集約した。
            //   各段が自前の `.skipped(` を持つか、`classify(` / `unsignedSkip` を経由すること。
            //   分類の中身は `testClassifyKeepsTheSelfTestOutcomeStringsAndStatuses` が実行して固定する。
            XCTAssertTrue(window.contains(".skipped(") || window.contains("classify(")
                          || window.contains("unsignedSkip"),
                          "\(identifier) の近傍に .skipped( 分岐が見つからない（unauthorizedStatuses 経路が無い）")
        }

        // 対象 + decoy 2 件 = 3 件を同時に並置していること（1 decoy だけに戻す退行を防ぐ）。
        XCTAssertTrue(code.contains("decoyID2"), "decoy が 2 件目を持っていない（3 件並置に退行している）")
    }

    /// V3 WP-6 点 6: 後始末の残存確認は throwing delete の内部確認に加えて、別経路
    /// （fail-closed な `credentialExists`）でも再確認すること。`hasCredential` は
    /// 使わない（既存 pin `testCleanupVerificationNeverGoesThroughHasCredential` が
    /// 全体を通して固定している不変条件と同じ理由）。
    func testCleanupRecheckUsesCredentialExistsNotHasCredential() throws {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("enum KeychainSelfTest"),
                      "KeychainSelfTest.swift を読めていない（pin が空振りする）")

        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        XCTAssertTrue(code.contains("KeychainCredentialStore.credentialExists(profileID:"),
                      "後始末で credentialExists による再確認をしていない")
        XCTAssertFalse(code.contains("hasCredential("),
                       "後始末が hasCredential( を使っている（fail-open）")
    }

    /// 計画 B WP16: 9 箇所に散っていた `catch .status` の分類を 1 つにした。段名と出力文字列は
    /// 抽出前と同一（`--keychain-selftest` の出力・終了コードの契約）。キーチェーンには触れない。
    func testClassifyKeepsTheSelfTestOutcomeStringsAndStatuses() {
        typealias Store = KeychainCredentialError
        // 認可されていない符号 = SKIPPED（署名なし / profile なし）。
        for status: OSStatus in [-34018, -25291] {
            XCTAssertEqual(KeychainSelfTest.classify(Store.status(status, operation: "SecItemAdd"), stage: "store"),
                           .skipped("unsigned or no profile"))
        }
        // それ以外の status は段名に operation を足して FAILED。
        XCTAssertEqual(KeychainSelfTest.classify(Store.status(-25300, operation: "SecItemAdd"), stage: "store"),
                       .failed(stage: "store(SecItemAdd)", status: -25300))
        XCTAssertEqual(KeychainSelfTest.classify(Store.status(-25300, operation: "SecItemCopyMatching(data)"),
                                                 stage: "three-items(decoy1)"),
                       .failed(stage: "three-items(decoy1)(SecItemCopyMatching(data))", status: -25300))
        // notFound は、段が指定したときだけ errSecItemNotFound。指定が無ければ他の error と同じ -1。
        XCTAssertEqual(KeychainSelfTest.classify(Store.notFound, stage: "resolve", notFoundStatus: errSecItemNotFound),
                       .failed(stage: "resolve", status: errSecItemNotFound))
        XCTAssertEqual(KeychainSelfTest.classify(Store.notFound, stage: "deleted-reference(delete)"),
                       .failed(stage: "deleted-reference(delete)", status: -1))
        XCTAssertEqual(KeychainSelfTest.classify(Store.usernameMismatch(expectedLength: 1, foundLength: 2),
                                                 stage: "three-items(target)"),
                       .failed(stage: "three-items(target)", status: -1))
        struct Other: Error {}
        XCTAssertEqual(KeychainSelfTest.classify(Other(), stage: "persistentReference"),
                       .failed(stage: "persistentReference", status: -1))
    }

    /// 合成秘密は 1 箇所の定数（値は従来のリテラルと同じ。実パスワードではない）。
    func testSyntheticSecretIsASingleConstantWithTheOriginalValue() throws {
        XCTAssertEqual(KeychainSelfTest.syntheticSecret,
                       Array("synthetic-pw-DO-NOT-LEAK-keychain-selftest".utf8))
        let text = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift"), encoding: .utf8)
        let occurrences = text.components(separatedBy: "synthetic-pw-DO-NOT-LEAK-keychain-selftest").count - 1
        XCTAssertEqual(occurrences, 1, "合成秘密のリテラルが \(occurrences) 箇所にある（定数 1 つに集約する）")
    }

    private static func functionBody(of signature: String, in code: String) -> String? {
        guard let range = code.range(of: signature) else { return nil }
        let after = code[range.upperBound...]
        let stops = ["\n    public static func ", "\n    private static func ", "\n}"]
        let end = stops.compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        return String(after[..<end])
    }

    private static func strippedKeychainStoreSource() throws -> String {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPKeychain/KeychainCredentialStore.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
    }

    /// decoy の setup が失敗したときも、その decoy 自身を削除してから終了すること
    /// （self-audit 指摘: `store` は SecItemAdd 成功後に throw しうるので、片付けないと
    ///   合成資格情報の孤児が本番キーチェーンに残る）。`decoy1-setup` / `decoy2-setup` の
    /// 失敗印字より前に、同じ catch ブロック内で該当 decoy の delete が呼ばれている。
    func testDecoySetupFailuresCleanUpTheirOwnItems() throws {
        let url = Self.repositoryRoot.appendingPathComponent("Sources/SSTPApp/KeychainSelfTest.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        for (marker, id) in [("decoy1-setup", "decoyID1"), ("decoy2-setup", "decoyID2")] {
            let failRange = try XCTUnwrap(code.range(of: "print(\"FAILED \(marker)\")"), "\(marker) の失敗印字が無い")
            // 直前の `} catch {` からこの印字までを、その decoy の catch ブロックとみなす。
            let before = code[..<failRange.lowerBound]
            let catchStart = try XCTUnwrap(before.range(of: "} catch {", options: .backwards), "\(marker) の catch が無い")
            let block = String(code[catchStart.upperBound..<failRange.lowerBound])
            XCTAssertTrue(block.contains("KeychainCredentialStore.delete("),
                          "\(marker) の catch で delete を呼んでいない（孤児が残る）")
            XCTAssertTrue(block.contains(id) || block.contains("[decoyID1, decoyID2]"),
                          "\(marker) の catch が自分自身（\(id)）を削除対象にしていない")
        }
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
