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

    /// 編集画面は入力中のユーザー名から案内を作る（保存前の下書きにはプロファイルが無い）。
    /// プロファイルから作る形と同じ結果で、ユーザー名は 1 個の引数に閉じる。
    func testTheUsernameFormMatchesTheProfileFormAndQuotes() throws {
        let profile = try ConnectionProfile.make(
            name: "test", host: "vpn.example", port: 443, sni: "", username: "alice")
        XCTAssertEqual(
            CredentialSetupInstructions.command(for: .rootFile, username: "alice", toolPath: "./build/sstpcred"),
            CredentialSetupInstructions.command(for: .rootFile, profile: profile, toolPath: "./build/sstpcred"))
        XCTAssertEqual(
            CredentialSetupInstructions.command(for: .rootFile, username: "o'neil; rm -rf ~", toolPath: "./build/sstpcred"),
            "sudo ./build/sstpcred --install-file --user 'o'\\''neil; rm -rf ~'")
    }

    /// keychainReference lane は**この画面で保存する**ので、ターミナルの案内を出さない。
    /// 文言は計画 A §2.6 で固定されている（画面とログで同じ選択から組み立てる）。
    func testTheKeychainReferenceLaneTellsTheUserThatNoTerminalIsNeeded() throws {
        let profile = try ConnectionProfile.make(
            name: "test", host: "vpn.example", port: 443, sni: "", username: "alice")

        XCTAssertEqual(
            CredentialSetupInstructions.command(
                for: .keychainReference, profile: profile, toolPath: "./build/sstpcred"),
            "（この画面で保存します。ターミナル操作は不要です）")
        XCTAssertEqual(
            CredentialSetupInstructions.explanation(for: .keychainReference),
            "パスワードはユーザーIDと一緒に OS のキーチェーンへ暗号化保存されます。"
            + "設計上、このアプリと VPN 拡張だけが読める領域です"
            + "（別 OS ユーザー・他アプリからの読み取り不可は実機で測定中）。")
        XCTAssertEqual(
            CredentialSetupInstructions.logLine(for: .keychainReference),
            "資格情報は OS のキーチェーンに暗号化保存した項目から拡張が読みます。")
    }

    /// ★ V3 WP-D: 保存トグルを廃止したので、この lane の案内は
    ///   「暗号化保存される」を前提に書く。ただし**未測定の主張は断定しない**。
    ///
    ///   (a) 「保存されます」という前提が書かれていること（保存しない選択を
    ///       案内してはならない — その選択はもう画面に無い）。
    ///   (b) 未測定（別 OS ユーザー・他アプリからの読み取り不可）が同じ文の中で
    ///       明示され、断定の**後ろ**に置かれていること（文として読めること）。
    ///   (c) 現行方式は Data Protection キーチェーンなので「ログインキーチェーン」
    ///       とは書かないこと（散文が実装の逆方向へ腐るのを塞ぐ）。
    func testTheKeychainLaneCopyAssumesStorageButStillFlagsTheUnmeasuredClaim() throws {
        let explanation = CredentialSetupInstructions.explanation(for: .keychainReference)
        XCTAssertTrue(explanation.contains("暗号化保存されます"),
                      "暗号化保存が前提であることを書いていない: \(explanation)")
        let claim = try XCTUnwrap(explanation.range(of: "だけが読める"),
                                  "読み手の範囲について何も書いていない")
        let pending = try XCTUnwrap(explanation.range(of: "実機で測定中"),
                                    "未測定であることを明示していない")
        XCTAssertLessThan(claim.lowerBound, pending.lowerBound,
                          "「測定中」の但し書きが主張より前にある（文として読めない）")
        // ★ self-audit 指摘: 読み手の範囲は「設計上」で限定し、現在形の断定
        //   （「だけが読めます」）で書かない — 同じ性質を括弧内で「測定中」と
        //   言うことと矛盾する。
        let hedge = try XCTUnwrap(explanation.range(of: "設計上"),
                                  "読み手の範囲を「設計上」で限定していない（未測定の断定）")
        XCTAssertLessThan(hedge.lowerBound, claim.lowerBound, "「設計上」が主張の前に無い")
        XCTAssertFalse(explanation.contains("だけが読めます"),
                       "未測定の性質を現在形で断定している: \(explanation)")
        for stale in ["ログインキーチェーン", "トグル", "保存しない"] {
            XCTAssertFalse(explanation.contains(stale),
                           "廃止した UX / 旧方式の語が案内に残っている: \(stale)")
            XCTAssertFalse(CredentialSetupInstructions.logLine(for: .keychainReference)
                            .contains(stale),
                           "接続ログの 1 行に旧方式の語が残っている: \(stale)")
        }
    }

    /// 既存 3 経路の explanation / logLine は**変えない**（WP2 の指示）。
    /// ここが落ちたら、keychainReference を足すついでに別 lane の文言を触っている。
    func testTheOtherLanesKeepTheirExistingCopy() {
        XCTAssertEqual(
            CredentialSetupInstructions.explanation(for: .systemKeychain),
            "System キーチェーン経路は無効です。root 専用ファイルを使用してください。")
        XCTAssertEqual(
            CredentialSetupInstructions.explanation(for: .rootFile),
            "パスワードは root 専用の 0600 ファイルに置きます（この接続先に対して一度だけ）。"
            + "トンネルを動かすシステム拡張が読み取ります。保存時の暗号化はなく、FileVault が"
            + "ディスク全体を守ります。")
        XCTAssertEqual(
            CredentialSetupInstructions.explanation(for: .appSupplied),
            "接続時のアプリからの資格情報受け渡しは v22 では無効です。")
        XCTAssertEqual(
            CredentialSetupInstructions.logLine(for: .systemKeychain),
            "System キーチェーン経路は無効です。")
        XCTAssertEqual(
            CredentialSetupInstructions.logLine(for: .rootFile),
            "資格情報は root 専用ファイルから拡張が読みます。")
        XCTAssertEqual(
            CredentialSetupInstructions.logLine(for: .appSupplied),
            "接続時のアプリからの資格情報受け渡しは v22 では無効です。")
    }

    /// どの lane の案内にも**秘密を置く場所が無い**こと（引数にも文言にも）。
    /// `command` は `toolPath` と username しか受け取らない設計をここで固定する。
    func testNoLanesSetupCopyCarriesASecret() throws {
        let profile = try ConnectionProfile.make(
            name: "test", host: "vpn.example", port: 443, sni: "", username: "alice")
        for lane in CredentialStrategy.allCases {
            let command = CredentialSetupInstructions.command(
                for: lane, profile: profile, toolPath: "./build/sstpcred")
            for token in ["--password", "-w ", "synthetic-pw"] {
                XCTAssertFalse(command.contains(token),
                               "\(lane.rawValue) の案内が秘密を argv に載せている: \(token)")
            }
        }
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
