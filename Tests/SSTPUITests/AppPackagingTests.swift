// AppPackagingTests.swift — 配布形態（sysex / appex）が lane の選択肢を決めることの pin。
//
// ★ なぜこれが要るか（WP1 の self-audit 指摘 P1）:
//   `CredentialStrategy.availableCases` に `.keychainReference` を足した時点で、
//   **sysex ビルドの設定画面から未配線の lane を選んで永続化できる**状態が作れた。
//   sysex（root）では login キーチェーンの項目を解決できない（F7 = −25300 実測）ので、
//   その状態は「接続できないのに保存できてしまう」詰みになる。
//   ⇒ 選択肢そのものを配布形態で絞り、保存も fail-closed で拒否する。
//
// ここは純ロジックなので `swift test` で確かめられる（画面は pin で固定する）。

import XCTest
@testable import SSTPApp
import SSTPCore

final class AppPackagingTests: XCTestCase {

    // MARK: - Info.plist の値の解釈

    /// 無い・型違い・未知の値は **sysex**（現行の挙動を黙って変えない。§2.3）。
    func testUnknownOrMissingPackagingValuesFallBackToSysex() {
        XCTAssertEqual(AppPackaging.read(from: nil), .sysex)
        XCTAssertEqual(AppPackaging.read(from: 23), .sysex)
        XCTAssertEqual(AppPackaging.read(from: ["appex"]), .sysex)
        XCTAssertEqual(AppPackaging.read(from: "APPEX"), .sysex, "大文字は未知の値として扱う")
        XCTAssertEqual(AppPackaging.read(from: "systemextension"), .sysex)
        XCTAssertEqual(AppPackaging.read(from: ""), .sysex)
    }

    /// 既知の値は素直に読む（前後の空白は落とす。plutil で書いた値の改行事故を吸収）。
    func testKnownPackagingValuesAreRead() {
        XCTAssertEqual(AppPackaging.read(from: "sysex"), .sysex)
        XCTAssertEqual(AppPackaging.read(from: "appex"), .appex)
        XCTAssertEqual(AppPackaging.read(from: " appex\n"), .appex)
    }

    /// `swift test` のホストは `SSTPPackaging` を持たないので sysex になる。
    /// これが崩れると、以下の「既定は rootFile」系のテストが別の理由で緑になる。
    func testTheTestHostIsSeenAsASysexPackaging() {
        XCTAssertEqual(AppPackaging.current, .sysex,
                       "テストホストが appex に見えている（以降の既定値テストが空振りする）")
    }

    // MARK: - lane の選択肢（sysex / appex の 2 ケース）

    func testSelectableStrategiesAreDecidedByThePackaging() {
        XCTAssertEqual(AppPackaging.selectableStrategies(for: .sysex), [.rootFile])
        XCTAssertEqual(AppPackaging.selectableStrategies(for: .appex), [.keychainReference])
        // インスタンス側の便宜プロパティが static と食い違わないこと。
        for packaging in AppPackaging.allCases {
            XCTAssertEqual(packaging.selectableStrategies,
                           AppPackaging.selectableStrategies(for: packaging),
                           "\(packaging.rawValue) の選択肢が 2 経路で食い違う")
        }
    }

    /// 選択肢は **1 つも空にならない**（空だと設定画面が何も選べない状態になり、
    /// 「保存を拒否し続けるのに理由が画面に無い」詰みになる）。
    /// また選択肢はすべて `CredentialStrategy.availableCases` の部分集合であること
    /// （resolve が明示扱いしない値を選ばせてはならない）。
    func testEveryPackagingOffersAtLeastOneLaneAndOnlyResolvableOnes() {
        XCTAssertEqual(AppPackaging.allCases.count, 2, "配布形態が増えたらこの表も増やす")
        for packaging in AppPackaging.allCases {
            let lanes = AppPackaging.selectableStrategies(for: packaging)
            XCTAssertFalse(lanes.isEmpty, "\(packaging.rawValue) の選択肢が空")
            XCTAssertEqual(Set(lanes).count, lanes.count, "\(packaging.rawValue) の選択肢が重複")
            for lane in lanes {
                XCTAssertTrue(CredentialStrategy.availableCases.contains(lane),
                              "\(packaging.rawValue) が resolve 不能な lane \(lane.rawValue) を提示している")
            }
        }
    }

    /// 既定 lane は選択肢の先頭。選択肢と別に決めると必ずドリフトする。
    func testTheDefaultLaneIsTheFirstSelectableLaneForThePackaging() {
        XCTAssertEqual(AppPackaging.defaultStrategy(for: .sysex), .rootFile)
        XCTAssertEqual(AppPackaging.defaultStrategy(for: .appex), .keychainReference)
        for packaging in AppPackaging.allCases {
            XCTAssertEqual(AppPackaging.defaultStrategy(for: packaging),
                           AppPackaging.selectableStrategies(for: packaging).first)
        }
    }

    /// 保存済みの値が読めないときの `current` は packaging の既定 lane を返す。
    ///
    /// ★ この環境では App Group コンテナが取れない（entitlement が無い）ので、
    ///   `containerUnavailable` の throw になる（「読めない」経路。「保存が無い」
    ///   経路ではない）。取れる環境では保存済み値が既定を上書きしうるので、
    ///   そのときは測っていないことを明示して skip する（偽緑にしない）。
    @MainActor
    func testTheDefaultLaneFollowsThePackagingWhenNothingIsStored() throws {
        try XCTSkipUnless(CredentialStrategyStore.path == "(コンテナが取れない)",
                          "App Group コンテナが見える環境では保存済み値が既定を上書きする")
        XCTAssertEqual(CredentialStrategyStore.current(packaging: .sysex), .rootFile)
        XCTAssertEqual(CredentialStrategyStore.current(packaging: .appex), .keychainReference)
    }

    /// fail-closed（WP3）: 保存済みの値が配布形態の選択肢に**含まれない**ときは
    /// 保存値を採用せず既定へ倒す（sysex で keychain-reference が保存されていても
    /// rootFile、appex で root-file が保存されていても keychainReference）。
    ///
    /// ★ この環境では App Group コンテナが取れない（`current(packaging:)` は
    ///   常に「保存値が無い」経路を通る）ので、I/O を経由しない純粋な判定関数
    ///   `resolveCurrent(storedRawValue:packaging:)` を直接検証する。コンテナが
    ///   見える環境でこの前提が崩れたら他のテスト（`testTheDefaultLaneFollows...`）
    ///   が先に教える。
    func testStoredLaneNotOfferedByThePackagingFallsBackToTheDefault() {
        XCTAssertEqual(
            CredentialStrategyStore.resolveCurrent(
                storedRawValue: CredentialStrategy.keychainReference.rawValue,
                packaging: .sysex),
            .rootFile,
            "sysex で keychain-reference の保存値がそのまま採用されている（接続できない lane に詰む）")
        XCTAssertEqual(
            CredentialStrategyStore.resolveCurrent(
                storedRawValue: CredentialStrategy.rootFile.rawValue,
                packaging: .appex),
            .keychainReference,
            "appex で root-file の保存値がそのまま採用されている（接続できない lane に詰む）")
    }

    // MARK: - 保存の受理判定（fail-closed）

    /// 配布形態に合わない lane は **保存する前に**理由付きで拒否する。
    /// 理由が nil のまま拒否すると、画面には何も出ずに設定が黙って戻る。
    func testSavingALaneThatDoesNotMatchThePackagingIsRejectedWithAReason() {
        for packaging in AppPackaging.allCases {
            let allowed = AppPackaging.selectableStrategies(for: packaging)
            for lane in CredentialStrategy.allCases where !allowed.contains(lane) {
                let reason = CredentialStrategyStore.rejection(of: lane, for: packaging)
                XCTAssertNotNil(reason,
                                "\(packaging.rawValue) が \(lane.rawValue) の保存を受理している")
                XCTAssertFalse(reason?.isEmpty ?? true,
                               "\(packaging.rawValue)/\(lane.rawValue) の拒否理由が空")
            }
            for lane in allowed {
                XCTAssertNil(CredentialStrategyStore.rejection(of: lane, for: packaging),
                             "\(packaging.rawValue) が自分の lane \(lane.rawValue) を拒否している")
            }
        }
    }

    /// `save` が拒否判定を**通っている**こと（`rejection` を作っただけで
    /// 呼んでいなければ、上のテストは緑のまま保存が通る）。
    /// 受理される lane と拒否される lane で戻り値が別の文字列になることで区別する。
    @MainActor
    func testSaveRefusesTheLaneThatThePackagingDoesNotOffer() throws {
        let refusedUnderSysex = CredentialStrategyStore.save(.keychainReference, packaging: .sysex)
        XCTAssertEqual(refusedUnderSysex,
                       CredentialStrategyStore.rejection(of: .keychainReference, for: .sysex),
                       "sysex で keychain-reference の保存が拒否理由を返していない")

        let refusedUnderAppex = CredentialStrategyStore.save(.rootFile, packaging: .appex)
        XCTAssertEqual(refusedUnderAppex,
                       CredentialStrategyStore.rejection(of: .rootFile, for: .appex),
                       "appex で root-file の保存が拒否理由を返していない")

        // 受理される lane は「拒否理由」では落ちない（この環境では App Group
        // コンテナが取れないので別の理由で失敗しうる。そこは区別する）。
        //
        // ★ ここだけは**実際に書き込みを試みる**経路なので、コンテナが見える環境
        //   （= 利用者の実設定に触れる）では走らせない。テストが本番の設定を
        //   書き換えるのは、測定が対象を壊す形の 1 つ。
        try XCTSkipUnless(CredentialStrategyStore.path == "(コンテナが取れない)",
                          "コンテナが見える環境では利用者の実設定に書き込んでしまう")
        let accepted = CredentialStrategyStore.save(.rootFile, packaging: .sysex)
        XCTAssertNotEqual(accepted, refusedUnderSysex)
        if let accepted {
            XCTAssertNotEqual(accepted,
                              CredentialStrategyStore.rejection(of: .rootFile, for: .appex),
                              "受理される lane が拒否理由で落ちている")
        }
    }

    /// 拒否理由は**選べる lane を名指しする**（「無効です」だけでは直せない）。
    func testTheRejectionReasonNamesTheLaneThePackagingActuallyOffers() throws {
        let reason = try XCTUnwrap(
            CredentialStrategyStore.rejection(of: .keychainReference, for: .sysex))
        XCTAssertTrue(reason.contains(CredentialStrategy.rootFile.displayName),
                      "sysex の拒否理由が選べる lane を名指ししていない: \(reason)")
        let appexReason = try XCTUnwrap(
            CredentialStrategyStore.rejection(of: .rootFile, for: .appex))
        XCTAssertTrue(appexReason.contains(CredentialStrategy.keychainReference.displayName),
                      "appex の拒否理由が選べる lane を名指ししていない: \(appexReason)")
    }

    // MARK: - 保存先は `ProfileStorage`（計画 C C16 / S13）

    /// ★ 計画 C C16: `save` は書いた後に読み戻して**バイト列で**比べる。lane へ解決し直して
    ///   比べると、読み戻しが別のバイト列（ここでは末尾に空白が付く）でも同じ lane に
    ///   解決されて「保存しました」になる。実ファイルには触れない（注入した保存先）。
    @MainActor
    func testSaveReportsAFailureWhenTheReadBackBytesDiffer() {
        let storage = ReadBackAltersBytesStorage()
        let reason = CredentialStrategyStore.save(.rootFile, packaging: .sysex, storage: storage)
        XCTAssertEqual(storage.writes, [Data((CredentialStrategy.rootFile.rawValue + "\n").utf8)],
                       "保存の書式（rawValue + 改行）が変わっている（既存の利用者のファイルを読めなくなる）")
        XCTAssertNotNil(reason, "読み戻しが書いたバイト列と違うのに保存成功を返している")
    }

    /// ★ 計画 C C16: `save` の成功経路。受理される lane を注入した保存先へ書くと nil（成功）を返し、
    ///   保存先には `rawValue + 改行` のバイト列だけが入る（`testSaveReportsAFailureWhenTheReadBackBytesDiffer` の対）。
    ///   実ファイル・App Group コンテナには触れない。
    @MainActor
    func testSaveSucceedsAndStoresExactlyTheRawValueWithANewline() throws {
        let storage = InMemoryProfileStorage(nil)
        XCTAssertNil(CredentialStrategyStore.save(.rootFile, packaging: .sysex, storage: storage),
                     "受理される lane の保存が失敗を返している")
        XCTAssertEqual(try storage.read(), Data((CredentialStrategy.rootFile.rawValue + "\n").utf8))
        XCTAssertEqual(storage.writeCount, 1)
    }

    /// ★ 計画 C C16: 「読めない」（`read()` が throw）は「無い」と区別する。どちらも
    ///   packaging の既定へ倒すが、読めないときだけ理由（case 名）を残す。
    @MainActor
    func testAnUnreadableStoreFallsBackToTheDefaultAndRecordsWhy() {
        var reasons: [String] = []
        let unreadable = InMemoryProfileStorage(Data((CredentialStrategy.rootFile.rawValue + "\n").utf8),
                                                failsToRead: true)
        XCTAssertEqual(CredentialStrategyStore.current(packaging: .sysex, storage: unreadable,
                                                       unreadable: { reasons.append($0) }),
                       .rootFile)
        XCTAssertEqual(CredentialStrategyStore.current(packaging: .appex, storage: unreadable,
                                                       unreadable: { reasons.append($0) }),
                       .keychainReference)
        let expected = ErrorDiagnostics.errorCaseName(InMemoryProfileStorage.InjectedReadFailure())
        XCTAssertEqual(reasons, [expected, expected], "読めないのに既定へ倒した理由を残していない")

        reasons = []
        XCTAssertEqual(CredentialStrategyStore.current(packaging: .appex, storage: InMemoryProfileStorage(nil),
                                                       unreadable: { reasons.append($0) }),
                       .keychainReference)
        XCTAssertEqual(reasons, [], "保存が無いだけ（初回）を「読めない」と記録している")
    }

    /// ★ 計画 C C16: legacy 値の書き戻しは起動時の `migrateLegacyIfNeeded` だけが行い、
    ///   `current` は読むだけ。書き戻し先はこの packaging の既定。
    @MainActor
    func testOnlyTheLaunchMigrationRewritesALegacyLane() throws {
        for legacy in [CredentialStrategy.systemKeychain, .appSupplied] {
            for packaging in AppPackaging.allCases {
                let storage = InMemoryProfileStorage(Data((legacy.rawValue + "\n").utf8))
                let fallback = AppPackaging.defaultStrategy(for: packaging)
                XCTAssertEqual(CredentialStrategyStore.current(packaging: packaging, storage: storage), fallback)
                XCTAssertEqual(storage.writeCount, 0, "current が書き戻している（\(legacy.rawValue)）")

                CredentialStrategyStore.migrateLegacyIfNeeded(packaging: packaging, storage: storage)
                XCTAssertEqual(storage.writeCount, 1)
                XCTAssertEqual(try storage.read(), Data((fallback.rawValue + "\n").utf8),
                               "\(packaging.rawValue) の legacy 値を packaging の既定へ移していない")
            }
        }
        let current = InMemoryProfileStorage(Data((CredentialStrategy.rootFile.rawValue + "\n").utf8))
        CredentialStrategyStore.migrateLegacyIfNeeded(packaging: .sysex, storage: current)
        XCTAssertEqual(current.writeCount, 0, "legacy でない保存値まで書き換えている")
    }

    // MARK: - build-app.sh との綴りの一致（WP7）

    /// `build-app.sh` はシェルなので `AppPackaging` を import できず、`Info.plist` のキー名と
    /// 配布形態の語彙を**綴り直して**持っている。片方だけ変えると、アプリは常に sysex へ
    /// 倒れる（未知の値は sysex）ので、appex ビルドが黙って sysex として動く。
    /// 綴りの一致をここで固定する。
    func testBuildAppScriptSpellsThePackagingKeyAndValuesLikeTheApp() throws {
        let url = Self.repositoryRoot.appendingPathComponent("scripts/build-app.sh")
        let script = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(script.isEmpty, "build-app.sh が読めない — 0 件走査を緑にしない")

        // 書き込み側: plutil -replace <key> が AppPackaging.infoPlistKey と同じ綴りであること。
        XCTAssertTrue(script.contains("plutil -replace \(AppPackaging.infoPlistKey) "),
                      "build-app.sh が plutil -replace \(AppPackaging.infoPlistKey) を書いていない"
                      + "（アプリが読むキーと綴りがズレると常に sysex に倒れる）")

        // 受理側: SSTP_PACKAGING の case の腕が allCases の rawValue と一致すること。
        let anchor = "case \"$PACKAGING\" in\n"
        let start = try XCTUnwrap(script.range(of: anchor),
                                  "build-app.sh に case \"$PACKAGING\" in が無い")
        let armLine = script[start.upperBound...]
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        let arm = armLine.trimmingCharacters(in: .whitespaces)
        XCTAssertTrue(arm.hasSuffix(") ;;"), "case の最初の腕が受理の腕でない: \(arm)")
        let words = arm.dropLast(") ;;".count).split(separator: "|").map(String.init)
        XCTAssertEqual(words, AppPackaging.allCases.map(\.rawValue),
                       "build-app.sh の SSTP_PACKAGING の受理値が AppPackaging.allCases と違う")
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

/// 読み戻すと書いたバイト列の末尾に空白が付く保存先（計画 C C16）。lane へ解決し直すと
/// 同じ値になるので、バイト比較でしか検出できない。
@MainActor
private final class ReadBackAltersBytesStorage: ProfileStorage {
    private(set) var writes: [Data] = []

    func read() throws -> Data? {
        writes.last.map { $0 + Data(" ".utf8) }
    }

    func write(_ data: Data) {
        writes.append(data)
    }
}
