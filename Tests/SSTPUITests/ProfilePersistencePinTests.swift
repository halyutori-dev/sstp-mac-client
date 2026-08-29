// ProfilePersistencePinTests.swift — 「接続先が保存できる」ことの構造的な pin。
//
// ★ なぜソース走査で守るのか（実測した失敗の形、2026-08-29）:
//
//   保存に `UserDefaults` を使っていたとき、**プロセスを跨ぐと消えていた**。
//   しかも壊れ方が最悪だった:
//     * 書き込みは例外を出さない
//     * **同じプロセス内では読める**（cfprefsd がプロセス内キャッシュを持つので、
//       書いた直後の読み戻しすら成功する）
//     * 初回起動で種を 1 件入れる実装なので、一覧は常に「1 件」に見える
//       ⇒ **種が失敗を隠していた。画面を見ても気づけない。**
//
//   原因はログに出ていた:
//     CFPrefsPlistSource<…> (Domain: com.ratrun.sstpclient, …,
//       Container: (null), …): Path not accessible
//   サンドボックス下なのに cfprefsd がコンテナ無しでドメインを解決し、
//   `~/Library/Preferences/…` へ書こうとして拒否されていた。
//   App Group の suite に替えても跨プロセスでは残らなかった。
//
//   ⇒ cfprefsd に頼らず App Group コンテナ内のファイルへ自分で書く形にした。
//
// 跨プロセスの永続化は unit test では測れない（別プロセスが要る）。実測は
//   ./build/SSTP Client.app/Contents/MacOS/SSTPApp --profile-add <名前>
//   ./build/SSTP Client.app/Contents/MacOS/SSTPApp --profile-list
// で行う。このファイルが守るのは**その形へ戻らないこと**だけ。

import XCTest
@testable import SSTPUI

final class ProfilePersistencePinTests: XCTestCase {

    private static let storePath = "Sources/SSTPApp/ProfileStoreObject.swift"

    /// 既定の保存先が `UserDefaults` 系に戻っていないこと。
    func testTheDefaultProfileStorageIsAFileInTheGroupContainerNotUserDefaults() throws {
        let source = try ContractSource.text(of: Self.storePath)
        // 観測床: 走査対象が本物であること。
        XCTAssertTrue(source.contains("final class ProfileStoreObject"),
                      "保存の実装を読めていない（pin が空振りする）")

        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")

        // 既定引数がファイル保存であること。
        XCTAssertTrue(code.contains("storage: ProfileStorage = GroupContainerFileStorage()"),
                      "既定の保存先がコンテナ内のファイルではない（跨プロセスで消える形に戻った）")

        // `UserDefaults` を保存経路に使っていないこと。
        // （検証用の in-memory 実装は残るが、UserDefaults は残さない）
        XCTAssertFalse(code.contains("UserDefaults"),
                       "保存に UserDefaults を使っている。サンドボックス下で跨プロセスに残らず、"
                       + "しかも同一プロセス内では読めるので気づけない")

        // ★ 走査の検出力の自己確認: 合成入力が実際に一致すること。
        let synthetic = "    init(defaults: UserDefaults = .standard) { }"
        XCTAssertTrue(synthetic.contains("UserDefaults"), "検査語が合成入力に一致しない（空振り）")
    }

    /// 書いた直後に**読み戻して一致を確かめている**こと。
    /// これが無いと、保存先が書き込みを受け付けていないことに気づけない
    /// （例外も出ず、同一プロセス内では読めてしまうため）。
    func testPersistVerifiesTheWriteByReadingItBack() throws {
        let source = try ContractSource.text(of: Self.storePath)
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")

        guard let range = code.range(of: "private func persist()") else {
            return XCTFail("persist() が見つからない")
        }
        let body = String(code[range.lowerBound...].prefix(900))
        XCTAssertTrue(body.contains("storage.read()"),
                      "保存後に読み戻していない（書けなかったことに気づけない）")
        XCTAssertTrue(body.contains("readBack == encoded") || body.contains("encoded == readBack"),
                      "読み戻したバイト列と書いたバイト列を比較していない")
        XCTAssertTrue(body.contains("lastError"),
                      "不一致のときに理由を残していない（黙って捨てている）")
    }

    /// 種（初回起動の 1 件）が**失敗を隠す**構造なので、種を入れる経路が
    /// 保存の検証を通ることを固定する。
    func testTheSeedIsWrittenThroughTheSameVerifiedPersistPath() throws {
        let source = try ContractSource.text(of: Self.storePath)
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
        guard let range = code.range(of: "private func load(") else {
            return XCTFail("load() が見つからない")
        }
        let body = String(code[range.lowerBound...].prefix(700))
        XCTAssertTrue(body.contains("persist()"),
                      "種を入れた後に persist() を通っていない（検証つきの保存を経由しない）")
    }
}
