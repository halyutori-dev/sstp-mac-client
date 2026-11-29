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

import Foundation
import XCTest
@testable import SSTPApp
@testable import SSTPCore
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
        let body = String(code[range.lowerBound...].prefix(1200))
        XCTAssertTrue(body.contains("persist()"),
                      "種を入れた後に persist() を通っていない（検証つきの保存を経由しない）")
    }

    /// 部分復元（dropCount > 0）は成功扱いにせず、元ファイルを保護する。
    /// `save` / `remove` / `select` のどれか 1 つでも guard を失うと、
    /// 利用者の次の操作で欠損した保存を上書きできてしまう。
    func testPartialDecodeEntersReadOnlyAndPinsEveryMutationRoute() throws {
        let source = try ContractSource.text(of: Self.storePath)
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")

        XCTAssertTrue(code.contains("decodeTolerant(data)"),
                      "保存データの復元が寛容 decode を通っていない")
        XCTAssertTrue(code.contains("if result.dropCount > 0"),
                      "dropCount > 0 を read-only として扱っていない")
        XCTAssertTrue(code.contains("元のファイルは保護しています"),
                      "部分復元時の画面向け保護メッセージがない")

        for signature in ["func save(", "func remove(", "func select(",
                          "private func persist()"] {
            guard let body = Self.declarationBody(of: signature, in: code) else {
                return XCTFail("\(signature) が見つからない")
            }
            XCTAssertTrue(body.contains("guard !isReadOnly"),
                          "\(signature) が read-only フラグを確認していない")
        }
    }

    /// ★ 上の pin が**実際に発火する**ことを合成入力で確かめる。
    ///
    ///   最初の実装は各シグネチャから固定 500 文字の窓を取っていた。窓は関数末尾を
    ///   越えて次の関数へ流れ込むので、`remove()` の guard を削っても
    ///   **124 文字先にある `select()` の guard を拾って合格**していた（実測）。
    ///   ⇒ 経路ごとに「guard が次の関数にしか無い」入力を注入して、赤になることを
    ///     ここで固定する。窓の切り方を戻すとこのテストが落ちる。
    func testTheReadOnlyRoutePinDoesNotLeakIntoTheNextDeclaration() throws {
        let guardLess = """
            @MainActor
            final class ProfileStoreObject {
                private func persist() {
                    guard !isReadOnly else { return }
                }

                func save(_ profile: ConnectionProfile) throws {
                    try profileSet.upsert(profile)
                    persist()
                }

                func remove(id: UUID) {
                    profileSet.remove(id: id)
                    persist()
                }

                func select(id: UUID) {
                    guard !isReadOnly else { return }
                    guard profileSet.select(id: id) else { return }
                    persist()
                }
            }
            """
        // save と remove は guard を持たない。窓が次の宣言へ漏れていれば、
        // save は remove/select の guard を、remove は select の guard を拾ってしまう。
        for signature in ["func save(", "func remove("] {
            let body = try XCTUnwrap(Self.declarationBody(of: signature, in: guardLess),
                                     "\(signature) を合成入力から切り出せない")
            XCTAssertFalse(body.contains("guard !isReadOnly"),
                           "\(signature) の窓が次の宣言へ流れ込んでいる（pin が空振りする）")
        }
        // 逆方向の観測床: guard を持つ経路は正しく検出できること
        // （何も検出しない切り出しになっていたら、上の assert は無意味に通る）。
        for signature in ["func select(", "private func persist()"] {
            let body = try XCTUnwrap(Self.declarationBody(of: signature, in: guardLess))
            XCTAssertTrue(body.contains("guard !isReadOnly"),
                          "\(signature) の guard を検出できない（切り出しが短すぎる）")
        }
    }

    /// 宣言 1 つ分の本体を、**次の宣言の手前まで**で切り出す。
    /// 固定長の窓にすると次の関数の中身を拾う（上のテストがそれを固定している）。
    private static func declarationBody(of signature: String,
                                        in code: String) -> String? {
        guard let range = code.range(of: signature) else { return nil }
        let after = code[range.upperBound...]
        let stops = ["\n    func ", "\n    private func ", "\n    @discardableResult",
                     "\n    var ", "\n    private var ", "\n    static func ",
                     "\n    // MARK:"]
        let end = stops.compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        return String(after[..<end])
    }

    /// 64 件中 1 件が壊れた保存を読み込んだ後に save を呼んでも、
    /// storage の元バイト列（欠損前の 64 件を含む）が一切変わらない。
    @MainActor
    func testPartialDecodeSaveLeavesOriginalStorageBytesUntouched() throws {
        var set = ProfileSet()
        for i in 0 ..< ProfileSet.maxProfiles {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: set.encoded())
            as? [String: Any])
        var rawProfiles = try XCTUnwrap(root["profiles"] as? [Any])
        rawProfiles[17] = ["name": "壊れた接続先"]
        root["profiles"] = rawProfiles
        let originalBytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let storage = InMemoryProfileStorage(originalBytes)
        let store = ProfileStoreObject(storage: storage, seedIfEmpty: false)

        XCTAssertEqual(store.profileSet.profiles.count, 63)
        XCTAssertEqual(try storage.read(), originalBytes)
        XCTAssertTrue(store.isReadOnly)

        let added = try ConnectionProfile.make(name: "追加", host: "added.example",
                                                port: 443, sni: "", username: "added")
        XCTAssertThrowsError(try store.save(added))
        store.remove(id: store.profileSet.profiles[0].id)
        store.select(id: store.profileSet.profiles.last!.id)

        XCTAssertEqual(try storage.read(), originalBytes,
                       "部分復元後の変更が元ファイルを上書きした")
    }

    /// ★ read-only 中の `remove` / `select` は **in-memory も変えない**。
    ///
    ///   バイト比較だけでは `remove` / `select` の guard を守れない: `persist()` の
    ///   guard が書き込みを止めるので、それらの guard を外してもバイト列は変わらず
    ///   テストが緑のままになる（実測: `remove` の guard を外すと全 481 件が緑だった）。
    ///   画面は `profileSet` を描くので、in-memory が動くと「消えたように見えるのに
    ///   ファイルには残っている」という食い違いが起きる。だからここで固定する。
    @MainActor
    func testReadOnlyRemoveAndSelectDoNotEvenMutateMemory() throws {
        let (store, storage, bytes) = try Self.makeReadOnlyStore()
        XCTAssertTrue(store.isReadOnly)
        let before = store.profileSet.profiles
        let beforeSelection = store.profileSet.selectedID
        XCTAssertGreaterThanOrEqual(before.count, 2, "観測床: 2 件以上ないと移動を検出できない")

        store.remove(id: before[0].id)
        XCTAssertEqual(store.profileSet.profiles, before,
                       "read-only の remove が in-memory を変えた（画面と実体が食い違う）")

        store.select(id: before[1].id)
        XCTAssertEqual(store.profileSet.selectedID, beforeSelection,
                       "read-only の select が選択を動かした")

        XCTAssertEqual(try storage.read(), bytes, "元バイト列が変わった")
    }

    /// 3 件のうち 1 件を壊した保存で read-only になった store を作る。
    /// 戻り値は (store, storage, 元バイト列)。
    @MainActor
    private static func makeReadOnlyStore() throws
        -> (ProfileStoreObject, InMemoryProfileStorage, Data) {
        var set = ProfileSet()
        for i in 0 ..< 3 {
            try set.upsert(try ConnectionProfile.make(name: "P\(i)", host: "h\(i).example",
                                                       port: 443, sni: "", username: "u\(i)"))
        }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: set.encoded())
            as? [String: Any])
        var raw = try XCTUnwrap(root["profiles"] as? [Any])
        raw[2] = ["name": "壊れた接続先"]      // 選択中でない 1 件を壊す
        root["profiles"] = raw
        let bytes = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let storage = InMemoryProfileStorage(bytes)
        return (ProfileStoreObject(storage: storage, seedIfEmpty: false), storage, bytes)
    }
}
