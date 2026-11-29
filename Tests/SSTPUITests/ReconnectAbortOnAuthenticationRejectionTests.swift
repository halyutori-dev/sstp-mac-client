// ReconnectAbortOnAuthenticationRejectionTests.swift — V3 WP-C2 赤テスト。
//
// 691（認証拒否）を受けたら、自動再接続は試行回数を残していても即座に止める
// べきである。判定は `SessionCoordinator.shouldAbortReconnect(code:)` という
// 純粋関数に切り出す — これは NetworkExtension を触らないので実際に unit test
// できる（`shouldOpenCredentialSheet` と同じ流儀）。
//
// 配線（`syncFromTunnel` の 691 判定の位置・停止処理が開く接続先と順序）は、偽の NE を
// 注入した `SessionCoordinatorBehaviorTests` が出力で固定する（計画 B WP12 でソース走査の
// pin を引退）。

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore

final class ReconnectAbortOnAuthenticationRejectionTests: XCTestCase {

    // MARK: - 1. `shouldAbortReconnect` の純粋な判定

    func testAuthenticationRejectedAborts() {
        XCTAssertTrue(SessionCoordinator.shouldAbortReconnect(code: .authenticationRejected))
    }

    func testNilCodeDoesNotAbort() {
        XCTAssertFalse(SessionCoordinator.shouldAbortReconnect(code: nil),
                       "理由が取れない（nil）なら従来どおり回数で有界であるべき")
    }

    func testOtherCodesDoNotAbort() {
        for code in ProviderFailureCode.allCases where code != .authenticationRejected {
            XCTAssertFalse(SessionCoordinator.shouldAbortReconnect(code: code),
                           "691 以外の code (\(code)) で誤って停止している")
        }
    }

    // MARK: - 2. `ReconnectPolicy.forceGiveUpForAuthenticationRejection` との整合

    /// `shouldAbortReconnect` が true を返す場面では、ポリシー側も
    /// 「回数を残していても諦める」新メソッドを持っていること
    /// （`ReconnectPolicyTests` が算術そのものは固定する。ここでは
    ///   「呼び出し側が両方揃えて使う」ことをソース走査で確認する）。
    func testSessionCoordinatorCallsForceGiveUpWhenAborting() throws {
        let src = try ContractSource.text(of: "Sources/SSTPApp/SessionCoordinator.swift")
        let code = Self.stripComments(src)
        XCTAssertTrue(code.contains("forceGiveUpForAuthenticationRejection()"),
                      "認証拒否の停止が ReconnectPolicy 側の休眠へ倒れていない")
    }

    // MARK: - helpers

    private static func stripComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
    }
}
