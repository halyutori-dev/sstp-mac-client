// CredentialFileRecordTests.swift — 案 A のファイル形式が壊れた入力を通さないこと。

import Foundation
import XCTest
@testable import SSTPCore

final class CredentialFileRecordTests: XCTestCase {

    func testRoundTripKeepsUsernameAndSecret() throws {
        let secret: [UInt8] = Array("s3cr3t-value".utf8)
        let bytes = try CredentialFileRecord.encode(username: "test", secret: secret)
        let (u, s) = try CredentialFileRecord.decode(bytes, path: "/x",
                                                     expectedUsername: "test")
        XCTAssertEqual(u, "test")
        XCTAssertEqual(s, secret)
    }

    /// 空・巨大・切り詰め・型違いはすべて拒否する（fail-closed）。
    func testMalformedInputsAreRefused() throws {
        let good = try CredentialFileRecord.encode(username: "test",
                                                   secret: Array("abcd".utf8))
        // 空
        XCTAssertThrowsError(try CredentialFileRecord.decode([], path: "/x",
                                                             expectedUsername: "test"))
        // 上限超過
        let tooBig = [UInt8](repeating: 0x41, count: CredentialFileRecord.maxBytes + 1)
        XCTAssertThrowsError(try CredentialFileRecord.decode(tooBig, path: "/x",
                                                             expectedUsername: "test"))
        // 切り詰め（宣言長と実長が食い違う）
        XCTAssertThrowsError(try CredentialFileRecord.decode(Array(good.dropLast()),
                                                             path: "/x",
                                                             expectedUsername: "test"))
        // version 違い
        var badVersion = good; badVersion[0] = 99
        XCTAssertThrowsError(try CredentialFileRecord.decode(badVersion, path: "/x",
                                                             expectedUsername: "test"))
        // ping（秘密を含まない type）は資格情報として受けない
        let ping = ProviderMessage.encodePing()
        XCTAssertThrowsError(try CredentialFileRecord.decode(ping, path: "/x",
                                                             expectedUsername: "test"))
    }

    /// ★ username が構成と一致しないファイルは拒否する。
    ///   一致しない資格情報で認証を試すと、サーバ側でアカウントロックを招きうる。
    func testUsernameMismatchIsRefused() throws {
        let bytes = try CredentialFileRecord.encode(username: "alice",
                                                     secret: Array("abcd".utf8))
        XCTAssertThrowsError(try CredentialFileRecord.decode(bytes, path: "/x",
                                                             expectedUsername: "bob")) { e in
            guard case CredentialFileError.usernameMismatch = e else {
                return XCTFail("username 不一致として扱われていない: \(e)")
            }
        }
        // 期待値が空なら確かめない（構成に username が無い場合）。
        XCTAssertNoThrow(try CredentialFileRecord.decode(bytes, path: "/x",
                                                         expectedUsername: ""))
    }

    /// ★ エラーの説明に**秘密が混ざらない**こと。
    ///   診断を出すこと自体が漏洩経路になってはならない。
    func testErrorDescriptionsNeverCarryTheSecret() throws {
        let secret = Array("SUPER-SECRET-VALUE".utf8)
        let bytes = try CredentialFileRecord.encode(username: "alice", secret: secret)
        do {
            _ = try CredentialFileRecord.decode(bytes, path: "/x", expectedUsername: "bob")
            XCTFail("拒否されるべき入力が通った")
        } catch {
            var text = "\(error)"
            if let e = error as? CredentialFileError { text += " " + e.description }
            XCTAssertFalse(text.contains("SUPER-SECRET-VALUE"),
                           "エラー説明に秘密が載っている: \(text)")
            XCTAssertFalse(text.contains("alice"), "エラー説明に username 値が載っている")
        }
        // 上限も同様（バイト列を出さない）。
        let tooBig = [UInt8](repeating: 0x41, count: CredentialFileRecord.maxBytes + 1)
        do {
            _ = try CredentialFileRecord.decode(tooBig, path: "/x", expectedUsername: "")
            XCTFail("拒否されるべき入力が通った")
        } catch {
            XCTAssertFalse("\(error)".contains("AAAA"), "エラーに入力バイト列が載っている")
        }
    }

    /// 上限は ProviderMessage と同じ値を使う（別に持つとドリフトする）。
    func testTheCapIsSharedWithProviderMessage() {
        XCTAssertEqual(CredentialFileRecord.maxBytes, ProviderMessage.maxTotal)
    }
}
