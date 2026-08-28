// MSCHAPv2AuthTests.swift — W1-7b の DoD。
//
// 出自（provenance）:
//   - challenge / response / authenticator response の値: **RFC 2759 §9.2 "Hash Example"**
//     (UserName "User", Password "clientPass") — 既存の `RFC2759Tests` と同一のベクタ。
//   - Response の 49 バイト構造（Peer-Challenge[16] | Reserved[8]=0 | NT-Response[24] | Flags[1]=0）:
//     RFC 2759 §4 "Response Packet"。移植元の形状照合:
//     third_party/open-sstp-client @ 5f97511c
//       client/ppp/auth/MSCHAPV2Client.kt:28-33（value=49, offset 24 に response）
//   - CHAP フレーム（code/id/length | value-size | value | name）: RFC 1994 §4.1 +
//       unit/ppp/auth/ChapField.kt:8-28
//   - Failure の `E=<n> R=<0|1> C=<hex> V=3 M=<msg>`: RFC 2759 §6 / §9.
//   - MPPE 鍵の期待値: 既存 golden（`CReferenceParityTests`。コンパイル済み C リファレンスの実出力）。
//
// ★ このファイルの核心 ★
// CONTEXT §4.1 の実測どおりリレーが TLS を終端しているので、**サーバの Authenticator Response
// 検証がこの設計における唯一のエンドツーエンドのサーバ認証**である。`S=` を parse するだけで
// 比較しない移植は、なりすましリレーを無言で受理する。よって fail-open 4 態を個別に pin する。

import XCTest
@testable import SSTPCore

/// 決められたバイト列を返す注入用 RandomSource（テスト専用）。
struct FixedRandomSource: RandomSource {
    let bytes: [UInt8]
    func randomBytes(_ count: Int) throws(AuthFailure) -> [UInt8] {
        precondition(bytes.count >= count, "fixture の乱数が足りない")
        return Array(bytes.prefix(count))
    }
}

struct FailingRandomSource: RandomSource {
    func randomBytes(_ count: Int) throws(AuthFailure) -> [UInt8] {
        throw .randomSourceFailed(status: -25291)
    }
}

final class MSCHAPv2AuthTests: XCTestCase {

    // MARK: - RFC 2759 §9.2 のベクタ（合成でない「公式」値。パスワードは RFC 自身の例）

    static let userName = "User"
    static let rfcPassword = "clientPass"          // RFC 2759 §9.2 の例。合成値扱い（本番資格情報ではない）
    static let authenticatorChallenge: [UInt8] = [
        0x5B, 0x5D, 0x7C, 0x7D, 0x7B, 0x3F, 0x2F, 0x3E, 0x3C, 0x2C, 0x60, 0x21, 0x32, 0x26, 0x26, 0x28,
    ]
    static let peerChallenge: [UInt8] = [
        0x21, 0x40, 0x23, 0x24, 0x25, 0x5E, 0x26, 0x2A, 0x28, 0x29, 0x5F, 0x2B, 0x3A, 0x33, 0x7C, 0x7E,
    ]
    static let ntResponse: [UInt8] = [
        0x82, 0x30, 0x9E, 0xCD, 0x8D, 0x70, 0x8B, 0x5E, 0xA0, 0x8F, 0xAA, 0x39,
        0x81, 0xCD, 0x83, 0x54, 0x42, 0x33, 0x11, 0x4A, 0x3D, 0x85, 0xD6, 0xDF,
    ]
    static let authenticatorResponse = "S=407A5589115FD0D6209F510FE9C04566932CDA56"
    /// 既存 golden（CReferenceParityTests）: password "clientPass" + 上の NT-Response。
    static let expectedSendKey: [UInt8] = [
        0xD5, 0xF0, 0xE9, 0x52, 0x1E, 0x3E, 0xA9, 0x58, 0x96, 0x45, 0xE8, 0x60, 0x51, 0xC8, 0x22, 0x26,
    ]
    static let expectedRecvKey: [UInt8] = [
        0x8B, 0x7C, 0xDC, 0x14, 0x9B, 0x99, 0x3A, 0x1B, 0xA1, 0x18, 0xCB, 0x15, 0x3F, 0x56, 0xDC, 0xCB,
    ]

    static let challengeID: UInt8 = 0x2A
    static let serverName = "SoftEther"            // 合成のサーバ名

    private func makeAuthenticator(
        random: any RandomSource = FixedRandomSource(bytes: MSCHAPv2AuthTests.peerChallenge)
    ) throws -> MSCHAPv2Authenticator {
        try MSCHAPv2Authenticator(
            credentials: InMemoryCredentialProvider(username: Self.userName,
                                                    syntheticPassword: Self.rfcPassword),
            random: random)
    }

    /// CHAP Challenge フレーム（RFC 1994 §4.1）: code=1 | id | length(2) | value-size(1) | value | name
    private func challengeFrame(id: UInt8 = MSCHAPv2AuthTests.challengeID,
                                value: [UInt8] = MSCHAPv2AuthTests.authenticatorChallenge,
                                name: String = MSCHAPv2AuthTests.serverName) -> [UInt8] {
        let nameBytes = Array(name.utf8)
        let length = 4 + 1 + value.count + nameBytes.count
        return [1, id, UInt8(length >> 8), UInt8(length & 0xFF), UInt8(value.count)] + value + nameBytes
    }

    private func successFrame(id: UInt8 = MSCHAPv2AuthTests.challengeID, message: String) -> [UInt8] {
        let m = Array(message.utf8)
        let length = 4 + m.count
        return [3, id, UInt8(length >> 8), UInt8(length & 0xFF)] + m
    }

    private func failureFrame(id: UInt8 = MSCHAPv2AuthTests.challengeID, message: String) -> [UInt8] {
        let m = Array(message.utf8)
        let length = 4 + m.count
        return [4, id, UInt8(length >> 8), UInt8(length & 0xFF)] + m
    }

    // MARK: - 1. フレームレベルの往復（RFC 2759 §9.2 のバイト列そのもの）

    func testChallengeToResponse_bytesAreTheRFC2759Vectors() throws {
        var auth = try makeAuthenticator()
        XCTAssertNil(try auth.start(), "CHAP はピア主導なので自分からは送らない")

        let step = try auth.receive(challengeFrame())
        guard case .send(let payload) = step else { return XCTFail("Challenge には Response。got \(step)") }

        // RFC 2759 §4: value = Peer-Challenge[16] | Reserved[8]=0 | NT-Response[24] | Flags[1]=0
        var value = Self.peerChallenge
        value += [UInt8](repeating: 0, count: 8)
        value += Self.ntResponse
        value.append(0)
        XCTAssertEqual(value.count, 49)

        let nameBytes = Array(Self.userName.utf8)
        let length = 4 + 1 + 49 + nameBytes.count          // = 58
        var expected: [UInt8] = [2, Self.challengeID, UInt8(length >> 8), UInt8(length & 0xFF), 49]
        expected += value
        expected += nameBytes

        XCTAssertEqual(payload, expected, "Response フレームが RFC 2759 §9.2 のベクタと一致しない")
        // 長さフィールドの手計算を独立に固定する
        XCTAssertEqual(Array(payload[0...4]), [0x02, 0x2A, 0x00, 0x3A, 0x31])
        // NT-Response が RFC の期待値どおりの位置に入っていること
        XCTAssertEqual(Array(payload[5 + 24 ..< 5 + 48]), Self.ntResponse)
    }

    func testSuccess_verifiesServerAuthenticatorAndYieldsMPPEKeys() throws {
        var auth = try makeAuthenticator()
        _ = try auth.receive(challengeFrame())
        let step = try auth.receive(successFrame(message: Self.authenticatorResponse))
        guard case .succeeded(let success) = step else { return XCTFail("Success は成功。got \(step)") }
        let keys = try XCTUnwrap(success.mppeKeys, "MS-CHAPv2 の成功は MPPE 鍵を運ぶ（W1-9 の HLAK 用）")
        XCTAssertEqual(keys.sendKey, Self.expectedSendKey)
        XCTAssertEqual(keys.recvKey, Self.expectedRecvKey)
    }

    /// Success の後ろに `M=<msg>` が付く実装（RFC 2759 §5）でも通ること。
    func testSuccess_withTrailingMessageField() throws {
        var auth = try makeAuthenticator()
        _ = try auth.receive(challengeFrame())
        let step = try auth.receive(
            successFrame(message: Self.authenticatorResponse + " M=Welcome"))
        guard case .succeeded = step else { return XCTFail("M= 付きの Success も成功。got \(step)") }
    }

    // MARK: - 2. ★ fail-open 4 態 ★ — どれも「中断」でなければならない

    /// 中断したことを 1 箇所で判定する。**成功も ignore も許さない。**
    private func assertAborts(
        _ message: String, expected: AuthFailure? = nil,
        _ label: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        var auth = try makeAuthenticator()
        _ = try auth.receive(challengeFrame())
        do {
            let step = try auth.receive(successFrame(message: message))
            XCTFail("\(label): 中断しなかった（fail-open）。got \(step)", file: file, line: line)
        } catch let failure as AuthFailure {
            if let expected {
                XCTAssertEqual(failure, expected, "\(label): 失敗の型が想定と違う", file: file, line: line)
            }
        }
    }

    /// ① `S=` フィールドが無い。
    func testFailOpen_successWithoutSField_aborts() throws {
        try assertAborts("M=You are in", expected: .serverAuthenticatorMissing, "S= 欠落")
        try assertAborts("", expected: .serverAuthenticatorMissing, "空メッセージ")
    }

    /// ② `S=` の長さが不正（"S=" + 40 hex = 42 バイトでない）。
    func testFailOpen_successWithWrongLengthSField_aborts() throws {
        let short = String(Self.authenticatorResponse.dropLast(2))          // 40 バイト
        let long = Self.authenticatorResponse + "AB"                        // 44 バイト
        try assertAborts(short, "S= が短い")
        try assertAborts(long, "S= が長い")
        try assertAborts("S=", "S= が空")
    }

    /// ③ 16 進の大文字小文字が違う（RFC 2759 §8.7 は大文字を規定）。
    func testFailOpen_successWithLowercaseHex_aborts() throws {
        let lower = "S=" + Self.authenticatorResponse.dropFirst(2).lowercased()
        XCTAssertEqual(lower.count, 42)
        XCTAssertNotEqual(lower, Self.authenticatorResponse, "小文字化されていない")
        try assertAborts(lower, "S= の hex が小文字")
    }

    /// ④ 値が単に一致しない（なりすましリレー）。
    func testFailOpen_successWithMismatchedSField_aborts() throws {
        // 末尾 1 桁だけ違う（前方一致で通してしまう実装を捕まえる）
        let tailDiff = String(Self.authenticatorResponse.dropLast()) + "7"
        XCTAssertNotEqual(tailDiff, Self.authenticatorResponse)
        try assertAborts(tailDiff, expected: .serverAuthenticatorMismatch, "末尾 1 桁違い")
        // 先頭 1 桁だけ違う（後方一致で通してしまう実装を捕まえる）
        let headDiff = "S=5" + Self.authenticatorResponse.dropFirst(3)
        XCTAssertNotEqual(headDiff, Self.authenticatorResponse)
        try assertAborts(headDiff, expected: .serverAuthenticatorMismatch, "先頭 1 桁違い")
        // 全部ゼロ
        try assertAborts("S=" + String(repeating: "0", count: 40),
                         expected: .serverAuthenticatorMismatch, "全ゼロ")
    }

    /// 検証が「中断」で終わることを AuthSession 越しにも確認する
    /// （認証器が投げても session が握り潰さないこと）。
    func testMismatchTerminatesTheSession() throws {
        var session = AuthSession(try makeAuthenticator())
        _ = try session.start()
        _ = try session.receive(challengeFrame())
        let tailDiff = String(Self.authenticatorResponse.dropLast()) + "7"
        XCTAssertThrowsError(try session.receive(successFrame(message: tailDiff)))
        guard case .terminated(.serverAuthenticatorMismatch) = session.state else {
            return XCTFail("なりすまし検出後は terminated。got \(session.state)")
        }
    }

    // MARK: - 比較は定数時間（型で強制されていることの確認）

    func testConstantTimeEquals_semantics() {
        XCTAssertTrue(ConstantTime.equals([1, 2, 3], [1, 2, 3]))
        XCTAssertFalse(ConstantTime.equals([1, 2, 3], [9, 2, 3]))   // 先頭が違う
        XCTAssertFalse(ConstantTime.equals([1, 2, 3], [1, 2, 9]))   // 末尾が違う
        XCTAssertFalse(ConstantTime.equals([1, 2, 3], [1, 2]))      // 長さが違う
        XCTAssertTrue(ConstantTime.equals([], []))
    }

    /// `AuthenticatorResponse` は `Equatable` に適合していない。
    /// これにより「うっかり `==` で比較する」経路が**コンパイルできない**。
    /// （型を Equatable にすると API surface golden も赤くなる = 二重の網）
    func testAuthenticatorResponseIsNotEquatable() {
        XCTAssertFalse((AuthenticatorResponse.self as Any.Type) is any Equatable.Type,
                       "AuthenticatorResponse が Equatable になった = `==` で比較できてしまう")
    }

    // MARK: - 3. Failure の E= 分類

    func testFailure_E691_isBadCredentials() throws {
        var auth = try makeAuthenticator()
        _ = try auth.receive(challengeFrame())
        let c = String(repeating: "A", count: 32)
        do {
            _ = try auth.receive(failureFrame(
                message: "E=691 R=1 C=\(c) V=3 M=Authentication failure"))
            XCTFail("Failure は失敗")
        } catch let failure as AuthFailure {
            XCTAssertEqual(failure, .badCredentials(msChapError: 691))
        }
    }

    func testFailure_E648_isPasswordExpired() throws {
        var auth = try makeAuthenticator()
        _ = try auth.receive(challengeFrame())
        do {
            _ = try auth.receive(failureFrame(message: "E=648 R=0 V=3 M=Password expired"))
            XCTFail("Failure は失敗")
        } catch let failure as AuthFailure {
            XCTAssertEqual(failure, .passwordExpired)
        }
    }

    func testFailure_otherCodesAreLiftedNotSwallowed() throws {
        for (code, expected) in [(646, 646), (647, 647), (649, 649), (709, 709)] {
            var auth = try makeAuthenticator()
            _ = try auth.receive(challengeFrame())
            do {
                _ = try auth.receive(failureFrame(message: "E=\(code) R=0 V=3 M=x"))
                XCTFail("E=\(code) も失敗")
            } catch let failure as AuthFailure {
                XCTAssertEqual(failure, .serverReportedError(code: expected))
            }
        }
    }

    func testFailure_unparseableIsStillAFailure() throws {
        // fail-closed: E= が読めなくても「成功」にはしない。
        for message in ["", "garbage", "E= R=1", "E=notanumber V=3"] {
            var auth = try makeAuthenticator()
            _ = try auth.receive(challengeFrame())
            do {
                _ = try auth.receive(failureFrame(message: message))
                XCTFail("読めない Failure でも失敗でなければならない: '\(message)'")
            } catch is AuthFailure {
                // どの型でもよい。成功しないことが要件。
            }
        }
    }

    // MARK: - 4. フレームの取り違え / 不正形（fail-closed）

    func testChallengeWithWrongValueSizeIsRejected() throws {
        for size in [8, 15, 17, 32] {
            var auth = try makeAuthenticator()
            let bad = challengeFrame(value: [UInt8](repeating: 0x11, count: size))
            XCTAssertThrowsError(try auth.receive(bad), "value-size=\(size) を受理してはいけない")
        }
    }

    func testSuccessBeforeChallengeIsRejected() throws {
        var auth = try makeAuthenticator()
        XCTAssertThrowsError(
            try auth.receive(successFrame(message: Self.authenticatorResponse)),
            "Challenge を見る前の Success を受理してはいけない（検証材料が無い）")
    }

    func testFrameWithOtherIdentifierIsIgnored() throws {
        var auth = try makeAuthenticator()
        _ = try auth.receive(challengeFrame(id: 0x2A))
        XCTAssertEqual(
            try auth.receive(successFrame(id: 0x99, message: Self.authenticatorResponse)),
            AuthStep.ignore, "別 Identifier の Success を受理してはいけない")
    }

    func testDeclaredLengthLongerThanActualBytesIsRejected() throws {
        var auth = try makeAuthenticator()
        // length フィールドだけ大きい（N1 の「長さ 0 として読まれる」系の無言破壊の予防）
        var frame = challengeFrame()
        frame[2] = 0xFF; frame[3] = 0xFF
        XCTAssertThrowsError(try auth.receive(frame))
    }

    // MARK: - 5. peer challenge は毎回新しい（固定値はリレーに対して再生可能）

    func testTwoConsecutiveHandshakesProduceDifferentPeerChallenges() throws {
        func peerChallengeOfOneHandshake() throws -> [UInt8] {
            // 本番の RandomSource（SecRandomCopyBytes）を使う。
            var auth = try MSCHAPv2Authenticator(
                credentials: InMemoryCredentialProvider(username: Self.userName,
                                                        syntheticPassword: Self.rfcPassword),
                random: SecRandomSource())
            guard case .send(let payload) = try auth.receive(challengeFrame()) else {
                throw AuthFailure.malformedFrame(reason: "Response が出ない")
            }
            return Array(payload[5..<21])                 // value の先頭 16 バイト = Peer-Challenge
        }
        let first = try peerChallengeOfOneHandshake()
        let second = try peerChallengeOfOneHandshake()
        XCTAssertEqual(first.count, 16)
        XCTAssertEqual(second.count, 16)
        XCTAssertNotEqual(first, second, "peer challenge が毎回同じ = リレーに対して再生可能")
        XCTAssertNotEqual(first, [UInt8](repeating: 0, count: 16), "peer challenge が全ゼロ")
        XCTAssertNotEqual(second, [UInt8](repeating: 0, count: 16), "peer challenge が全ゼロ")
    }

    func testRandomSourceFailureIsPropagatedNotPapered() throws {
        var auth = try makeAuthenticator(random: FailingRandomSource())
        XCTAssertThrowsError(try auth.receive(challengeFrame())) { error in
            XCTAssertEqual(error as? AuthFailure, .randomSourceFailed(status: -25291))
        }
    }

    // MARK: - 6. source-scan pin: Tests/ の外に challenge/nonce リテラルと他の RNG が無いこと

    func testNoRNGOrChallengeLiteralsOutsideTests() throws {
        let scan = try SourceScan(root: PAPTests.repoRoot.appendingPathComponent("Sources"))

        // 観測下限（0 件走査の緑を禁止）
        XCTAssertGreaterThanOrEqual(scan.files.count, 8, "走査したファイルが少なすぎる（scan が空振り）")
        XCTAssertGreaterThanOrEqual(scan.totalLines, 500, "走査した行数が少なすぎる（scan が空振り）")

        // ① 暗号論的でない / 別系統の RNG が Sources/ に無いこと。
        //    `UUID()` は除外する: SSTPCORRELATIONID は毎回新しい UUID である必要があり
        //    （固定するとリレー運営者に永続的クライアント識別子を渡す）、UUID v4 は
        //    それ自体が暗号論的乱数から作られるため、ここで禁止すべき対象ではない。
        let forbiddenRNG = [
            "arc4random", "SystemRandomNumberGenerator", "RandomNumberGenerator",
            ".random(in:", "Int.random", "UInt8.random", "Double.random",
            ".shuffled()", "drand48", "srandom(", "rand()",
        ]
        var rngHits: [String] = []
        for file in scan.files {
            for (lineNo, line) in file.lines.enumerated() where !SourceScan.isComment(line) {
                for token in forbiddenRNG where line.contains(token) {
                    rngHits.append("\(file.relativePath):\(lineNo + 1): \(token)")
                }
            }
        }
        XCTAssertEqual(rngHits, [], "Sources/ に注入不能な RNG がある:\n\(rngHits.joined(separator: "\n"))")

        // ② SecRandomCopyBytes は本番の RandomSource ちょうど 1 ファイルにのみ現れること。
        let secRandomFiles = scan.files
            .filter { f in f.lines.contains { $0.contains("SecRandomCopyBytes") && !SourceScan.isComment($0) } }
            .map(\.relativePath)
        XCTAssertEqual(secRandomFiles, ["SSTPCore/Auth/RandomSource.swift"],
                       "SecRandomCopyBytes の出現箇所が 1 つでない: \(secRandomFiles)")

        // ③ 秘密を実際に借用する**呼び出し箇所**がちょうど 2 つであること（PLAN W1-7a:
        //    「秘密の境界はちょうど 2 つ」）。API surface の golden は宣言しか見ないので、
        //    「`withSecret` を新たに呼ぶ 3 つ目の消費者」はそちらでは捕まらない。
        //      1. MSCHAPv2Authenticator … NT hash を作る（借用は init の 1 回だけ）
        //      2. PAPClient             … 平文を Authenticate-Request に載せる（D3 の同意型が必要）
        //    Seam.swift は `withSecret` の**定義**なので消費者ではない。
        //
        //    ★ W2-1 で走査範囲を `SSTPCore/` に限定した。理由と代償の埋め方:
        //      * `CredentialProvider` の**実装**は必ず `func withSecret` を宣言するので、
        //        この文字列検査から見ると「消費者が増えた」と区別できない。W2-1 は
        //        Keychain を読む実装（`sstpctl/KeychainCredentials.swift`）を必要とし、
        //        それを `Sources/SSTPCore` に置くと `SecretHygieneTests` の
        //        `closureLoans.count == 2` が赤くなる（＝置き場所は sstpctl しかない）。
        //      * 守りたい不変条件「**製品モジュールの中で**秘密を借用する消費者は 2 つ」は
        //        この限定でそのまま維持される。
        //      * `sstpctl` 側は `Tests/SSTPCoreTests/Transport/DevHarnessPinTests.swift` が
        //        「`withSecret` の出現はちょうど 1 ファイル・それは宣言であり呼び出しでは
        //        ない・そのファイルは秘密を String へ戻さない」を検査する。
        var withSecretCallSites: [String] = []
        let coreFiles = scan.files.filter { $0.relativePath.hasPrefix("SSTPCore/") }
        XCTAssertGreaterThanOrEqual(coreFiles.count, 8,
            "SSTPCore/ の走査が空振りしている（\(coreFiles.count) ファイル）")
        for file in coreFiles where file.relativePath != "SSTPCore/Seam.swift" {
            for (lineNo, line) in file.lines.enumerated()
            where line.contains("withSecret") && !SourceScan.isComment(line) {
                withSecretCallSites.append("\(file.relativePath):\(lineNo + 1)")
            }
        }
        XCTAssertEqual(
            withSecretCallSites.map { String($0.split(separator: ":")[0]) }.sorted(),
            ["SSTPCore/Auth/MSCHAPv2Authenticator.swift", "SSTPCore/Auth/PAPClient.swift"],
            """
            秘密を借用する消費者がちょうど 2 つでない。3 つ目の受け渡し口が増えている:
            \(withSecretCallSites.joined(separator: "\n"))
            """)

        // ④ challenge / nonce と名の付く定数に長いバイト列リテラルが埋まっていないこと。
        //    （固定 challenge は「テストは通るがリレーに対して再生可能」という典型の無言の穴）
        let literalHits = scan.challengeNonceByteLiterals()
        XCTAssertEqual(literalHits, [],
                       "Sources/ に固定の challenge/nonce リテラルがある:\n\(literalHits.joined(separator: "\n"))")
    }
}
