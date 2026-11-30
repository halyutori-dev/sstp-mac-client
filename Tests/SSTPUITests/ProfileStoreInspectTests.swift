// ProfileStoreInspectTests.swift — `--profile-store-inspect` が**形だけ**を出す
// ことの pin（V3 WP-B 決定 4・5）。
//
// ★ なぜ整形を純粋関数に切り出すのか: この診断は署名済みアプリの中でしか意味が
//   ない（App Group コンテナとキーチェーンは TCC / entitlement 越し）。実行そのものは
//   `swift test` で測れないので、**出力の作り方**だけを I/O から切り離し、合成の
//   `ProfileSet` を流して「値が出ていない」ことを実際に確かめる。
//
// ★ このファイルは `scanLegacyLoginKeychain()` を**呼ばない**。呼ぶと利用者の
//   実キーチェーン項目に触れる（V3-COMMON の禁止）。旧項目の検出は署名済み
//   アプリの中で利用者が実行する面で、ここでは整形だけを固定する。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
import SSTPMacIdentity

final class ProfileStoreInspectTests: XCTestCase {

    /// 混入したら一目で分かる合成値。**本番の値ではない。**
    private static let sentinels = ["synthetic-name-alpha", "synthetic-host-alpha.invalid",
                                    "synthetic-user-alpha", "synthetic-name-beta",
                                    "synthetic-host-beta.invalid", "synthetic-user-beta"]

    /// 旧形式 1 件 + 新形式 1 件。**保存 → 復元を通す**（診断が読むのは
    /// 復元後の集合なので、新形式は `username` が空になっている）。
    private static func decodedSet() throws -> ProfileSet {
        var set = ProfileSet()
        try set.upsert(try ConnectionProfile.make(name: "synthetic-name-alpha",
                                                   host: "synthetic-host-alpha.invalid",
                                                   port: 8443, sni: "",
                                                   username: "synthetic-user-alpha"))
        try set.upsert(try ConnectionProfile.make(name: "synthetic-name-beta",
                                                   host: "synthetic-host-beta.invalid",
                                                   port: 443, sni: "",
                                                   username: "synthetic-user-beta",
                                                   credentialID: UUID()))
        return try ProfileSet.decode(set.encoded())
    }

    // MARK: - 1. 出す内容（件数・真偽値・status だけ）

    func testTheReportStatesTheShapeOfEveryProfile() throws {
        let set = try Self.decodedSet()
        let text = ProfileStoreInspect.report(
            read: .ok(byteCount: 1234),
            decode: .decoded(set, dropped: 0),
            legacy: .present(uuidAccounts: 0, otherAccounts: 1))

        XCTAssertTrue(text.contains("read: ok bytes=1234"), text)
        XCTAssertTrue(text.contains("decode: ok dropped=0"), text)
        XCTAssertTrue(text.contains("count: 2"), text)
        XCTAssertTrue(text.contains("selected: present"), text)
        XCTAssertTrue(text.contains("needs-migration: 1"), text)
        XCTAssertTrue(
            text.contains("profile[0]: hasUsername=true hasCredentialID=false selected=true"),
            text)
        XCTAssertTrue(
            text.contains("profile[1]: hasUsername=false hasCredentialID=true selected=false"),
            text)
        XCTAssertTrue(
            text.contains("legacy-login-keychain: present uuid-accounts=0 other-accounts=1"),
            text)
    }

    /// 「読めなかった」と「無い」を出力でも区別する（区別しないと、診断を見ても
    /// 上書き事故の条件だったのかが分からない）。
    func testTheReportDistinguishesAbsentFromUnreadable() {
        let absent = ProfileStoreInspect.report(read: .absent, decode: .notAttempted,
                                                 legacy: .absent)
        XCTAssertTrue(absent.contains("read: absent"), absent)
        XCTAssertTrue(absent.contains("decode: not-attempted"), absent)
        XCTAssertTrue(absent.contains("legacy-login-keychain: absent"), absent)

        let unreadable = ProfileStoreInspect.report(read: .failed(code: 257),
                                                     decode: .notAttempted,
                                                     legacy: .unavailable(status: -25300))
        XCTAssertTrue(unreadable.contains("read: error code=257"), unreadable)
        XCTAssertTrue(unreadable.contains("legacy-login-keychain: unavailable status=-25300"),
                      unreadable)
        XCTAssertFalse(unreadable.contains("read: absent"),
                       "読めなかったのに「無い」と出している")

        // ★ self-audit 指摘: コンテナ不能は NSError code 0 に潰さず名前で出す。
        let noContainer = ProfileStoreInspect.report(read: .containerUnavailable,
                                                      decode: .notAttempted,
                                                      legacy: .absent)
        XCTAssertTrue(noContainer.contains("read: error container-unavailable"), noContainer)
        XCTAssertFalse(noContainer.contains("code=0"), "コンテナ不能が code=0（エラー無しに見える）で出ている")
        XCTAssertFalse(noContainer.contains("read: absent"), noContainer)
    }

    /// 保存全体が壊れているときはプロファイル行を出さない（出せる事実が無い）。
    func testAFailedDecodeReportsNoProfileLines() {
        let text = ProfileStoreInspect.report(read: .ok(byteCount: 10), decode: .failed,
                                               legacy: .absent)
        XCTAssertTrue(text.contains("decode: failed"), text)
        XCTAssertFalse(text.contains("profile["), "復元できていないのに行を出している")
        XCTAssertFalse(text.contains("count:"), "復元できていないのに件数を出している")
    }

    /// 落とした件数は出す（dropCount > 0 は read-only の条件）。
    func testTheReportCarriesTheDropCount() throws {
        let set = try Self.decodedSet()
        let text = ProfileStoreInspect.report(read: .ok(byteCount: 99),
                                               decode: .decoded(set, dropped: 3),
                                               legacy: .absent)
        XCTAssertTrue(text.contains("decode: ok dropped=3"), text)
    }

    func testTheReportSaysWhenNothingIsSelected() throws {
        var set = try Self.decodedSet()
        set.selectedID = nil
        let text = ProfileStoreInspect.report(read: .ok(byteCount: 1),
                                               decode: .decoded(set, dropped: 0),
                                               legacy: .absent)
        XCTAssertTrue(text.contains("selected: absent"), text)
    }

    // MARK: - 2. 値は出さない（合成値を流して実際に確かめる）

    func testNoProfileValueEverReachesTheReport() throws {
        let set = try Self.decodedSet()
        let text = ProfileStoreInspect.report(read: .ok(byteCount: 1234),
                                               decode: .decoded(set, dropped: 0),
                                               legacy: .present(uuidAccounts: 1,
                                                                otherAccounts: 2))
        // 観測床: 合成値が実際にこの集合へ入っていること（入っていなければ
        // 「出ていない」は空振りになる）。
        XCTAssertTrue(set.profiles.contains { $0.name == "synthetic-name-alpha" },
                      "合成値が集合に入っていない（検出器が使えない）")
        XCTAssertTrue(set.profiles.contains { $0.username == "synthetic-user-alpha" },
                      "旧形式の平文 username が集合に入っていない（検出器が使えない）")

        for sentinel in Self.sentinels {
            XCTAssertFalse(text.contains(sentinel), "診断の出力に値が出ている: \(sentinel)")
        }
        // 識別子も出さない（要らない情報は出さないのが既定）。
        for profile in set.profiles {
            XCTAssertFalse(text.contains(profile.id.uuidString), "プロファイル id が出ている")
            if let credentialID = profile.credentialID {
                XCTAssertFalse(text.contains(credentialID.uuidString), "参照 ID が出ている")
            }
        }
        XCTAssertFalse(text.contains("8443"), "ポートが出ている")
    }

    // MARK: - 3. ソース走査（値の面に触れていない・書き込まない）

    private static func inspectSource() throws -> ContractSource.SwiftFile {
        let file = try ContractSource.swiftFiles(under: "Sources/SSTPApp")
            .first { $0.relativePath.hasSuffix("/ProfileStoreInspect.swift") }
        let unwrapped = try XCTUnwrap(file, "診断の実装を読めていない（pin が空振りする）")
        XCTAssertTrue(unwrapped.code.contains("enum ProfileStoreInspect"),
                      "走査対象が本物でない")
        return unwrapped
    }

    func testTheInspectSourceNeverTouchesAValueBearingField() throws {
        let code = try Self.inspectSource().code
        for forbidden in ["destinationLabel", "authLabel", ".name", ".host", ".sni", ".port"]
            where code.contains(forbidden) {
            XCTFail("診断が値の面に触れている: \(forbidden)")
        }
        // `username` は**空かどうか**だけを見る（値そのものは読まない）。
        var searchStart = code.startIndex
        var usernameUses = 0
        while let found = code.range(of: ".username", range: searchStart..<code.endIndex) {
            usernameUses += 1
            XCTAssertTrue(code[found.upperBound...].hasPrefix(".isEmpty"),
                          "username を真偽値以外の形で使っている")
            searchStart = found.upperBound
        }
        XCTAssertEqual(usernameUses, 1, "観測床: username の判定が 1 箇所ではない")

        // 検出力の自己確認: 合成入力が実際に一致すること。
        XCTAssertTrue("lines.append(\"name=\\(profile.name)\")".contains(".name"),
                      "検査語が合成入力に一致しない（空振り）")
    }

    /// 診断は**書かない**。保存経路を一切通さないことを構造で固定する
    /// （フラグではなく、呼べる関数が存在しないことで担保する）。
    func testTheInspectSourceCannotWriteAnything() throws {
        let code = try Self.inspectSource().code
        for forbidden in ["write(", "ProfileStoreObject(", ".save(", "persist("]
            where code.contains(forbidden) {
            XCTFail("診断が保存経路に触れている: \(forbidden)")
        }
    }

    /// 旧キーチェーンの検出は「どちらのキーチェーンを見たか」を明示し、
    /// **値を取り出さない**。
    func testTheLegacyScanIsExplicitAboutTheKeychainAndTakesNoSecret() throws {
        let code = try Self.inspectSource().code
        XCTAssertTrue(code.contains("kSecUseDataProtectionKeychain as String: false"),
                      "旧（ファイル型）キーチェーン側を明示していない")
        XCTAssertTrue(code.contains("kSecReturnAttributes as String: true"),
                      "属性だけを取る形になっていない")
        for forbidden in ["kSecReturnData", "kSecValueData", "SecItemDelete", "SecItemAdd",
                          "SecItemUpdate"] where code.contains(forbidden) {
            XCTFail("検出だけのはずの経路が値または変更に触れている: \(forbidden)")
        }
        XCTAssertTrue(code.contains("KeychainCredentialStore.service"),
                      "service 文字列を独自に持っている（単一の正から取っていない）")
    }

    // MARK: - 4. 起動引数（出荷版に残る入口）

    func testMainSwiftDispatchesTheInspectFlagInTheShippingPath() throws {
        let main = try ContractSource.text(of: "Sources/SSTPApp/main.swift")
        XCTAssertTrue(
            main.contains("commandLineArguments.count == 2"
                          + " && commandLineArguments[1] == \"--profile-store-inspect\""),
            "--verify-symbols と同じ argv 形式（argc==2・値を取らない）で受けていない")

        let dispatch = try XCTUnwrap(main.range(of: "ProfileStoreInspect.run()"),
                                     "診断を呼んでいない")
        let gate = try XCTUnwrap(main.range(of: "#if SSTP_PROBES"),
                                 "probe ゲートを読めていない（pin が空振りする）")
        XCTAssertLessThan(dispatch.upperBound, gate.lowerBound,
                          "出荷版に残す診断入口が probe ゲートの内側にある")
    }
}
