// ProviderClassNamePinTests.swift — WP4: provider クラス名の**単一の正**。
//
// ★ なぜこの pin が要るか（計画 A §2.1 / U3）:
//
//   同じ `PacketTunnelProvider` を 2 通りの包み方で OS に渡す。
//     * sysex — `Resources/SSTPTunnel/Info.plist` の
//       `NetworkExtension.NEProviderClasses["com.apple.networkextension.packet-tunnel"]`
//     * appex — `Resources/SSTPTunnelAppex/Info.plist` の
//       `NSExtension.NSExtensionPrincipalClass`
//   OS はこの**文字列**でクラスを探す。見つからないときは例外ではなく
//   「プロバイダが起動しない」という形で壊れるので、原因が分かりにくい。
//
//   Swift のモジュール名を含む名前（`SSTPTunnel.PacketTunnelProvider`）を書くと、
//   ターゲットを分割・改名した瞬間に**両方の plist が黙って古くなる**。
//   だから `@objc(SSTPPacketTunnelProvider)` で ObjC 名を固定し、
//   3 箇所（sysex plist / appex plist / ソース）が同一文字列であることを pin する。
//   `build-app.sh` は同じ名前を `nm` で成果物のシンボルとして確認する（ビルド時オラクル）。

import Foundation
import XCTest
import MacTestSupport

final class ProviderClassNamePinTests: XCTestCase {

    /// 3 箇所が共有する唯一の文字列。ここを変えるなら 3 箇所すべてを同じ
    /// change set で変える（この pin が赤で知らせる）。
    static let objcClassName = "SSTPPacketTunnelProvider"

    func testTheProviderObjCNameIsPinnedInSourceAndBothInfoPlists() throws {
        // ── ソース: @objc(名前) が付いていること ────────────────────────────
        let providerSource = try String(
            contentsOf: SDKLocation.url("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
            encoding: .utf8)
        XCTAssertFalse(providerSource.isEmpty,
                       "provider のソースが読めない — 0 件走査を緑にしない")
        let code = Self.codeWithoutLineComments(providerSource)
        XCTAssertTrue(code.contains("@objc(\(Self.objcClassName))"),
                      "provider に @objc(\(Self.objcClassName)) が無い"
                      + "（plist の名前が Swift のモジュール名に依存してしまう）")
        XCTAssertTrue(code.contains("public final class PacketTunnelProvider: NEPacketTunnelProvider"),
                      "provider が public でない（appex / sysex の入口から参照できない）")

        // ── sysex 側: NEProviderClasses[packet-tunnel] ────────────────────
        let sysexPlist = try Self.plist(at: "Resources/SSTPTunnel/Info.plist")
        let networkExtension = try XCTUnwrap(sysexPlist["NetworkExtension"] as? [String: Any],
                                             "sysex Info.plist に NetworkExtension 辞書が無い")
        let providerClasses = try XCTUnwrap(
            networkExtension["NEProviderClasses"] as? [String: Any],
            "sysex Info.plist に NEProviderClasses が無い")
        let sysexClass = try XCTUnwrap(
            providerClasses["com.apple.networkextension.packet-tunnel"] as? String,
            "sysex Info.plist に packet-tunnel の写像が無い")
        XCTAssertEqual(sysexClass, Self.objcClassName,
                       "sysex の NEProviderClasses がモジュール修飾名などになっている")

        // ── appex 側: NSExtensionPrincipalClass ───────────────────────────
        let appexPlist = try Self.plist(at: "Resources/SSTPTunnelAppex/Info.plist")
        let nsExtension = try XCTUnwrap(appexPlist["NSExtension"] as? [String: Any],
                                        "appex Info.plist に NSExtension 辞書が無い")
        let appexClass = try XCTUnwrap(nsExtension["NSExtensionPrincipalClass"] as? String,
                                       "appex Info.plist に NSExtensionPrincipalClass が無い")
        XCTAssertEqual(appexClass, Self.objcClassName,
                       "appex の NSExtensionPrincipalClass が sysex 側と食い違っている")

        // 2 つの plist が**同じ**名前を指していること（片方だけ直す事故を塞ぐ）。
        XCTAssertEqual(sysexClass, appexClass,
                       "sysex と appex が別のクラス名を指している"
                       + "（同じ provider を使う設計が崩れている）")
    }

    /// appex の Info.plist が NE の appex として最低限成立していること。
    /// `NEMachServiceName` は sysex 専用なので、appex 側には**在ってはならない**。
    func testTheAppexInfoPlistDeclaresThePacketTunnelExtensionPoint() throws {
        let appexPlist = try Self.plist(at: "Resources/SSTPTunnelAppex/Info.plist")
        XCTAssertEqual(appexPlist["CFBundlePackageType"] as? String, "XPC!",
                       "appex の CFBundlePackageType が XPC! でない")
        XCTAssertEqual(appexPlist["CFBundleIdentifier"] as? String,
                       "com.ratrun.sstpclient.tunnel",
                       "appex の bundle ID が拡張の識別子と違う")
        XCTAssertEqual(appexPlist["CFBundleExecutable"] as? String, "SSTPTunnelAppex",
                       "appex の CFBundleExecutable が実行ファイル名と違う")
        let nsExtension = try XCTUnwrap(appexPlist["NSExtension"] as? [String: Any],
                                        "appex Info.plist に NSExtension 辞書が無い")
        XCTAssertEqual(nsExtension["NSExtensionPointIdentifier"] as? String,
                       "com.apple.networkextension.packet-tunnel",
                       "appex の拡張ポイントが packet-tunnel でない")
        XCTAssertNil(appexPlist["NEMachServiceName"],
                     "appex に NEMachServiceName が在る（sysex 専用のキー）")
        XCTAssertNil(nsExtension["NEMachServiceName"],
                     "appex の NSExtension に NEMachServiceName が在る（sysex 専用のキー）")
    }

    /// CFBundleVersion は app / sysex / appex の 3 つで揃っていなければならない。
    /// ズレると OS は「同じ版」と見て古い拡張を動かし続ける
    /// （`build-app.sh` 「拡張のバージョン」節で実測済みの罠）。
    func testTheBundleVersionIsTheSameAcrossAppSysexAndAppex() throws {
        let paths = ["Resources/SSTPApp/Info.plist",
                     "Resources/SSTPTunnel/Info.plist",
                     "Resources/SSTPTunnelAppex/Info.plist"]
        var versions: [String: String] = [:]
        for path in paths {
            let value = try XCTUnwrap(Self.plist(at: path)["CFBundleVersion"] as? String,
                                      "\(path) に CFBundleVersion が無い")
            versions[path] = value
        }
        XCTAssertEqual(Set(versions.values).count, 1,
                       "CFBundleVersion が揃っていない: \(versions)")
        // 観測床: 22（appex 導入前の版）に据え置かれていないこと。
        // NEProviderClasses の値が変わったので、版を上げないと OS は入れ替えない。
        for (path, value) in versions {
            XCTAssertNotEqual(value, "22",
                              "\(path) の CFBundleVersion が 22 のまま"
                              + "（provider クラス名を変えたのに版を上げていない）")
        }
    }

    /// CFBundleShortVersionString も app / sysex / appex の 3 つで揃っていなければならない
    /// （WP7）。`CFBundleVersion` だけを揃えて表示用の版を片方に置き去りにすると、
    /// 利用者に見える版と OS が比べる版が別物になる。
    func testTheShortVersionStringIsTheSameAcrossAppSysexAndAppex() throws {
        let paths = ["Resources/SSTPApp/Info.plist",
                     "Resources/SSTPTunnel/Info.plist",
                     "Resources/SSTPTunnelAppex/Info.plist"]
        var versions: [String: String] = [:]
        for path in paths {
            let value = try XCTUnwrap(Self.plist(at: path)["CFBundleShortVersionString"] as? String,
                                      "\(path) に CFBundleShortVersionString が無い")
            versions[path] = value
        }
        XCTAssertEqual(versions.count, 3, "3 つの plist を読めていない")
        XCTAssertEqual(Set(versions.values).count, 1,
                       "CFBundleShortVersionString が揃っていない: \(versions)")
    }

    /// WP7: 拡張の bundle ID の**既定値**は `TunnelBundle.identifier` の 1 箇所だけ。
    /// アプリ側の 4 箇所（TC / SystemExtensionInstaller / 2 つの probe）が
    /// `?? "…"` で個別に書いていた綴りを、定数への参照に畳んだことを固定する。
    ///
    /// ★ `Sources` 配下にこの字面が残ってよいのは、**値が同じだが役割が別**の 2 箇所だけ:
    ///   `ProviderFailureDomain.name`（アプリへ渡す NSError の domain。wire 上の定数で
    ///   `ProviderFailureClassificationTests` が別に固定している）と、拡張の
    ///   `Logger(subsystem:)`（ログの絞り込みキー。`/usr/bin/log show` の述語に使う）。
    ///   増えたら、ここへ足す前に `TunnelBundle.identifier` で足りないかを考える。
    func testTheTunnelBundleIdentifierLiteralLivesInOnePlaceInSources() throws {
        let literal = "\"com.ratrun.sstpclient.tunnel\""
        var hits: [String: Int] = [:]
        var scanned = 0
        // アプリと SDK の両方の Sources を走査する（TunnelBundle.swift は SDK の SSTPCore にある）。
        var urls: [URL] = []
        for (sources, floor) in [(Self.repositoryRoot.appendingPathComponent("Sources"), 30),
                                 (try SDKLocation.root().appendingPathComponent("Sources"), 40)] {
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(
                at: sources, includingPropertiesForKeys: nil))
            let found = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            // 片側だけで床を満たさないよう、木ごとに下限を置く。
            XCTAssertGreaterThanOrEqual(found.count, floor, "\(sources.path) を走査できていない")
            urls += found
        }
        for url in urls where url.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            let count = Self.codeWithoutLineComments(text).components(separatedBy: literal).count - 1
            if count > 0 { hits[url.lastPathComponent] = count }
        }
        XCTAssertGreaterThan(scanned, 50, "Sources を走査できていない（\(scanned) ファイル）— 0 件走査を緑にしない")
        XCTAssertEqual(hits["TunnelBundle.swift"], 1,
                       "拡張の bundle ID の字面は TunnelBundle.swift にちょうど 1 つ: \(hits)")
        XCTAssertEqual(hits, ["TunnelBundle.swift": 1,
                              "ProviderFailureClassification.swift": 1,
                              "PacketTunnelProvider.swift": 1],
                       "拡張の bundle ID の字面が TunnelBundle.swift 以外に増えている"
                       + "（個別に `?? \"…\"` と書かず TunnelBundle.identifier を参照する）")
    }

    /// WP4b [監査指摘 P2]: `build-app.sh` の adhoc 除去キー一覧
    /// (`ADHOC_STRIPPED_KEYS`) と、署名後の不在検査 (`verify_ent_absent` の呼び出し)
    /// が別々にキーを列挙していると、片方だけ直して 2 つの鏡がドリフトしうる。
    /// 一覧を 1 つの配列にし、不在検査の呼び出し側がそれ（から導出した変数）を
    /// 読む形へ変えたことを固定する。
    func testAdhocStrippedKeysAreASingleArrayReadByTheAbsenceCheck() throws {
        let source = try String(
            contentsOf: Self.repositoryRoot.appendingPathComponent("scripts/build-app.sh"),
            encoding: .utf8)
        XCTAssertFalse(source.isEmpty, "build-app.sh が読めない — 0 件走査を緑にしない")

        // ── ADHOC_STRIPPED_KEYS=( ... ) ブロックを切り出す ──────────────────
        guard let arrayStart = source.range(of: "ADHOC_STRIPPED_KEYS=(\n") else {
            XCTFail("ADHOC_STRIPPED_KEYS=( ブロックが見つからない")
            return
        }
        guard let arrayEnd = source.range(
            of: "\n)", range: arrayStart.upperBound..<source.endIndex)
        else {
            XCTFail("ADHOC_STRIPPED_KEYS=( ブロックの終端 ')' が見つからない")
            return
        }
        let arrayBlock = String(source[arrayStart.upperBound..<arrayEnd.lowerBound])
        // 空振り床: ブロックを実際に切り出せていること（アンカーが変わって
        // 空文字列を比較しているだけ、を防ぐ）。
        XCTAssertGreaterThanOrEqual(arrayBlock.count, 60,
                                    "ADHOC_STRIPPED_KEYS ブロックが短すぎる（空振り）: \(arrayBlock)")

        // 4 キーが全部含まれていること（バックスラッシュ escape の有無を問わない
        // 部分文字列で確認する）。
        for needle in ["networking", "networkextension",
                       "system-extension", "install",
                       "keychain-access-groups",
                       "security", "app-sandbox"] {
            XCTAssertTrue(arrayBlock.contains(needle),
                          "ADHOC_STRIPPED_KEYS ブロックに '\(needle)' が無い")
        }
        let keyLines = arrayBlock
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        XCTAssertEqual(keyLines.count, 4,
                       "ADHOC_STRIPPED_KEYS が 4 キーでない（実際 \(keyLines.count): \(keyLines)）")

        // ── verify_ent_absent の呼び出し側に別のキー列挙が無いこと ──────────
        // 呼び出しは 1 行に収まっている（配列展開のみ）はずなので、行単位で見る。
        let callLines = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { $0.contains("verify_ent_absent \"$APP\"")
                   || $0.contains("verify_ent_absent \"$EXT_BUNDLE\"") }
        XCTAssertEqual(callLines.count, 2,
                       "verify_ent_absent(app/ext) の呼び出しが 2 箇所でない（実際 \(callLines.count)）"
                       + "（空振り: 呼び出し自体が見つからない）")
        for line in callLines {
            XCTAssertTrue(line.contains("ADHOC_STRIPPED_KEYS_PLAIN"),
                          "verify_ent_absent の呼び出しが ADHOC_STRIPPED_KEYS_PLAIN を読んでいない: \(line)")
            XCTAssertFalse(line.contains("com.apple.developer.networking.networkextension"),
                           "verify_ent_absent の呼び出しに entitlement 名が直接書かれている"
                           + "（ADHOC_STRIPPED_KEYS を読まず別に列挙している）: \(line)")
        }
    }

    // MARK: - Helpers

    private static var repositoryRoot: URL {
        SDKLocation.appRoot   // このリポジトリ（SDK のソースは SDKLocation.url で読む）
    }

    private static func plist(at relativePath: String) throws -> [String: Any] {
        let url = try SDKLocation.url(relativePath)
        let data = try Data(contentsOf: url)
        let object = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil)
        guard let dictionary = object as? [String: Any] else {
            throw NSError(domain: "ProviderClassNamePinTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "plist の最上位が辞書ではない: \(relativePath)",
            ])
        }
        return dictionary
    }

    private static func codeWithoutLineComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let range = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<range.lowerBound])
            }
            .joined(separator: "\n")
    }
}
