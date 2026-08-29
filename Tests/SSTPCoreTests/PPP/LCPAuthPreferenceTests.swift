// LCPAuthPreferenceTests.swift — 認証方式の**希望**を LCP に伝える経路の pin。
//
// ★ なぜ必要か（実測で確定した誤解）:
//   これまで「この SoftEther サーバは PAP しか提供しない」と記録していたが、
//   実際の LCP 交換を観測したら違った:
//
//       lcp rx configureRequest id=0 [auth=PAP]
//       lcp tx configureAck id=0 [auth=PAP]      ← 無条件に Ack していた
//       LCP opened auth=pap
//
//   PPP では**認証方式はサーバ（authenticator）が提案**し、クライアントは
//   Configure-Nak で**対案を出せる**（RFC 1661 §5.3）。こちらが PAP を無条件に
//   Ack していたので、サーバは PAP のまま進んでいただけだった。
//   `--auth mschapv2` を指定しても LCP 層に伝わっていなかった。
//
// ★ これは driver 側の `papSteeringReply` ハック（MS-CHAPv2 の提案をわざと Nak して
//   PAP へ誘導する）の正しい置き場所でもある。あのコメント自身が
//   「これは LCPConfig の preferredAuthMethod に属する」と書いていた。
//
// 平文である PAP に**黙って落ちない**ことが、このファイルが守る性質。

import XCTest
@testable import SSTPCore

private let ourMagic: UInt32 = 0x3767_24C2
private let peerMagic: UInt32 = 0x1122_3344

private func makeLCP(preferring preferred: LCPAuthMethod?) -> LCP {
    LCP(config: LCPConfig(magicNumber: ourMagic, mru: 1400, firstIdentifier: 1,
                          preferredAuth: preferred))
}

private func peerConfigure(_ code: LCPCode, id: UInt8, _ options: [LCPOption]) -> [UInt8] {
    try! LCPPacket.configure(code: code, identifier: id, options: options).frame()
}

private func sent(_ actions: [LCPAction]) -> [[UInt8]] {
    actions.compactMap { if case .send(let f) = $0 { return f } else { return nil } }
}

/// 送出フレームを Configure-* として解いて (code, options) を返す。
private func decodeConfigure(_ frame: [UInt8]) throws -> (LCPCode, [LCPOption]) {
    let (_, payload) = try PPPFramer.sstp.decode(frame)
    guard case .configure(let code, _, let options) = try LCPPacket.decode(payload) else {
        throw NSError(domain: "test", code: 1)
    }
    return (code, options)
}

final class LCPAuthPreferenceTests: XCTestCase {

    private let papOption = LCPOption.authenticationProtocol(
        protocol: LCPAuthProtocol.pap, data: [])
    private let msChapOption = LCPOption.authenticationProtocol(
        protocol: LCPAuthProtocol.chap, data: [LCPCHAPAlgorithm.msCHAPv2])

    // MARK: - ★ 本題: PAP を提案されても MS-CHAPv2 を要求する

    func testOfferedPAPWhilePreferringMSCHAPv2_isNakedWithMSCHAPv2() throws {
        var lcp = makeLCP(preferring: .msChapV2)
        _ = lcp.start()

        let actions = lcp.receive(frame: peerConfigure(.configureRequest, id: 0x40,
                                                       [papOption, .magicNumber(peerMagic)]))
        let frames = sent(actions)
        // 観測床: 何かを送っていること。0 件を「Nak した」と読まない。
        XCTAssertFalse(frames.isEmpty, "応答を返していない")

        // Configure-Nak が出て、その中身が MS-CHAPv2 であること。
        var sawNakWithMSCHAPv2 = false
        for f in frames {
            let (code, options) = try decodeConfigure(f)
            guard code == .configureNak else { continue }
            XCTAssertFalse(options.isEmpty, "空の Nak は意味を持たない")
            if options.contains(msChapOption) { sawNakWithMSCHAPv2 = true }
        }
        XCTAssertTrue(sawNakWithMSCHAPv2,
                      "PAP を提案されたら MS-CHAPv2 を対案する Configure-Nak を出すべき")

        // ★ そして PAP を受理済みにしてはいけない（平文に黙って落ちない）。
        XCTAssertNotEqual(lcp.negotiated.authMethod, .pap,
                          "Nak したのに PAP を negotiated に入れてはいけない")
    }

    /// 鏡像: MS-CHAPv2 を提案されて PAP を希望する場合（driver のハックの置き換え）。
    func testOfferedMSCHAPv2WhilePreferringPAP_isNakedWithPAP() throws {
        var lcp = makeLCP(preferring: .pap)
        _ = lcp.start()

        let actions = lcp.receive(frame: peerConfigure(.configureRequest, id: 0x41,
                                                       [msChapOption, .magicNumber(peerMagic)]))
        let frames = sent(actions)
        XCTAssertFalse(frames.isEmpty)
        var sawNakWithPAP = false
        for f in frames {
            let (code, options) = try decodeConfigure(f)
            guard code == .configureNak else { continue }
            if options.contains(papOption) { sawNakWithPAP = true }
        }
        XCTAssertTrue(sawNakWithPAP, "PAP を希望するなら PAP を対案する Nak を出すべき")
        XCTAssertNotEqual(lcp.negotiated.authMethod, .msChapV2)
    }

    // MARK: - 一致するときは Ack

    func testOfferedMatchingMethod_isAcked() throws {
        for (preferred, option, expected) in [
            (LCPAuthMethod.msChapV2, msChapOption, LCPAuthMethod.msChapV2),
            (LCPAuthMethod.pap, papOption, LCPAuthMethod.pap),
        ] {
            var lcp = makeLCP(preferring: preferred)
            _ = lcp.start()
            let actions = lcp.receive(frame: peerConfigure(.configureRequest, id: 0x42,
                                                           [option, .magicNumber(peerMagic)]))
            let frames = sent(actions)
            XCTAssertFalse(frames.isEmpty, "preferred=\(preferred)")
            let (code, _) = try decodeConfigure(frames[0])
            XCTAssertEqual(code, .configureAck, "希望と一致したら Ack すべき preferred=\(preferred)")
            // Ack した内容が negotiated に入ること。
            _ = lcp.receive(frame: try LCPPacket.configure(
                code: .configureAck, identifier: 1,
                options: [.mru(1400), .magicNumber(ourMagic)]).frame())
            XCTAssertEqual(lcp.negotiated.authMethod, expected, "preferred=\(preferred)")
        }
    }

    // MARK: - 希望なしなら提案を受け入れる（既存の振る舞いを壊さない）

    func testNoPreference_acceptsWhateverIsOffered() throws {
        for (option, expected) in [(papOption, LCPAuthMethod.pap),
                                   (msChapOption, LCPAuthMethod.msChapV2)] {
            var lcp = makeLCP(preferring: nil)
            _ = lcp.start()
            let actions = lcp.receive(frame: peerConfigure(.configureRequest, id: 0x43,
                                                           [option, .magicNumber(peerMagic)]))
            let (code, _) = try decodeConfigure(sent(actions)[0])
            XCTAssertEqual(code, .configureAck, "希望なしなら提案を受け入れる")
            _ = lcp.receive(frame: try LCPPacket.configure(
                code: .configureAck, identifier: 1,
                options: [.mru(1400), .magicNumber(ourMagic)]).frame())
            XCTAssertEqual(lcp.negotiated.authMethod, expected)
        }
    }

    // MARK: - EAP など未対応の提案は従来どおり MS-CHAPv2 へ誘導

    func testOfferedEAP_isStillNakedTowardsMSCHAPv2() throws {
        for preferred in [LCPAuthMethod.msChapV2, LCPAuthMethod.pap] {
            var lcp = makeLCP(preferring: preferred)
            _ = lcp.start()
            let eap = LCPOption.authenticationProtocol(protocol: LCPAuthProtocol.eap, data: [])
            let actions = lcp.receive(frame: peerConfigure(.configureRequest, id: 0x44,
                                                           [eap, .magicNumber(peerMagic)]))
            var sawNak = false
            for f in sent(actions) {
                let (code, options) = try decodeConfigure(f)
                if code == .configureNak, !options.isEmpty { sawNak = true }
            }
            XCTAssertTrue(sawNak, "EAP は未対応なので Nak すべき preferred=\(preferred)")
            XCTAssertNil(lcp.negotiated.authMethod, "EAP を受理してはいけない")
        }
    }

    /// ★ 繰り返し同じ方式を提案されても、希望と違う限り受理しないこと。
    ///   1 回目だけ Nak して 2 回目に諦めて Ack する実装だと、平文に落ちる。
    func testRepeatedPAPOffersAreNotEventuallyAccepted() throws {
        var lcp = makeLCP(preferring: .msChapV2)
        _ = lcp.start()
        for round in 0 ..< 5 {
            let actions = lcp.receive(frame: peerConfigure(.configureRequest,
                                                           id: UInt8(0x50 + round),
                                                           [papOption, .magicNumber(peerMagic)]))
            for f in sent(actions) {
                let (code, _) = try decodeConfigure(f)
                XCTAssertNotEqual(code, .configureAck,
                                  "round \(round): PAP を Ack してはいけない")
            }
            XCTAssertNotEqual(lcp.negotiated.authMethod, .pap, "round \(round)")
        }
    }
}
