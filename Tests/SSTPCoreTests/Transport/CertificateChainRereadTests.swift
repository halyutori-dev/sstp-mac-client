// CertificateChainRereadTests.swift — `.ready` の後に証明書チェーンが遅れて
// publish される OS 側の競合への対処を固定する。
//
// ★ 何が起きていたか（Fable の調査で機構が確定、2026-08-30）
//
//   症状: `FAILED at=tls reason=emptyCertificateChain` が**間欠的に**出る。
//
//   当初の仮説（docs にも書いていた）は「TLS セッション再開でサーバが証明書を
//   再送しないため」。**これは誤りだった。** 実測: fresh process で 370 回握手し、
//   SPI (`sec_protocol_metadata_get_session_resumed` / `_get_ticket_offered`) で
//   読み出すと、**このクライアントはこの OS で一度も再開しない**。
//   失敗した握手はすべて完全な握手だった。
//
//   本当の機構: boringssl shim が `peer_certificate_chain` を接続の metadata へ
//   **`.ready` より後に非同期で置くことがある**（fresh process の 2〜3%）。
//   検証経路は同じ接続で証明書を既に見ており、50ms 後に読み直すと 11/11 で出た。
//   Apple のヘッダは handler を "invoke one or more times" と書いているので、
//   0 回はドキュメント上の契約違反 = OS 側の異常。アプリの誤用ではない。
//
// ★ このテストが守るもの:
//   1. 一時的に取れないだけなら**読み直して成功する**（接続を落とさない）
//   2. 何度読んでも取れないなら**元のエラーで失敗する**（空やゼロ埋めを成功にしない）
//   3. 読み直しは**有界**（無限に粘らない）
//
//   TLS 無しでこれを測るために leaf DER の取り方を注入可能にしてある。
//   注入した偽物は「何回呼ばれたか」を数えるだけで、TLS の検証には一切触らない。

import Network
import XCTest
@testable import SSTPCore

final class CertificateChainRereadTests: XCTestCase {

    /// 呼ばれた回数を数え、指定回数だけ失敗してから成功する reader。
    private final class CountingReader: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private let failuresBeforeSuccess: Int
        private let der: [UInt8]
        private let error: Error

        init(failuresBeforeSuccess: Int,
             der: [UInt8] = [0x30, 0x82, 0x01, 0x0A],
             error: Error = PeerCertificateSourceError.emptyCertificateChain) {
            self.failuresBeforeSuccess = failuresBeforeSuccess
            self.der = der
            self.error = error
        }

        var callCount: Int { lock.withLock { calls } }

        func read(_ connection: NWConnection) throws -> [UInt8] {
            let attempt = lock.withLock { () -> Int in calls += 1; return calls }
            if attempt <= failuresBeforeSuccess { throw error }
            return der
        }
    }

    /// 決着を別スレッドから受け取る箱。
    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Void, Error>?
        func set(_ v: Result<Void, Error>) { lock.withLock { if value == nil { value = v } } }
        func get() -> Result<Void, Error>? { lock.withLock { value } }
    }

    /// 到達しない endpoint（実際に接続はしない。reader の呼ばれ方だけを測る）。
    private func endpoint() -> TLSEndpoint {
        try! TLSEndpoint(host: "127.0.0.1", port: 9, sniOverride: "localhost")
    }

    // MARK: - 1. 読み直しの上限が有界であること（定数の pin）

    func testTheRereadBudgetIsBoundedAndSmall() {
        XCTAssertEqual(NWTLSTransport.maxChainReads, 4)
        XCTAssertEqual(NWTLSTransport.chainRereadDelay, .milliseconds(50))
        // 最悪の追加時間が握手予算より十分小さいこと（粘りすぎて握手を殺さない）。
        let worstCase = NWTLSTransport.chainRereadDelay * NWTLSTransport.maxChainReads
        XCTAssertLessThan(worstCase, .seconds(1),
                          "読み直しの最悪時間が長すぎる（握手予算を食う）")
    }

    // MARK: - 2. ★一時的な失敗は読み直しで回復する

    /// 1 回失敗して 2 回目に出る = 実測された形（11/11 が 1 回で回復した）。
    func testATransientlyEmptyChainRecoversOnTheSecondRead() async throws {
        let reader = CountingReader(failuresBeforeSuccess: 1)
        let transport = NWTLSTransport(endpoint: endpoint(),
                                       handshakeTimeout: .seconds(5),
                                       leafReader: reader.read)
        let handshake = try await transport.awaitHandshakeAfterSimulatedReady()
        XCTAssertEqual(handshake.leafCertificateDER, [0x30, 0x82, 0x01, 0x0A])
        XCTAssertEqual(reader.callCount, 2, "読み直しが 1 回で足りていない")
    }

    /// 上限ぎりぎり（4 回失敗 → 5 回目で成功）でも回復する。
    func testItStillRecoversAtTheEdgeOfTheBudget() async throws {
        let reader = CountingReader(failuresBeforeSuccess: NWTLSTransport.maxChainReads)
        let transport = NWTLSTransport(endpoint: endpoint(),
                                       handshakeTimeout: .seconds(5),
                                       leafReader: reader.read)
        _ = try await transport.awaitHandshakeAfterSimulatedReady()
        XCTAssertEqual(reader.callCount, NWTLSTransport.maxChainReads + 1)
    }

    // MARK: - 3. ★取れないままなら fail-closed（最重要）

    /// ずっと取れない場合は**元のエラーで失敗**する。
    /// 空チェーンを成功に化けさせない（D2 の不変条件）。
    func testAPermanentlyEmptyChainStillFailsWithTheOriginalError() async throws {
        let reader = CountingReader(failuresBeforeSuccess: .max)
        let transport = NWTLSTransport(endpoint: endpoint(),
                                       handshakeTimeout: .seconds(5),
                                       leafReader: reader.read)
        // ★ 締切を付ける。読み直しが有界でない実装だと、この呼び出しは**戻らない**。
        //   最初は `withThrowingTaskGroup` で締切を付けたが、**それでもハングした**:
        //   group はスコープを抜けるときに全 child を待つので、決着しない child が
        //   1 つあると待ち続ける。`cancelAll()` は
        //   `withCheckedThrowingContinuation` を解決しないので効かない。
        //   ⇒ 構造化しない `Task` に投げ、箱を polling する。決着しない Task は
        //     放置する（テストプロセスは終わるので害が無い）。
        //   「無限に粘る」は**赤で落ちる**べきで、無応答になってはならない。
        let box = OutcomeBox()
        let task = Task {
            do {
                _ = try await transport.awaitHandshakeAfterSimulatedReady()
                box.set(.success(()))
            } catch {
                box.set(.failure(error))
            }
        }
        var outcome: Result<Void, Error>?
        for _ in 0 ..< 50 {
            if let settled = box.get() { outcome = settled; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        task.cancel()
        guard let outcome else {
            XCTFail("5 秒で決着しなかった — 読み直しが有界でない（無限に粘っている）")
            return
        }
        switch outcome {
        case .success:
            XCTFail("チェーンが取れないのに成功した（fail-closed が壊れている）")
        case .failure(let error as PeerCertificateSourceError):
            XCTAssertEqual(error, .emptyCertificateChain,
                           "別のエラーに置き換わっている（原因が読めなくなる）")
        case .failure(let error):
            XCTFail("想定外のエラー: \(error)")
        }
        // 有界であること: 上限 + 1 回で打ち切る（無限に読み直さない）。
        XCTAssertEqual(reader.callCount, NWTLSTransport.maxChainReads + 1,
                       "読み直しの回数が上限と一致しない（無限に粘っている疑い）")
    }

    /// チェーン以外のエラー（metadata そのものが無い等）は**読み直さず即失敗**。
    /// 読み直しても直らないものに時間を使わない。
    func testANonChainErrorIsNotRetried() async {
        struct Other: Error {}
        let reader = CountingReader(failuresBeforeSuccess: .max, error: Other())
        let transport = NWTLSTransport(endpoint: endpoint(),
                                       handshakeTimeout: .seconds(5),
                                       leafReader: reader.read)
        do {
            _ = try await transport.awaitHandshakeAfterSimulatedReady()
            XCTFail("失敗すべきところで成功した")
        } catch {
            XCTAssertTrue(error is Other, "エラーが置き換わっている: \(error)")
        }
        XCTAssertEqual(reader.callCount, 1,
                       "チェーン以外のエラーを読み直している（無駄に待つ）")
    }
}
