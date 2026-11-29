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
        // 読み取りバッファをゼロ消去していること。
        XCTAssertTrue(code.contains("for i in buffer.indices { buffer[i] = 0 }"),
                      "読み取りバッファをゼロ消去していない")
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
        // v22 production has one lane; no provider-message inbox wait may
        // turn a failed root-file read into an implicit alternate transport.
        XCTAssertTrue(code.contains("guard resolution.wasExplicit, strategy == .rootFile"),
                      "provider が非明示/legacy strategy を root-file に暗黙 fallback している")
        XCTAssertFalse(code.contains("context.inbox.wait"),
                       "実機で届かなかった provider-message 待ちが runtime に残っている")
    }

    /// v22 production は rootFile だけを出荷選択肢にする。暗号化 transport
    /// のコア型は将来の再検証用に残るが、App/Provider runtime からは到達不能。
    func testProductionCredentialLaneIsRootFileOnly() throws {
        let tunnel = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        let app = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        let strategy = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPCore/CredentialStrategy.swift"), encoding: .utf8)
        let store = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPApp/CredentialStrategyStore.swift"), encoding: .utf8)

        XCTAssertTrue(strategy.contains("availableCases: [CredentialStrategy] = [.rootFile]"),
                      "production selectable/default lane が rootFile だけではない")
        XCTAssertTrue(strategy.contains("parsed == .rootFile"),
                      "legacy appSupplied が resolve で rootFile に移行されていない")
        XCTAssertTrue(store.contains("CredentialStrategy.appSupplied.rawValue"),
                      "保存済み appSupplied の明示移行を検出できない")
        XCTAssertTrue(store.contains("CredentialStrategy.rootFile.rawValue"),
                      "legacy lane を rootFile へ書き戻していない")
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

        XCTAssertGreaterThanOrEqual(tunnel.components(separatedBy: "inbox.clear()").count - 1, 3,
                                    "start/stop/異常終了の stale credential 消去が揃っていない")
        XCTAssertTrue(tunnel.contains("let resolution = CredentialStrategy.resolve(configuration: conf)"),
                      "strategy を構成から解決していない")
        XCTAssertTrue(tunnel.contains("guard resolution.wasExplicit, strategy == .rootFile"),
                      "provider runtime が非明示 strategy を接続前に拒否していない")
        XCTAssertTrue(app.contains("資格情報経路は root-file のみ有効です"),
                      "App の unavailable strategy error が旧 lane を示している")
        XCTAssertFalse(tunnel.contains("receiver.open(messageData)"),
                       "runtime から到達不能な provider-message 復号を残している")
        XCTAssertFalse(tunnel.contains("ProviderMessage.optionsKey"),
                       "旧 credential options key を provider が読む")
        XCTAssertFalse(tunnel.contains("credential accepted"),
                       "到達不能な暗号化資格情報 ACK が runtime に残っている")
    }

    /// 既存構成を再利用しても、旧 passwordReference が NetworkExtension
    /// configuration/status surface に残らない。
    func testNonSystemCredentialStrategiesClearLegacyPasswordReferenceBeforeSaving() throws {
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
        let productionCode = code.components(separatedBy: "func startGateBProbe").first ?? code
        XCTAssertEqual(productionCode.components(separatedBy: "proto.passwordReference = nil").count - 1, 1,
                       "production lane の旧 passwordReference 消去が無いか、条件付きでない")
        let gateBCode = code.components(separatedBy: "func startGateBProbe").dropFirst().joined()
        XCTAssertTrue(gateBCode.contains("proto.passwordReference = nil"),
                      "Gate B は非秘密経路として旧 passwordReference を clear する")

        // この保護は connect の strategy capture 後、構成保存前に置く。
        let capture = try XCTUnwrap(code.range(of: "let selectedStrategy = credentialStrategy"))
        let clearRange = try XCTUnwrap(code.range(of: "proto.passwordReference = nil"))
        let saveRange = try XCTUnwrap(code.range(of: "try await manager.saveToPreferences()"))
        XCTAssertLessThan(capture.lowerBound, clearRange.lowerBound,
                          "strategy capture より前に passwordReference を消している")
        XCTAssertLessThan(clearRange.lowerBound, saveRange.lowerBound,
                          "passwordReference の消去が構成保存より後になっている")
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

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
