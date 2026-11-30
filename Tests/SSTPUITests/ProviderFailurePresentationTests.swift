// ProviderFailurePresentationTests.swift — V3 WP-C 赤テスト。
//
// `ProviderFailurePresentation` は `TunnelController.pollOnce` が
// `fetchLastDisconnectError` から受け取る NSError を画面文言へ写す純粋関数。
// **userInfo の値は一切読まない** — 拡張がそこへ何を詰めても（合成の
// username を入れても）出力に現れないことを直接 pin する。

import Foundation
import XCTest
@testable import SSTPApp
import SSTPCore
import SSTPMacIdentity

final class ProviderFailurePresentationTests: XCTestCase {

    private static let ownDomain = ProviderFailureDomain.name(providerBundleIdentifier: TunnelBundle.identifier)

    // MARK: - 自 domain の各 code

    func testEachKnownOwnDomainCodeProducesNonNilText() {
        for code in ProviderFailureCode.allCases {
            let error = NSError(domain: Self.ownDomain, code: code.rawValue)
            XCTAssertNotNil(ProviderFailurePresentation.text(for: error),
                           "code=\(code) が nil になっている")
            XCTAssertEqual(ProviderFailurePresentation.code(for: error), code)
        }
    }

    func testAuthenticationRejectedTextMatchesThePlannedWording() {
        let error = NSError(domain: Self.ownDomain,
                            code: ProviderFailureCode.authenticationRejected.rawValue)
        XCTAssertEqual(ProviderFailurePresentation.text(for: error),
            "認証が拒否されました（サーバーがユーザーIDまたはパスワードを受け付けませんでした。コード 691）。"
            + "接続先を編集してパスワードを再入力してください。")
    }

    // MARK: - 他 domain + underlying に自 domain

    func testOtherDomainWithOwnDomainUnderlyingUsesTheUnderlyingCode() {
        let underlying = NSError(domain: Self.ownDomain,
                                 code: ProviderFailureCode.authenticationRejected.rawValue)
        let wrapper = NSError(domain: "NEVPNErrorDomain", code: 1,
                              userInfo: [NSUnderlyingErrorKey: underlying])
        XCTAssertEqual(ProviderFailurePresentation.code(for: wrapper), .authenticationRejected)
        XCTAssertEqual(ProviderFailurePresentation.text(for: wrapper),
                       ProviderFailurePresentation.text(for: underlying))
    }

    // MARK: - 未知 code → nil

    func testUnknownCodeInOwnDomainReturnsNil() {
        let error = NSError(domain: Self.ownDomain, code: 999_999)
        XCTAssertNil(ProviderFailurePresentation.text(for: error))
        XCTAssertNil(ProviderFailurePresentation.code(for: error))
    }

    func testUnrelatedDomainWithoutUnderlyingReturnsNil() {
        let error = NSError(domain: "NEVPNErrorDomain", code: 1)
        XCTAssertNil(ProviderFailurePresentation.text(for: error))
        XCTAssertNil(ProviderFailurePresentation.code(for: error))
    }

    func testUnrelatedDomainWithUnrelatedUnderlyingReturnsNil() {
        let underlying = NSError(domain: "NEVPNErrorDomain", code: 2)
        let wrapper = NSError(domain: "NEVPNErrorDomain", code: 1,
                              userInfo: [NSUnderlyingErrorKey: underlying])
        XCTAssertNil(ProviderFailurePresentation.text(for: wrapper))
    }

    // MARK: - userInfo に合成の username を入れても出力に現れない

    func testSyntheticUsernameInUserInfoNeverAppearsInOutput() {
        let syntheticUsername = "totally-not-a-real-user-9f3c"
        let error = NSError(domain: Self.ownDomain,
                            code: ProviderFailureCode.credentialUnavailable.rawValue,
                            userInfo: ["lane": "keychainReference",
                                       "detail": "usernameMismatch",
                                       "username": syntheticUsername,
                                       NSLocalizedDescriptionKey: syntheticUsername])
        let text = ProviderFailurePresentation.text(for: error)
        XCTAssertNotNil(text)
        XCTAssertFalse(text!.contains(syntheticUsername),
                       "userInfo の任意文字列がそのまま画面文言に出ている")
    }

    func testSyntheticUsernameInUnderlyingUserInfoNeverAppearsInOutput() {
        let syntheticUsername = "totally-not-a-real-user-9f3c"
        let underlying = NSError(domain: Self.ownDomain,
                                 code: ProviderFailureCode.session.rawValue,
                                 userInfo: [NSLocalizedDescriptionKey: syntheticUsername])
        let wrapper = NSError(domain: "NEVPNErrorDomain", code: 1,
                              userInfo: [NSUnderlyingErrorKey: underlying,
                                         "username": syntheticUsername])
        let text = ProviderFailurePresentation.text(for: wrapper)
        XCTAssertNotNil(text)
        XCTAssertFalse(text!.contains(syntheticUsername))
    }
}
