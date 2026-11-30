// CredentialLaneUIPinTests.swift — 資格情報 lane の画面側の構造 pin。
//
// ★ なぜソース走査なのか:
//   SwiftUI のビューは `swift test` で描画できない（AppKit の画面も、
//   `SecureField` に打つ操作も再現できない）。だから「入力欄が正しい lane の
//   分岐の中にだけある」「秘密を String に残さない」「保存の順序が
//   プロファイル → キーチェーンである」といった**構造**を、
//   `ProfilePersistencePinTests` と同じ流儀で固定する。
//   見た目そのものは利用者ゲート（計画 A §4 WP2 オラクル 3）。

import Foundation
import XCTest
@testable import SSTPApp
import SSTPCore

final class CredentialLaneUIPinTests: XCTestCase {

    private static let sheetPath = "Sources/SSTPApp/ProfileEditorSheet.swift"
    private static let settingsPath = "Sources/SSTPApp/SettingsView.swift"
    private static let laneDescriptionPath = "Sources/SSTPApp/LaneDescription.swift"

    private static func code(of relativePath: String) throws -> String {
        let source = try ContractSource.text(of: relativePath)
        return source.split(separator: "\n", omittingEmptySubsequences: false)
            .map(ContractSource.stripComment)
            .joined(separator: "\n")
    }

    // MARK: - 1. `SecureField` は keychainReference 分岐の中にだけある

    /// パスワード入力欄が rootFile lane の画面にも出ると、**置き場所の無い秘密を
    /// 打たせる**ことになる（rootFile は root 専用ファイルが唯一の入り口）。
    func testTheSecureFieldExistsOnlyInsideTheKeychainReferenceBranch() throws {
        let code = try Self.code(of: Self.sheetPath)
        // 観測床: 走査対象が本物であること。
        XCTAssertTrue(code.contains("struct ProfileEditorSheet"),
                      "編集シートの実装を読めていない（pin が空振りする）")

        XCTAssertEqual(code.components(separatedBy: "SecureField(").count - 1, 1,
                       "SecureField が 0 個か 2 個以上ある（lane 分岐の外に漏れている疑い）")

        let laneArm = try XCTUnwrap(code.range(of: "case .keychainReference:"),
                                    "資格情報の入力面に keychainReference の分岐が無い")
        let field = try XCTUnwrap(code.range(of: "SecureField("))
        XCTAssertLessThan(laneArm.lowerBound, field.lowerBound,
                          "SecureField が keychainReference の分岐より前にある")

        // 宣言 1 つ分に絞った検査（索引の前後関係だけでは、別の関数へ移っても通る）。
        let keychainBody = try XCTUnwrap(
            Self.functionBody(of: "private func keychainReferenceFields(", in: code),
            "keychainReference lane の入力面の関数が無い")
        XCTAssertTrue(keychainBody.contains("SecureField("),
                      "SecureField が keychainReference lane の入力面に無い")
        let rootFileBody = try XCTUnwrap(
            Self.functionBody(of: "private func terminalInstructions(", in: code),
            "rootFile lane の案内の関数が無い")
        XCTAssertFalse(rootFileBody.contains("SecureField("),
                       "rootFile lane の案内に SecureField がある（置き場所の無い秘密を打たせる）")
    }

    /// ★ 上の切り出しが**実際に発火する**ことを合成入力で確かめる。
    ///   固定長の窓にすると次の関数の中身を拾い、分岐の外へ出しても緑になる。
    func testTheDeclarationWindowDoesNotLeakIntoTheNextFunction() throws {
        let synthetic = """
            struct ProfileEditorSheet: View {

                @ViewBuilder
                private func terminalInstructions(_ p: ConnectionProfile?) -> some View {
                    Text("sudo ...")
                }

                @ViewBuilder
                private func keychainReferenceFields(_ p: ConnectionProfile?) -> some View {
                    SecureField("パスワード", text: $password)
                }
            }
            """
        let rootFileBody = try XCTUnwrap(
            Self.functionBody(of: "private func terminalInstructions(", in: synthetic))
        XCTAssertFalse(rootFileBody.contains("SecureField("),
                       "窓が次の宣言へ流れ込んでいる（pin が空振りする）")
        let keychainBody = try XCTUnwrap(
            Self.functionBody(of: "private func keychainReferenceFields(", in: synthetic))
        XCTAssertTrue(keychainBody.contains("SecureField("),
                      "窓が短すぎて本文を読めていない")
    }

    /// ★ V3 WP-D 決定 1・5: keychainReference lane に**保存トグルを置かない**。
    ///
    ///   旧 pin は「トグルの既定が on」を固定していたが、トグル自体が
    ///   「off で保存」＝設定とキーチェーンの実体が食い違う状態を作れる面だった
    ///   （`commitSecureProfile` はその組み合わせを拒否するだけで、利用者は
    ///   なぜ保存できないのか分からない）。消す手段は削除ボタン 1 つに寄せる。
    func testTheKeychainLanePageHasNoSaveToggleAndKeepsItsDeleteButton() throws {
        let code = try Self.code(of: Self.sheetPath)
        let body = try XCTUnwrap(
            Self.functionBody(of: "private func keychainReferenceFields(", in: code),
            "keychainReference lane の入力面の関数が無い")

        XCTAssertFalse(body.contains("Toggle("),
                       "keychainReference 分岐にトグルがある（保存しない選択を作れてしまう）")
        XCTAssertFalse(code.contains("savesPassword"),
                       "保存トグルの状態がまだ残っている")

        // 残る事実だけを pin する。
        XCTAssertTrue(body.contains("SecureField("), "パスワードの入力欄が無い")
        // 1 ページ構成では、ユーザーの入力欄がパスワード欄のすぐ上にある。読み取り専用の
        // ユーザーID の行を重ねて出さない（同じ値が 2 回並ぶ）。
        XCTAssertFalse(body.contains("ユーザーID"), "パスワード欄の上にユーザーID の行が重複している")
        // ★ WP19: 「保存済み」の文言は `KeychainFieldPresentation` へ移った。画面がその
        //   状態行を描くことをここで、文言そのものを `PresentationKeychainFieldTests`
        //   （`testEveryAvailabilityAndCredentialIDCombinationMatchesTheFormerView`）で固定する。
        XCTAssertTrue(body.contains("statusLabel(field.status)"), "保存状態の行を描いていない")
        XCTAssertEqual(KeychainFieldPresentation(availability: .present, hasCredentialID: true)
                        .status?.text, "保存済み（更新するには入力）", "保存済みの表示が無い")
        XCTAssertTrue(body.contains("保存したパスワードを削除"), "削除ボタンが無い")

        // ★ 検出力の自己確認: 編集画面の `Toggle(`（自動再接続）は存在する
        //   ので、上の XCTAssertFalse は「窓が効いている」ことに依存している。
        XCTAssertTrue(code.contains("Toggle(\"切れたら自動で張り直す\""),
                      "走査対象（自動再接続のトグル）が消えている = 窓の検査が空振り")
    }

    // MARK: - 2. 秘密の扱い（inout バッファ・ゼロ消去・String を残さない）

    func testTheEnteredSecretIsHandedOverAsAByteBufferAndWipedAfterwards() throws {
        let code = try Self.code(of: Self.sheetPath)
            + Self.code(of: "Sources/SSTPApp/SecureProfileEditorSession.swift")

        XCTAssertTrue(code.contains("KeychainCredentialStore.store("),
                      "入力したパスワードをキーチェーンへ保存していない")
        XCTAssertTrue(code.contains("secret: &"),
                      "秘密を inout で渡していない（呼び出し側バッファがゼロ消去されない）")
        XCTAssertTrue(code.contains("init(scope: KeychainScope = .production)"),
                      "本番 scope でキーチェーンを触っていない")
        XCTAssertTrue(code.contains("[UInt8](password.utf8)"),
                      "入力を [UInt8] のバッファへ写していない")
        XCTAssertTrue(code.contains("password = \"\""),
                      "@State の文字列を保存後に空へ戻していない")
        XCTAssertTrue(code.contains("zeroize(&bytes)"),
                      "入力バッファを zeroize(&bytes) で消去していない")

        // 秘密をログ・文字列補間へ載せていないこと。
        for forbidden in ["\\(password)", "\\(bytes)", "\\(secret)", "print(password",
                          "password, privacy", "bytes, privacy"] {
            XCTAssertFalse(code.contains(forbidden), "秘密を補間/ログに載せている: \(forbidden)")
        }

        // ★ 検査の検出力の自己確認: 合成入力が実際に一致すること。
        XCTAssertTrue("Text(\"pw=\\(password)\")".contains("\\(password)"),
                      "検査語が合成入力に一致しない（空振り）")
    }

    /// ★ V3 WP-D で書き直した pin。
    ///
    ///   旧 pin は「`onCommit(profile)` が `KeychainCredentialStore.store(` より
    ///   前にある」（§2.6 の順序）を索引比較で見ていたが、その字面はどちらも
    ///   **到達不能になった rootFile lane 側のコード**に属していた。現行の
    ///   keychainReference lane は世代方式（新項目を作って読み戻し、そのあとで
    ///   プロファイルの参照を切り替える）なので順序は逆で、旧 pin は
    ///   「消すべきコードが残っていること」を要求していた。
    ///
    ///   実際の順序（store → verify → publish → retire）は
    ///   `SecureProfileCommitTests` が**注入したクロージャで実行して**固定する。
    ///   ここで pin するのは、その実行器へ渡す ID が**未使用の新しい UUID** で
    ///   あること — プロファイルの id を使うと世代を分けられず、保存の途中で
    ///   落ちたときに「参照だけ新しく、項目は壊れている」状態が残る。
    func testTheKeychainItemIsCreatedUnderAFreshGenerationIDNotTheProfileID() throws {
        let code = try Self.code(of: Self.sheetPath)
            + Self.code(of: "Sources/SSTPApp/SecureProfileEditorSession.swift")
        XCTAssertTrue(code.contains("let generation = UUID()"),
                      "新世代の ID を新しく作っていない")
        XCTAssertTrue(code.contains("newGeneration: generation"),
                      "新世代の ID を保存の実行器へ渡していない")
        XCTAssertFalse(code.contains("profileID: profile.id"),
                       "キーチェーン項目をプロファイルの id で作っている（世代を分けられない）")
        XCTAssertTrue(code.contains("KeychainCredentialStore.store("),
                      "入力したパスワードをキーチェーンへ保存していない")
    }

    /// 現行経路は `SecureProfileCommit` を通る。到達不能だった旧 2 段構造
    /// （`ProfileCommitDecision.preflight` + `ProfileCommitTransaction.run`）が
    /// 復活していないことも併せて固定する — あの分岐は rootFile lane からしか
    /// 呼ばれず、rootFile では `CredentialAction` が常に `.none` なので、
    /// テストが 22 本緑でも利用者の保存は 1 行も試されていなかった。
    func testTheSheetCommitsThroughTheWiredSecureCommitExecutor() throws {
        let code = try Self.code(of: Self.sheetPath)
            + Self.code(of: "Sources/SSTPApp/SecureProfileEditorSession.swift")
        // ★ V3 WP-A: シートは `JournaledSecureCommit.run` を呼ぶ形になった
        //   （各段をディスクのジャーナルへ記録するため）。その中から
        //   `SecureProfileCommit.run` を呼んでいることを**下で**確かめるので、
        //   保存の判定と順序が別経路へ分岐していないことは保たれている。
        XCTAssertTrue(code.contains("JournaledSecureCommit.run("),
                      "現行経路の実行器（JournaledSecureCommit）を呼んでいない")
        let journaled = try Self.code(of: "Sources/SSTPApp/CredentialJournal.swift")
        XCTAssertTrue(journaled.contains("SecureProfileCommit.run("),
                      "ジャーナル付きの配線が保存の実行器（SecureProfileCommit）を通っていない")
        // `Self.code(of:)` は行コメントを落としてから渡すので、散文に残る
        // 「旧 API を消した」という説明では発火しない（コードだけを見る）。
        for gone in ["ProfileCommitDecision", "ProfileCommitTransaction",
                     "savesPassword", "onRestore", "onRemove"] {
            XCTAssertFalse(code.contains(gone),
                           "到達不能だった旧 API が残っている: \(gone)")
        }
        // ★ 検査の検出力の自己確認: 走査対象からコメントが落ちていること。
        XCTAssertFalse(code.contains("ProfileCommitDecision.preflight"),
                       "コメントを落とせていない（この pin は字面に反応してしまう）")
        // 判定は純粋関数側にある（`@State` を直接読む判定を画面へ戻さない）。
        let executor = try Self.code(of: "Sources/SSTPApp/CredentialGenerationTransaction.swift")
        XCTAssertTrue(executor.contains("SecureCommitPlan.plan("),
                      "実行器が判定表を通っていない")
        XCTAssertTrue(executor.contains("CredentialGenerationTransaction.run("),
                      "実行器が世代トランザクションを通っていない")
    }

    /// 保存済みパスワードの削除ボタンがこの画面にあること（消す手段の無い保存を作らない）。
    func testTheSheetCanDeleteAStoredPassword() throws {
        let code = try Self.code(of: Self.sheetPath)
        XCTAssertTrue(code.contains("editor.delete("), "画面が編集セッションの削除を呼ばない")
        let session = try Self.code(of: "Sources/SSTPApp/SecureProfileEditorSession.swift")
        XCTAssertTrue(session.contains("KeychainCredentialStore.delete("),
                      "検証済みセッションから実際の削除へ到達しない")
        XCTAssertTrue(code.contains("保存したパスワードを削除"),
                      "削除ボタンの文言が無い")
        XCTAssertTrue(session.contains("KeychainCredentialStore.credentialExists("),
                      "保存済みかどうかを表示していない（利用者は入力の必要性を判断できない）")
    }

    // MARK: - 2b. 削除の残存確認: 確認不能を「保存なし」に読み替えない（Codex 第三者監査 round 1 指摘 2）

    /// `deleteStoredPassword` の宣言 1 つ分の本体だけを切り出す（次の宣言
    /// `refreshStoredPasswordFlag` の手前まで）。固定長の窓にすると、次の関数が
    /// 別処理を拾って誤検出する。確認と保存判定は共通の編集セッションが持つ。
    private static func deleteStoredPasswordBody(in code: String) -> String? {
        guard let start = code.range(of: "private func deleteStoredPassword(") else { return nil }
        guard let end = code.range(of: "private func refreshStoredPasswordFlag(",
                                   range: start.upperBound..<code.endIndex) else { return nil }
        return String(code[start.upperBound..<end.lowerBound])
    }

    /// 削除後の残存確認そのものが失敗した（`credentialExists` が throw した）ときに
    /// `hasCredential`（`try?` でエラーを `false` に潰す）へフォールバックしては
    /// ならない——確認不能を「保存されていない」と描くと、削除が実際には失敗して
    /// パスワードが残っているのに、画面は「まだ保存されていません」に見えてしまう。
    func testDeleteStoredPasswordDoesNotFallBackToHasCredentialWhenExistenceIsUnconfirmable() throws {
        let code = try Self.code(of: Self.sheetPath)
        guard let body = Self.deleteStoredPasswordBody(in: code) else {
            return XCTFail("deleteStoredPassword / refreshStoredPasswordFlag の宣言が見つからない"
                           + "（pin が空振りする）")
        }

        XCTAssertFalse(body.contains("hasCredential("),
                       "確認不能な残存確認で hasCredential( を使っている"
                       + "（throw を「無い」に読み替える fail-open）: \(body)")
        XCTAssertTrue(body.contains("editor.delete("), "実行テスト済みの削除処理を呼ばない")
        let session = try Self.code(of: "Sources/SSTPApp/SecureProfileEditorSession.swift")
        XCTAssertFalse(session.contains("hasCredential("))
        XCTAssertTrue(session.contains("KeychainCredentialStore.credentialExists("))
        XCTAssertTrue(session.contains("availability = .unverified"))

        // ★ 検出力の自己確認: `hasCredential(` を含む合成入力には実際に反応すること。
        let synthetic = "private func deleteStoredPassword(_ p: Int) { hasCredential( }\n"
            + "    private func refreshStoredPasswordFlag("
        let syntheticBody = try XCTUnwrap(Self.deleteStoredPasswordBody(in: synthetic))
        XCTAssertTrue(syntheticBody.contains("hasCredential("),
                      "検査語が合成入力に一致しない（空振り）")
    }

    /// 確認不能は専用の UI 状態（`storedPasswordUnverified`）を持ち、
    /// どちらか（保存済み／未保存）へ寄せずに画面へ出す。削除ボタンは
    /// 消さない（利用者が再試行できるべき）。
    func testStoredPasswordUnverifiedHasItsOwnUIBranchAndKeepsTheDeleteButton() throws {
        let code = try Self.code(of: Self.sheetPath)
        XCTAssertTrue(code.contains("editor.availability == .unverified"),
                      "確認不能を持つ専用の状態が無い")
        // ★ WP19: 文言は `KeychainFieldPresentation` へ移った（真理値表は
        //   `PresentationKeychainFieldTests.testUnverifiedIsItsOwnStatusAndKeepsTheDeleteButton`）。
        //   ここでは実際の値と、下の確認不能の腕がその状態行を描くことを見る。
        XCTAssertEqual(KeychainFieldPresentation(availability: .unverified, hasCredentialID: true)
                        .status?.text, "保存状態を確認できません", "確認不能の文言が画面に無い")

        guard let start = code.range(of: "if storedPasswordUnverified") else {
            return XCTFail("storedPasswordUnverified の分岐が画面に無い")
        }
        guard let elseIf = code.range(of: "} else if hasStoredPassword",
                                      range: start.upperBound..<code.endIndex) else {
            return XCTFail("hasStoredPassword 分岐が見つからない（窓の終端を決められない）")
        }
        let branch = String(code[start.upperBound..<elseIf.lowerBound])
        XCTAssertTrue(branch.contains("deleteStoredPassword(profile)"),
                      "確認不能の表示から削除ボタンが消えている（利用者が再試行できない）: \(branch)")
        XCTAssertTrue(branch.contains("statusLabel(field.status)"),
                      "確認不能の腕が状態行を描いていない: \(branch)")
    }

    // MARK: - 3. 設定画面: 選択肢は packaging が決める / 断定しない文言

    func testTheSettingsPickerOffersOnlyTheLanesOfThisPackaging() throws {
        let code = try Self.code(of: Self.settingsPath)
        XCTAssertTrue(code.contains("struct SettingsView"),
                      "設定画面の実装を読めていない（pin が空振りする）")
        XCTAssertFalse(code.contains("ForEach(CredentialStrategy.availableCases"),
                       "配布形態に関係なく全 lane を並べている（未配線 lane を選べる）")
        XCTAssertTrue(code.contains("selectableStrategies"),
                      "packaging で絞った選択肢を使っていない")
    }

    /// U2（appex から読めるか／別 OS ユーザーから読めないか）は**未測定**なので、
    /// keychainReference について断定形を書いてはならない。
    ///
    /// ★ V3 WP-B: 「login キーチェーン」の語を落とした。現行方式は
    ///   **Data Protection キーチェーン**（明示的な共有 access group 付き）で、
    ///   ファイル型の login キーチェーンではない（`KeychainScope` の
    ///   `kSecUseDataProtectionKeychain` / docs/appstore-credential-implementation.md）。
    ///   散文が実装の逆方向へ腐るのを塞ぐ。「設計上」と「実機で測定中」を
    ///   分ける既存の形はそのまま保つ。
    ///
    /// ★ WP19: 説明の判断は `LaneDescription` へ移った。字面の並びはその宣言ファイルで見て、
    ///   設定画面はそれを描くことだけを見る。lane ごとの実際の値（「設計上」→「測定中」の並び、
    ///   keychainReference が断定文に落ちないこと）は `PresentationLaneDescriptionTests`
    ///   （`testTheKeychainLaneNeverClaimsTheUnmeasuredCrossUserResult` と全 lane の表）が実行して固定する。
    func testTheKeychainLaneDescriptionDoesNotClaimTheUnmeasuredCrossUserResult() throws {
        let settings = try Self.code(of: Self.settingsPath)
        XCTAssertTrue(settings.contains("LaneDescription(strategy: strategy)"),
                      "設定画面が lane の説明を表示型から取っていない")
        let code = try Self.code(of: Self.laneDescriptionPath)
        // ソースでは 2 つのリテラルを `+` で繋いでいるので、断片ごとに見て
        // 並び順も確かめる（連結後の 1 文字列は源には現れない）。
        let designClaim = "設計上このアプリと VPN 拡張だけが読める Data Protection キーチェーンに保存します"
        let notMeasuredYet = "（別 OS ユーザー・他アプリからの読み取り不可は実機で測定中）"
        let design = try XCTUnwrap(code.range(of: designClaim),
                                   "keychainReference の説明（設計上の主張）が無い")
        let pending = try XCTUnwrap(code.range(of: notMeasuredYet),
                                    "keychainReference の説明が未測定を明示していない")
        XCTAssertLessThan(design.upperBound, pending.lowerBound,
                          "「測定中」の但し書きが主張より前にある（文として読めない）")

        let flatClaim = "この Mac の他の OS ユーザーからは読めません"
        let lane = try XCTUnwrap(code.range(of: "case .keychainReference:"),
                                 "説明文に keychainReference の分岐が無い")
        let assertive = try XCTUnwrap(code.range(of: flatClaim),
                                      "rootFile 側の断定文が消えている（既存文言は変えない）")
        XCTAssertLessThan(lane.lowerBound, assertive.lowerBound,
                          "keychainReference が断定文の側に落ちている（U2 未測定なのに断定する）")

        // ★ 画面に出す文言（コメントは除く）に旧方式の語を残さない。
        //   `CredentialSetupInstructions` 側の同じ pin（`CredentialSetupInstructionsTests`）
        //   と対で、設定画面と登録ダイアログの両方を塞ぐ。
        for stale in ["login キーチェーン", "ログインキーチェーン"] {
            XCTAssertFalse(code.contains(stale) || settings.contains(stale),
                           "設定画面の文言に旧方式（ファイル型 login キーチェーン）の語が残っている: \(stale)")
        }
    }

    /// ★ 実行テストの穴を塞ぐ pin。
    ///
    ///   `AppPackagingTests` の「既定は packaging が決める」「受理される lane は
    ///   拒否理由で落ちない」の 2 本は、App Group コンテナが**見える**環境では
    ///   利用者の実設定に触れるので skip する（実測: このテストホストでは見える）。
    ///   skip した先の配線を誰も見ないと、`AppPackaging.defaultStrategy` を作った
    ///   だけで `current` が使っていない状態が緑になる。だからここで固定する。
    func testTheStoreActuallyWiresThePackagingIntoItsDefaultAndItsAcceptance() throws {
        let code = try Self.code(of: "Sources/SSTPApp/CredentialStrategyStore.swift")
        XCTAssertTrue(code.contains("enum CredentialStrategyStore"),
                      "経路の永続化の実装を読めていない（pin が空振りする）")

        XCTAssertTrue(code.contains("AppPackaging.defaultStrategy(for: packaging)"),
                      "既定 lane を packaging から取っていない")
        // WP3: 非明示（設定なし・壊れ・legacy）に加えて、明示だが配布形態の選択肢に
        // 無い保存値（他 packaging の残骸）も既定へ倒す（fail-closed の抜け穴対処）。
        XCTAssertTrue(code.contains("guard resolution.wasExplicit,"),
                      "非明示（設定なし・壊れ・legacy）を packaging の既定へ倒す判定を読めていない")
        XCTAssertTrue(code.contains("AppPackaging.selectableStrategies(for: packaging).contains(resolution.strategy) else {"),
                      "配布形態の選択肢に無い明示値を packaging の既定へ倒していない")

        // 受理判定は**コンテナに触れる前**に置く（fail-closed）。後ろに置くと、
        // 合わない lane をファイルへ書いてから拒否する形になりうる。
        let check = try XCTUnwrap(code.range(of: "rejection(of: strategy, for: packaging)"),
                                  "save が受理判定を呼んでいない")
        // `current` 側にも `guard let url` があるので、save 固有の文言で位置を取る。
        let container = try XCTUnwrap(code.range(of: "App Group コンテナが取れません。"),
                                      "save がコンテナを取る箇所を読めていない")
        XCTAssertLessThan(check.lowerBound, container.lowerBound,
                          "受理判定が保存先へ触れた後になっている")
    }

    /// ★ 計画 C C16: legacy lane の書き戻しは起動時に 1 回だけ（`SSTPClientApp.init`）。
    ///   `current` は読むだけなので、この呼び出しが消えると legacy 値は移行されないまま残る
    ///   （解決は既定へ倒れるので画面からは気づけない）。
    func testTheAppMigratesTheLegacyLaneOnceAtLaunch() throws {
        let app = try Self.code(of: "Sources/SSTPApp/SSTPClientApp.swift")
        let initBody = try XCTUnwrap(app.range(of: "init() {"), "SSTPClientApp.init を読めていない（pin が空振りする）")
        let body = try XCTUnwrap(app.range(of: "var body: some Scene"), "SSTPClientApp.body を読めていない")
        let migration = try XCTUnwrap(app.range(of: "CredentialStrategyStore.migrateLegacyIfNeeded()"),
                                      "起動時に legacy lane を移行していない")
        XCTAssertTrue(initBody.upperBound <= migration.lowerBound && migration.upperBound <= body.lowerBound,
                      "移行の呼び出しが init の中にない")

        let store = try Self.code(of: "Sources/SSTPApp/CredentialStrategyStore.swift")
        XCTAssertEqual(store.components(separatedBy: "storage.write(").count - 1, 2,
                       "書き込みは save と migrateLegacyIfNeeded の 2 箇所だけのはず（current が書き戻していないか）")
    }

    // MARK: - 4. appex ではシステム拡張の導入面を出さない / 問い合わせない

    /// `refreshInstalledState()` の呼び出しは **packaging を見る 1 箇所**だけを通す。
    /// 直接呼ぶ場所が増えると、appex 版で「未インストール」と表示し続ける
    /// （拡張が存在しないので必ずそうなる）＝画面が嘘をつく。
    func testTheInstalledStateIsOnlyQueriedThroughThePackagingGate() throws {
        let files = try ContractSource.swiftFiles(under: "Sources/SSTPApp")
        XCTAssertGreaterThanOrEqual(files.count, 10, "走査したファイルが少なすぎる")
        let callers = files.filter { $0.code.contains("refreshInstalledState()") }
            .map(\.relativePath).sorted()
        XCTAssertEqual(callers,
                       ["Sources/SSTPApp/AppPackaging.swift",
                        "Sources/SSTPApp/SystemExtensionInstaller.swift"],
                       "packaging ゲートを通らない refreshInstalledState 呼び出しがある")

        let gate = try Self.code(of: "Sources/SSTPApp/AppPackaging.swift")
        XCTAssertTrue(gate.contains("guard AppPackaging.managesSystemExtension")
                      || gate.contains("guard Self.managesSystemExtension")
                      || gate.contains("guard managesSystemExtension"),
                      "ゲートが packaging を見ていない")

        for path in ["Sources/SSTPApp/SettingsView.swift",
                     "Sources/SSTPApp/SSTPClientApp.swift"] {
            let code = try Self.code(of: path)
            XCTAssertTrue(code.contains("refreshInstalledStateIfManaged()"),
                          "\(path) がゲート経由で問い合わせていない")
        }
    }

    /// 導入 UI（「インストール / 有効化」「無効化」）は sysex のときだけ描く。
    func testTheSystemExtensionInstallUIIsGatedByThePackaging() throws {
        for path in [Self.settingsPath, "Sources/SSTPApp/MainWindowView.swift"] {
            let code = try Self.code(of: path)
            let gate = try XCTUnwrap(code.range(of: "AppPackaging.managesSystemExtension"),
                                     "\(path) がシステム拡張の面を packaging で絞っていない")
            let marker = path == Self.settingsPath ? "インストール / 有効化" : "システム拡張"
            let ui = try XCTUnwrap(code.range(of: marker),
                                   "\(path) の走査対象（\(marker)）が消えている")
            XCTAssertLessThan(gate.lowerBound, ui.lowerBound,
                              "\(path) のシステム拡張の面がゲートより前にある")
        }
    }

    // MARK: - 5. 「保存されていません」で編集シートを資格情報から開く

    func testAMissingStoredPasswordReopensTheCredentialPage() throws {
        let coordinator = try Self.code(of: "Sources/SSTPApp/SessionCoordinator.swift")
        XCTAssertTrue(coordinator.contains("case TunnelController.Failure.credentialNotStored = error"),
                      "接続失敗の判別に型付きエラー（credentialNotStored）を使っていない")
        XCTAssertFalse(coordinator.contains("CredentialLaneMessages.notStored"),
                       "接続失敗の判別が文言の部分一致に戻っている")
        XCTAssertTrue(coordinator.contains("beginEditingSelectedProfile(startingAt: .credential)"),
                      "資格情報から開き直していない")
        let sheet = try Self.code(of: Self.sheetPath)
        XCTAssertTrue(sheet.contains("beginEditor(at: initialPage)"),
                      "シートが initialPage を見ていない")
        // 1 ページ構成では「資格情報から開く」= パスワード欄に入力の焦点を置いて開く。
        XCTAssertTrue(sheet.contains("passwordFocused = initial == .credential"),
                      "資格情報から開く指定でパスワード欄に焦点を置いていない")
        let keychainBody = try XCTUnwrap(Self.functionBody(of: "private func keychainReferenceFields(", in: sheet))
        XCTAssertTrue(keychainBody.contains(".focused($passwordFocused)"), "焦点の印がパスワード欄に付いていない")
        // 保存状態（保存済み・未保存）は開いたときに読み直す（旧形式の項目は begin が見ない）。
        let begin = try XCTUnwrap(Self.functionBody(of: "private func beginEditor(", in: sheet))
        let guardLine = try XCTUnwrap(begin.range(of: "guard editor.begin("))
        let refresh = try XCTUnwrap(begin.range(of: "refreshStoredPasswordFlag("), "開いたときに保存状態を読み直していない")
        XCTAssertLessThan(guardLine.lowerBound, refresh.lowerBound)
    }

    /// 入力途中（どこかの欄が空・不正）でも、資格情報の表示は**保存されている接続先**から作る。
    /// 入力中の値（検査に通らないと nil）から作ると、旧形式の案内が出たり削除が押せなくなったりする。
    func testTheCredentialSectionUsesTheSavedIdentityNotTheLiveDraft() throws {
        let sheet = try Self.code(of: Self.sheetPath)
        let begin = try XCTUnwrap(Self.functionBody(of: "private func beginEditor(", in: sheet))
        XCTAssertTrue(begin.contains("identity = try? draft?.validated()"), "開いた時点の接続先を控えていない")
        let form = try XCTUnwrap(Self.functionBody(of: "private func form(", in: sheet))
        XCTAssertTrue(form.contains("credentialSection(identity, username: current.username)"),
                      "資格情報の入力面に入力中の値を渡している")
        // rootFile lane の案内は入力中のユーザー名（前後の空白を除く）に追従し、コピー済みの印は変わったら消す。
        let section = try XCTUnwrap(Self.functionBody(of: "private func credentialSection(", in: sheet))
        XCTAssertTrue(section.contains("terminalInstructions(username: username.trimmingCharacters(in: .whitespacesAndNewlines))"),
                      "案内のコマンドが入力中のユーザー名から作られていない")
        let terminal = try XCTUnwrap(Self.functionBody(of: "private func terminalInstructions(", in: sheet))
        XCTAssertTrue(terminal.contains(".disabled(username.isEmpty)"), "ユーザー名が空でもコピーできる")
        XCTAssertTrue(terminal.contains(".onChange(of: command) { _, _ in copied = false }"),
                      "ユーザー名を直した後も「コピーしました」が残る")
        // 保存ボタンは押せる（押すと何が悪いかを名指しする）。入力不正で黙って灰色にしない。
        XCTAssertTrue(sheet.contains(".disabled(editor.mustReopen)"), "保存ボタンが失敗ロック以外でも無効になる")
        let save = try XCTUnwrap(Self.functionBody(of: "private func save(", in: sheet))
        XCTAssertTrue(save.contains("credentialError = nil"), "入力の誤りの横に前回の保存失敗が残る")
    }

    /// 編集シートは 1 ページ（2026-11-30、利用者: ページを分ける利点が無い）。
    /// 資格情報の入力面（keychainReference ならパスワード欄、rootFile なら sstpcred の案内）は
    /// **ユーザーの欄のすぐ下**にあり、「次へ」を押さずに保存できる。
    func testTheEditorIsASinglePageWithTheCredentialUnderTheUserField() throws {
        let code = try Self.code(of: Self.sheetPath)
        XCTAssertFalse(code.contains("Button(\"次へ\")"), "2 ページ目へ進むボタンが残っている")
        XCTAssertFalse(code.contains("credentialConfirmation("), "2 ページ目の画面が残っている")
        let form = try XCTUnwrap(Self.functionBody(of: "private func form(", in: code), "編集画面の関数が無い")
        let user = try XCTUnwrap(form.range(of: "labelled(\"ユーザー\")"), "ユーザーの欄が無い")
        let credential = try XCTUnwrap(form.range(of: "credentialSection("), "資格情報の入力面が編集画面に無い")
        let auth = try XCTUnwrap(form.range(of: "labelled(\"認証\")"), "認証の行が無い")
        XCTAssertLessThan(user.lowerBound, credential.lowerBound, "資格情報の入力面がユーザーの欄より上にある")
        XCTAssertLessThan(credential.lowerBound, auth.lowerBound, "資格情報の入力面がユーザーの欄の直後にない")
        XCTAssertTrue(form.contains("save(binding.wrappedValue)"), "編集画面から保存できない")
        let save = try XCTUnwrap(Self.functionBody(of: "private func save(", in: code))
        XCTAssertTrue(save.contains("try current.validated()") && save.contains("commit(profile, strategy: editor.strategy)"),
                      "保存が検査を通した値を lane ごとの保存へ渡していない")
        let section = try XCTUnwrap(Self.functionBody(of: "private func credentialSection(", in: code))
        XCTAssertTrue(section.contains("case .keychainReference:") && section.contains("keychainReferenceFields(")
                      && section.contains("terminalInstructions("), "資格情報の入力面が lane で分岐していない")
    }

    /// WP18: `CredentialStrategyStore.current` はファイルを読む（C16 以降は読むだけ。legacy 値の書き戻しは起動時の移行が 1 回行う）。
    /// SwiftUI の `body` は打鍵ごとに評価されるので、シートはセッションが 1 回だけ解決した
    /// `editor.strategy` を使い、ストアを直接呼ばない。
    func testSheetNeverResolvesTheCredentialStrategyDirectly() throws {
        let sheet = try Self.code(of: Self.sheetPath)
        XCTAssertTrue(sheet.contains("struct ProfileEditorSheet"),
                      "編集シートの実装を読めていない（pin が空振りする）")
        XCTAssertFalse(sheet.contains("CredentialStrategyStore.current"),
                       "シートが body 評価の中で lane を解決している（セッションの strategy を使う）")
        XCTAssertTrue(sheet.contains("editor.strategy"),
                      "シートがセッションの解決済み lane を使っていない")
    }

    func testSheetEntryAndActionsUseTheExecutableSessionAndRespectItsFailureLock() throws {
        let sheet = try Self.code(of: Self.sheetPath)
        XCTAssertTrue(sheet.contains("@StateObject private var editor = SecureProfileEditorSession()"))
        XCTAssertTrue(sheet.contains(".onAppear { beginEditor(at: initialPage) }"))
        // ★ F7-05(a): `.form` を直書きすると、提示中のシートが別の接続先へ
        //   差し替わったときに `startingAt: .credential` の指定が失われる
        //   （「パスワードが保存されていません」で開き直す経路がこれ）。
        XCTAssertTrue(sheet.contains(".onChange(of: draft?.id) { _, _ in beginEditor(at: initialPage) }"),
                      "差し替え時に要求ページを捨てている")
        XCTAssertFalse(sheet.contains("beginEditor(at: .form)"),
                       "要求された開き方を無視して通常の開き方へ固定する呼び出しが残っている")
        XCTAssertTrue(sheet.contains("guard editor.begin(draft: &draft, packaging: AppPackaging.current)"))
        XCTAssertTrue(sheet.contains("editor.commit(profile: profile"))
        XCTAssertTrue(sheet.contains("password: &password, journal: journal, publish: onCommit"))
        XCTAssertTrue(sheet.contains("editor.delete(profile)"))
        XCTAssertTrue(sheet.contains("editor.mustReopen ? \"閉じる\" : \"キャンセル\""))
        XCTAssertEqual(sheet.components(separatedBy: ".disabled(profile == nil || editor.mustReopen)").count - 1, 2,
                       "削除ボタン2面が失敗ロックを尊重する")
        XCTAssertEqual(sheet.components(separatedBy: ".disabled(editor.mustReopen)").count - 1, 1,
                       "保存ボタンが失敗ロックを尊重する")
    }

    func testEditorAndKeychainSourcesDoNotInterpolateSecretValuesIntoDiagnostics() throws {
        for path in [Self.sheetPath, "Sources/SSTPApp/SecureProfileEditorSession.swift",
                     "Sources/SSTPKeychain/KeychainCredentialStore.swift"] {
            var code = try Self.code(of: path)
            if path == Self.sheetPath {
                // 兼用ファイル末尾の旧rootFile用CLI案内はユーザー名を意図的に表示する。
                // ここはApp Storeの編集画面本体を対象とし、各laneの案内は別テストで固定する。
                let boundary = try XCTUnwrap(code.range(of: "enum CredentialSetupInstructions"))
                code = String(code[..<boundary.lowerBound])
                XCTAssertTrue(code.contains("struct ProfileEditorSheet"))
            }
            XCTAssertFalse(code.isEmpty)
            // ★ V6-04 残り: ユーザーID は秘密と同じ扱いにする（新形式では
            //   キーチェーンの暗号化ペイロードの中にしか無い）。`draft` /
            //   `payload` の丸ごと補間も、中身にユーザーID・秘密が入る。
            for forbidden in ["\\(password)", "\\(bytes)", "\\(secret)", "\\(username)",
                              "\\(profile.username)", "\\(originalUsername)",
                              "\\(draft", "\\(payload",
                              "\\(resolved.secret)", "\\(resolved.username)", "print(password"] {
                XCTAssertFalse(code.contains(forbidden), "\(path): \(forbidden)")
            }
        }

        // ★ 検出力の自己確認: 追加した検査語が合成入力に実際に一致すること
        //   （一致しない語を並べても検査は常に緑になる）。
        for (sample, forbidden) in [("Text(\"u=\\(profile.username)\")", "\\(profile.username)"),
                                    ("Text(\"was=\\(originalUsername)\")", "\\(originalUsername)"),
                                    ("Text(\"d=\\(draft?.username)\")", "\\(draft"),
                                    ("log(\"p=\\(payload.count)\")", "\\(payload")] {
            XCTAssertTrue(sample.contains(forbidden),
                          "検査語が合成入力に一致しない（空振り）: \(forbidden)")
        }
    }

    /// F7-04: 旧形式（`credentialID == nil`）の保存に「空欄なら再利用」と案内しない。
    /// その経路は `SecureCommitPlan.plan` が `requireReentry` に倒すので、
    /// 空欄で保存すると必ず再入力要求になる＝案内が嘘になる。
    ///
    /// ★ WP19 で縮めた pin。旧 pin は `if profile?.credentialID == nil {` の字面と、その腕・
    ///   `} else {` の腕に置かれた 2 つの案内の順序を見ていた。判断は `KeychainFieldPresentation`
    ///   へ移り、意味（どの組み合わせでどの案内・どの欄の文言が出るか、profile が nil の行を
    ///   含む）は `PresentationKeychainFieldTests` の
    ///   `testTheReuseHintIsOnlyForTheNewFormatAndTheMigrationHintOnlyForTheLegacyOne` と
    ///   `testTheProfileMappingReproducesTheFormerOptionalChainIncludingNil` が実行して固定する。
    ///   ここに残すのは「view が表示型を描き、判断を view に戻していない」ことだけ。
    func testTheKeychainLanePageDrawsTheKeychainFieldPresentation() throws {
        let code = try Self.code(of: Self.sheetPath)
        let body = try XCTUnwrap(
            Self.functionBody(of: "private func keychainReferenceFields(", in: code),
            "keychainReference lane の入力面の関数が無い")

        XCTAssertTrue(body.contains(
            "KeychainFieldPresentation(availability: editor.availability, profile: profile)"),
                      "入力面が表示型を作っていない（判断が view に残っている疑い）")
        XCTAssertTrue(body.contains("SecureField(field.placeholder"),
                      "パスワード欄の文言を表示型から取っていない")
        XCTAssertTrue(body.contains("field.hint"), "案内文を表示型から取っていない")
        XCTAssertTrue(body.contains("field.showsDelete"), "削除ボタンの可視を表示型から取っていない")
        XCTAssertFalse(body.contains("credentialID"),
                       "旧形式／新形式の判定が view に戻っている（表示型の真理値表を迂回する）")
    }

    /// F7-05(b): 提示中の編集シートへは設定画面の「パスワードを再入力」が届かない
    /// （同じ id では `onChange` が発火しないし、`sheet(isPresented:)` の自前実装は
    /// 提示中に item が変わってもシートを差し替えない）。無反応のボタンを押させず、
    /// 先に閉じてもらう。
    func testTheReentryButtonIsDisabledWhileTheEditorSheetIsPresented() throws {
        let code = try Self.code(of: Self.settingsPath)
        let button = try XCTUnwrap(code.range(of: "Button(\"パスワードを再入力\")"),
                                   "再入力の導線が消えている")
        let rest = String(code[button.upperBound...])
        let disabled = try XCTUnwrap(
            rest.range(of: ".disabled(coordinator.editingProfile != nil)"),
            "編集シートが出ている間も押せる（押しても何も起きない）")
        // ★ WP19: 案内の文言と「編集中だけ出す」判断は `IntegrityEntryPresentation` へ移った
        //   （`PresentationIntegrityEntryTests.testEveryInputCombinationMatchesTheFormerSettingsView`
        //   が 48 行の表で固定）。ここでは画面がその値を無効化の後ろで描くことと、
        //   表示型へ渡す「編集中」が無効化と同じ式であることを見る。
        let hint = try XCTUnwrap(rest.range(of: "row.editingHint"),
                                 "押せない理由を画面に出していない")
        XCTAssertLessThan(disabled.lowerBound, hint.lowerBound,
                          "案内が無効化より前にある（別のボタンの案内を読んでいる疑い）")
        XCTAssertTrue(code.contains("isEditing: coordinator.editingProfile != nil"),
                      "表示型へ渡す「編集中」が無効化の条件と食い違う")
        let entry = JournalFixtures.entry(profile: UUID(), generation: UUID(), previous: nil,
                                          state: .published)
        XCTAssertEqual(IntegrityEntryPresentation(entry: entry, isUnverifiable: false,
                                                  needsReentry: true, isEditing: true).editingHint,
                       "編集画面を閉じてから操作してください", "押せない理由を画面に出していない")
    }

    /// 「保存されていません」は**型付きの case** で運ぶ（SC は文字列の部分一致で分岐しない）。
    /// ただし SC は `String(describing: error)` を `FAILED …` としてラダーへ出すので、
    /// description は従来の `.start(notStored)` と**完全に同じ**でなければならない
    /// （接頭辞「トンネルの開始に失敗: 」が落ちると画面の文言が変わる）。
    func testCredentialNotStoredDescribesExactlyLikeTheOldStartFailure() {
        XCTAssertEqual(
            String(describing: TunnelController.Failure.credentialNotStored),
            String(describing: TunnelController.Failure.start(CredentialLaneMessages.notStored)))
        XCTAssertEqual(
            String(describing: TunnelController.Failure.credentialNotStored),
            "トンネルの開始に失敗: パスワードが保存されていません")
    }

    /// 理由文字列は **1 箇所で宣言**する。TunnelController が投げる文言と
    /// SessionCoordinator が照合する文言が別々のリテラルだと、片方を直したときに
    /// 「接続は失敗するのに編集シートが開かない」黙った壊れ方になる。
    func testTheReasonStringIsDeclaredExactlyOnce() throws {
        XCTAssertEqual(CredentialLaneMessages.notStored, "パスワードが保存されていません")
        let files = try ContractSource.swiftFiles(under: "Sources/SSTPApp")
        let literal = "\"\(CredentialLaneMessages.notStored)"
        let declarers = files.filter { $0.code.contains(literal) }.map(\.relativePath).sorted()
        XCTAssertEqual(declarers, ["Sources/SSTPApp/TunnelController.swift"],
                       "「パスワードが保存されていません」がリテラルで複数箇所に散っている")
    }

    // MARK: - 宣言 1 つ分の切り出し

    /// `signature` から**次の宣言の手前まで**を返す。
    /// 固定長の窓にすると次の関数の中身を拾う（上の decoy テストがそれを固定している）。
    private static func functionBody(of signature: String, in code: String) -> String? {
        guard let range = code.range(of: signature) else { return nil }
        let after = code[range.upperBound...]
        let stops = ["\n    @ViewBuilder", "\n    func ", "\n    private func ",
                     "\n    var ", "\n    private var ", "\n    static func ",
                     "\n    // MARK:", "\n}"]
        let end = stops.compactMap { after.range(of: $0)?.lowerBound }.min() ?? after.endIndex
        return String(after[..<end])
    }
}
