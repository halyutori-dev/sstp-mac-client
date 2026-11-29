// CredentialStrategyTests.swift — 資格情報経路の選択が fail-closed であること。

import Foundation
import XCTest
@testable import SSTPCore

final class CredentialStrategyTests: XCTestCase {

    func testProductionStrategiesExcludeLegacySystemKeychain() {
        XCTAssertEqual(CredentialStrategy.availableCases, [.rootFile, .keychainReference])
        XCTAssertEqual(CredentialStrategy.allCases.count, 4) // legacy decode sentinel remains
        for s in CredentialStrategy.availableCases {
            XCTAssertEqual(CredentialStrategy(rawValue: s.rawValue), s)
            XCTAssertFalse(s.displayName.isEmpty)
        }
    }

    /// ★ 未知の値は**漏れる側へ倒してはならない**。
    ///   設定の綴り間違いが「全ユーザーから読める経路」へ倒れると、
    ///   タイプミスが静かに秘密を露出させる。
    func testUnknownValuesFallClosedNotToTheLeakyPath() {
        for raw in ["", "systemkeychain", "SYSTEM-KEYCHAIN", "root_file",
                    "app supplied", "nonsense", "0"] {
            let got = CredentialStrategy.from(configuration: [
                CredentialStrategy.configurationKey: raw,
            ])
            XCTAssertNotEqual(got, .systemKeychain,
                              "未知の値 \(raw.debugDescription) が漏れる経路へ倒れた")
            XCTAssertTrue(got.closesCrossUserBoundary,
                          "未知の値 \(raw.debugDescription) が境界を閉じない経路へ倒れた")
        }
        // キーが無い場合も同じ。
        let missing = CredentialStrategy.from(configuration: [:])
        XCTAssertNotEqual(missing, .systemKeychain)
        XCTAssertTrue(missing.closesCrossUserBoundary)
        // 型違い（String でない）も同じ。
        let wrongType = CredentialStrategy.from(configuration: [
            CredentialStrategy.configurationKey: 42,
        ])
        XCTAssertNotEqual(wrongType, .systemKeychain)
    }

    /// 正しい値は素直に通ること（逆方向の観測床。これが無いと「常に fallback」でも上が緑）。
    func testExplicitValuesAreHonoured() {
        for s in CredentialStrategy.availableCases {
            let got = CredentialStrategy.from(configuration: [
                CredentialStrategy.configurationKey: s.rawValue,
            ])
            XCTAssertEqual(got, s, "明示した経路が通らない: \(s.rawValue)")
        }
        // Legacy system-keychain values explicitly migrate to safe fallback.
        XCTAssertEqual(CredentialStrategy.from(configuration: [
            CredentialStrategy.configurationKey: "system-keychain",
        ]), .rootFile)
        XCTAssertEqual(CredentialStrategy.from(configuration: [
            CredentialStrategy.configurationKey: "app-supplied",
        ]), .rootFile)

        // keychain-reference は明示扱いで、wasExplicit == true になること。
        let resolution = CredentialStrategy.resolve(configuration: [
            CredentialStrategy.configurationKey: "keychain-reference",
        ])
        XCTAssertEqual(resolution.strategy, .keychainReference)
        XCTAssertTrue(resolution.wasExplicit, "keychain-reference が fallback 扱いになっている")
    }

    /// ★ `origin` が「設定にあった」と「壊れていて倒れた」を区別すること。
    ///
    ///   ログに `root-file` とだけ出ると、設定がそうだったのか、設定が壊れて
    ///   倒れたのかが分からない。比較の記録としては別の事実なので分ける。
    func testResolutionDistinguishesExplicitFromFallback() {
        for s in CredentialStrategy.availableCases {
            let r = CredentialStrategy.resolve(configuration: [
                CredentialStrategy.configurationKey: s.rawValue,
            ])
            XCTAssertEqual(r.strategy, s)
            XCTAssertTrue(r.wasExplicit, "明示した値が fallback 扱いになっている")
            XCTAssertEqual(r.origin, "explicit")
        }
        let legacy = CredentialStrategy.resolve(configuration: [
            CredentialStrategy.configurationKey: "system-keychain",
        ])
        XCTAssertEqual(legacy.strategy, .rootFile)
        XCTAssertFalse(legacy.wasExplicit)
        let retired = CredentialStrategy.resolve(configuration: [
            CredentialStrategy.configurationKey: "app-supplied",
        ])
        XCTAssertEqual(retired.strategy, .rootFile)
        XCTAssertFalse(retired.wasExplicit)
        for bad in ["", "nonsense", "SYSTEM-KEYCHAIN"] {
            let r = CredentialStrategy.resolve(configuration: [
                CredentialStrategy.configurationKey: bad,
            ])
            XCTAssertFalse(r.wasExplicit, "未知の値が explicit 扱いになっている: \(bad)")
            XCTAssertEqual(r.origin, "fallback")
            XCTAssertTrue(r.strategy.closesCrossUserBoundary,
                          "fallback が漏れる経路へ倒れた")
        }
        // キー無しも fallback。
        let missing = CredentialStrategy.resolve(configuration: [:])
        XCTAssertFalse(missing.wasExplicit)
        XCTAssertEqual(missing.origin, "fallback")
    }

    /// M1 の実測結果を型に固定する。System キーチェーンは境界を閉じない。
    func testTheMeasuredFactAboutTheSystemKeychainIsEncodedInTheType() {
        XCTAssertFalse(CredentialStrategy.systemKeychain.closesCrossUserBoundary,
                       "M1 = READABLE の実測と型が食い違っている")
        XCTAssertTrue(CredentialStrategy.rootFile.closesCrossUserBoundary)
        XCTAssertTrue(CredentialStrategy.appSupplied.closesCrossUserBoundary)
        XCTAssertTrue(CredentialStrategy.keychainReference.closesCrossUserBoundary,
                      "login キーチェーンは OS ユーザー単位なので境界を閉じるはず")
        // ログイン不在での成立可否（案の選択に効く事実）。
        XCTAssertTrue(CredentialStrategy.rootFile.worksWithoutLoggedInUser)
        XCTAssertFalse(CredentialStrategy.appSupplied.worksWithoutLoggedInUser)
        XCTAssertFalse(CredentialStrategy.keychainReference.worksWithoutLoggedInUser,
                       "login キーチェーンはログイン中のユーザーの区画にしかない")
    }
}
