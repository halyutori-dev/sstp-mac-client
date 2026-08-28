// SecretHygieneTests.swift — W1-7a の DoD。
//
// 出自（provenance）:
//   - UTF-16LE の要求（BOM なし・終端 NUL なし）: RFC 2759 §8.3
//     ("Only the password is hashed without including any terminating 0")
//   - "clientPass" → PasswordHash: RFC 2759 §9.2 "Hash Example"
//   - sentinel / 非 ASCII / 非 BMP のパスワードは**合成値**（synthetic）。
//     本番の資格情報は一切登場しない（I4）。
//
// このファイルが守るもの:
//   1. 秘密を触る境界は `MSCHAPv2.ntPasswordHash(_ secret: borrowing SecretBytes)`
//      ちょうど 1 つであること（API surface の golden で機械的に強制）。
//   2. その**本番経路を通して** UTF-16LE が BOM/NUL 無しで正しいこと。
//      「境界を消して定数を埋める」抜け道は、複数の異なる入力が
//      互いに異なる既知出力へ写ることを要求して封鎖する。
//   3. sentinel が redactedDescription にも診断出力にも出ないこと。

import XCTest
@testable import SSTPCore

final class SecretHygieneTests: XCTestCase {

    // MARK: - 合成資格情報（本番の値ではない）

    /// 診断出力に混入したら即座に判別できる形の合成 sentinel。
    static let sentinel = "SENTINEL-SYNTHETIC-PW-7Q4Z-DO-NOT-LOG"

    // MARK: - 1. 秘密の境界を通した UTF-16LE の pin（RFC 2759 §8.3）

    /// 期待値は **`MD4.hash` に明示的な UTF-16LE バイト列リテラルを与えて**作る。
    /// `String.utf16` を使うヘルパを経由しない（オラクルと被検体が同一出典になるのを避ける）。
    private func expectedNTHash(utf16LE bytes: [UInt8]) -> [UInt8] {
        MD4.hash(bytes)
    }

    /// 本番境界（`SecretBytes` を直接取る唯一の関数）を通す。
    private func productionNTHash(_ synthetic: String) -> NTHash {
        let secret = SecretBytes(utf8Of: synthetic)
        return MSCHAPv2.ntPasswordHash(secret)
    }

    func testUTF16LE_noBOM_noTrailingNUL_throughProductionBoundary() {
        // "A" は UTF-16LE でちょうど 2 バイト: 41 00。
        let a = productionNTHash("A")
        XCTAssertEqual(a.bytes, expectedNTHash(utf16LE: [0x41, 0x00]),
                       "本番境界の UTF-16LE が 41 00 になっていない")

        // BOM を付けてしまう実装（FF FE 41 00）と一致してはならない。
        XCTAssertNotEqual(a.bytes, expectedNTHash(utf16LE: [0xFF, 0xFE, 0x41, 0x00]),
                          "UTF-16LE に BOM が付いている（RFC 2759 §8.3 違反）")

        // 終端 NUL を付けてしまう実装（41 00 00 00）と一致してはならない。
        XCTAssertNotEqual(a.bytes, expectedNTHash(utf16LE: [0x41, 0x00, 0x00, 0x00]),
                          "UTF-16LE に終端 NUL が付いている（RFC 2759 §8.3 違反）")

        // ビッグエンディアンで並べた実装（00 41）と一致してはならない。
        XCTAssertNotEqual(a.bytes, expectedNTHash(utf16LE: [0x00, 0x41]),
                          "UTF-16 のバイト順が LE でない")
    }

    func testUTF16LE_nonASCII_throughProductionBoundary() {
        // "pä" = U+0070 U+00E4 → LE: 70 00 E4 00（合成値）
        let h = productionNTHash("pä")
        XCTAssertEqual(h.bytes, expectedNTHash(utf16LE: [0x70, 0x00, 0xE4, 0x00]),
                       "非 ASCII の UTF-16LE 変換が誤り")
    }

    func testUTF16LE_nonBMP_surrogatePair_throughProductionBoundary() {
        // "𝄞" = U+1D11E → UTF-16 サロゲート対 D834 DD1E → LE: 34 D8 1E DD（合成値）
        let h = productionNTHash("\u{1D11E}")
        XCTAssertEqual(h.bytes, expectedNTHash(utf16LE: [0x34, 0xD8, 0x1E, 0xDD]),
                       "非 BMP（サロゲート対）の UTF-16LE 変換が誤り")
    }

    /// 抜け道の封鎖: 「境界関数を消して定数を返す」実装は、
    /// **異なる入力が異なる出力へ写る**という要求を満たせない。
    func testBoundaryIsNotAConstant_distinctInputsGiveDistinctHashes() {
        let inputs = ["A", "pä", "\u{1D11E}", "clientPass", Self.sentinel]
        let hashes = inputs.map { productionNTHash($0).bytes }
        XCTAssertEqual(hashes.count, inputs.count)
        for i in hashes.indices {
            for j in hashes.indices where j > i {
                XCTAssertNotEqual(hashes[i], hashes[j],
                                  "入力 \(i) と \(j) が同じ NT hash を返した（境界が定数化している）")
            }
        }
    }

    /// 本番境界が RFC 2759 §9.2 の公式ベクタを通ること（既存 golden と同じ入力・同じ期待値）。
    func testProductionBoundaryMatchesRFC2759Vector() {
        let expected: [UInt8] = [
            0x44, 0xEB, 0xBA, 0x8D, 0x53, 0x12, 0xB8, 0xD6,
            0x11, 0x47, 0x44, 0x11, 0xF5, 0x69, 0x89, 0xAE,
        ]
        XCTAssertEqual(productionNTHash("clientPass").bytes, expected)
    }

    // MARK: - 3. sentinel が診断面に出ないこと

    func testRedactedDescriptionNeverContainsTheSecret() {
        let secret = SecretBytes(utf8Of: Self.sentinel)
        let redacted = secret.redactedDescription()
        XCTAssertFalse(redacted.contains(Self.sentinel), "redactedDescription に平文が出た: \(redacted)")
        XCTAssertFalse(redacted.contains("SENTINEL"), "redactedDescription に平文の断片が出た: \(redacted)")
        XCTAssertEqual(redacted, "<redacted len=\(Self.sentinel.utf8.count)>")
    }

    func testNTHashDiagnosticsNeverContainTheSecret() {
        let h = productionNTHash(Self.sentinel)
        // NTHash は「秘密ではない中間値」だが、平文が混ざっていないことは pin する。
        for dumped in [String(describing: h), String(reflecting: h)] {
            XCTAssertFalse(dumped.contains(Self.sentinel), "NTHash の出力に平文が出た: \(dumped)")
            XCTAssertFalse(dumped.contains("SENTINEL"), "NTHash の出力に平文の断片が出た: \(dumped)")
        }
    }

    /// sentinel を**本番の認証経路に実際に流して**、認証層の診断面に出ないことを見る。
    /// PAP の**送信バイト列**には（PAP の定義上）平文が入る — それが同意型を要求する理由。
    /// ここで検査するのは診断・エラー・要約であって、ワイヤではない。
    func testAuthLayerDiagnosticsNeverContainTheSecret() throws {
        let credentials = InMemoryCredentialProvider(username: "sentinel-user",
                                                    syntheticPassword: Self.sentinel)
        let server = "sentinel.example.invalid"
        var diagnostics: [String] = []

        // --- MS-CHAPv2 経路
        var chap = try MSCHAPv2Authenticator(credentials: credentials, random: SecRandomSource())
        diagnostics.append(chap.redactedSummary())
        let challenge: [UInt8] = [1, 0x01, 0x00, 0x15, 16] + [UInt8](repeating: 0x5A, count: 16)
        _ = try chap.receive(challenge)
        diagnostics.append(chap.redactedSummary())
        // 失敗経路の文言も診断面
        do {
            _ = try chap.receive([3, 0x01, 0x00, 0x06, UInt8(ascii: "S"), UInt8(ascii: "=")])
            XCTFail("不正な S= が通った")
        } catch let failure as AuthFailure {
            diagnostics.append(String(describing: failure))
            diagnostics.append(failure.localizedDescription)
        }

        // --- PAP 経路（同意あり）
        guard let granted = PAPConsent.grant(server: server, typedPhrase: PAPConsent.requiredPhrase) else {
            return XCTFail("同意が発行できない")
        }
        var pap = try PAPClient(consent: granted, server: server,
                                credentials: credentials, identifier: 1)
        diagnostics.append(pap.redactedSummary())
        _ = try pap.start()
        diagnostics.append(pap.redactedSummary())
        do {
            _ = try pap.receive([0x03, 0x01, 0x00, 0x04])
            XCTFail("Nak が通った")
        } catch let failure as AuthFailure {
            diagnostics.append(String(describing: failure))
        }

        // --- 同意が別サーバ向けだった場合のエラー文言も診断面
        guard let otherGrant = PAPConsent.grant(server: "elsewhere.example.invalid",
                                                typedPhrase: PAPConsent.requiredPhrase) else {
            return XCTFail("同意が発行できない")
        }
        do {
            _ = try PAPClient(consent: otherGrant, server: server,
                              credentials: credentials, identifier: 1)
            XCTFail("別サーバ向けの同意が通った")
        } catch let failure as AuthFailure {
            diagnostics.append(String(describing: failure))
        }

        // --- 本番経路で取り出した秘密の redacted 表現（Keychain から出た直後の姿）
        diagnostics.append(try credentials.withSecret { (secret: borrowing SecretBytes) -> String in
            secret.redactedDescription()
        })

        // --- AuthSession の状態も診断面（UI へ出る可能性がある）
        var session = AuthSession(try MSCHAPv2Authenticator(credentials: credentials,
                                                            random: SecRandomSource()))
        _ = try session.start()
        diagnostics.append(String(describing: session.state))
        diagnostics.append(String(describing: session.attemptedProtocols))

        // 観測下限: 診断面を 1 つも集めていないのに緑、を禁止する。
        XCTAssertGreaterThanOrEqual(diagnostics.count, 10, "診断面を集められていない（空振り）")
        for (index, text) in diagnostics.enumerated() {
            XCTAssertFalse(text.contains(Self.sentinel),
                           "診断面 #\(index) に平文パスワードが出た: \(text)")
            XCTAssertFalse(text.contains("SENTINEL"),
                           "診断面 #\(index) に平文の断片が出た: \(text)")
            XCTAssertFalse(text.lowercased().contains("sentinel-synthetic"),
                           "診断面 #\(index) に平文の断片が出た: \(text)")
        }
    }

    // MARK: - 2. API surface の golden（W1-7a: 文字列 grep ではなくインタフェースのダンプ）

    /// 秘密の境界を「文字列 grep」で守ると、ラベルを `secret:` に変えるだけで通り抜ける。
    /// そこで **`-emit-module-interface` の実出力**を checked-in golden と diff する。
    ///
    /// 走査対象は「凍結 seam（Seam.swift / PPPEnvelope.swift）＋ Crypto/ ＋ Auth/」の
    /// 自己完結した部分集合。他レーン（SSTP/ / PPP/ / Diagnostics/）は自分のファイルの
    /// 依存ではないので、この golden は他レーンの進行に影響されない。
    /// ただし「秘密の境界が他レーンに増えていないこと」はモジュール全体に対して確かめる
    /// （`testSecretBoundaryCardinalityAcrossWholeModule`）。
    func testAPISurfaceGoldenForSecretCarryingTypes() throws {
        let interface = try Self.emitInterface(files: Self.secretSurfaceSources())
        let actual = Self.declarations(of: Self.secretCarryingTypes, in: interface)

        XCTAssertGreaterThanOrEqual(actual.count, 20,
            "抽出できた宣言が少なすぎる = 抽出そのものが空振りしている:\n\(actual.joined(separator: "\n"))")

        let goldenURL = Self.goldenDirectory.appendingPathComponent("secret-surface.api-golden.txt")
        guard let goldenText = try? String(contentsOf: goldenURL, encoding: .utf8) else {
            let dump = actual.joined(separator: "\n") + "\n"
            try? dump.write(to: goldenURL, atomically: true, encoding: .utf8)
            return XCTFail("golden が無いので現状を書き出した。内容を目視レビューしてコミットすること: \(goldenURL.path)")
        }
        // `#` 始まりは出自ヘッダ（provenance）。比較対象ではない。
        let golden = goldenText.components(separatedBy: "\n")
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        if actual != golden {
            let added = actual.filter { !golden.contains($0) }
            let removed = golden.filter { !actual.contains($0) }
            XCTFail("""
                秘密を運ぶ型の public API が golden と一致しない。
                意図した変更なら golden を更新すること（\(goldenURL.path)）。
                意図していなければ、秘密の受け渡し口が増減している。
                + 追加: \(added.joined(separator: "\n+ 追加: "))
                - 削除: \(removed.joined(separator: "\n- 削除: "))
                """)
        }
    }

    /// 「秘密の境界はちょうど 2 つ」（PLAN W1-7a）を**モジュール全体**に対して強制する。
    ///   ① `borrowing SecretBytes` を**直接の引数**として取るのは `MSCHAPv2.ntPasswordHash` だけ。
    ///   ② `SecretBytes` を**クロージャ引数**として貸し出すのは `CredentialProvider.withSecret`
    ///      とその実装 `InMemoryCredentialProvider.withSecret` の 2 つだけ（凍結 seam 由来）。
    /// 他レーンが 3 つ目の受け渡し口を作ったらここが赤くなる。
    func testSecretBoundaryCardinalityAcrossWholeModule() throws {
        let sources = try Self.allSwiftFiles(under: Self.repoRoot.appendingPathComponent("Sources/SSTPCore"))
        XCTAssertGreaterThanOrEqual(sources.count, 8, "走査対象が少なすぎる（空振り）")
        let interface = try Self.emitInterface(files: sources)

        var directBoundaries: [String] = []
        var closureLoans: [String] = []
        for line in interface {
            guard line.contains("SecretBytes") else { continue }
            // クロージャ経由の貸し出し: `(borrowing SSTPCore.SecretBytes) ... -> R` の形
            if line.contains("(borrowing SSTPCore.SecretBytes)") {
                closureLoans.append(line)
            } else if line.contains("borrowing SSTPCore.SecretBytes") {
                directBoundaries.append(line)
            }
        }

        XCTAssertEqual(directBoundaries.count, 1, """
            `borrowing SecretBytes` を直接取る public 宣言が 1 つでない。
            秘密に触る境界はちょうど 1 つ（MSCHAPv2.ntPasswordHash）でなければならない。
            \(directBoundaries.joined(separator: "\n"))
            """)
        XCTAssertTrue(directBoundaries[0].contains("ntPasswordHash"),
                      "唯一の境界が ntPasswordHash でない: \(directBoundaries[0])")
        XCTAssertEqual(closureLoans.count, 2, """
            `SecretBytes` をクロージャで貸し出す宣言が 2 つでない
            （CredentialProvider.withSecret とその in-memory 実装のみが想定）。
            \(closureLoans.joined(separator: "\n"))
            """)
    }

    // MARK: - golden の材料

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)          // .../Tests/SSTPCoreTests/Auth/SecretHygieneTests.swift
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static var goldenDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Golden")
    }

    /// 秘密を運びうる型。ここに入っている型の public 宣言は全て golden で固定される。
    static let secretCarryingTypes = [
        "SecretBytes", "NTHash", "PlaintextPasswordUse", "PAPConsent",
        "CredentialProvider", "InMemoryCredentialProvider",
        "MSCHAPv2", "MPPE", "PAPClient", "MSCHAPv2Authenticator",
        "AuthSession", "AuthenticatorResponse", "RandomSource", "SecRandomSource",
        "Authenticator", "AuthFailure", "AuthStep", "AuthSuccess", "MPPEKeyPair",
    ]

    /// 自己完結した部分集合（他レーンのファイルに依存しない）。
    static func secretSurfaceSources() -> [String] {
        let core = repoRoot.appendingPathComponent("Sources/SSTPCore")
        var files = [
            core.appendingPathComponent("Seam.swift").path,
            core.appendingPathComponent("PPPEnvelope.swift").path,
        ]
        for directory in ["Crypto", "Auth"] {
            files += (try? allSwiftFiles(under: core.appendingPathComponent(directory))) ?? []
        }
        return files.sorted()
    }

    static func allSwiftFiles(under root: URL) throws -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var out: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            out.append(url.path)
        }
        return out.sorted()
    }

    /// `swiftc -emit-module-interface` の実出力（ヘッダのコメント行は除く）。
    ///
    /// 失敗したときに何が悪かったのか分かる形にしてある。ここは一度
    /// 「他レーンが `Sources/` を書き換えている最中にファイル一覧と実コンパイルが
    /// ずれて、`NSCocoaErrorDomain Code=4` という原因不明の赤になる」形で
    /// 実際に flake した。**中身のある失敗メッセージは検査の一部**なので、
    /// ずれを検出したらそう名指しして落ちる（黙ってスキップも自動リトライもしない）。
    static func emitInterface(files: [String]) throws -> [String] {
        // 一時ファイルを個別に消すのではなく、専用ディレクトリごと捨てる。
        let workDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SSTPCore-api-golden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }
        let output = workDirectory.appendingPathComponent("SSTPCore.swiftinterface")

        let missingBefore = files.filter { !FileManager.default.fileExists(atPath: $0) }
        guard missingBefore.isEmpty else {
            throw NSError(domain: "SecretHygiene", code: 3, userInfo: [
                NSLocalizedDescriptionKey:
                    "入力ファイルが消えている（他のプロセスが Sources/ を書き換えている？）:\n"
                    + missingBefore.joined(separator: "\n"),
            ])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [
            "swiftc", "-emit-module", "-emit-module-interface",
            "-emit-module-interface-path", output.path,
            "-emit-module-path", workDirectory.appendingPathComponent("SSTPCore.swiftmodule").path,
            "-enable-library-evolution", "-swift-version", "6",
            "-module-name", "SSTPCore",
            "-target", "arm64-apple-macosx14.0",
        ] + files
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("SWIFT") || key.hasPrefix("SWIFTPM") { env[key] = nil }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let log = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let text = try? String(contentsOf: output, encoding: .utf8) else {
            let missingAfter = files.filter { !FileManager.default.fileExists(atPath: $0) }
            let race = missingAfter.isEmpty
                ? ""
                : "\n※ コンパイル中に消えた入力ファイル（= 走査とビルドのずれ）:\n"
                  + missingAfter.joined(separator: "\n")
            throw NSError(domain: "SecretHygiene", code: 1, userInfo: [
                NSLocalizedDescriptionKey: """
                    module interface を出力できなかった（xcrun swiftc exit \(process.terminationStatus)）。
                    library evolution 下でモジュール全体がビルドできない可能性がある。
                    入力 \(files.count) ファイル。コンパイラ出力:
                    \(String(decoding: log, as: UTF8.self))\(race)
                    """,
            ])
        }
        // 先頭の `// swift-interface-format-version` などはツールチェーン依存なので落とす。
        return text.components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\t", with: "  ") }
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// インタフェースから、指定した型の宣言ブロックの中身だけを取り出す。
    /// ネストの深さで囲みを判定する（型名は行頭の宣言に現れる）。
    static func declarations(of typeNames: [String], in interface: [String]) -> [String] {
        var out: [String] = []
        var depth = 0
        var capturing: String?
        var captureDepth = 0

        for raw in interface {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let opens = raw.filter { $0 == "{" }.count
            let closes = raw.filter { $0 == "}" }.count

            if capturing == nil, depth == 0 {
                for name in typeNames
                where line.range(of: "\\b(struct|enum|class|protocol|extension)\\s+\(name)\\b",
                                 options: .regularExpression) != nil {
                    capturing = name
                    captureDepth = depth
                    out.append("[\(name)] \(line)")
                    break
                }
            } else if let current = capturing {
                if closes > opens, depth + opens - closes <= captureDepth {
                    capturing = nil
                } else {
                    out.append("[\(current)] \(line)")
                }
            }
            depth += opens - closes
        }
        return out
    }
}
