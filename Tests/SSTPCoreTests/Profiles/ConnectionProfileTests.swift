// ConnectionProfileTests.swift — 保存する接続先（プロファイル）の値としての性質。
//
// 何を守るテストか:
//   1. **画面に出す「接続先」は 1 つの文字列**（ホストか SNI のどちらか一方）。
//      Windows の SSTP 設定に合わせて「接続名 + 接続先」だけを出すのが要件なので、
//      両方を並べる表示に戻ったらここが落ちる。
//   2. 妥当性検査は**空・範囲外を通さない**。通すと「保存できたのに接続できない
//      プロファイル」が生まれ、押しても何も起きない画面になる。
//   3. 前後の空白は**保存時に落とす**。`" vpn.example.com "` を保存させると
//      TLS の SNI が空白付きになり、原因の分かりにくい失敗になる。

import XCTest
@testable import SSTPCore

final class ConnectionProfileTests: XCTestCase {

    // MARK: - 1. 「接続先」は 1 つだけ

    /// SNI が空なら、接続先の表示はホスト名そのもの。
    func testDestinationIsTheHostWhenNoSNIIsGiven() throws {
        let p = try ConnectionProfile.make(name: "社内", host: "vpn.example.com",
                                           port: 443, sni: "", username: "test")
        XCTAssertEqual(p.destinationLabel, "vpn.example.com")
    }

    /// ★ 要件の核: **ホストと SNI を両方は出さない。**
    ///   両方が異なるとき出すのは「TLS で実際に検証される名前」= SNI。
    ///   IP 直打ち + SNI という構成で、画面に IP と名前が 2 つ並ぶのを禁じる。
    func testDestinationIsTheSNIWhenItDiffersFromTheHostAndNeverShowsBoth() throws {
        let p = try ConnectionProfile.make(name: "IP 直", host: "203.0.113.9",
                                           port: 443, sni: "vpn.example.com",
                                           username: "test")
        XCTAssertEqual(p.destinationLabel, "vpn.example.com")
        XCTAssertFalse(p.destinationLabel.contains("203.0.113.9"),
                       "接続先の表示にホストと SNI が両方出ている: \(p.destinationLabel)")
    }

    /// 443 は既定なので省く。それ以外は**必ず出す**（違うポートを黙って隠すと、
    /// 「同じ接続先が 2 つある」ように見える）。
    func testPortAppearsInTheDestinationOnlyWhenItIsNotTheDefault() throws {
        let standard = try ConnectionProfile.make(name: "a", host: "h.example",
                                                  port: 443, sni: "", username: "u")
        XCTAssertEqual(standard.destinationLabel, "h.example")

        let odd = try ConnectionProfile.make(name: "b", host: "h.example",
                                             port: 8443, sni: "", username: "u")
        XCTAssertEqual(odd.destinationLabel, "h.example:8443")
    }

    /// 同じ接続先で名前だけ違うプロファイルは**別物として並ぶ**。
    /// id が同じになると片方が消える（実際に踏みやすい）。
    func testTwoProfilesWithTheSameDestinationGetDistinctIdentities() throws {
        let a = try ConnectionProfile.make(name: "本番", host: "h.example",
                                           port: 443, sni: "", username: "u")
        let b = try ConnectionProfile.make(name: "検証", host: "h.example",
                                           port: 443, sni: "", username: "u")
        XCTAssertNotEqual(a.id, b.id)
    }

    // MARK: - 2. 妥当性検査

    func testEmptyFieldsAndOutOfRangePortsAreRefused() {
        let cases: [(String, () throws -> ConnectionProfile)] = [
            ("名前が空", { try ConnectionProfile.make(name: "  ", host: "h.example",
                                                     port: 443, sni: "", username: "u") }),
            ("ホストが空", { try ConnectionProfile.make(name: "n", host: " ",
                                                       port: 443, sni: "", username: "u") }),
            ("ユーザーが空", { try ConnectionProfile.make(name: "n", host: "h.example",
                                                         port: 443, sni: "", username: "") }),
            ("ポート 0", { try ConnectionProfile.make(name: "n", host: "h.example",
                                                      port: 0, sni: "", username: "u") }),
            ("ポート 65536", { try ConnectionProfile.make(name: "n", host: "h.example",
                                                          port: 65_536, sni: "", username: "u") }),
        ]
        for (label, make) in cases {
            XCTAssertThrowsError(try make(), "\(label) が受理された") { error in
                XCTAssertFalse("\(error)".isEmpty, "\(label): 理由が空")
            }
        }
    }

    /// 受理側の対。拒否だけを固定すると「全部拒否する」実装で緑になる。
    func testAWellFormedProfileIsAccepted() throws {
        let p = try ConnectionProfile.make(name: " 社内 VPN ", host: " vpn.example.com ",
                                           port: 443, sni: " ", username: " test ")
        XCTAssertEqual(p.name, "社内 VPN")
        XCTAssertEqual(p.host, "vpn.example.com")
        XCTAssertEqual(p.username, "test")
        XCTAssertEqual(p.sni, "", "空白だけの SNI は空に正規化されるべき")
    }

    // MARK: - 3. 認証は MS-CHAPv2 だけ

    /// 認証方式は**プロファイルの一部**（要件）だが、選べる値は 1 つしかない。
    /// 増えたらこのテストが落ちて、UI に選択肢を出す作業を思い出させる。
    func testTheOnlyStorableAuthMethodIsMSCHAPv2() throws {
        XCTAssertEqual(RequestedAuthMethod.allCases.map(\.rawValue), ["mschapv2"])
        let p = try ConnectionProfile.make(name: "n", host: "h.example",
                                           port: 443, sni: "", username: "u")
        XCTAssertEqual(p.auth, .msChapV2)
        XCTAssertEqual(p.authLabel, "MS-CHAPv2")
    }

    // MARK: - 4. 実効 SNI（接続に使う値）

    /// 表示用の 1 文字列とは別に、**接続に使う SNI** は明示的に取れること。
    /// 表示を 1 つにしたせいで実接続のホストが変わったら重大な回帰。
    func testTheEffectiveSNIFallsBackToTheHostButTheHostItselfNeverChanges() throws {
        let plain = try ConnectionProfile.make(name: "n", host: "h.example",
                                               port: 443, sni: "", username: "u")
        XCTAssertEqual(plain.effectiveSNI, "h.example")
        XCTAssertEqual(plain.host, "h.example")

        let overridden = try ConnectionProfile.make(name: "n", host: "203.0.113.9",
                                                    port: 443, sni: "h.example", username: "u")
        XCTAssertEqual(overridden.effectiveSNI, "h.example")
        XCTAssertEqual(overridden.host, "203.0.113.9",
                       "表示を SNI にしたせいで接続先ホストが書き換わっている")
    }
}
