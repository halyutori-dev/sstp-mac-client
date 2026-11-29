// CredentialPathPinTests.swift — 資格情報ファイル案（案 A）の足場を固定する。
//
// ★ ここが守るのは「採用の宣言」ではなく**単一の正**である。
//   書き手（root の sstpcred）と読み手（root の拡張）が別々にパスを持つと、
//   書いた場所と読む場所が食い違い、「資格情報が無い」に見える壊れ方をする。
//   だから候補パスと App Group の識別子は SSTPCore の 1 箇所だけで宣言する。

import Foundation
import XCTest
@testable import SSTPCore

final class CredentialPathPinTests: XCTestCase {

    func testTheAppGroupIdentifierIsDeclaredOnlyOnceInSources() throws {
        let root = Self.repositoryRoot
        var offenders: [String] = []
        for module in ["Sources/SSTPApp", "Sources/SSTPUI", "Sources/SSTPCore",
                       "Sources/SSTPTunnel", "Sources/sstpcred", "Sources/sstpctl"] {
            let dir = root.appendingPathComponent(module, isDirectory: true)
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
                    offenders.append(url.path.replacingOccurrences(of: root.path + "/", with: ""))
                }
            }
        }
        XCTAssertEqual(offenders, ["Sources/SSTPCore/CredentialFilePaths.swift"],
                       "App Group の識別子がリテラルで複数箇所に散っている（ドリフトする）")
        XCTAssertEqual(AppGroup.identifier, "2U5G544JTD.com.ratrun.sstpclient")
    }

    /// 候補パスの性質。**採用の是非ではなく、測定の足場が壊れていないこと**を見る。
    func testCandidatePathsAreUsableAsAMeasurementScaffold() {
        let dirs = CredentialFilePaths.candidateDirectories
        XCTAssertGreaterThanOrEqual(dirs.count, 2, "候補が 1 つだと切り分けにならない")
        XCTAssertEqual(Set(dirs).count, dirs.count, "候補が重複している")
        for d in dirs {
            XCTAssertTrue(d.hasPrefix("/"), "候補は絶対パスであること: \(d)")
            XCTAssertFalse(d.hasSuffix("/"), "末尾のスラッシュは付けない: \(d)")
            // 利用者のホーム配下を候補にしてはならない。root 専用にできないし、
            // 実測で「root が利用者の container へ書くと EPERM」が確定している。
            XCTAssertFalse(d.hasPrefix("/Users/"), "利用者のホーム配下は候補にしない: \(d)")
        }
        // 第 1 候補は拡張自身の group container（実測で UserDefaults がここへ落ちる）。
        XCTAssertTrue(dirs[0].hasPrefix("/var/root/Library/Group Containers/"),
                      "第 1 候補が拡張自身の container ではない: \(dirs[0])")
        XCTAssertTrue(dirs[0].hasSuffix(AppGroup.identifier),
                      "第 1 候補の container が App Group と一致しない: \(dirs[0])")
    }

    /// 測定用マーカーと本番のファイル名が**別**であること。
    /// 同じにすると、測定が本番の資格情報を上書きする。
    func testTheProbeMarkerNameDiffersFromTheProductionName() {
        XCTAssertNotEqual(CredentialFilePaths.probeFileName,
                          CredentialFilePaths.credentialFileName,
                          "測定用マーカーが本番のファイル名と同じ（本番を壊す）")
        XCTAssertTrue(CredentialFilePaths.probeFileName.contains("probe"),
                      "マーカーだと分かる名前にする")
        XCTAssertEqual(CredentialFilePaths.probePaths.count,
                       CredentialFilePaths.candidateDirectories.count)
        for p in CredentialFilePaths.probePaths {
            XCTAssertTrue(p.hasSuffix(CredentialFilePaths.probeFileName))
        }
    }

    /// ★ 案 A の読み手（**出荷版に入る本番コード**）が秘密を出力しないこと。
    ///
    ///   以前はここで拡張の probe を見ていたが、その probe は撤去した:
    ///   `SSTP_PROBES=1` は secure timestamp を外すので notarize できず、
    ///   notarize されていない拡張は有効化を拒否される（実測 2026-08-31:
    ///   `FAILED CODE_SIGNATURE_INVALID` / `spctl: rejected source=Unnotarized`）。
    ///   ⇒ 拡張側の挙動は probe では測れないので、**実装が自分の結果を記録する**形に
    ///     した。守る価値があるのはそちらなので、pin もそちらへ移した。
    func testTheRootFileReaderNeverLogsFileContents() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/RootFileCredentials.swift"),
                             encoding: .utf8)
        // 観測床: 走査対象が本物であること。
        XCTAssertTrue(src.contains("enum RootFileCredentials"),
                      "読み手の実装を読めていない（pin が空振りする）")

        let code = src.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        // 読んだバイト列をログや文字列補間へ載せていないこと。
        for forbidden in ["\\(bytes)", "\\(buffer)", "\\(secret)", "bytes, privacy",
                          "secret, privacy", "buffer, privacy"] {
            XCTAssertFalse(code.contains(forbidden),
                           "秘密をログ/補間に載せている: \(forbidden)")
        }
        // 観測床: 実際に読み、権限を確かめ、errno を記録していること。
        XCTAssertTrue(code.contains("read(fd"), "1 バイトも読んでいない")
        XCTAssertTrue(code.contains("stat("), "権限を確かめていない（注入経路になる）")
        XCTAssertTrue(code.contains("0o600"), "0600 を要求していない")
        XCTAssertTrue(code.contains("errno"), "errno を記録していない（原因が分からない）")
        // 読み取りバッファをゼロ消去していること（dead store として最適化で消えない
        // `zeroize(&…)` — `memset_s` — を使う。for ループの代入は消されうる）。
        XCTAssertTrue(code.contains("zeroize(&buffer)"),
                      "読み取りバッファを zeroize(&buffer) で消去していない")
    }

    /// ★ 経路間のフォールバックが無いこと。
    ///
    ///   ある経路が失敗して別の経路へ落ちると、(1) 漏れる経路（System キーチェーン）へ
    ///   戻りうる、(2)「どの経路が動いたか」が曖昧になって比較の記録にならない。
    func testThereIsNoCrossStrategyFallbackInTheExtension() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                             encoding: .utf8)
        XCTAssertTrue(src.contains("CredentialStrategy.resolve(configuration:"),
                      "経路の解決を読めていない（pin が空振りする）")

        let code = src.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        // 死んだフォールバック経路が復活していないこと。
        XCTAssertFalse(code.contains("PersistentRefCredentials("),
                       "sysex で解決できない passwordReference 経路が復活している（実測 -25300）")
        XCTAssertFalse(code.contains("SystemKeychainCredentials"),
                       "System キーチェーン実装が出荷Providerへ残っている")
        // v22 production has two lanes (rootFile / keychainReference); no
        // legacy/unknown strategy may reach either.
        XCTAssertTrue(code.contains("guard resolution.wasExplicit, strategy == .rootFile || strategy == .keychainReference"),
                      "provider が非明示/legacy strategy を root-file/keychain-reference に暗黙 fallback している")
    }

    /// v22 production は rootFile / keychainReference だけを出荷選択肢にする。
    /// 暗号化 transport のコア型は将来の再検証用に残るが、App/Provider runtime
    /// からは到達不能。
    func testProductionCredentialLanesAreRootFileAndKeychainReferenceOnly() throws {
        let tunnel = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        let app = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        let strategy = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPCore/CredentialStrategy.swift"), encoding: .utf8)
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
        XCTAssertTrue(app.contains("selectedStrategy.rawValue"),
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

    /// Authenticator の生成後は元の CredentialProvider を保持しない。
    /// NT hash と pending response はセッション終了時に明示消去する。
    func testAuthenticationDropsCredentialAndClearsDerivedState() throws {
        let driver = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPCore/Transport/SSTPSessionDriver.swift"), encoding: .utf8)
        let auth = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPCore/Auth/MSCHAPv2Authenticator.swift"), encoding: .utf8)
        XCTAssertTrue(driver.contains("private var credentials"),
                      "driver が CredentialProvider を不変に保持している")
        XCTAssertTrue(driver.contains("self.credentials = nil"),
                      "authenticator 生成後に CredentialProvider を解放していない")
        XCTAssertTrue(driver.contains("clearSensitiveState()"),
                      "セッション終了時の derived secret 消去が無い")
        XCTAssertTrue(auth.contains("mutating func clearSensitiveState"),
                      "MS-CHAPv2 の derived state 消去 API が無い")
        XCTAssertTrue(auth.contains("ntHash.zeroize()"), "NT hash を消去していない")
        XCTAssertTrue(auth.contains("ntResponse"), "ntResponse の寿命検査が空振りしている")
        XCTAssertTrue(auth.contains("defer { pending.zeroize() }"),
                      "terminal auth path が pending derived state を消去していない")
    }

    func testProviderLifecycleSeparatesRestartedGenerations() throws {
        let tunnel = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        XCTAssertTrue(tunnel.contains("let context = lifecycle.begin(startedAt: mark)"),
                      "start が新しい lifecycle context/generation を原子的に開始していない")
        XCTAssertTrue(tunnel.contains("lifecycle.invalidate()"),
                      "stop が旧 lifecycle を無効化していない")
        XCTAssertTrue(tunnel.contains("generation: generation"),
                      "非同期 callback が generation に束縛されていない")
        XCTAssertTrue(tunnel.contains("lifecycle.claimReadLoop(generation)"),
                      "旧 lifecycle の packet read loop を拒否していない")
    }

    /// pin: テストのクエリが login キーチェーンに触れないこと（計画 A §3）。
    ///
    ///   `KeychainCredentialStore` の全 `SecItem*` 呼び出しは `scope.keychain` が
    ///   非 nil なら `kSecUseKeychain` / `kSecMatchSearchList` を必ず付ける実装に
    ///   している。テスト側は `KeychainScope.production` を**一切使わない**ことで、
    ///   実装の scope 分岐が正しく効いていることの前提を固定する。
    func testTestsNeverUseTheProductionKeychainScope() throws {
        let testsRoot = Self.repositoryRoot.appendingPathComponent("Tests")
        let files = try FileManager.default.subpathsOfDirectory(atPath: testsRoot.path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(files.count, 10, "走査対象が少なすぎる（空振り）")
        var sawTheStore = false
        // production を指す字面は 3 種類ある: 完全修飾形 (`KeychainScope.production`)、
        // 型推論で短縮された引数形 (`scope: .production`)、および式の終端に出る
        // `.production)`。この pin 自身の中には平文で書かず、部品から組む
        // （このファイルは自分自身を除外しているが、除外が緩んでも自己一致しないように）。
        let scopeWord = "production"
        let forbidden = [
            "KeychainScope." + scopeWord,
            "scope: ." + scopeWord,
            "." + scopeWord + ")",
        ]
        for rel in files {
            if rel.hasSuffix("CredentialPathPinTests.swift") { continue }
            // ★ CredentialLaneUIPinTests.swift は ProfileEditorSheet.swift の
            //   **ソーステキストに** `scope: .production` という字面があるかを検査する
            //   メタテストで、その字面は文字列リテラルとして存在するだけ。この
            //   テストファイル自身が KeychainCredentialStore を production scope で
            //   叩いているわけではないので、字面検査から除外する。
            if rel.hasSuffix("CredentialLaneUIPinTests.swift") { continue }
            let text = try String(contentsOf: testsRoot.appendingPathComponent(rel), encoding: .utf8)
            if text.contains("KeychainCredentialStore.") { sawTheStore = true }
            for pattern in forbidden {
                XCTAssertFalse(text.contains(pattern),
                               "\(rel) が production scope を使っている（login キーチェーンに触れる）: \(pattern)")
            }
        }
        XCTAssertTrue(sawTheStore, "KeychainCredentialStore を使うテストが 1 つも無い（pin が空振り）")
    }

    /// keychain-reference lane は appex（利用者権限）専用。sysex（root）で選ばれたら
    /// 名指しで拒否する（F7: root と利用者のキーチェーン領域が違うので resolve しても
    /// −25300 になる。到達させる前に fail-closed で止める）。
    func testKeychainReferenceLaneRefusesToRunAsRoot() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        let code = src.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        // 観測床: keychainReference 分岐そのものを読めていること（pin が空振りしない）。
        XCTAssertTrue(code.contains("strategy == .keychainReference"),
                      "keychainReference 分岐を読めていない（pin が空振りする）")
        XCTAssertTrue(code.contains("geteuid() != 0"),
                      "keychain-reference lane が root（sysex）実行を拒否していない")
        XCTAssertTrue(code.contains("proto.passwordReference != nil"),
                      "keychain-reference lane が passwordReference の有無を確かめていない")
    }

    /// ★ keychain-reference の解決（**出荷版に入る本番コード**）が秘密や
    ///   username を出力しないこと。`testTheRootFileReaderNeverLogsFileContents`
    ///   と同じ流儀（値そのものは pin できないので、値を触るコードの形を pin する）。
    func testProviderNeverLogsTheKeychainSecret() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        // 観測床: 解決の呼び出しそのものを読めていること。
        XCTAssertTrue(src.contains("KeychainCredentialStore.resolve("),
                      "keychainReference の解決を読めていない（pin が空振りする）")

        let code = src.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        // 秘密・username をログ/補間に載せていないこと。
        for forbidden in ["\\(secret)", "secret, privacy", "\\(foundUsername)",
                          "foundUsername, privacy", "\\(bytes)"] {
            XCTAssertFalse(code.contains(forbidden),
                           "秘密/username をログ/補間に載せている: \(forbidden)")
        }
        // 「経路 X を通った」は副作用の不在ではなく記録に残る経路識別子で assert する
        // （監査ガイドの教訓）。lane 名を含むログ行が実際に存在すること。
        XCTAssertTrue(code.contains("credential lane=keychain-reference status=ok"),
                      "成功ログに lane 識別子が無い")
        XCTAssertTrue(code.contains("credential lane=keychain-reference status="),
                      "失敗ログに lane 識別子が無い")
        // 解決した秘密の所有権を InMemoryCredential へ移していること（Array の
        // copy-on-write により、bytes: init + 呼び出し側 defer ゼロ消去では
        // 複製しか消せない — consuming init で deinit に一本化する）。
        XCTAssertTrue(code.contains("InMemoryCredential(username: foundUsername, consuming: &secret)"),
                      "秘密の所有権を consuming init で移していない")
    }

    /// ★ `InMemoryCredential(username:bytes:)` は呼び出し側の配列を COW で複製するだけなので、
    ///   呼び出し側の defer ゼロ消去は複製しか消せない。出荷コードは所有権を移す
    ///   `consuming:` 初期化子だけを使う。
    func testNoSourceBuildsAnInMemoryCredentialFromABytesArgument() throws {
        let root = Self.repositoryRoot
        var scanned = 0
        var offenders: [String] = []
        let dir = root.appendingPathComponent("Sources", isDirectory: true)
        let e = try XCTUnwrap(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil))
        for case let url as URL in e where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            scanned += 1
            let code = Self.stripLineComments(text)
            var from = code.startIndex
            // 初期化子の宣言そのものも禁止する（呼び出し元ゼロの dead API を残さない — WP16）。
            if code.contains("init(username: String, bytes:") {
                offenders.append(url.path.replacingOccurrences(of: root.path + "/", with: "") + " (declaration)")
            }
            while let r = code.range(of: "InMemoryCredential(username:", range: from..<code.endIndex) {
                let tail = code[r.upperBound...]
                let call = tail.prefix { $0 != ")" }
                if call.contains("bytes:") {
                    offenders.append(url.path.replacingOccurrences(of: root.path + "/", with: ""))
                }
                from = r.upperBound
            }
        }
        XCTAssertGreaterThan(scanned, 20, "Sources を走査できていない（pin が空振りする）")
        XCTAssertEqual(offenders, [],
                       "InMemoryCredential(username:bytes:) の呼び出し、または init(username:bytes:) の宣言がある（consuming: &secret に移す。bytes: 版は削除済み）")
    }

    /// ★ driver が認証後に自分の参照を捨てても、provider の局所 `credentials` が残ると
    ///   `InMemoryCredential.deinit` のゼロ消去は `driver.run()` が戻るまで走らない。
    ///   driver の初期化子が閉じた直後に局所の参照を捨てる。
    func testProviderDropsItsCredentialReferenceRightAfterTheDriverIsBuilt() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        let code = Self.stripLineComments(src)
        let marker = "let driver = SSTPSessionDriver("
        let start = try XCTUnwrap(code.range(of: marker), "driver の生成を読めていない（pin が空振りする）")
        // 初期化子の閉じ括弧を括弧の釣り合いで探す。
        var depth = 1
        var close: String.Index?
        var i = start.upperBound
        while i < code.endIndex {
            let c = code[i]
            if c == "(" { depth += 1 }
            if c == ")" { depth -= 1; if depth == 0 { close = i; break } }
            i = code.index(after: i)
        }
        let end = try XCTUnwrap(close, "driver の初期化子の閉じ括弧が見つからない")
        let after = code[code.index(after: end)...]
        let window = after.split(separator: "\n", omittingEmptySubsequences: false).prefix(20)
            .joined(separator: "\n")
        let drop = try XCTUnwrap(window.range(of: "credentials = nil"),
                                 "driver の初期化子の直後 20 行以内に `credentials = nil` が無い（secret が driver.run() の間ずっと provider に残る）")
        let run = try XCTUnwrap(window.range(of: "driver.run()"),
                                "driver.run() の位置を読めていない（pin が空振りする）")
        XCTAssertLessThan(drop.lowerBound, run.lowerBound, "`credentials = nil` が driver.run() より後にある")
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
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
