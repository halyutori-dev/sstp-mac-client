import XCTest
@testable import SSTPCore

private struct ClearingAuthenticator: Authenticator, SensitiveStateClearable {
    var cleared = false
    let pppProtocol: PPPProtocol = .chap

    mutating func start() throws(AuthFailure) -> AuthStep? {
        cleared ? nil : .ignore
    }

    mutating func receive(_ payload: [UInt8]) throws(AuthFailure) -> AuthStep {
        .ignore
    }

    mutating func clearSensitiveState() {
        cleared = true
    }
}

private struct SuccessAuthenticator: Authenticator, SensitiveStateClearable {
    let pppProtocol: PPPProtocol = .chap
    var cleared = false

    mutating func start() throws(AuthFailure) -> AuthStep? { nil }

    mutating func receive(_ payload: [UInt8]) throws(AuthFailure) -> AuthStep {
        .succeeded(AuthSuccess(mppeKeys: MPPEKeyPair(
            sendKey: Array(repeating: 0xA5, count: 16),
            recvKey: Array(repeating: 0x5A, count: 16))))
    }

    mutating func clearSensitiveState() { cleared = true }
}

final class SensitiveStateTests: XCTestCase {
    func testNTHashCanEraseItsLocalDerivedCopy() {
        var hash = NTHash(Array(repeating: 0xA5, count: 16))
        hash.zeroize()
        XCTAssertEqual(hash.bytes, Array(repeating: 0, count: 16))
    }

    func testMPPEKeyPairCanEraseItsLocalDerivedCopy() {
        var keys = MPPEKeyPair(sendKey: Array(repeating: 0xA5, count: 16),
                               recvKey: Array(repeating: 0x5A, count: 16))
        keys.zeroize()
        XCTAssertEqual(keys.sendKey, Array(repeating: 0, count: 16))
        XCTAssertEqual(keys.recvKey, Array(repeating: 0, count: 16))
    }

    func testAuthSessionInvokesAuthenticatorSensitiveStateHook() throws {
        var session = AuthSession(ClearingAuthenticator())
        session.clearSensitiveState()
        XCTAssertNil(try session.start())
    }

    func testAuthSessionClearsSuccessfulMPPEStateCopy() throws {
        var session = AuthSession(SuccessAuthenticator())
        _ = try session.start()
        _ = try session.receive([0])
        session.clearSensitiveState()
        guard case .succeeded(let success) = session.state,
              let keys = success.mppeKeys else {
            return XCTFail("successful authentication state disappeared")
        }
        XCTAssertEqual(keys.sendKey, Array(repeating: 0, count: 16))
        XCTAssertEqual(keys.recvKey, Array(repeating: 0, count: 16))
    }
}
