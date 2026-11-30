// CredentialPathPinTests.swift — 資格情報ファイル案（案 A）の足場を固定する。
//
// ★ ここが守るのは「採用の宣言」ではなく**単一の正**である。
//   書き手（root の sstpcred）と読み手（root の拡張）が別々にパスを持つと、
//   書いた場所と読む場所が食い違い、「資格情報が無い」に見える壊れ方をする。
//   だから候補パスと App Group の識別子は SSTPCore の 1 箇所だけで宣言する。

import Foundation
import XCTest
import MacTestSupport
@testable import SSTPCore

final class CredentialPathPinTests: XCTestCase {

    func testTheAppGroupIdentifierIsDeclaredOnlyOnceInSources() throws {
        let root = Self.repositoryRoot
        var offenders: [String] = []
        for module in ["Sources/SSTPApp", "Sources/SSTPUI", "Sources/SSTPCore",
                       "Sources/SSTPTunnel", "Sources/sstpcred", "Sources/sstpctl"] {
            _ = root
            let dir = try SDKLocation.url(module)
            guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
            else { continue }
            for case let url as URL in e where url.pathExtension == "swift" {
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { line -> String in
                        guard let r = line.range(of: "//") else { return String(line) }
                        return String(line[line.startIndex..<r.lowerBound])
                    }
                    .joined(separator: "\n")
                // リテラルとして書いている箇所を探す（宣言そのものは除く）。
                if code.contains("\"2U5G544JTD.com.ratrun.sstpclient\"") {
                    offenders.append(url.path.replacingOccurrences(of: dir.path, with: module))
                }
            }
        }
        XCTAssertEqual(offenders, ["Sources/SSTPCore/CredentialFilePaths.swift"],
                       "App Group の識別子がリテラルで複数箇所に散っている（ドリフトする）")
        XCTAssertEqual(AppGroup.identifier, "2U5G544JTD.com.ratrun.sstpclient")
    }

    /// v22 production は rootFile / keychainReference だけを出荷選択肢にする。
    /// 暗号化 transport のコア型は将来の再検証用に残るが、App/Provider runtime
    /// からは到達不能。
    func testProductionCredentialLanesAreRootFileAndKeychainReferenceOnly() throws {
        let tunnel = try String(contentsOf: SDKLocation.url("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        let app = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        let strategy = try String(contentsOf: SDKLocation.url("Sources/SSTPCore/CredentialStrategy.swift"), encoding: .utf8)
        let store = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/CredentialStrategyStore.swift"), encoding: .utf8)

        XCTAssertTrue(strategy.contains("availableCases: [CredentialStrategy] = [.rootFile, .keychainReference]"),
                      "production selectable/default lane が rootFile/keychainReference だけではない")
        XCTAssertTrue(strategy.contains("availableCases.contains(parsed)"),
                      "legacy appSupplied が resolve で rootFile に移行されていない")
        XCTAssertTrue(store.contains("CredentialStrategy.appSupplied.rawValue"),
                      "保存済み appSupplied の明示移行を検出できない")
        XCTAssertTrue(store.contains("AppPackaging.defaultStrategy(for: packaging).rawValue"),
                      "legacy lane を packaging の既定へ書き戻していない")
        XCTAssertTrue(app.contains("let selectedStrategy = credentialStrategy"),
                      "接続中に経路を再読している")
        XCTAssertTrue(app.contains("Self.providerConfiguration(for: endpoint, lane: selectedStrategy)")
                      && app.contains("credentialLane: lane"),
                      "providerConfiguration が capture 済みの経路を使っていない")
        XCTAssertFalse(app.contains("EphemeralCredentialSender"),
                       "暗号化 transport が production App runtime に到達可能")
        XCTAssertFalse(app.contains("sendProviderMessage"),
                       "実機で届かなかった provider-message が production App runtime に残っている")
        XCTAssertFalse(app.contains("ProviderMessage.optionsKey"),
                       "旧 credential options key が起動経路へ戻っている")
        XCTAssertFalse(app.contains("ProviderMessage.encodeCredential"),
                       "credential frame を start options に戻している")

        XCTAssertTrue(tunnel.contains("let resolution = CredentialStrategy.resolve(configuration: conf)"),
                      "strategy を構成から解決していない")
        XCTAssertTrue(tunnel.contains("guard resolution.wasExplicit, strategy == .rootFile || strategy == .keychainReference"),
                      "provider runtime が非明示 strategy を接続前に拒否していない")
        XCTAssertTrue(app.contains("資格情報経路は root-file / keychain-reference のみ有効です"),
                      "App の unavailable strategy error が選択肢を示していない")
        XCTAssertFalse(tunnel.contains("receiver.open(messageData)"),
                       "runtime から到達不能な provider-message 復号を残している")
        XCTAssertFalse(tunnel.contains("ProviderMessage.optionsKey"),
                       "旧 credential options key を provider が読む")
        XCTAssertFalse(tunnel.contains("credential accepted"),
                       "到達不能な暗号化資格情報 ACK が runtime に残っている")
    }

    /// `passwordReference` は **keychainReference lane のときだけ**載る。
    ///
    /// ★ `connect` は `@MainActor` かつ NetworkExtension を呼ぶので unit test できない。
    ///   だから代入の**個数と位置**を固定する:
    ///     * `proto.passwordReference = nil` がちょうど 1 箇所（他 lane の消去）
    ///     * `proto.passwordReference = ` の代入が合計ちょうど 2 箇所
    ///       （nil 1 + 永続参照 1。3 箇所目は「どの lane でも載る」経路の疑い）
    ///     * 両方が strategy capture の後、構成保存の前
    ///   これが崩れると、旧経路の参照が残る／keychain lane で参照が載らない、の
    ///   どちらかが黙って起きる。
    func testPasswordReferenceIsSetOnlyForTheKeychainReferenceLane() throws {
        let app = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        let code = app.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        XCTAssertTrue(code.contains("proto.passwordReference = nil"),
                      "旧 passwordReference を消去していない")
        XCTAssertFalse(code.contains("if selectedStrategy != .systemKeychain"),
                       "credential-bearing passwordReference が特定経路に残る")
        XCTAssertEqual(code.components(separatedBy: "proto.passwordReference = nil").count - 1, 1,
                       "旧 passwordReference の消去が無いか、無条件の消去が混入している")
        XCTAssertEqual(code.components(separatedBy: "proto.passwordReference = ").count - 1, 2,
                       "passwordReference の代入が「nil 1 箇所 + 参照 1 箇所」になっていない")

        // 参照は keychainReference lane の分岐の中で取る（他 lane へ漏らさない）。
        XCTAssertTrue(code.contains("selectedStrategy == .keychainReference"),
                      "lane を見ずに passwordReference を決めている")
        XCTAssertTrue(code.contains("KeychainCredentialStore.persistentReference("),
                      "永続参照を唯一の正（KeychainCredentialStore）から取っていない")
        XCTAssertEqual(code.components(separatedBy: "throw Failure.credentialNotStored").count - 1, 2,
                       "参照が無いときの停止が型付きエラー（credentialNotStored）になっていない")
        XCTAssertTrue(code.contains("Failure.start(CredentialLaneMessages.notStored).description"),
                      "停止理由の文言が共有の宣言から来ていない")

        // 両方の代入は connect の strategy capture 後、構成保存前に置く。
        let capture = try XCTUnwrap(code.range(of: "let selectedStrategy = credentialStrategy"))
        let clearRange = try XCTUnwrap(code.range(of: "proto.passwordReference = nil"))
        let saveRange = try XCTUnwrap(code.range(of: "try await manager.saveToPreferences()"))
        let firstAssignment = try XCTUnwrap(code.range(of: "proto.passwordReference = "))
        let lastAssignment = try XCTUnwrap(code.range(of: "proto.passwordReference = ",
                                                      options: .backwards))
        XCTAssertLessThan(capture.lowerBound, clearRange.lowerBound,
                          "strategy capture より前に passwordReference を消している")
        XCTAssertLessThan(clearRange.lowerBound, saveRange.lowerBound,
                          "passwordReference の消去が構成保存より後になっている")
        XCTAssertLessThan(capture.lowerBound, firstAssignment.lowerBound,
                          "strategy capture より前に passwordReference を代入している")
        XCTAssertLessThan(lastAssignment.upperBound, saveRange.lowerBound,
                          "passwordReference の代入が構成保存より後になっている")
    }

    /// プロファイルを削除したら、その profileID のキーチェーン項目も消す。
    /// 残すと「消したはずのパスワードが Keychain Access に残っている」状態になる
    /// （利用者から見て削除が効いていない）。
    ///
    /// ★ round-2 self-audit 指摘 3 で `removeSelectedProfile()` は
    ///   `KeychainCredentialStore.delete` を直接呼ばなくなった —
    ///   `CredentialItemRemoving` という注入点（既定実装
    ///   `ProductionCredentialItemRemover`）を経由する。テストが fake を注入して
    ///   実行時に本物の login キーチェーンへ触れずに済むようにするための変更。
    ///   この pin は 2 段に分けて同じ保証を保つ:
    ///     1. `removeSelectedProfile()` が `credentialRemover.delete(generation: p.id)`
    ///        を呼んでいる（削除対象の profileID を渡している）。
    ///     2. その既定実装 `ProductionCredentialItemRemover.delete` が
    ///        `KeychainCredentialStore.delete(..., scope: .production)` へ実際に
    ///        繋がっている（注入点の存在だけで本番経路が失われていない）。
    func testProfileRemovalDeletesTheKeychainItem() throws {
        let coordinator = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/SessionCoordinator.swift"), encoding: .utf8)
        let code = coordinator.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
        // 観測床: 走査対象が本物であること。
        XCTAssertTrue(code.contains("func removeSelectedProfile()"),
                      "削除の実装を読めていない（pin が空振りする）")

        // 宣言 1 つ分に絞る（固定長の窓は次の関数へ流れ込む）。
        let start = try XCTUnwrap(code.range(of: "func removeSelectedProfile()"))
        let after = code[start.upperBound...]
        let end = ["\n    func ", "\n    private func ", "\n    // MARK:"]
            .compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        let body = String(after[..<end])

        XCTAssertTrue(body.contains("credentialRemover.delete("),
                      "プロファイル削除がキーチェーン項目の削除経路（credentialRemover）を呼んでいない")
        // ★ V3 WP-A: 削除キーの導出は**1 箇所だけ**（`deletionKey`）にした。
        //   削除の呼び出しと、失敗時の案内に出す `account=` の両方が同じ値を読む。
        //   以前は案内側が `p.id` を書いていたので、`credentialID` を持つ
        //   プロファイルでは「存在しない account を探してください」と案内していた。
        XCTAssertTrue(body.contains("let deletionKey = p.credentialAccount"),
                      "削除キーを credentialAccount から一度だけ導いていない")
        XCTAssertTrue(body.contains("credentialRemover.delete(generation: deletionKey)"),
                      "削除するキーチェーン項目が「削除したプロファイル」のものではない")
        XCTAssertTrue(body.contains("account=\\(deletionKey.uuidString)"),
                      "失敗時の案内が削除に使ったキーと違う値を指している")

        // ★ 切り出しの検出力の自己確認: 次の関数にしか delete が無い合成入力では
        //   本文が空振りすること（窓が漏れていたら緑になってしまう）。
        let synthetic = """
                func removeSelectedProfile() {
                    guard profiles.remove(id: p.id) else { return }
                }

                func select(_ profile: ConnectionProfile) {
                    credentialRemover.delete(generation: p.id)
                }
            """
        let syntheticStart = try XCTUnwrap(synthetic.range(of: "func removeSelectedProfile()"))
        let syntheticAfter = synthetic[syntheticStart.upperBound...]
        let syntheticEnd = ["\n    func ", "\n    private func ", "\n    // MARK:"]
            .compactMap { syntheticAfter.range(of: $0)?.lowerBound }.min()
            ?? syntheticAfter.endIndex
        XCTAssertFalse(String(syntheticAfter[..<syntheticEnd])
            .contains("credentialRemover.delete("),
                       "切り出しが次の宣言へ流れ込んでいる（pin が空振りする）")

        // 2 段目: 既定実装が本番 scope の Keychain 削除へ実際に繋がっていること。
        let removerStart = try XCTUnwrap(code.range(of: "struct ProductionCredentialItemRemover"),
                                          "ProductionCredentialItemRemover を読めていない（pin が空振りする）")
        let removerAfter = code[removerStart.upperBound...]
        let removerEnd = ["\n}"].compactMap { removerAfter.range(of: $0)?.lowerBound }.min()
            ?? removerAfter.endIndex
        let removerBody = String(removerAfter[..<removerEnd])
        XCTAssertTrue(removerBody.contains("KeychainCredentialStore.delete("),
                      "既定実装が本番の KeychainCredentialStore.delete へ繋がっていない")
        XCTAssertTrue(removerBody.contains("scope: .production"),
                      "既定実装が本番 scope を見ていない")
    }

    private static func stripLineComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")
    }

    private static var repositoryRoot: URL {
        SDKLocation.appRoot   // このリポジトリ（SDK のソースは SDKLocation.url で読む）
    }
}
