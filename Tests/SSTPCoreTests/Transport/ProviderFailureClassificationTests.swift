// ProviderFailureClassificationTests.swift — V3 WP-C 赤テスト。
//
// `ProviderFailureCode` / `ProviderFailureDomain` は拡張（SSTPTunnelKit）と
// アプリ（SSTPApp）の両方が読む契約なので、この 1 箇所（SSTPCore）に置く。
// 691 の判定（`SSTPSessionFailure.msChapError` を見る）と、691 以外を 691 と
// 偽らないことの pin は `Tests/SSTPTunnelTests/ProviderFailureNSErrorTests.swift`。

import Foundation
import XCTest
@testable import SSTPCore

final class ProviderFailureClassificationTests: XCTestCase {

    // MARK: - 契約の rawValue（一度出荷したら変えない）

    func testCodeRawValuesAreStable() {
        XCTAssertEqual(ProviderFailureCode.authenticationRejected.rawValue, 691)
        XCTAssertEqual(ProviderFailureCode.badConfiguration.rawValue, 1)
        XCTAssertEqual(ProviderFailureCode.tls.rawValue, 2)
        XCTAssertEqual(ProviderFailureCode.credentialUnavailable.rawValue, 3)
        XCTAssertEqual(ProviderFailureCode.session.rawValue, 4)
        XCTAssertEqual(ProviderFailureCode.peerDisconnected.rawValue, 5)
        XCTAssertEqual(ProviderFailureCode.diagnosticOnly.rawValue, 6)
    }

    func testDomainIsTheTunnelSubsystemString() {
        XCTAssertEqual(ProviderFailureDomain.name, "com.ratrun.sstpclient.tunnel")
    }

    // MARK: - `.auth` 段の 691 の診断文字列

    /// `SSTPSessionDriver.short(_:)` が 691 のときに作る診断文字列
    /// （`String(describing: AuthFailure.badCredentials(msChapError: 691))`）。
    /// 分類には使わない（unified log の `失敗理由:` に出る字面の記録）。
    func testObservationFloorMatchesTheActualDriverStringRepresentation() {
        let reason = SSTPLadder.sanitize(String(describing:
            AuthFailure.badCredentials(msChapError: 691)))
        XCTAssertEqual(reason, "badCredentials(msChapError: Optional(691))")
    }
}
