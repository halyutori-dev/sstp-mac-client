// ProviderFailureNSErrorTests.swift — V3 WP-C 赤テスト。
//
// `ProviderStartError.asNSError()` は startTunnel の completionHandler /
// cancelTunnelWithError へ渡す NSError を組み立てる。domain と code は
// `fetchLastDisconnectError` を読むアプリ側（`ProviderFailurePresentation`）との
// 契約なので固定する。`NSLocalizedDescriptionKey` は**秘密・username・host を
// 含まない定型文**であること（= 元の associated value を一切埋め込まないこと）を
// 直接 pin する。

import Foundation
import XCTest
import SSTPCore
@testable import SSTPTunnelKit

final class ProviderFailureNSErrorTests: XCTestCase {

    private static let domain = "com.ratrun.sstpclient.tunnel"

    // MARK: - domain / code の写し

    func testBadConfigurationMapsToCode1() {
        let secretLookingDetail = "host=leak.example.internal user=should-not-appear"
        let error = ProviderStartError.badConfiguration(secretLookingDetail).asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.badConfiguration.rawValue)
        XCTAssertFalse(error.localizedDescription.contains(secretLookingDetail),
                       "badConfiguration の詳細文字列がそのまま画面文言に出ている")
    }

    func testTLSMapsToCode2() {
        let error = ProviderStartError.tls("NWError.posix(61)").asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.tls.rawValue)
    }

    func testCredentialUnavailableMapsToCode3AndCarriesOnlyCaseNames() {
        let error = ProviderStartError.credentialUnavailable(
            lane: "keychainReference", detail: "usernameMismatch").asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.credentialUnavailable.rawValue)
        // lane/detail は case 名だけの非秘密分類子 — userInfo に載ってよい。
        XCTAssertEqual(error.userInfo["lane"] as? String, "keychainReference")
        XCTAssertEqual(error.userInfo["detail"] as? String, "usernameMismatch")
    }

    func testSessionEndedMapsToCode5() {
        let error = ProviderStartError.sessionEnded.asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.peerDisconnected.rawValue)
    }

    func testDiagnosticOnlyMapsToCode6() {
        let error = ProviderStartError.diagnosticOnly("ACK まで到達した").asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.diagnosticOnly.rawValue)
    }

    // MARK: - `.session` 段の 691 分岐（`SSTPSessionFailure.msChapError` を型で運ぶ）

    /// `PacketTunnelProvider.runSession` の catch と同じ組み立て: 診断文字列は
    /// `SSTPLadder.failureLine`、691 は `SSTPSessionFailure.msChapError` から取る。
    private static func sessionError(_ failure: SSTPSessionFailure) -> ProviderStartError {
        .session(SSTPLadder.failureLine(failure), msChapError: failure.msChapError)
    }

    /// driver が CHAP Failure（E=691）を受けたときに作る失敗と同じ形。
    private static func authFailure(_ auth: AuthFailure, msChapError: Int?,
                                    prefix: String = "") -> SSTPSessionFailure {
        SSTPSessionFailure(stage: .auth, reason: prefix + String(describing: auth),
                           msChapError: msChapError)
    }

    func testSessionWithAuthRejected691MapsToCode691() {
        let failure = Self.authFailure(.badCredentials(msChapError: 691), msChapError: 691)
        let error = Self.sessionError(failure).asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.authenticationRejected.rawValue)
    }

    /// ★ 診断文字列は `SSTPLadder.sanitize` で 160 字に切られる。691 を文字列から
    ///   探していた頃は、前置きが長いと 691 が切り落とされて汎用 code へ落ちた
    ///   （自動再接続が誤ったパスワードで再試行する）。型で運べば切られない。
    func testAuthRejected691SurvivesTheLadderTruncation() {
        let failure = Self.authFailure(.badCredentials(msChapError: 691), msChapError: 691,
                                       prefix: String(repeating: "x", count: 200))
        XCTAssertFalse(SSTPLadder.failureLine(failure).contains("691"),
                       "前置きが短く、160 字の切り詰めを再現できていない（テストが空振りする）")
        let error = Self.sessionError(failure).asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.authenticationRejected.rawValue)
    }

    /// ★ 691 以外は汎用 code にする（fail-closed）。番号が取れなかった
    ///   `badCredentials(msChapError: nil)` や別の番号を 691 と偽ると、
    ///   「パスワードを直せ」という誤った案内を利用者に見せてしまう。
    func testBadCredentialsWithoutA691NumberMapsToGenericSessionCode() {
        for number in [nil, 648] as [Int?] {
            let failure = Self.authFailure(.badCredentials(msChapError: number), msChapError: number)
            let error = Self.sessionError(failure).asNSError()
            XCTAssertEqual(error.domain, Self.domain)
            XCTAssertEqual(error.code, ProviderFailureCode.session.rawValue,
                           "msChapError=\(String(describing: number)) を 691 と誤判定している")
        }
    }

    /// 文字列に 691 の字面があっても、型の番号が無ければ 691 にしない
    /// （分類は文字列ではなく `msChapError` だけで決まる）。
    func testSession691LookingTextWithoutTheTypedNumberMapsToGenericSessionCode() {
        let text = "FAILED at=auth reason=badCredentials(msChapError: Optional(691))"
        let error = ProviderStartError.session(text, msChapError: nil).asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.session.rawValue)
    }

    func testSessionWithNon691AuthTextMapsToGenericSessionCode() {
        for reason in ["passwordExpired",
                       "serverReportedError(code: 648)",
                       "serverAuthenticatorMismatch",
                       "no_credential_supplied",
                       "peer_offered_no_auth_protocol"] {
            let failure = SSTPSessionFailure(stage: .auth, reason: reason)
            let error = Self.sessionError(failure).asNSError()
            XCTAssertEqual(error.domain, Self.domain)
            XCTAssertEqual(error.code, ProviderFailureCode.session.rawValue,
                           "691 以外の認証失敗を汎用コード以外へ分類している: \(reason)")
        }
    }

    func testSessionWithNonAuthTextMapsToGenericSessionCode() {
        let failure = SSTPSessionFailure(stage: .ipcp, reason: "ipcp_failed:negotiationTimedOut")
        let error = Self.sessionError(failure).asNSError()
        XCTAssertEqual(error.domain, Self.domain)
        XCTAssertEqual(error.code, ProviderFailureCode.session.rawValue)
    }

    // MARK: - 段の名前（SDK: 実機で「どこで止まったか」をアプリが示せるように）

    /// セッション失敗は、止まった**段の名前**（固定の列挙値）と MS-CHAPv2 の番号だけを
    /// userInfo に載せる。診断文字列（reason）は載せない（host 等が入りうる）。
    func testSessionFailureCarriesOnlyTheStageNameAndMSCHAPNumber() {
        let failure = SSTPSessionFailure(stage: .auth, reason: "serverReportedError host=leak.example.internal",
                                         msChapError: 649)
        let error = ProviderStartError.session(SSTPLadder.failureLine(failure), msChapError: 649,
                                               stage: failure.stage).asNSError()
        XCTAssertEqual(error.code, ProviderFailureCode.session.rawValue)
        XCTAssertEqual(error.userInfo["stage"] as? String, "auth")
        XCTAssertEqual(error.userInfo["msChapError"] as? Int, 649)
        XCTAssertFalse(error.userInfo.values.contains { "\($0)".contains("leak.example.internal") })
        XCTAssertEqual(Set(error.userInfo.keys), [NSLocalizedDescriptionKey, "stage", "msChapError"])
    }

    func testSessionFailureWithoutAStageCarriesNoStageKey() {
        let error = ProviderStartError.session("x", msChapError: nil).asNSError()
        XCTAssertNil(error.userInfo["stage"])
        XCTAssertNil(error.userInfo["msChapError"])
    }

    // MARK: - 再接続の判断に使う失敗の種類

    func testFailureKindsForReconnection() {
        XCTAssertEqual(ProviderStartError.session("x", msChapError: 691).reconnectKind, .authenticationRejected)
        XCTAssertEqual(ProviderStartError.session("x", msChapError: 649).reconnectKind, .authenticationRejected,
                       "CHAP の Failure（691 以外）も同じ資格情報で繰り返さない")
        XCTAssertEqual(ProviderStartError.session("x", msChapError: nil, stage: .auth).reconnectKind,
                       .authenticationRejected, "認証の段の失敗（E= が読めない・期限切れ等）を繰り返した")
        XCTAssertEqual(ProviderStartError.session("x", msChapError: nil, stage: .echo).reconnectKind, .transient)
        XCTAssertEqual(ProviderStartError.tls("x").reconnectKind, .transient)
        XCTAssertEqual(ProviderStartError.sessionEnded.reconnectKind, .transient)
        XCTAssertEqual(ProviderStartError.credentialUnavailable(lane: "l", detail: "d").reconnectKind,
                       .credentialUnavailable)
        XCTAssertEqual(ProviderStartError.badConfiguration("x").reconnectKind, .configuration)
        XCTAssertEqual(ProviderStartError.diagnosticOnly("x").reconnectKind, .configuration)
    }

    // MARK: - 定型文であること（associated value を丸ごと出さない）

    func testLocalizedDescriptionsNeverEmbedTheRawAssociatedString() {
        let secretLooking = "username=alice password=CorrectHorse host=vpn.example.internal"
        let cases: [ProviderStartError] = [
            .badConfiguration(secretLooking),
            .tls(secretLooking),
            .session(secretLooking, msChapError: nil),
            .session(secretLooking, msChapError: 691),
            .diagnosticOnly(secretLooking),
        ]
        for c in cases {
            let error = c.asNSError()
            XCTAssertFalse(error.localizedDescription.contains(secretLooking),
                           "\(c) の NSError が associated value を丸ごと文言に出している")
            XCTAssertFalse(error.localizedDescription.contains("alice"))
            XCTAssertFalse(error.localizedDescription.contains("CorrectHorse"))
            XCTAssertFalse(error.localizedDescription.contains("vpn.example.internal"))
        }
    }

    func testAuthenticationRejectedDescriptionMatchesThePlannedWording() {
        let failure = Self.authFailure(.badCredentials(msChapError: 691), msChapError: 691)
        let error = Self.sessionError(failure).asNSError()
        XCTAssertEqual(error.localizedDescription,
            "認証が拒否されました（サーバーがユーザーIDまたはパスワードを受け付けませんでした。コード 691）。"
            + "接続先を編集してパスワードを再入力してください。")
    }

    // MARK: - source-grep pin: NSError 生成箇所で host/username/secret を補間していない

    func testTheNSErrorBuilderNeverInterpolatesHostUsernameOrSecret() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/ProviderFailureNSError.swift"),
                             encoding: .utf8)
        XCTAssertTrue(src.contains("asNSError"),
                      "asNSError の実装を読めていない（pin が空振りする）")

        let code = src.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let r = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<r.lowerBound])
            }
            .joined(separator: "\n")

        // NSLocalizedDescriptionKey の代入行はどれも文字列補間 ( `\(` ) を使わない
        // ——固定テーブルからしか作らないという構造そのものを固定する。
        for line in code.split(separator: "\n") where line.contains("NSLocalizedDescriptionKey") {
            XCTAssertFalse(line.contains("\\("),
                           "NSLocalizedDescriptionKey の代入が文字列補間を使っている: \(line)")
        }
        for forbidden in ["\\(host", "\\(username", "\\(secret", "\\(password"] {
            XCTAssertFalse(code.contains(forbidden),
                           "host/username/secret を補間している: \(forbidden)")
        }
    }

    // MARK: - source-grep pin: 資格情報取得失敗の分岐が新しい case を投げている

    func testCredentialResolutionFailurePathThrowsTheDedicatedCase() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                             encoding: .utf8)
        XCTAssertTrue(src.contains("credentials == nil, !ackOnly"),
                      "資格情報未解決の分岐を読めていない（pin が空振りする）")
        XCTAssertTrue(src.contains("ProviderStartError.credentialUnavailable(lane:"),
                      "資格情報取得失敗が専用の code（3）に写る case を投げていない")
    }

    // MARK: - source-grep pin: 接続後の失敗でもトンネルを畳む

    func testSessionFailureTeardownUsesTheGateThatSurvivesASuccessfulStart() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                             encoding: .utf8)
        guard let start = src.range(of: "private func settleAndCancel("),
              let end = src.range(of: "// MARK: - stopTunnel", range: start.upperBound..<src.endIndex) else {
            return XCTFail("settleAndCancel の本体を読めていない（pin が空振りする）")
        }
        let body = String(src[start.upperBound..<end.lowerBound])
        XCTAssertTrue(body.contains("lifecycle.withTeardownCurrent(generation,"),
                      "後始末が完了済みの世代で止まるゲートを使っている（接続後の失敗で Connected が残る）")
        XCTAssertTrue(body.contains("cancelTunnelWithError(reportable)"),
                      "後始末の中でトンネルを止めていない")
    }

    // MARK: - source-grep pin: 接続後の設定再適用の失敗もトンネルを畳む（計画 C C13）

    /// driver は IPCP の `.opened` ごとに設定を再適用する。完了済みの世代で
    /// `settle(` に送ると「settle 済み」で何もせず、OS は Connected のまま残る。
    /// `settleAndCancel(` は `withTeardownCurrent` を通るので、未完了なら
    /// completion + cancel、完了済みなら cancel だけになる。
    func testSettingsFailureGoesThroughTheTeardownGate() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                             encoding: .utf8)
        let switchStart = try XCTUnwrap(src.range(of: "switch outcome {"),
                                        "設定完了クロージャの switch を読めていない（pin が空振りする）")
        let failed = try XCTUnwrap(src.range(of: "case .failed(let error):",
                                             range: switchStart.upperBound..<src.endIndex),
                                   "設定失敗の case を読めていない（pin が空振りする）")
        let tail = src[failed.upperBound..<src.endIndex]
        let firstLine = tail.drop(while: { $0.isWhitespace }).prefix(while: { $0 != "\n" })
        XCTAssertTrue(firstLine.hasPrefix("self.settleAndCancel(completionHandler, generation: generation, context: context,"),
                      "設定失敗が teardown ゲートを通っていない（接続後の再適用失敗で Connected が残る）: \(firstLine)")
    }

    // MARK: - source-grep pin: 失敗理由は 1 つの失敗につき 1 回（計画 C C14）

    /// `失敗理由:` は `settle` の claimed 分岐と `settleAndCancel` の 2 分岐の
    /// ちょうど 3 箇所で、どの経路も 1 回だけ通る。`runSession` の catch 本文には
    /// 置かない（置くと settleAndCancel の分と二重になる）。`TLS 失敗:` も無い
    /// （`settle` が `startTunnel 失敗` + `失敗理由` を出す）。
    func testFailureReasonIsLoggedOncePerFailure() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                             encoding: .utf8)
        XCTAssertEqual(src.components(separatedBy: "\"失敗理由:").count - 1, 3,
                       "失敗理由: のリテラルが 3 箇所（settle 1 + settleAndCancel 2）でない")
        XCTAssertFalse(src.contains("TLS 失敗:"),
                       "TLS 失敗: が残っている（settle の失敗理由と重複する）")
        let start = try XCTUnwrap(src.range(of: "private func runSession("),
                                  "runSession を読めていない（pin が空振りする）")
        let end = try XCTUnwrap(src.range(of: "/// ラダーのイベントをログに残し", range: start.upperBound..<src.endIndex),
                                "runSession の終わりを読めていない（pin が空振りする）")
        let body = String(src[start.upperBound..<end.lowerBound])
        XCTAssertTrue(body.contains("session 失敗:"), "catch の session 失敗: を読めていない（pin が空振りする）")
        XCTAssertFalse(body.contains("失敗理由:"),
                       "runSession に 失敗理由: がある（settleAndCancel と二重になる）")
        XCTAssertFalse(body.contains("Self.log.error(\"session 失敗:"),
                       "session 失敗: が error のまま（利用者の停止で error を出さない）")
        XCTAssertTrue(body.contains("lifecycle.isCurrent(generation)"),
                      "session 失敗: が世代の現在判定で守られていない")
    }

    // MARK: - source-grep pin: CHAP の 691 は型で運ばれる（driver の `.chap` catch）

    /// `SSTPSessionFailure.msChapError` を埋める唯一の箇所。どのテストも driver を
    /// 通して駆動しないので、取り出しの形が崩れたら 691 の判定が黙って 999 側へ落ちる。
    func testTheChapCatchInTheDriverCarriesTheTypedMsChapErrorNumber() throws {
        let src = try String(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/SSTPCore/Transport/SSTPSessionDriver.swift"),
                             encoding: .utf8)
        let receive = try XCTUnwrap(src.range(of: "session.receive(payload)"),
                                    "CHAP 応答を受ける箇所を読めていない（pin が空振りする）")
        let catchStart = try XCTUnwrap(src.range(of: "} catch {", range: receive.upperBound..<src.endIndex),
                                       "receive の catch が見つからない")
        // catch 本体の終わり: 直後に現れる `auth = session`（成功経路）まで。
        let catchEnd = try XCTUnwrap(src.range(of: "auth = session", range: catchStart.upperBound..<src.endIndex),
                                     "catch 本体の終わりが見つからない")
        let body = String(src[catchStart.upperBound..<catchEnd.lowerBound])
        XCTAssertTrue(body.contains("if case .badCredentials(let number) = error"),
                      "CHAP Failure の E= 番号を型のまま取り出していない")
        XCTAssertTrue(body.contains("msChapError: msChapError)"),
                      "取り出した番号を SSTPSessionFailure へ渡していない")
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
