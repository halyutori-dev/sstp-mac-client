// CallConnectedTests.swift — W1-9 の DoD。
//
// **既存の crypto の golden は作り直さない**: HLAK/CMK/CMAC の正しさは
// `Crypto/CMACParityTests.swift`（実 C リファレンス `sstp-cmac.c` の実出力）と
// `Crypto/RFC3079Tests.swift`（RFC 3079 §3.5.3 公式ベクタ）が既に pin している。
// ここで新しく検証するのは**組み立ての配線**（leaf DER → certHash → 112 バイト）。
//
// fixture の出所:
//
//  H1 MPPE send/recv 鍵
//     password "clientPass" / RFC 2759 §9.2 の NT-Response から導かれる MPPE 鍵。
//     `Tests/SSTPCoreTests/Crypto/CReferenceParityTests.swift:67-73` に**既に緑で存在する**
//     三者一致（RFC 3079 §3.5.3 の SendStartKey128 / 実 C リファレンスの実出力 / Swift）:
//       mppe_send_key = D5F0E9521E3EA9589645E86051C82226
//       mppe_recv_key = 8B7CDC149B993A1BA118CB153F56DCCB
//
//  H2 nonce = 0xA5 × 32
//     **合成**。`sstp-mac-plan/sstp_readiness_probe.py:77` の `build_synthetic_ack` の既定値。
//
//  H3 leaf 証明書 DER
//     **合成**（ASCII 33 バイト "SYNTHETIC-LEAF-CERT-DER-FOR-TESTS"）。
//     この経路は DER を**ハッシュするだけ**なので、DER の中身が X.509 として妥当である
//     必要はない。合成にした理由: 実エンドポイントの leaf は Let's Encrypt で ~90 日ごとに
//     更新される（CONTEXT §4.1）ため、実バイト列を fixture にすると必ず腐る。
//     再現コマンド:
//       printf 'SYNTHETIC-LEAF-CERT-DER-FOR-TESTS' | shasum -a 256
//         → b84b9d47abf426457e5d3de039175ba07ba88c46dd4dbbc6efc2484e40f78648
//       printf 'SYNTHETIC-LEAF-CERT-DER-FOR-TESTS' | shasum -a 1
//         → ecea0037bc132d8b29271c7d1a156dd152037835
//
//  H4 112 バイトの golden（下の `expectedSHA256Message` / `expectedSHA1Message`）
//     **OpenSSL 3.3.2 で独立に計算した値**（CryptoKit も本 Swift 実装も使っていない）。
//     使ったコマンド列（この機体で実行・2026-08-29）:
//       HLAK=D5F0E9521E3EA9589645E86051C822268B7CDC149B993A1BA118CB153F56DCCB
//       printf 'SYNTHETIC-LEAF-CERT-DER-FOR-TESTS' > leaf.der
//       openssl dgst -sha256 -r leaf.der                                  # certHash
//       # cmk_input = "SSTP inner method derived CMK" || LE16(32) || 0x01
//       openssl dgst -sha256 -mac HMAC -macopt hexkey:$HLAK -r cmk_input.bin
//         → CMK  = 150707E682B16F4CA9430560C562894AFD10050DB4182D35C3E9E06284445271
//       # cc_zeroed.bin = 112 バイト（[80,112) はゼロ）
//       openssl dgst -sha256 -mac HMAC -macopt hexkey:$CMK -r cc_zeroed.bin
//         → CMAC = 95C46417B9AAEB4AA015A097ACF4C052761A32E835439095B8ED0A0D1259B726
//     SHA-1 版（N5 の可変 bitmask 経路）も同じ手順で LE16(20)=0x14,0x00 として計算:
//         CMK  = 3AFBFF0BA79DD9743BD09949FA99F9D0C92D3698
//         CMAC = B4AB28D3F9FB240023E582119F907B8CB18D31EA
//
//  H5 D2 の source-scan pin
//     禁止シンボル名の**文字列リテラルはこのテストファイルにしか置かない**
//     （`Sources/` 側のコメントに書くと自分の pin が自分で赤くなる）。

import XCTest
@testable import SSTPCore

/// テスト用の固定 DER 供給元（D2 の注入点）。
private struct FixedPeerCertificateSource: PeerCertificateSource {
    let der: [UInt8]
    func leafCertificateDER() throws -> [UInt8] { der }
}

private struct FailingPeerCertificateSource: PeerCertificateSource {
    struct Boom: Error {}
    func leafCertificateDER() throws -> [UInt8] { throw Boom() }
}

final class CallConnectedTests: XCTestCase {

    // H1
    let mppeSendKey: [UInt8] = [
        0xD5, 0xF0, 0xE9, 0x52, 0x1E, 0x3E, 0xA9, 0x58,
        0x96, 0x45, 0xE8, 0x60, 0x51, 0xC8, 0x22, 0x26,
    ]
    let mppeRecvKey: [UInt8] = [
        0x8B, 0x7C, 0xDC, 0x14, 0x9B, 0x99, 0x3A, 0x1B,
        0xA1, 0x18, 0xCB, 0x15, 0x3F, 0x56, 0xDC, 0xCB,
    ]
    // H2
    let nonce = [UInt8](repeating: 0xA5, count: 32)
    // H3
    var leafDER: [UInt8] { Array("SYNTHETIC-LEAF-CERT-DER-FOR-TESTS".utf8) }

    // H4 (SHA-256, bitmask 0x02)
    let expectedSHA256Message: [UInt8] = [
        0x10, 0x01, 0x00, 0x70, 0x00, 0x04, 0x00, 0x01,
        0x00, 0x03, 0x00, 0x68, 0x00, 0x00, 0x00, 0x02,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xB8, 0x4B, 0x9D, 0x47, 0xAB, 0xF4, 0x26, 0x45,
        0x7E, 0x5D, 0x3D, 0xE0, 0x39, 0x17, 0x5B, 0xA0,
        0x7B, 0xA8, 0x8C, 0x46, 0xDD, 0x4D, 0xBB, 0xC6,
        0xEF, 0xC2, 0x48, 0x4E, 0x40, 0xF7, 0x86, 0x48,
        0x95, 0xC4, 0x64, 0x17, 0xB9, 0xAA, 0xEB, 0x4A,
        0xA0, 0x15, 0xA0, 0x97, 0xAC, 0xF4, 0xC0, 0x52,
        0x76, 0x1A, 0x32, 0xE8, 0x35, 0x43, 0x90, 0x95,
        0xB8, 0xED, 0x0A, 0x0D, 0x12, 0x59, 0xB7, 0x26,
    ]

    // H4 (SHA-1, bitmask 0x01) — certHash も MAC も 20 バイトで、残りはゼロ padding。
    let expectedSHA1Message: [UInt8] = [
        0x10, 0x01, 0x00, 0x70, 0x00, 0x04, 0x00, 0x01,
        0x00, 0x03, 0x00, 0x68, 0x00, 0x00, 0x00, 0x01,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5, 0xA5,
        0xEC, 0xEA, 0x00, 0x37, 0xBC, 0x13, 0x2D, 0x8B,
        0x29, 0x27, 0x1C, 0x7D, 0x1A, 0x15, 0x6D, 0xD1,
        0x52, 0x03, 0x78, 0x35, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xB4, 0xAB, 0x28, 0xD3, 0xF9, 0xFB, 0x24, 0x00,
        0x23, 0xE5, 0x82, 0x11, 0x9F, 0x90, 0x7B, 0x8C,
        0xB1, 0x8D, 0x31, 0xEA, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]

    private func request(bitmask: UInt8) -> CryptoBindingRequest {
        CryptoBindingRequest(hashProtocolBitmask: bitmask, nonce: nonce)
    }

    // MARK: - DoD: 112 バイトが golden と一致（SHA-256）

    func testBuild_matchesTheOpenSSLDerivedGolden_sha256() throws {
        let message = try CallConnectedAssembly.build(
            request: request(bitmask: 0x02),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)
        XCTAssertEqual(message.count, 112)
        XCTAssertEqual(message, expectedSHA256Message)
    }

    /// N5 の可変 bitmask がこの経路まで通っていること（0x01 のみのピア → SHA-1）。
    func testBuild_matchesTheOpenSSLDerivedGolden_sha1WhenPeerOffersOnlySHA1() throws {
        let message = try CallConnectedAssembly.build(
            request: request(bitmask: 0x01),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)
        XCTAssertEqual(message, expectedSHA1Message)
        XCTAssertEqual(message[15], 0x01, "Hash Protocol 欄は選んだ方式を反映する")
    }

    func testBuild_prefersSHA256WhenBothOffered() throws {
        let message = try CallConnectedAssembly.build(
            request: request(bitmask: 0x03),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)
        XCTAssertEqual(message, expectedSHA256Message)
    }

    func testBuild_failsClosedOnUnknownBitmask() {
        XCTAssertThrowsError(try CallConnectedAssembly.build(
            request: request(bitmask: 0x00),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)) { error in
            XCTAssertEqual(error as? SSTPCodecError, .unknownHashProtocolBitmask(0x00))
        }
    }

    // MARK: - DoD: MAC は [80,112) をゼロにしたバッファ上で計算されている

    func testMac_isComputedOverTheBufferWithBytes80To112Zeroed() throws {
        let message = try CallConnectedAssembly.build(
            request: request(bitmask: 0x02),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)

        // 出力から MAC 欄をゼロに戻したものが、MAC の入力そのものであること。
        var zeroed = message
        for i in 80..<112 { zeroed[i] = 0 }
        let recomputed = SSTPCryptoBinding.computeCompoundMac(
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey, isServer: false,
            callConnectedMessageWithZeroedMac: zeroed, hashProtocol: .sha256)
        XCTAssertEqual(Array(message[80..<112]), recomputed)

        // ゼロ化を忘れた（= 自分の MAC を含むバッファ上で計算した）場合は
        // golden と一致しないこと。ゼロ化が本当に効いていることの確認。
        let wrong = SSTPCryptoBinding.computeCompoundMac(
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey, isServer: false,
            callConnectedMessageWithZeroedMac: message, hashProtocol: .sha256)
        XCTAssertNotEqual(wrong, recomputed)
    }

    // MARK: - DoD: leaf DER は注入され、その SHA が cert hash 欄に入る

    func testCertHashFieldIsTheDigestOfTheInjectedLeafDER() throws {
        let message = try CallConnectedAssembly.build(
            request: request(bitmask: 0x02),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)
        // printf 'SYNTHETIC-LEAF-CERT-DER-FOR-TESTS' | shasum -a 256
        let expected: [UInt8] = [
            0xB8, 0x4B, 0x9D, 0x47, 0xAB, 0xF4, 0x26, 0x45,
            0x7E, 0x5D, 0x3D, 0xE0, 0x39, 0x17, 0x5B, 0xA0,
            0x7B, 0xA8, 0x8C, 0x46, 0xDD, 0x4D, 0xBB, 0xC6,
            0xEF, 0xC2, 0x48, 0x4E, 0x40, 0xF7, 0x86, 0x48,
        ]
        XCTAssertEqual(Array(message[48..<80]), expected)

        // 別の DER を渡せば cert hash 欄が変わる（DER が本当に読まれている証拠）。
        let other = try CallConnectedAssembly.build(
            request: request(bitmask: 0x02),
            certificateSource: FixedPeerCertificateSource(der: leafDER + [0x00]),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)
        XCTAssertNotEqual(Array(other[48..<80]), expected)
        XCTAssertNotEqual(Array(other[80..<112]), Array(message[80..<112]),
                          "cert hash は MAC 入力に含まれるので MAC も変わる")
    }

    func testCertificateSourceFailure_propagates() {
        XCTAssertThrowsError(try CallConnectedAssembly.build(
            request: request(bitmask: 0x02),
            certificateSource: FailingPeerCertificateSource(),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey),
            "証明書が取れないことを握り潰して 0 埋めで送ってはならない")
    }

    func testEmptyDER_isRejected() {
        XCTAssertThrowsError(try CallConnectedAssembly.build(
            request: request(bitmask: 0x02),
            certificateSource: FixedPeerCertificateSource(der: []),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)) { error in
            XCTAssertEqual(error as? CallConnectedAssemblyError, .emptyLeafCertificate)
        }
    }

    func testNonceOfWrongLength_isRejected() {
        XCTAssertThrowsError(try CallConnectedAssembly.build(
            request: CryptoBindingRequest(hashProtocolBitmask: 0x02, nonce: [0x00, 0x01]),
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)) { error in
            XCTAssertEqual(error as? CallConnectedAssemblyError, .malformedNonce(length: 2))
        }
    }

    // MARK: - 状態機械との結線（組み立てた 112 バイトがそのまま送られる）

    func testAssembledMessageIsWhatTheStateMachineSends() throws {
        var m = SSTPControlStateMachine(host: "example.invalid", startedAt: ContinuousClock.now)
        let t = ContinuousClock.now
        _ = m.start(now: t)
        _ = m.httpResponseReceived(statusCode: 200, now: t)
        let actions = m.receive(SSTPFixtures.callConnectAck(bitmask: 0x02, nonce: nonce), now: t)
        guard case .authenticationMayStart(let req) = actions.first(where: {
            if case .authenticationMayStart = $0 { return true } else { return false }
        }) else { return XCTFail("認証開始の action が無い") }

        let message = try CallConnectedAssembly.build(
            request: req,
            certificateSource: FixedPeerCertificateSource(der: leafDER),
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey)
        let out = m.callConnectedReady(message: message, now: t)
        XCTAssertTrue(out.contains(.send(expectedSHA256Message)))
        XCTAssertEqual(m.state, .established)
    }

    // MARK: - DoD: D2 の source-scan pin（禁止 API が Sources/ に無いこと）

    /// **走査根は `Sources/SSTPCore` である**（`Sources/` 全体ではない）。W2-1 で
    /// 縮めた。理由と、縮めた分をどこで埋めたか:
    ///
    ///   * ローカルオラクル（W0-1）は**自己署名**証明書を出す（実測: `CN=<コンテナの
    ///     ホスト名>`・SAN 無し）。OS 既定の信頼評価はこれを拒否し、Network.framework で
    ///     接続ごとの信頼判定を行う API は禁止 API しか無い。したがって
    ///     **ローカル実サーバに対する E2E は、開発ハーネス側に 1 箇所の override が
    ///     無いと原理的に成立しない**（W2-1 の done-definition が要求している）。
    ///   * D2 の危険は「素朴な `complete(true)` が外側 TLS の検証を丸ごと無効化する」
    ///     こと。**製品コード（`Sources/SSTPCore/`）ではそれを引き続き全面禁止する** —
    ///     この検査がそれを守る。
    ///   * `Sources/sstpctl/` 側は野放しにしない。`Tests/SSTPCoreTests/Transport/
    ///     DevHarnessPinTests.swift` が、①出現はちょうど 1 ファイル ②その同じファイルに
    ///     実 `SecTrustEvaluateWithError` がある ③`complete(true)` の無条件呼び出しが
    ///     無い ④loopback ゲートがある ⑤`--insecure-local-anchor` フラグ以外から
    ///     到達できない、を検査する。**縮めた分より検査は厚くなっている。**
    func testForbiddenVerifyBlockAPIAppearsNowhereUnderSources() throws {
        // H5: この文字列リテラルはこのファイルにしか存在してはならない。
        let forbidden = "sec_protocol_options_set_verify" + "_block"
        let root = Self.coreSourcesRoot()
        var scanned = [String]()
        var offenders = [String]()
        for url in Self.swiftFiles(under: root) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned.append(url.lastPathComponent)
            if text.contains(forbidden) { offenders.append(url.path) }
        }
        // 0 件走査の緑を禁止する（観測下限）＋「走査すべき場所に届いているか」の確認。
        XCTAssertGreaterThanOrEqual(scanned.count, 8,
            "Sources/ の .swift を 8 本以上走査していること（0 件走査の緑を禁止）: \(root.path)")
        XCTAssertTrue(scanned.contains("SSTPControlStateMachine.swift"),
            "走査が SSTP/ ディレクトリに届いていない。走査したファイル: \(scanned)")
        XCTAssertTrue(scanned.contains("PeerCertificateSource.swift"),
            "走査が D2 の実装ファイルに届いていない。走査したファイル: \(scanned)")
        XCTAssertEqual(offenders, [],
            "D2: 素朴な実装は complete(true) を返して**外側 TLS の信頼評価を丸ごと無効化する**。"
          + "leaf DER は sec_protocol_metadata_access_peer_certificate_chain →"
          + " sec_certificate_copy_ref → SecCertificateCopyData で取得すること。")
    }

    /// 実装側が使うべき API が実際に使われていることの正の pin
    /// （禁止 API が無いことだけでは「DER を取る実装が存在しない」でも緑になる）。
    ///
    /// **行コメントを除いた本文**で探す。コメントを含めて探すと、3 段の API 名を
    /// 説明したコメントだけで緑になり、実装を消しても検出できない
    /// （実際に decoy F7 でその偽陽性を観測したため修正した）。
    func testRealImplementationUsesTheApprovedCertificateChainAPI() throws {
        var scanned = 0
        var found = [String]()
        for url in Self.swiftFiles(under: Self.sourcesRoot()) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned += 1
            let code = Self.strippingLineComments(text)
            if code.contains("sec_protocol_metadata_access_peer_certificate_chain")
                && code.contains("sec_certificate_copy_ref")
                && code.contains("SecCertificateCopyData") {
                found.append(url.lastPathComponent)
            }
        }
        XCTAssertGreaterThanOrEqual(scanned, 8)
        XCTAssertFalse(found.isEmpty,
            "D2 の承認された 3 段（chain → copy_ref → CopyData）を**コードとして**"
          + "実装しているファイルが無い（コメントでの言及は数えない）")
    }

    /// 行コメント（`//` 以降）を落とす。ブロックコメントは本リポジトリで未使用なので扱わない
    /// — 使い始めたらここを直すこと。
    static func strippingLineComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let range = line.range(of: "//") else { return String(line) }
                return String(line[line.startIndex..<range.lowerBound])
            }
            .joined(separator: "\n")
    }

    /// `Tests/…/SSTP/` から見た `Sources/` の絶対パス。`#filePath` 基準なので
    /// カレントディレクトリに依存しない。
    static func sourcesRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)   // …/Tests/SSTPCoreTests/SSTP/<this file>
        for _ in 0..<4 { url = url.deletingLastPathComponent() }  // → リポジトリルート
        return url.appendingPathComponent("Sources")
    }

    /// 製品コードだけ。禁止 API の走査根（上の doc コメント参照）。
    static func coreSourcesRoot() -> URL {
        sourcesRoot().appendingPathComponent("SSTPCore")
    }

    /// `Sources/` 以下の .swift を再帰列挙する。**symlink されたディレクトリも辿る**
    /// （`subpathsOfDirectory` は symlink を辿らないため、走査漏れが「違反 0 件」に
    /// 見えてしまう）。
    static func swiftFiles(under root: URL) -> [URL] {
        var out = [URL]()
        var stack = [root]
        var visited = Set<String>()
        let fm = FileManager.default
        while let dir = stack.popLast() {
            let resolved = dir.resolvingSymlinksInPath()
            guard visited.insert(resolved.path).inserted else { continue }
            guard let entries = try? fm.contentsOfDirectory(
                at: resolved, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for entry in entries {
                let target = entry.resolvingSymlinksInPath()
                let isDir = (try? target.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
                if isDir == true {
                    stack.append(target)
                } else if target.pathExtension == "swift" {
                    out.append(target)
                }
            }
        }
        return out
    }

    func testSourcesRootResolvesToARealDirectoryWithSwiftFiles() throws {
        let root = Self.sourcesRoot()
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir),
                      "scan root が存在しない: \(root.path)")
        XCTAssertTrue(isDir.boolValue)
        let files = Self.swiftFiles(under: root).map(\.lastPathComponent)
        XCTAssertGreaterThanOrEqual(files.count, 8, "走査対象: \(files)")
    }
}
