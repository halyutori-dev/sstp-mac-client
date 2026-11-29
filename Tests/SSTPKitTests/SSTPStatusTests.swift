// SSTPStatusTests.swift — NEVPNStatus から SDK の状態への写像。
//
// ★ 未知の値（将来の OS が足すもの）は「接続済み」に倒さない（fail-closed）。

import NetworkExtension
import XCTest
@testable import SSTPKit

final class SSTPStatusTests: XCTestCase {

    func testEveryKnownStatusMaps() {
        XCTAssertEqual(SSTPStatus(.invalid), .invalid)
        XCTAssertEqual(SSTPStatus(.disconnected), .disconnected)
        XCTAssertEqual(SSTPStatus(.connecting), .connecting)
        XCTAssertEqual(SSTPStatus(.connected), .connected)
        XCTAssertEqual(SSTPStatus(.reasserting), .reasserting)
        XCTAssertEqual(SSTPStatus(.disconnecting), .disconnecting)
    }

    func testUnknownStatusIsNotConnected() {
        let unknown = NEVPNStatus(rawValue: 999)
        XCTAssertNotNil(unknown)
        XCTAssertEqual(SSTPStatus(unknown!), .invalid)
        XCTAssertFalse(SSTPStatus(unknown!).isActive)
    }

    func testOnlyConnectingConnectedAndReassertingAreActive() {
        XCTAssertEqual([SSTPStatus.invalid, .disconnected, .connecting, .connected, .reasserting, .disconnecting]
                        .filter(\.isActive), [.connecting, .connected, .reasserting])
    }
}
