// SecureProfileCommitTests.swift — keychainReference lane の**現行の保存経路**を
// 実際に回すテスト（V3 WP-D オラクル 4）。
//
// ★ なぜこのファイルが要るか:
//   これまで「保存の判定表」を固定していた `ProfileCommitDecisionTests` /
//   `ProfileCommitTransactionTests` は、**現行経路が一度も呼ばない**コード
//   （`ProfileCommitDecision.preflight` の keychainReference 分岐と
//   `ProfileCommitTransaction.run`）を試していた。`commit()` は
//   keychainReference なら `commitSecureProfile` へ抜け、rootFile lane では
//   `CredentialAction` が常に `.none` になるので、`.store` / `.deleteStored` の
//   分岐には到達しない。つまり 22 本のテストが緑でも、利用者が押す保存は
//   1 行も試されていなかった。
//
//   このファイルは実際に走る経路（`SecureProfileCommit.run`）を、
//   store / 読み戻し / プロファイル保存 / 旧世代削除を**注入したクロージャ**で
//   回して、呼び出し順・引数・失敗時の後始末を固定する。
//
// ★ 秘密は扱わない。合成のユーザー名と合成の参照バイト列だけを使い、
//   実キーチェーンには一切触れない（クロージャで置き換えてある）。

import Foundation
import XCTest
@testable import SSTPApp
import SSTPCore

final class SecureProfileCommitTests: XCTestCase {

    private enum Injected: Error, CustomStringConvertible {
        case failure
        var description: String { "injected-failure" }
    }

    /// 呼び出し順・引数を記録する。値そのもの（秘密）は通らない。
    private final class Recorder {
        var calls: [String] = []
        var stored: [UUID] = []
        var sources: [SecureProfileCommit.PasswordSource] = []
        var usernames: [String] = []
        var verified: [Data] = []
        var discarded: [UUID] = []
        var published: [ConnectionProfile] = []
        var retired: [UUID] = []
    }

    /// store が返す「永続参照」の代わり（合成バイト列）。
    private static let syntheticReference = Data([0x5A, 0x5B, 0x5C])

    private static func makeProfile(username: String = "synthetic-user",
                                    credentialID: UUID? = nil) throws -> ConnectionProfile {
        try ConnectionProfile.make(name: "synthetic", host: "vpn.example", port: 443,
                                   sni: "", username: username, credentialID: credentialID)
    }

    private static func run(profile: ConnectionProfile,
                            isNew: Bool,
                            hasStored: Bool,
                            passwordEmpty: Bool,
                            usernameChanged: Bool,
                            generation: UUID,
                            into recorder: Recorder,
                            existsResult: Bool? = nil,
                            existsFails: Bool = false,
                            storeFails: Bool = false,
                            verifyFails: Bool = false,
                            discardFails: Bool = false,
                            publishFails: Bool = false,
                            retireFails: Bool = false) -> SecureProfileCommit.Outcome {
        SecureProfileCommit.run(
            profile: profile,
            isNew: isNew,
            hasStored: hasStored,
            passwordEmpty: passwordEmpty,
            usernameChanged: usernameChanged,
            newGeneration: generation,
            existingCredentialExists: { _ in
                recorder.calls.append("exists")
                if existsFails { throw Injected.failure }
                return existsResult ?? hasStored
            },
            store: { generation, username, source in
                recorder.calls.append("store")
                recorder.stored.append(generation)
                recorder.sources.append(source)
                recorder.usernames.append(username)
                if storeFails { throw Injected.failure }
                return syntheticReference
            },
            verify: { reference, _ in
                recorder.calls.append("verify")
                recorder.verified.append(reference)
                if verifyFails { throw Injected.failure }
            },
            discard: { generation in
                recorder.calls.append("discard")
                recorder.discarded.append(generation)
                if discardFails { throw Injected.failure }
            },
            publish: { published in
                recorder.calls.append("publish")
                recorder.published.append(published)
                if publishFails { throw Injected.failure }
            },
            retire: { old in
                recorder.calls.append("retire")
                recorder.retired.append(old)
                if retireFails { throw Injected.failure }
            })
    }

    // MARK: - 1. 新規保存（旧世代が無いので削除を呼んではならない）

    func testANewProfileStoresVerifiesPublishesAndRetiresNothing() throws {
        let profile = try Self.makeProfile()
        let generation = UUID()
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: true, hasStored: false,
                               passwordEmpty: false, usernameChanged: false,
                               generation: generation, into: recorder)

        XCTAssertEqual(recorder.calls, ["store", "verify", "publish"],
                       "新規保存の呼び出し順が違う（旧世代が無いのに削除を呼んでいる疑い）")
        XCTAssertEqual(recorder.stored, [generation],
                       "新世代を専用の ID で保存していない")
        XCTAssertEqual(recorder.verified, [Self.syntheticReference],
                       "store が返した参照で読み戻していない")
        XCTAssertEqual(recorder.retired, [], "旧世代が無いのに削除を呼んだ")
        XCTAssertEqual(recorder.discarded, [], "成功したのに新世代を捨てた")
        XCTAssertEqual(recorder.published.map(\.credentialID), [generation],
                       "保存したプロファイルが新世代を指していない")
        XCTAssertEqual(outcome, .committed(published: recorder.published[0]))
    }

    // MARK: - 2. パスワード変更（新世代を公開してから旧世代を削除する）

    func testAChangedPasswordPublishesTheNewGenerationThenRetiresTheOldOne() throws {
        let old = UUID()
        let profile = try Self.makeProfile(credentialID: old)
        let generation = UUID()
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: false, usernameChanged: false,
                               generation: generation, into: recorder)

        XCTAssertEqual(recorder.calls, ["store", "verify", "publish", "retire"],
                       "新世代の保存・読み戻し・公開・旧世代削除の順序が違う")
        XCTAssertEqual(recorder.stored, [generation])
        XCTAssertEqual(recorder.published.map(\.credentialID), [generation],
                       "公開したプロファイルが新世代を指していない")
        XCTAssertEqual(recorder.retired, [old], "削除したのが旧世代の ID ではない")
        XCTAssertNotEqual(recorder.retired.first, generation,
                          "いま公開した世代を削除している")
        XCTAssertEqual(outcome, .committed(published: recorder.published[0]))
    }

    /// `credentialID` を持たない（旧形式の）既存プロファイルの旧世代は
    /// `profile.id` にある。ここを取りこぼすと平文時代の項目が永久に残る。
    func testALegacyProfileWithoutACredentialIDRetiresTheItemUnderItsOwnID() throws {
        let profile = try Self.makeProfile()
        let generation = UUID()
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: false, usernameChanged: false,
                               generation: generation, into: recorder)

        XCTAssertEqual(recorder.calls, ["store", "verify", "publish", "retire"])
        XCTAssertEqual(recorder.retired, [profile.id],
                       "旧形式（credentialID なし）の項目を profile.id で削除していない")
        XCTAssertEqual(outcome, .committed(published: recorder.published[0]))
    }

    // MARK: - 3. username 変更 + 空パスワード（保存済みの秘密で新世代へ）

    func testAChangedUsernameWithAnEmptyFieldPublishesANewGeneration() throws {
        let old = UUID(), generation = UUID()
        let profile = try Self.makeProfile(username: "edited-user", credentialID: old)
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: true, usernameChanged: true,
                               generation: generation, into: recorder)

        XCTAssertEqual(recorder.calls, ["store", "verify", "publish", "retire"])
        XCTAssertEqual(recorder.published.first?.username, "edited-user")
        XCTAssertEqual(recorder.published.first?.credentialID, generation)
        XCTAssertEqual(recorder.retired, [old])
        XCTAssertEqual(recorder.sources, [.stored(generation: old)])
        XCTAssertEqual(recorder.usernames, ["edited-user"])
        var expected = profile
        expected.credentialID = generation
        XCTAssertEqual(outcome, .committed(published: expected))
    }

    func testAnExplicitPasswordWinsEvenWhenTheUsernameAlsoChanges() throws {
        let recorder = Recorder()
        let profile = try Self.makeProfile(username: "edited-user", credentialID: UUID())
        _ = Self.run(profile: profile, isNew: false, hasStored: true,
                     passwordEmpty: false, usernameChanged: true,
                     generation: UUID(), into: recorder)
        XCTAssertEqual(recorder.sources, [.entered])
        XCTAssertEqual(recorder.usernames, ["edited-user"])
    }

    func testAStoredPasswordReadFailureDoesNotPublishOrRetireTheOldGeneration() throws {
        let recorder = Recorder()
        let old = UUID(), generation = UUID()
        let profile = try Self.makeProfile(username: "edited-user", credentialID: old)
        let result = Self.run(profile: profile, isNew: false, hasStored: true,
                              passwordEmpty: true, usernameChanged: true,
                              generation: generation, into: recorder, storeFails: true)
        XCTAssertEqual(result, .preparationFailed(cleanupFailed: false))
        XCTAssertEqual(recorder.calls, ["store", "discard"])
        XCTAssertEqual(recorder.sources, [.stored(generation: old)])
        XCTAssertEqual(recorder.discarded, [generation])
        XCTAssertTrue(recorder.published.isEmpty)
        XCTAssertTrue(recorder.retired.isEmpty)
    }

    func testUsernameOnlyUpdateRetainsBothGenerationsIfPublicationIsUncertain() throws {
        let recorder = Recorder()
        let profile = try Self.makeProfile(username: "edited-user", credentialID: UUID())
        let result = Self.run(profile: profile, isNew: false, hasStored: true,
                              passwordEmpty: true, usernameChanged: true,
                              generation: UUID(), into: recorder, publishFails: true)
        XCTAssertEqual(result, .publicationUncertain)
        XCTAssertEqual(recorder.calls, ["store", "verify", "publish"])
        XCTAssertTrue(recorder.discarded.isEmpty)
        XCTAssertTrue(recorder.retired.isEmpty)
    }

    func testAnEmptyFieldWithoutAStoredCredentialRequiresReentry() throws {
        for (isNew, hasStored, credentialID) in [(true, false, nil as UUID?),
                                                 (false, false, UUID()),
                                                 (false, true, nil as UUID?)] {
            let profile = try Self.makeProfile(credentialID: credentialID)
            let recorder = Recorder()

            let outcome = Self.run(profile: profile, isNew: isNew, hasStored: hasStored,
                                   passwordEmpty: true, usernameChanged: false,
                                   generation: UUID(), into: recorder)

            XCTAssertEqual(recorder.calls, [],
                           "isNew=\(isNew) hasStored=\(hasStored) で何かを呼んだ")
            XCTAssertEqual(outcome,
                           .requireReentry(reason: SecureCommitPlan.passwordRequiredReason),
                           "isNew=\(isNew) hasStored=\(hasStored) が再入力要求になっていない")
        }
    }

    // MARK: - 4. 変更なし保存（プロファイルだけ保存する）

    func testSaveOnlyRechecksMissingAndUnverifiableReferencesBeforePublishing() throws {
        for fail in [false, true] {
            let recorder = Recorder()
            let profile = try Self.makeProfile(credentialID: UUID())
            let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                                   passwordEmpty: true, usernameChanged: false,
                                   generation: UUID(), into: recorder,
                                   existsResult: false, existsFails: fail)
            XCTAssertEqual(recorder.calls, ["exists"])
            XCTAssertTrue(recorder.published.isEmpty)
            XCTAssertEqual(outcome, .requireReentry(reason: fail
                ? SecureCommitPlan.credentialUnverifiedReason : SecureCommitPlan.passwordRequiredReason))
        }
    }

    func testAnUnchangedSaveOnlyPublishesTheProfileItself() throws {
        let old = UUID()
        let profile = try Self.makeProfile(credentialID: old)
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: true, usernameChanged: false,
                               generation: UUID(), into: recorder)

        XCTAssertEqual(recorder.calls, ["exists", "publish"],
                       "変更なしの保存は現在の資格情報の存在確認後だけ公開する")
        XCTAssertEqual(recorder.published, [profile],
                       "編集中のプロファイルをそのまま保存していない")
        XCTAssertEqual(recorder.published.first?.credentialID, old,
                       "保存済みの世代を指し続けていない")
        XCTAssertEqual(outcome, .savedProfileOnly)
    }

    func testAFailedProfileSaveInTheSaveOnlyPathIsReportedAndNamesTheReason() throws {
        let profile = try Self.makeProfile(credentialID: UUID())
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: true, usernameChanged: false,
                               generation: UUID(), into: recorder, publishFails: true)

        XCTAssertEqual(recorder.calls, ["exists", "publish"])
        guard case .profileSaveFailed(let reason) = outcome else {
            return XCTFail("プロファイル保存の失敗が黙って成功扱いになっている: \(outcome)")
        }
        XCTAssertTrue(reason.contains("injected-failure"),
                      "失敗の理由を名指ししていない: \(reason)")
    }

    // MARK: - 5. 読み戻し失敗（新世代を捨てる・公開しない）

    func testAFailedReadbackDiscardsTheNewGenerationAndNeverPublishes() throws {
        for cleanupFails in [false, true] {
            let profile = try Self.makeProfile(credentialID: UUID())
            let generation = UUID()
            let recorder = Recorder()

            let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                                   passwordEmpty: false, usernameChanged: false,
                                   generation: generation, into: recorder,
                                   verifyFails: true, discardFails: cleanupFails)

            XCTAssertEqual(recorder.calls, ["store", "verify", "discard"],
                           "読み戻し失敗の後始末が違う（cleanupFails=\(cleanupFails)）")
            XCTAssertEqual(recorder.discarded, [generation],
                           "捨てたのが新世代の ID ではない")
            XCTAssertEqual(recorder.published, [],
                           "検証できていない世代を公開した")
            XCTAssertEqual(recorder.retired, [],
                           "公開していないのに旧世代を削除した")
            XCTAssertEqual(outcome, .preparationFailed(cleanupFailed: cleanupFails))
        }
    }

    func testAFailedStoreNeverPublishesAndLeavesTheOldGenerationAlone() throws {
        let old = UUID()
        let profile = try Self.makeProfile(credentialID: old)
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: false, usernameChanged: false,
                               generation: UUID(), into: recorder, storeFails: true)

        XCTAssertEqual(recorder.calls, ["store", "discard"])
        XCTAssertEqual(recorder.published, [])
        XCTAssertEqual(recorder.retired, [], "保存できていないのに旧世代を削除した")
        XCTAssertEqual(outcome, .preparationFailed(cleanupFailed: false))
    }

    // MARK: - 6. 公開の成否が不明（両世代を残す）

    func testAFailedPublicationKeepsBothGenerations() throws {
        let old = UUID()
        let profile = try Self.makeProfile(credentialID: old)
        let generation = UUID()
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: false, usernameChanged: false,
                               generation: generation, into: recorder, publishFails: true)

        XCTAssertEqual(recorder.calls, ["store", "verify", "publish"],
                       "公開の失敗後に削除を呼んでいる（生きている資格情報を消しうる）")
        XCTAssertEqual(recorder.discarded, [], "公開が届いたかもしれない世代を捨てた")
        XCTAssertEqual(recorder.retired, [], "旧世代を削除した（どちらも失う）")
        XCTAssertEqual(outcome, .publicationUncertain)
    }

    // MARK: - 7. 旧世代の削除失敗（プロファイルは新世代を指したまま）

    func testAFailedRetirementStillPointsTheProfileAtTheNewGeneration() throws {
        let old = UUID()
        let profile = try Self.makeProfile(credentialID: old)
        let generation = UUID()
        let recorder = Recorder()

        let outcome = Self.run(profile: profile, isNew: false, hasStored: true,
                               passwordEmpty: false, usernameChanged: false,
                               generation: generation, into: recorder, retireFails: true)

        XCTAssertEqual(recorder.calls, ["store", "verify", "publish", "retire"])
        guard case .retirementFailed(let published) = outcome else {
            return XCTFail("旧世代の削除失敗が黙って成功扱いになっている: \(outcome)")
        }
        XCTAssertEqual(published.credentialID, generation,
                       "旧世代を消せなかったのにプロファイルが旧世代を指している")
        XCTAssertEqual(recorder.discarded, [], "公開済みの新世代を捨てた")
    }

    // MARK: - 8. 判定表そのもの（純粋関数）

    /// 32 通り全部を回し、規則を**性質として**固定する。
    /// （実装をそのまま写すと検出力が無いので、件数と条件で言い換える）
    func testThePlanTableIsExhaustiveAndOnlyOneCombinationSkipsTheKeychain() {
        var newGeneration = 0
        var reuse: [String] = []
        var saveOnly: [String] = []
        var reentry = 0

        for isNew in [false, true] {
            for hasCredentialID in [false, true] {
                for hasStored in [false, true] {
                    for passwordEmpty in [false, true] {
                        for usernameChanged in [false, true] {
                            let plan = SecureCommitPlan.plan(
                                isNew: isNew, hasCredentialID: hasCredentialID,
                                hasStored: hasStored, passwordEmpty: passwordEmpty,
                                usernameChanged: usernameChanged)
                            let label = "isNew=\(isNew) id=\(hasCredentialID)"
                                + " stored=\(hasStored) empty=\(passwordEmpty)"
                                + " userChanged=\(usernameChanged)"
                            switch plan {
                            case .newGeneration:
                                XCTAssertFalse(passwordEmpty,
                                               "入力が空なのに新世代を作る: \(label)")
                                newGeneration += 1
                            case .saveProfileOnly:
                                XCTAssertTrue(passwordEmpty,
                                              "入力があるのに保存を省いた: \(label)")
                                saveOnly.append(label)
                            case .reuseStoredPassword:
                                reuse.append(label)
                            case .requireReentry:
                                XCTAssertTrue(passwordEmpty,
                                              "入力があるのに再入力を求めた: \(label)")
                                reentry += 1
                            }
                        }
                    }
                }
            }
        }

        XCTAssertEqual(newGeneration, 16, "入力があれば必ず新世代（16 通り）")
        XCTAssertEqual(saveOnly,
                       ["isNew=false id=true stored=true empty=true userChanged=false"],
                       "キーチェーンに触れずに保存できる組み合わせが 1 通りではない")
        XCTAssertEqual(reuse,
                       ["isNew=false id=true stored=true empty=true userChanged=true"])
        XCTAssertEqual(reentry, 14, "保存済みの参照が無ければ再入力要求")
    }

    func testMissingCredentialReentryReasonIsNonEmpty() {
        XCTAssertFalse(SecureCommitPlan.passwordRequiredReason.isEmpty)
    }
}
