// PAPTests.swift — W1-6 の DoD。
//
// 出自（provenance）:
//   - Authenticate-Request / Ack / Nak のバイト配置: **RFC 1334 §2.2**
//     (Code=1/2/3, Identifier, Length(2, big-endian), Peer-ID Length(1),
//      Peer-Id, Passwd-Length(1), Password / Msg-Length(1), Message)
//   - PPP プロトコル番号 0xC023: RFC 1334 §2 / `PPPProtocol.pap`（凍結 seam）
//   - 移植元の実装形状の照合:
//     third_party/open-sstp-client @ 5f97511c3afff7dcf76b763882e0e29207ad1a36
//       app/src/main/java/kittoku/osc/unit/ppp/auth/PAPFrame.kt:19-45（Request の write）
//       app/src/main/java/kittoku/osc/client/ppp/auth/PAPClient.kt:32-44（Ack/Nak の扱い）
//   - user "test" / パスワードは**合成値**。本番資格情報は登場しない（I4）。
//
// D3（交渉不可）: `PAPClient` は `PlaintextPasswordUse` なしでは**呼べない**。
// その「呼べない」は型でしか証明できない（compile 失敗は通常のテストケースにできない）ので、
// `testPAPGateFixture_failsToBuildWithoutCapability` が別パッケージのビルドで証明する。

import XCTest
@testable import SSTPCore

final class PAPTests: XCTestCase {

    // MARK: - 合成資格情報（I4: 本番の値は絶対に置かない）

    static let syntheticUser = "test"
    static let syntheticPassword = "pap-synthetic-pw"
    static let server = "sstp.example.invalid"

    private func provider() -> InMemoryCredentialProvider {
        InMemoryCredentialProvider(username: Self.syntheticUser, syntheticPassword: Self.syntheticPassword)
    }

    struct ConsentNotGranted: Error {}

    /// `PlaintextPasswordUse` は `~Copyable` なので `XCTUnwrap`（Copyable 要求）も
    /// autoclosure キャプチャも使えない。手で unwrap して move する。
    private func consent(server: String = PAPTests.server) throws -> PlaintextPasswordUse {
        guard let granted = PAPConsent.grant(server: server, typedPhrase: PAPConsent.requiredPhrase) else {
            throw ConsentNotGranted()
        }
        return granted
    }

    private func makeClient(identifier: UInt8 = 0x01) throws -> PAPClient {
        try PAPClient(consent: consent(), server: Self.server,
                      credentials: provider(), identifier: identifier)
    }

    // MARK: - Authenticate-Request のバイト配置（RFC 1334 §2.2）

    func testAuthenticateRequestBytes_matchRFC1334Layout() throws {
        var client = try makeClient(identifier: 0x01)
        let step = try client.start()

        let userBytes = Array(Self.syntheticUser.utf8)       // "test" = 74 65 73 74
        let passBytes = Array(Self.syntheticPassword.utf8)
        let expectedLength = 4 + 1 + userBytes.count + 1 + passBytes.count
        var expected: [UInt8] = [
            0x01,                                            // Code = Authenticate-Request
            0x01,                                            // Identifier
            UInt8(expectedLength >> 8), UInt8(expectedLength & 0xFF),
            UInt8(userBytes.count),
        ]
        expected += userBytes
        expected.append(UInt8(passBytes.count))
        expected += passBytes

        guard case .send(let payload)? = step else {
            return XCTFail("PAP は自分から Authenticate-Request を送る側。got \(String(describing: step))")
        }
        XCTAssertEqual(payload, expected, "Authenticate-Request のバイト配置が RFC 1334 §2.2 と違う")
        XCTAssertEqual(client.pppProtocol, PPPProtocol.pap)
        XCTAssertEqual(PPPProtocol.pap.rawValue, 0xC023)
    }

    /// 上のテストは期待値を RFC の**式**から組むので、式そのものの誤読は捕まえられない。
    /// こちらは全 12 バイトを手で書き下した golden（数え間違いが起きない長さを選んだ）。
    /// user "test"(4) / password "pw"(2) → Length = 4 + 1 + 4 + 1 + 2 = 12 = 0x000C。
    func testAuthenticateRequestBytes_handWrittenGoldenFrame() throws {
        var client = try PAPClient(
            consent: try consent(), server: Self.server,
            credentials: InMemoryCredentialProvider(username: "test", syntheticPassword: "pw"),
            identifier: 0x05)
        guard case .send(let payload)? = try client.start() else {
            return XCTFail("Authenticate-Request が出ない")
        }
        XCTAssertEqual(payload, [
            0x01,                    // Code = Authenticate-Request
            0x05,                    // Identifier
            0x00, 0x0C,              // Length = 12
            0x04,                    // Peer-ID Length = 4
            0x74, 0x65, 0x73, 0x74,  // "test"
            0x02,                    // Passwd-Length = 2
            0x70, 0x77,              // "pw"（合成値）
        ])
    }

    // MARK: - Ack → 成功 / Nak → 型付き失敗

    func testAuthenticateAck_yieldsSuccessWithNoMPPEKeys() throws {
        var client = try makeClient()
        _ = try client.start()
        // Ack, Msg-Length 0（RFC 1334 §2.2.2）
        let ack: [UInt8] = [0x02, 0x01, 0x00, 0x05, 0x00]
        let step = try client.receive(ack)
        guard case .succeeded(let success) = step else {
            return XCTFail("Ack は成功。got \(step)")
        }
        // PAP には MPPE 鍵導出が無い（HLAK を作れない = W1-9 の crypto binding は別経路）。
        XCTAssertNil(success.mppeKeys, "PAP から MPPE 鍵が出てはいけない")
    }

    func testAuthenticateAck_withoutMessageField_isAccepted() throws {
        var client = try makeClient()
        _ = try client.start()
        let ack: [UInt8] = [0x02, 0x01, 0x00, 0x04] // Msg-Length フィールドなし
        let step = try client.receive(ack)
        guard case .succeeded = step else { return XCTFail("Ack(メッセージなし) も成功。got \(step)") }
    }

    func testAuthenticateNak_yieldsTypedBadCredentials() throws {
        var client = try makeClient()
        _ = try client.start()
        let nak: [UInt8] = [0x03, 0x01, 0x00, 0x04]
        do {
            let step = try client.receive(nak)
            XCTFail("Nak は失敗でなければならない。got \(step)")
        } catch {
            XCTAssertEqual(error, AuthFailure.badCredentials(msChapError: nil))
        }
    }

    func testFrameForAnotherIdentifierIsIgnoredNotAccepted() throws {
        var client = try makeClient(identifier: 0x07)
        _ = try client.start()
        let ackWrongID: [UInt8] = [0x02, 0x42, 0x00, 0x04]
        XCTAssertEqual(try client.receive(ackWrongID), AuthStep.ignore,
                       "別 Identifier の Ack を受理してはいけない")
    }

    func testUnknownCodeIsRejectedFailClosed() throws {
        var client = try makeClient()
        _ = try client.start()
        let bogus: [UInt8] = [0x09, 0x01, 0x00, 0x04]
        XCTAssertThrowsError(try client.receive(bogus)) { error in
            XCTAssertEqual(error as? AuthFailure, .unexpectedCode(0x09))
        }
    }

    // MARK: - D3: 同意は接続先に紐づく（W4-4b）

    func testConsentIsBoundToTheServerItWasGrantedFor() throws {
        // `~Copyable` は autoclosure に捕まえられないので do/catch で受ける。
        do {
            let client = try PAPClient(consent: try consent(), server: "different.example.invalid",
                                       credentials: provider(), identifier: 1)
            XCTFail("別サーバ向けの同意で PAPClient が作れてしまった: \(client.pppProtocol)")
        } catch let error as AuthFailure {
            XCTAssertEqual(error, .consentServerMismatch(grantedFor: Self.server,
                                                         connectingTo: "different.example.invalid"))
        }
    }

    func testConsentRequiresTheExactPhrase() {
        // `Optional<PlaintextPasswordUse>` は ~Copyable なので XCTAssertNil/NotNil
        // （Copyable 要求）は使えない。パターンマッチで Bool に落とす。
        func isGranted(server: String, phrase: String) -> Bool {
            if case .some = PAPConsent.grant(server: server, typedPhrase: phrase) { return true }
            return false
        }
        XCTAssertFalse(isGranted(server: Self.server, phrase: "yes"))
        XCTAssertFalse(isGranted(server: Self.server, phrase: ""))
        XCTAssertFalse(isGranted(server: Self.server, phrase: PAPConsent.requiredPhrase.uppercased()))
        XCTAssertFalse(isGranted(server: Self.server, phrase: PAPConsent.requiredPhrase + " "))
        XCTAssertFalse(isGranted(server: "", phrase: PAPConsent.requiredPhrase))
        XCTAssertTrue(isGranted(server: Self.server, phrase: PAPConsent.requiredPhrase))
    }

    // MARK: - D3 の compile ゲート（別パッケージのビルド結果をオラクルにする）

    /// `Tests/Fixtures/PAPGateFixture` の 2 ターゲットを実際にビルドする。
    ///   - `PAPGateMissingCapability`: capability なしで `PAPClient` を呼ぶ → **失敗必須**
    ///   - `PAPGateWithCapability`:    capability ありで呼ぶ → **成功必須**（decoy）
    ///
    /// 後者が無いと前者の失敗は「ゲートが効いている証拠」ではなく
    /// 「fixture が壊れている証拠」でも成立してしまう（実際、開発中に
    /// パッケージ identity の誤りで**間違った理由で赤くなった**）。だから
    /// 失敗の**理由**まで見る。
    func testPAPGateFixture_failsToBuildWithoutCapability_andBuildsWithIt() throws {
        let fixture = Self.repoRoot
            .appendingPathComponent("Tests/Fixtures/PAPGateFixture").path

        let missing = try Self.runSwiftBuild(packagePath: fixture, target: "PAPGateMissingCapability")
        XCTAssertNotEqual(missing.exit, 0,
            "capability なしで PAPClient がビルドできてしまった = D3 のゲートが壊れている。\n\(missing.output)")
        // 「間違った理由での赤」を排除する: エラーが同意型の欠落そのものであること。
        XCTAssertTrue(missing.output.contains("missing argument for parameter 'consent'"),
            "ビルドは失敗したが理由がゲートではない（fixture 側の破損の可能性）:\n\(missing.output)")

        let withCap = try Self.runSwiftBuild(packagePath: fixture, target: "PAPGateWithCapability")
        XCTAssertEqual(withCap.exit, 0,
            "capability を渡してもビルドできない = fixture 自体が壊れている:\n\(withCap.output)")
    }

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)          // .../Tests/SSTPCoreTests/Auth/PAPTests.swift
            .deletingLastPathComponent()         // .../Auth
            .deletingLastPathComponent()         // .../SSTPCoreTests
            .deletingLastPathComponent()         // .../Tests
            .deletingLastPathComponent()         // リポジトリルート
    }

    static func runSwiftBuild(packagePath: String, target: String) throws -> (exit: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", "build", "--package-path", packagePath, "--target", target]
        // 親パッケージのビルド環境（SwiftPM が子プロセスへ渡す変数）を持ち込むと
        // ネストしたビルドが親の scratch path を掴みかねないので、明示的に落とす。
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("SWIFT") || key.hasPrefix("SWIFTPM") { env[key] = nil }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: - D3: 自動ダウングレードを実装しない

    /// ★ D3 の核心 ★ MS-CHAPv2 が失敗しても **PAP は試されない**。
    ///
    /// 理由（CONTEXT §0 / §4.1）: リレーが TLS を終端しているので、PAP に落ちることは
    /// 「弱い方式になる」ではなく「平文パスワードを第三者に渡す」。程度の差ではないので
    /// コードが暗黙に選んではいけない。
    ///
    /// このテストは初回から緑になる（フォールバックが存在しないので）。
    /// **検査力は decoy で証明する**: `AuthSession.receive` の catch に PAP フォールバックを
    /// 足すと `attemptedProtocols` が `[.chap, .pap]` になり `state` が `.terminated` を
    /// 外れるので、このテストは赤くなる。
    func testMSCHAPv2FailureNeverFallsBackToPAP() throws {
        var session = AuthSession(try MSCHAPv2Authenticator(
            credentials: provider(), random: SecRandomSource()))
        _ = try session.start()
        XCTAssertEqual(session.attemptedProtocols, [.chap])

        // サーバの Challenge → 自分の Response
        let challenge: [UInt8] = [1, 0x11, 0x00, 0x15, 16] + [UInt8](repeating: 0xAB, count: 16)
        guard case .send = try session.receive(challenge) else {
            return XCTFail("Challenge には Response")
        }

        // サーバが E=691 で拒否
        let failureMessage = Array("E=691 R=1 V=3 M=Authentication failure".utf8)
        let failure: [UInt8] = [4, 0x11,
                                UInt8((4 + failureMessage.count) >> 8),
                                UInt8((4 + failureMessage.count) & 0xFF)] + failureMessage
        XCTAssertThrowsError(try session.receive(failure)) { error in
            XCTAssertEqual(error as? AuthFailure, .badCredentials(msChapError: 691))
        }

        // ① PAP が着手されていない
        XCTAssertEqual(session.attemptedProtocols, [.chap],
                       "MS-CHAPv2 失敗後に別プロトコルへ進んだ = 自動ダウングレードが混入している")
        XCTAssertFalse(session.attemptedProtocols.contains(.pap),
                       "PAP が自動的に試された = D3 違反（平文パスワードが同意なしで出る）")
        // ② セッションは終了している
        guard case .terminated(.badCredentials(msChapError: 691)) = session.state else {
            return XCTFail("MS-CHAPv2 失敗後は terminated。got \(session.state)")
        }
        // ③ 以降の入力で復活しない
        XCTAssertThrowsError(try session.receive(challenge)) { error in
            XCTAssertEqual(error as? AuthFailure, .sessionAlreadyTerminated)
        }
    }

    /// PAP 自身が Nak を返しても、セッションは終了するだけで**再試行しない**。
    func testPAPNakTerminatesSessionWithoutRetry() throws {
        var session = AuthSession(try makeClient())
        _ = try session.start()
        XCTAssertEqual(session.attemptedProtocols, [.pap])
        XCTAssertThrowsError(try session.receive([0x03, 0x01, 0x00, 0x04]))
        XCTAssertEqual(session.attemptedProtocols, [.pap], "失敗後に別のプロトコルへ進んだ")
        guard case .terminated = session.state else {
            return XCTFail("失敗後は terminated。got \(session.state)")
        }
        // 終了後の入力は fail-closed（黙って再開しない）。
        XCTAssertThrowsError(try session.receive([0x02, 0x01, 0x00, 0x04])) { error in
            XCTAssertEqual(error as? AuthFailure, .sessionAlreadyTerminated)
        }
    }
}
