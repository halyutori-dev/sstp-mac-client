// SSTPStateMachineTests.swift — W1-3 の DoD。
//
// 台本（transcript）方式: 純関数 FSM に「バイト列」と「時刻」だけを与え、返ってきた
// action 列と状態を検査する。ソケットは登場しない。
//
// fixture の出所:
//   G1 HTTP リクエスト行 / Content-Length / URI
//      CONTEXT.md §4.3（`sstp-client 1.0.20` の `src/sstp-http.c` と SoftEther
//      `src/Cedar/Proto_SSTP.h:14` で一致確認済みと記載）。
//      MIT 側の実装 `third_party/open-sstp-client/.../terminal/SSLTerminal.kt:284-287`
//      にも同一の 4 行が存在する（順序のみ異なる。ヘッダ順序は HTTP の意味に影響しない）。
//      実測で `200 OK` を得た並び（CONTEXT §4.3 / `sstp_readiness_probe.py:123-126`）を採る。
//   G2 echo request/response のバイト列
//      `unit/sstp/ControlPacket.kt` の `NoAttributePacket`（length 8, numAttribute 0）
//      + type 8/9。SSTPCodecTests が同じ golden を別途 pin している。
//   G3 サーバの振る舞い（C10 / N11）
//      `sstp-reference-trees/softether-5x/src/Cedar/Proto_SSTP.c:209-273` の
//      `SstpProcessControlPacket` は case が 5 個（CALL_CONNECT_REQUEST /
//      CALL_CONNECTED / CALL_DISCONNECT / CALL_DISCONNECT_ACK / CALL_ABORT）で
//      **`default` も ECHO の case も無い** → クライアントの echo に応答は永久に来ない。
//      同 :420-440 サーバは ESTABLISHED 中のみ自分から ECHO_REQUEST を送る
//      （`SSTP_ECHO_SEND_INTERVAL_MIN 2500` / `_MAX 4792`, Proto_SSTP.h:19-20）。
//      同 :448 `LastRecvTick + SSTP_TIMEOUT(20s) <= Now` で切断。
//   すべての時間定数は `SSTPTiming`（Seam.swift）由来。ここで数値を再定義しない。

import XCTest
@testable import SSTPCore

final class SSTPStateMachineTests: XCTestCase {

    let host = "vpn624027891.vpnazure.net"
    /// 台本の基準時刻。`ContinuousClock.Instant` は算術のみ使うので実時間は待たない。
    let t0 = ContinuousClock.now

    private func fixedID() -> UUID {
        UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    }

    private func machine(at instant: ContinuousClock.Instant? = nil) -> SSTPControlStateMachine {
        SSTPControlStateMachine(host: host, correlationID: fixedID(),
                                startedAt: instant ?? t0)
    }

    // MARK: - action 列の検査ヘルパ

    private func sent(_ actions: [SSTPAction]) -> [[UInt8]] {
        actions.compactMap { if case .send(let b) = $0 { return b } else { return nil } }
    }
    private func logs(_ actions: [SSTPAction]) -> [SSTPLogEvent] {
        actions.compactMap { if case .log(let e) = $0 { return e } else { return nil } }
    }

    /// ESTABLISHED まで進めた FSM を返す（ACK は合成、CALL_CONNECTED は 112 バイトのダミー）。
    private func established(callConnected: [UInt8] = [UInt8](repeating: 0x00, count: 112))
    -> SSTPControlStateMachine {
        var m = machine()
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)
        _ = m.receive(SSTPFixtures.callConnectAck(), now: t0)
        _ = m.callConnectedReady(message: callConnected, now: t0)
        XCTAssertEqual(m.state, .established)
        return m
    }

    // MARK: - SSTP_DUPLEX_POST（G1）

    func testHTTPRequest_pinsTheURIAndContentLengthAndCorrelationID() {
        var m = machine()
        let actions = m.start(now: t0)
        XCTAssertEqual(m.state, .httpPosted)
        let bytes = sent(actions)
        XCTAssertEqual(bytes.count, 1)
        let text = String(decoding: bytes[0], as: UTF8.self)
        XCTAssertEqual(text,
            "SSTP_DUPLEX_POST /sra_{BA195980-CD49-458b-9E23-C84EE0ADCD75}/ HTTP/1.1\r\n"
          + "Host: vpn624027891.vpnazure.net\r\n"
          + "SSTPCORRELATIONID: {11111111-2222-3333-4444-555555555555}\r\n"
          + "Content-Length: 18446744073709551615\r\n"
          + "\r\n")
        // Content-Length は UInt64.max。文字列として一致すること（数値化して丸めない）。
        XCTAssertEqual(SSTPControlStateMachine.contentLengthValue, String(UInt64.max))
        XCTAssertEqual(SSTPControlStateMachine.contentLengthValue, "18446744073709551615")
    }

    func testCorrelationID_isFreshPerConnection() {
        let a = SSTPControlStateMachine(host: host, startedAt: t0)
        let b = SSTPControlStateMachine(host: host, startedAt: t0)
        XCTAssertNotEqual(a.correlationID, b.correlationID, "接続ごとに新しい UUID であること")
        XCTAssertTrue(String(decoding: a.httpRequestBytes, as: UTF8.self)
            .contains("SSTPCORRELATIONID: {\(a.correlationID.uuidString)}"))
    }

    func testHTTPNon200_closesWithoutSendingTheConnectRequest() {
        var m = machine()
        _ = m.start(now: t0)
        let actions = m.httpResponseReceived(statusCode: 503, now: t0)
        XCTAssertEqual(m.state, .closed(.httpRejected(statusCode: 503)))
        XCTAssertTrue(sent(actions).isEmpty)
        XCTAssertTrue(actions.contains(.closeTransport))
    }

    func testHTTP200_sendsTheFourteenByteConnectRequest() {
        var m = machine()
        _ = m.start(now: t0)
        let actions = m.httpResponseReceived(statusCode: 200, now: t0)
        XCTAssertEqual(m.state, .connectRequestSent)
        XCTAssertEqual(sent(actions), [[0x10, 0x01, 0x00, 0x0E,
                                        0x00, 0x01, 0x00, 0x01,
                                        0x00, 0x01, 0x00, 0x06,
                                        0x00, 0x01]])
    }

    // MARK: - ACK → 認証レーンへの受け渡し

    func testCallConnectAck_handsTheNonceAndBitmaskToTheAuthLane() {
        var m = machine()
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)
        let actions = m.receive(SSTPFixtures.callConnectAck(bitmask: 0x01), now: t0)

        guard case .awaitingCallConnected(let req) = m.state else {
            return XCTFail("awaitingCallConnected を期待したが \(m.state)")
        }
        XCTAssertEqual(req.nonce.count, 32)
        XCTAssertEqual(req.hashProtocolBitmask, 0x01)
        XCTAssertEqual(req.preferredHashProtocol, .sha1, "N5: 受信 bitmask に従うこと")
        XCTAssertTrue(actions.contains(.authenticationMayStart(req)))
    }

    // MARK: - DoD: NAK + STATUS_INFO → status を運ぶ終端状態

    func testCallConnectNakWithStatusInfo_reachesTerminalRejectedStateCarryingTheStatus() {
        var m = machine()
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)
        let actions = m.receive(SSTPFixtures.callConnectNak(targetAttributeID: 0x01, status: 2),
                                now: t0)

        XCTAssertEqual(m.state,
                       .rejected(SSTPStatusInfo(targetAttributeID: 0x01, status: 2)),
                       "status を落とさずに終端状態へ運ぶこと")
        XCTAssertTrue(actions.contains(.closeTransport))
        // 終端なので以後の tick で状態が動かない。
        XCTAssertTrue(m.tick(now: t0.advanced(by: .seconds(60))).isEmpty)
        XCTAssertEqual(m.state, .rejected(SSTPStatusInfo(targetAttributeID: 0x01, status: 2)))
    }

    func testCallConnectNakWithoutStatusInfo_stillRejects() {
        var m = machine()
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)
        _ = m.receive(SSTPFixtures.noAttributePacket(type: 0x0003), now: t0)
        XCTAssertEqual(m.state, .rejected(nil))
    }

    // MARK: - DoD: サーバ ABORT → こちらも ABORT を送って閉じる

    func testPeerAbort_weSendAbortThenClose() {
        var m = established()
        let actions = m.receive(SSTPFixtures.abortWithStatus(targetAttributeID: 0x00, status: 5),
                                now: t0.advanced(by: .seconds(1)))
        XCTAssertEqual(sent(actions), [[0x10, 0x01, 0x00, 0x08, 0x00, 0x05, 0x00, 0x00]],
                       "ABORT(0x0005) を返すこと")
        XCTAssertEqual(actions.last, .closeTransport, "ABORT を送った**後**に閉じること")
        XCTAssertEqual(m.state,
                       .closed(.abortedByPeer(SSTPStatusInfo(targetAttributeID: 0x00, status: 5))))
        XCTAssertTrue(logs(actions).contains(where: {
            if case .peerAbort = $0 { return true } else { return false } }))
    }

    func testPeerDisconnect_weAckThenClose() {
        var m = established()
        let actions = m.receive(SSTPFixtures.noAttributePacket(type: 0x0006),
                                now: t0.advanced(by: .seconds(1)))
        XCTAssertEqual(sent(actions), [[0x10, 0x01, 0x00, 0x08, 0x00, 0x07, 0x00, 0x00]],
                       "DISCONNECT_ACK(0x0007) を返すこと")
        XCTAssertEqual(m.state, .closed(.disconnectedByPeer(nil)))
    }

    func testLocalDisconnect_completesOnAck() {
        var m = established()
        let out = m.requestDisconnect(now: t0.advanced(by: .seconds(1)))
        XCTAssertEqual(sent(out), [[0x10, 0x01, 0x00, 0x08, 0x00, 0x06, 0x00, 0x00]])
        XCTAssertEqual(m.state, .disconnecting)
        _ = m.receive(SSTPFixtures.noAttributePacket(type: 0x0007),
                      now: t0.advanced(by: .seconds(2)))
        XCTAssertEqual(m.state, .closed(.localDisconnectAcked))
    }

    // MARK: - DoD: peerTimeout の無音 → timedOut（受理/拒否の対）

    func testSilenceForPeerTimeout_timesOut() {
        var m = machine()
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)   // ここが最後の受信

        // 19 秒では**まだ**タイムアウトしない（片側だけのテストを禁止）。
        let justBefore = t0.advanced(by: SSTPTiming.peerTimeout - .seconds(1))
        _ = m.tick(now: justBefore)
        XCTAssertEqual(m.state, .connectRequestSent)

        let actions = m.tick(now: t0.advanced(by: SSTPTiming.peerTimeout))
        XCTAssertEqual(m.state, .timedOut(.handshake))
        XCTAssertTrue(actions.contains(.closeTransport))
        XCTAssertEqual(SSTPTiming.peerTimeout, .seconds(20), "N3 の SSTP_TIMEOUT")
    }

    func testInboundTrafficDuringHandshake_pushesTheTimeoutOut() {
        var m = machine()
        _ = m.start(now: t0)
        _ = m.httpResponseReceived(statusCode: 200, now: t0)
        // 15 秒目に ACK が来れば、その後 20 秒まで生きる。
        _ = m.receive(SSTPFixtures.callConnectAck(), now: t0.advanced(by: .seconds(15)))
        _ = m.tick(now: t0.advanced(by: .seconds(30)))
        guard case .awaitingCallConnected = m.state else {
            return XCTFail("受信で時計が更新されていない: \(m.state)")
        }
        _ = m.tick(now: t0.advanced(by: .seconds(36)))
        XCTAssertEqual(m.state, .timedOut(.handshake))
    }

    // MARK: - DoD: 25 秒沈黙の台本で 5 秒時点に echo（N3）

    func testTwentyFiveSecondSilentTranscript_emitsClientEchoAtTheFiveSecondMark() {
        var m = established()
        var echoInstants = [Duration]()
        for second in 1...25 {
            let now = t0.advanced(by: .seconds(second))
            let actions = m.tick(now: now)
            for bytes in sent(actions) where bytes == [0x10, 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00] {
                echoInstants.append(.seconds(second))
            }
        }
        XCTAssertEqual(echoInstants.first, .seconds(5),
                       "最初の echo は 5 秒時点（SSTPTiming.clientEchoInterval）")
        XCTAssertEqual(echoInstants, [.seconds(5), .seconds(10), .seconds(15),
                                      .seconds(20), .seconds(25)])
        XCTAssertEqual(SSTPTiming.clientEchoInterval, .seconds(5))
        XCTAssertEqual(m.ownEchoesSent, 5)
        // N3: 25 秒沈黙しても接続は生きている（D10 の fail-open が効くため）。
        XCTAssertEqual(m.state, .established)
    }

    // MARK: - DoD: 受信した ECHO_REQUEST に応答し freshness が更新される（C10 ①）

    func testInboundEchoRequest_isAnsweredAndRefreshesLastRecvAt() {
        var m = established()
        let at = t0.advanced(by: .seconds(3))
        let actions = m.receive(SSTPFixtures.noAttributePacket(type: 0x0008), now: at)

        XCTAssertEqual(sent(actions), [[0x10, 0x01, 0x00, 0x08, 0x00, 0x09, 0x00, 0x00]],
                       "ECHO_RESPONSE(0x0009) を返すこと")
        XCTAssertEqual(m.liveness.lastRecvAt, at, "freshness は「最後に何かを受信した時刻」")
        XCTAssertEqual(m.state, .established)
        XCTAssertTrue(logs(actions).contains(.inboundEchoRequestAnswered))
    }

    // MARK: - DoD: 自分の echo に応答が来なくても降格しない（C10 ③）

    func testNoReplyToOurOwnEcho_doesNotDemote() {
        var m = established()
        // 健全なピア: 自分からは 3 秒ごとに ECHO_REQUEST を送るが、
        // こちらの echo には**絶対に応答しない**（Proto_SSTP.c の switch に case が無い）。
        for second in 1...30 {
            let now = t0.advanced(by: .seconds(second))
            _ = m.tick(now: now)
            if second % 3 == 0 {
                _ = m.receive(SSTPFixtures.noAttributePacket(type: 0x0008), now: now)
            }
        }
        XCTAssertGreaterThanOrEqual(m.ownEchoesSent, 5, "こちらは echo を送り続けている")
        XCTAssertEqual(m.inboundEchoResponsesReceived, 0,
                       "自分の echo への応答は 1 度も来ていない")
        XCTAssertEqual(m.state, .established, "それでも降格しない")
        XCTAssertEqual(m.livenessVerdict(now: t0.advanced(by: .seconds(30))), .alive)
    }

    // MARK: - DoD: 学習窓の後に fail-open が働く（D10）

    func testFailOpenEngagesAfterTheLearnWindow_andNeverDeclaresDeath() {
        var m = established()
        var failOpenLog: SSTPLogEvent?

        // ownTimeout(15s) を**過ぎても**死と宣言しない（学習窓の中は判定を武装しない）。
        for second in 1...16 {
            _ = m.tick(now: t0.advanced(by: .seconds(second)))
        }
        XCTAssertEqual(m.state, .established,
                       "健全だが沈黙しているピアを 15 秒で殺してはならない")

        // 学習窓（20 秒）到達で freshness 判定を無効化し、ログに残す。
        for second in 17...25 {
            let actions = m.tick(now: t0.advanced(by: .seconds(second)))
            for e in logs(actions) {
                if case .sstpFreshnessDisabledFailOpen = e { failOpenLog = e }
            }
        }
        XCTAssertNotNil(failOpenLog, "fail-open をログに残すこと")
        XCTAssertEqual(failOpenLog, .sstpFreshnessDisabledFailOpen(learnWindow: SSTPTiming.peerLearnWindow))
        XCTAssertFalse(m.liveness.sstpFreshnessEnabled, "SSTP 層の判定は無効化されている")
        XCTAssertEqual(m.state, .established, "死んだと宣言しない")
        XCTAssertEqual(m.livenessVerdict(now: t0.advanced(by: .seconds(25))), .unverifiable)
        XCTAssertEqual(SSTPTiming.peerLearnWindow, .seconds(20))
    }

    /// fail-open の**反対側**。往復が 1 回観測できたら freshness を武装し、
    /// その後の沈黙は正しく死と判定する。これが無いと「常に fail-open」でも緑になる。
    func testObservedRoundTrip_armsFreshnessSoLaterSilenceIsDead() {
        var m = established()
        // 3 秒目にピアが自発的に echo を送ってきた = 「自分の送信 → サーバ echo」の往復。
        let roundTrip = t0.advanced(by: .seconds(3))
        let actions = m.receive(SSTPFixtures.noAttributePacket(type: 0x0008), now: roundTrip)
        XCTAssertTrue(logs(actions).contains(where: {
            if case .peerRoundTripObserved = $0 { return true } else { return false } }))
        XCTAssertTrue(m.liveness.sstpFreshnessEnabled)
        XCTAssertTrue(m.peerRoundTripObserved)

        // age 10 秒で noResponse（表示は変わるが接続は維持）。
        for second in 4...13 { _ = m.tick(now: t0.advanced(by: .seconds(second))) }
        XCTAssertEqual(m.state, .established)
        if case .noResponse = m.livenessVerdict(now: t0.advanced(by: .seconds(13))) {} else {
            XCTFail("age 10 秒で noResponse を期待: \(m.livenessVerdict(now: t0.advanced(by: .seconds(13))))")
        }

        // 17 秒目（age 14 秒）はまだ生きている。18 秒目（age 15 秒 = ownTimeout）で死。
        _ = m.tick(now: t0.advanced(by: .seconds(17)))
        XCTAssertEqual(m.state, .established)
        let dead = m.tick(now: t0.advanced(by: .seconds(18)))
        XCTAssertEqual(m.state, .timedOut(.liveness))
        XCTAssertTrue(dead.contains(.closeTransport))
        XCTAssertEqual(SSTPTiming.ownTimeout, .seconds(15))
    }

    // MARK: - 死活入力ポート（W1-5c = lane C が使う口）

    func testLivenessInputPort_lcpEchoMissesDeclareDeadOnlyAfterTheLatchIsArmed() {
        var m = established()
        // 一度も応答を得ていないピア: 2 連続欠落でも死と判定しない（A6 が否のケース）。
        _ = m.ingestLCPEcho(.opened, now: t0.advanced(by: .seconds(1)))
        _ = m.ingestLCPEcho(.requestUnanswered, now: t0.advanced(by: .seconds(10)))
        _ = m.ingestLCPEcho(.requestUnanswered, now: t0.advanced(by: .seconds(19)))
        XCTAssertEqual(m.liveness.lcpEchoConsecutiveMisses, 2)
        XCTAssertFalse(m.liveness.lcpEchoEverAnswered)
        XCTAssertEqual(m.state, .established, "latch が武装していないので死ではない")

        // 一度応答を得たら武装する。
        var n = established()
        _ = n.ingestLCPEcho(.replyReceived, now: t0.advanced(by: .seconds(1)))
        XCTAssertTrue(n.liveness.lcpEchoEverAnswered)
        XCTAssertEqual(n.liveness.lcpEchoConsecutiveMisses, 0)
        _ = n.ingestLCPEcho(.requestUnanswered, now: t0.advanced(by: .seconds(10)))
        XCTAssertEqual(n.state, .established, "1 回の欠落では死なない")
        let out = n.ingestLCPEcho(.requestUnanswered, now: t0.advanced(by: .seconds(19)))
        XCTAssertEqual(n.state, .timedOut(.liveness), "欠落 2 連続（主オラクル）で死")
        XCTAssertTrue(out.contains(.closeTransport))
        XCTAssertEqual(SSTPTiming.lcpEchoMissThreshold, 2)
    }

    func testLivenessInputPort_reporterProtocolIsDrained() {
        final class FakeLCPDriver: LCPEchoLivenessReporter {
            var queued: [LCPEchoEvent] = [.opened, .replyReceived, .requestUnanswered]
            func drainLCPEchoEvents() -> [LCPEchoEvent] {
                defer { queued = [] }
                return queued
            }
        }
        var m = established()
        let driver = FakeLCPDriver()
        _ = m.ingestLCPEchoEvents(from: driver, now: t0.advanced(by: .seconds(2)))
        XCTAssertTrue(driver.queued.isEmpty, "drain されていること")
        XCTAssertTrue(m.liveness.lcpEchoEverAnswered)
        XCTAssertEqual(m.liveness.lcpEchoConsecutiveMisses, 1)
    }

    // MARK: - データ経路

    func testInboundDataPacket_isDeliveredToPPPAndRefreshesFreshness() {
        var m = established()
        let at = t0.advanced(by: .seconds(2))
        let frame: [UInt8] = [0xFF, 0x03, 0xC0, 0x21, 0x09, 0x01, 0x00, 0x04]
        let actions = m.receive(try! SSTPDataPacket.encode(pppFrame: frame), now: at)
        XCTAssertTrue(actions.contains(.deliverToPPP(frame)))
        XCTAssertEqual(m.liveness.lastRecvAt, at)
    }

    func testSendPPP_wrapsInADataPacketAndRefreshesLastSendAt() throws {
        var m = established()
        let at = t0.advanced(by: .seconds(2))
        let frame: [UInt8] = [0xFF, 0x03, 0xC0, 0x21, 0x01, 0x01, 0x00, 0x04]
        let actions = try m.sendPPP(frame: frame, now: at)
        XCTAssertEqual(sent(actions), [[0x10, 0x00, 0x00, 0x0C] + frame])
        XCTAssertEqual(m.liveness.lastSendAt, at)

        // N1: 上限超過は throw（無言のマスクを出さない）。
        XCTAssertThrowsError(try m.sendPPP(frame: [UInt8](repeating: 0, count: SSTPLimits.maxPPPFrame + 1),
                                           now: at))
    }

    func testSendPPPBeforeEstablished_isRejected() {
        var m = machine()
        _ = m.start(now: t0)
        XCTAssertThrowsError(try m.sendPPP(frame: [0xFF, 0x03, 0xC0, 0x21], now: t0))
    }

    // MARK: - N2: 同期ずれを黙って続行しない

    func testUndecodableInbound_abortsInsteadOfSilentlyContinuing() {
        var m = established()
        let actions = m.receive([0x11, 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00],
                                now: t0.advanced(by: .seconds(1)))
        XCTAssertEqual(sent(actions), [[0x10, 0x01, 0x00, 0x08, 0x00, 0x05, 0x00, 0x00]],
                       "ABORT を送ること")
        XCTAssertEqual(m.state,
                       .closed(.localAbortOnDecodeFailure(.unsupportedVersion(0x11))))
        XCTAssertTrue(actions.contains(.closeTransport))
    }

    func testUnexpectedControlMessage_aborts() {
        var m = established()
        // サーバは CALL_CONNECT_REQUEST を送ってこない。
        _ = m.receive(SSTPFixtures.callConnectRequestBytes(), now: t0.advanced(by: .seconds(1)))
        XCTAssertEqual(m.state, .closed(.localAbortOnUnexpectedMessage(.callConnectRequest)))
    }

    // MARK: - 終端状態は動かない

    func testTerminalStatesAreInert() {
        var m = established()
        _ = m.receive(SSTPFixtures.abortWithStatus(targetAttributeID: 0, status: 1),
                      now: t0.advanced(by: .seconds(1)))
        let before = m.state
        XCTAssertTrue(m.tick(now: t0.advanced(by: .seconds(120))).isEmpty)
        XCTAssertTrue(m.receive(SSTPFixtures.noAttributePacket(type: 0x0008),
                                now: t0.advanced(by: .seconds(121))).isEmpty)
        XCTAssertEqual(m.state, before)
    }
}

// MARK: - 台本用のバイト列（合成。形式の出所は SSTPCodecTests のヘッダに記載）

enum SSTPFixtures {
    static func callConnectRequestBytes() -> [UInt8] {
        [0x10, 0x01, 0x00, 0x0E, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x06, 0x00, 0x01]
    }

    /// `sstp_readiness_probe.py:77-81` の `build_synthetic_ack` と同形。
    static func callConnectAck(bitmask: UInt8 = 0x02,
                               nonce: [UInt8] = [UInt8](repeating: 0xA5, count: 32)) -> [UInt8] {
        var out: [UInt8] = [0x10, 0x01, 0x00, 0x30, 0x00, 0x02, 0x00, 0x01,
                            0x00, 0x04, 0x00, 0x28]
        out += [0x00, 0x00, 0x00, bitmask]
        out += nonce
        return out
    }

    /// 属性を持たない 8 バイトの制御パケット（echo / disconnect / abort など）。
    static func noAttributePacket(type: UInt16) -> [UInt8] {
        [0x10, 0x01, 0x00, 0x08, UInt8(type >> 8), UInt8(type & 0xFF), 0x00, 0x00]
    }

    static func statusInfoAttribute(targetAttributeID: UInt8, status: UInt32) -> [UInt8] {
        [0x00, 0x02, 0x00, 0x0C,
         0x00, 0x00, 0x00, targetAttributeID,
         UInt8(status >> 24), UInt8((status >> 16) & 0xFF),
         UInt8((status >> 8) & 0xFF), UInt8(status & 0xFF)]
    }

    static func callConnectNak(targetAttributeID: UInt8, status: UInt32) -> [UInt8] {
        [0x10, 0x01, 0x00, 0x14, 0x00, 0x03, 0x00, 0x01]
            + statusInfoAttribute(targetAttributeID: targetAttributeID, status: status)
    }

    static func abortWithStatus(targetAttributeID: UInt8, status: UInt32) -> [UInt8] {
        [0x10, 0x01, 0x00, 0x14, 0x00, 0x05, 0x00, 0x01]
            + statusInfoAttribute(targetAttributeID: targetAttributeID, status: status)
    }
}
