// CredentialSetupInstructionsTests.swift — UI の資格情報案内が選択経路と一致し、
// ユーザー名を shell の別引数へ分解させないことを固定する。

import XCTest
@testable import SSTPApp
import SSTPCore

final class CredentialSetupInstructionsTests: XCTestCase {

    func testEachStrategyShowsItsOwnSafeSetupCommand() throws {
        let profile = try ConnectionProfile.make(
            name: "test", host: "vpn.example", port: 443, sni: "", username: "alice")

        XCTAssertEqual(
            CredentialSetupInstructions.command(
                for: .systemKeychain, profile: profile, toolPath: "./build/sstpcred"),
            "（無効な資格情報経路）")
        XCTAssertEqual(
            CredentialSetupInstructions.command(
                for: .rootFile, profile: profile, toolPath: "./build/sstpcred"),
            "sudo ./build/sstpcred --install-file --user 'alice'")
        XCTAssertEqual(
            CredentialSetupInstructions.command(
                for: .appSupplied, profile: profile, toolPath: "./build/sstpcred"),
            "（v22では無効な資格情報経路）")
    }

    func testUsernameIsQuotedAsOneShellArgumentEvenWithMetacharacters() throws {
        let profile = try ConnectionProfile.make(
            name: "test", host: "vpn.example", port: 443, sni: "",
            username: "a user; touch /tmp/not-created 'quoted'")
        let command = CredentialSetupInstructions.command(
            for: .rootFile, profile: profile, toolPath: "./build/sstpcred")

        XCTAssertEqual(
            command,
            "sudo ./build/sstpcred --install-file --user 'a user; touch /tmp/not-created '\\''quoted'\\'''")
        XCTAssertFalse(command.contains("--user a user"), "ユーザー名が複数の shell 引数になっている")
        XCTAssertFalse(command.contains("secret"), "秘密をコマンドへ埋め込んでいる")
    }

    func testToolPathWithSpacesIsQuotedAndAppSuppliedDoesNotMentionSstpcred() throws {
        let profile = try ConnectionProfile.make(
            name: "test", host: "vpn.example", port: 443, sni: "", username: "o'brien")
        let rootCommand = CredentialSetupInstructions.command(
            for: .rootFile, profile: profile, toolPath: "/tmp/My Tools/sstpcred")
        XCTAssertTrue(rootCommand.contains("'/tmp/My Tools/sstpcred'"))

        let appCommand = CredentialSetupInstructions.command(
            for: .appSupplied, profile: profile, toolPath: "/tmp/My Tools/sstpcred")
        XCTAssertEqual(appCommand, "（v22では無効な資格情報経路）")
    }
}
