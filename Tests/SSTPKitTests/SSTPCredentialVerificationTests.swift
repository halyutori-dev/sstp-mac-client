// SSTPCredentialVerificationTests.swift — 保存前に、構成の username と keychain 項目の username を照合する。
//
// ★ 監査 round 2: パスワードを alice で保存した後に構成の username だけを bob に変えて保存すると、
//   provider は keychain の alice で認証し、画面は bob と表示していた。保存時に照合して拒否する。
// ★ 一時キーチェーン（macOS のテスト専用）だけを使う。

#if os(macOS)  // 一時キーチェーン（SecKeychain）は macOS にしか無い
import Foundation
import XCTest
import SSTPTestSupport
import SSTPKeychain
@testable import SSTPKit

final class SSTPCredentialVerificationTests: XCTestCase {

    private var temporary: [TemporaryKeychain] = []
    override func tearDown() { temporary.forEach { $0.remove() }; temporary = []; super.tearDown() }

    private func scope() throws -> KeychainScope {
        let kc = try TemporaryKeychain()
        temporary.append(kc)
        return KeychainScope(keychain: kc.keychain, accessGroup: nil, service: "test.sdk.credential")
    }

    private func configuration(username: String) -> SSTPConfiguration {
        SSTPConfiguration(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000CC")!,
                          displayName: "T", host: "vpn.example.test", username: username)
    }

    func testAMatchingUsernameYieldsTheReference() throws {
        let scope = try scope()
        var secret = Array("synthetic-pw-DO-NOT-LEAK".utf8)
        let stored = try SSTPCredentialStore.store(&secret, for: configuration(username: "alice"), scope: scope)
        XCTAssertEqual(secret, Array(repeating: 0, count: secret.count), "呼び出し側のバッファを消していない")
        let ref = try SSTPCredentialStore.verifiedReference(for: configuration(username: "alice"), scope: scope)
        XCTAssertEqual(ref, stored)
    }

    func testAChangedUsernameIsRefusedUntilThePasswordIsStoredAgain() throws {
        let scope = try scope()
        var secret = Array("synthetic-pw-DO-NOT-LEAK".utf8)
        _ = try SSTPCredentialStore.store(&secret, for: configuration(username: "alice"), scope: scope)
        XCTAssertThrowsError(try SSTPCredentialStore.verifiedReference(for: configuration(username: "bob"),
                                                                       scope: scope)) {
            XCTAssertEqual($0 as? SSTPManagerError, .credentialUsernameMismatch)
        }
    }

    func testAMissingPasswordIsReportedAsSuch() throws {
        XCTAssertThrowsError(try SSTPCredentialStore.verifiedReference(for: configuration(username: "alice"),
                                                                       scope: try scope())) {
            XCTAssertEqual($0 as? SSTPManagerError, .passwordNotStored)
        }
    }

    func testTheBufferIsZeroedEvenWhenStoringFails() throws {
        var secret = Array("synthetic-pw".utf8)
        XCTAssertThrowsError(try SSTPCredentialStore.store(&secret, for: configuration(username: ""),
                                                           scope: try scope()))
        XCTAssertEqual(secret, Array(repeating: 0, count: secret.count))
    }
}
#endif
