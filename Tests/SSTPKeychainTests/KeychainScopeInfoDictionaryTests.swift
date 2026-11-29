// KeychainScopeInfoDictionaryTests.swift — appex の Info.plist から keychain の scope を作る（SDK 計画 §6.2）。
//
// ★ provider は継承させない（async 版の override で lifecycle を迂回できるため。監査 round 2）。
//   代わりにホストの appex の**署名済み Info.plist** に access group と service を書き、
//   provider がそこから読む。アプリ側（SSTPEnvironment）も同じキー名を使う。
// ★ キーが無い・空・型違いは nil（fail-closed）。呼び出し側が「既存 macOS 配布物の既定」へ
//   倒すかどうかを明示的に選ぶ。

import XCTest
@testable import SSTPKeychain

final class KeychainScopeInfoDictionaryTests: XCTestCase {

    func testBothKeysProduceADataProtectionScope() throws {
        let scope = try XCTUnwrap(KeychainScope(infoDictionary: [
            KeychainScope.infoAccessGroupKey: "TEST.sdk.group",
            KeychainScope.infoServiceKey: "test.sdk.credential",
        ]))
        XCTAssertEqual(scope.accessGroup, "TEST.sdk.group")
        XCTAssertEqual(scope.service, "test.sdk.credential")
        XCTAssertFalse(scope.usesTemporaryKeychain)
    }

    func testMissingEmptyOrWrongTypedKeysYieldNil() {
        XCTAssertNil(KeychainScope(infoDictionary: nil))
        XCTAssertNil(KeychainScope(infoDictionary: [:]))
        XCTAssertNil(KeychainScope(infoDictionary: [KeychainScope.infoAccessGroupKey: "TEST.g"]))
        XCTAssertNil(KeychainScope(infoDictionary: [KeychainScope.infoAccessGroupKey: "TEST.g",
                                                    KeychainScope.infoServiceKey: ""]))
        XCTAssertNil(KeychainScope(infoDictionary: [KeychainScope.infoAccessGroupKey: 1,
                                                    KeychainScope.infoServiceKey: "s"]))
        // Xcode のビルド設定が展開されずに残った値（$(…)）は識別子ではない。
        XCTAssertNil(KeychainScope(infoDictionary: [KeychainScope.infoAccessGroupKey: "$(AppIdentifierPrefix)x",
                                                    KeychainScope.infoServiceKey: "s"]))
    }

    func testKeyNamesArePinned() {
        XCTAssertEqual(KeychainScope.infoAccessGroupKey, "SSTPKeychainAccessGroup")
        XCTAssertEqual(KeychainScope.infoServiceKey, "SSTPKeychainService")
    }

    func testErrorCaseNamesCarryNoValues() {
        XCTAssertEqual(KeychainCredentialError.notFound.caseName, "notFound")
        XCTAssertEqual(KeychainCredentialError.usernameMismatch(expectedLength: 5, foundLength: 3).caseName,
                       "usernameMismatch")
        XCTAssertEqual(KeychainCredentialError.status(-25300, operation: "SecItemCopyMatching").caseName,
                       "status(-25300,SecItemCopyMatching)")
    }

    /// provider の scope の決め方: 両キーとも**無い**ときだけ既定（macOS の既存配布物）へ倒す。
    /// 片方だけ・空・型違い・未展開は誤設定なので nil（接続しない。noKeychainScope と報告できる）。
    func testProviderScopeFallsBackOnlyWhenBothKeysAreAbsent() {
        let legacy = KeychainScope(accessGroup: "TEST.legacy", service: "test.legacy")
        XCTAssertEqual(KeychainScope.forProvider(infoDictionary: [:], legacy: legacy)?.service, "test.legacy")
        XCTAssertEqual(KeychainScope.forProvider(infoDictionary: nil, legacy: legacy)?.service, "test.legacy")
        XCTAssertNil(KeychainScope.forProvider(infoDictionary: [:], legacy: nil), "既定が無い OS で倒れた")
        for broken: [String: Any] in [[KeychainScope.infoAccessGroupKey: "TEST.g"],
                                      [KeychainScope.infoServiceKey: "s"],
                                      [KeychainScope.infoAccessGroupKey: "", KeychainScope.infoServiceKey: "s"],
                                      [KeychainScope.infoAccessGroupKey: "$(X)g", KeychainScope.infoServiceKey: "s"],
                                      [KeychainScope.infoAccessGroupKey: 3, KeychainScope.infoServiceKey: "s"]] {
            XCTAssertNil(KeychainScope.forProvider(infoDictionary: broken, legacy: legacy), "\(broken)")
        }
        XCTAssertEqual(KeychainScope.forProvider(infoDictionary: [KeychainScope.infoAccessGroupKey: "TEST.g",
                                                                  KeychainScope.infoServiceKey: "s"],
                                                 legacy: legacy)?.accessGroup, "TEST.g")
    }
}
