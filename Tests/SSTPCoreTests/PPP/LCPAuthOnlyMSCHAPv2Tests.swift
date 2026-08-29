// LCPAuthOnlyMSCHAPv2Tests.swift — **PAP を受理する経路が存在しない**ことの pin。
//
// 経緯（実測で 2 段階に判明）:
//
//   1. これまで「この SoftEther サーバは PAP しか提供しない」と記録していたが誤りだった。
//      PPP では認証方式はサーバが提案し、クライアントは Configure-Nak で対案を出せる
//      （RFC 1661 §5.3）。実装が提案された PAP を**無条件に Ack**していただけで、
//      対案を出したら `AUTH ok method=mschapv2` まで通った。
//
//   2. Windows 組み込みの SSTP は PAP を選ばない。⇒ **PAP を型から削除した**。
//      平文の経路は「選ばない」のではなく**存在しない**。
//      `LCPAuthMethod` に `.pap` は無く、`PAPClient` も `PAPConsent` も削除済み。
//
// このファイルが守る性質: **どんな提案の並び・回数でも PAP で開かない。**

import XCTest
@testable import SSTPCore

private let ourMagic: UInt32 = 0x3767_24C2
private let peerMagic: UInt32 = 0x1122_3344

private func makeLCP() -> LCP {
    LCP(config: LCPConfig(magicNumber: ourMagic, mru: 1400, firstIdentifier: 1))
}

private func peerConfigure(_ code: LCPCode, id: UInt8, _ options: [LCPOption]) -> [UInt8] {
    try! LCPPacket.configure(code: code, identifier: id, options: options).frame()
}

private func sent(_ actions: [LCPAction]) -> [[UInt8]] {
    actions.compactMap { if case .send(let f) = $0 { return f } else { return nil } }
}

private func decodeConfigure(_ frame: [UInt8]) throws -> (LCPCode, [LCPOption]) {
    let (_, payload) = try PPPFramer.sstp.decode(frame)
    guard case .configure(let code, _, let options) = try LCPPacket.decode(payload) else {
        throw NSError(domain: "test", code: 1)
    }
    return (code, options)
}

final class LCPAuthOnlyMSCHAPv2Tests: XCTestCase {

    private let papOption = LCPOption.authenticationProtocol(
        protocol: LCPAuthProtocol.pap, data: [])
    private let eapOption = LCPOption.authenticationProtocol(
        protocol: LCPAuthProtocol.eap, data: [])
    private let msChapOption = LCPOption.authenticationProtocol(
        protocol: LCPAuthProtocol.chap, data: [LCPCHAPAlgorithm.msCHAPv2])

    /// 提案された方式に対する応答を取り出す。
    private func respond(to offered: LCPOption, id: UInt8 = 0x40) throws -> (LCPCode, [LCPOption], LCP) {
        var lcp = makeLCP()
        _ = lcp.start()
        let actions = lcp.receive(frame: peerConfigure(.configureRequest, id: id,
                                                       [offered, .magicNumber(peerMagic)]))
        let frames = sent(actions)
        // 観測床: 応答を返していること。0 件を「拒否した」と読まない。
        XCTAssertFalse(frames.isEmpty, "応答を返していない")
        let (code, options) = try decodeConfigure(frames[0])
        return (code, options, lcp)
    }

    // MARK: - ★ PAP は必ず Nak され、MS-CHAPv2 が対案される

    func testPAPOfferIsNakedWithMSCHAPv2() throws {
        let (code, options, lcp) = try respond(to: papOption)
        XCTAssertEqual(code, .configureNak, "PAP を Ack してはいけない")
        XCTAssertTrue(options.contains(msChapOption),
                      "MS-CHAPv2 を対案する Nak であるべき（空の Nak では相手が何をすべきか分からない）")
        XCTAssertNil(lcp.negotiated.authMethod, "PAP を negotiated に入れてはいけない")
    }

    /// EAP も未実装なので同じ扱い。
    func testEAPOfferIsNakedWithMSCHAPv2() throws {
        let (code, options, lcp) = try respond(to: eapOption)
        XCTAssertEqual(code, .configureNak)
        XCTAssertTrue(options.contains(msChapOption))
        XCTAssertNil(lcp.negotiated.authMethod)
    }

    /// CHAP でもアルゴリズムが MS-CHAPv2 以外なら受理しない（MD5-CHAP など）。
    func testCHAPWithOtherAlgorithmIsNaked() throws {
        let md5CHAP = LCPOption.authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                                       data: [0x05])   // RFC 1994 MD5
        let (code, options, lcp) = try respond(to: md5CHAP)
        XCTAssertEqual(code, .configureNak)
        XCTAssertTrue(options.contains(msChapOption))
        XCTAssertNil(lcp.negotiated.authMethod)
    }

    // MARK: - MS-CHAPv2 は受理する

    func testMSCHAPv2OfferIsAckedAndOpens() throws {
        var lcp = makeLCP()
        _ = lcp.start()
        let a1 = lcp.receive(frame: peerConfigure(.configureRequest, id: 0x41,
                                                  [msChapOption, .magicNumber(peerMagic)]))
        let (code, _) = try decodeConfigure(sent(a1)[0])
        XCTAssertEqual(code, .configureAck)
        _ = lcp.receive(frame: try LCPPacket.configure(
            code: .configureAck, identifier: 1,
            options: [.mru(1400), .magicNumber(ourMagic)]).frame())
        XCTAssertEqual(lcp.state, .opened)
        XCTAssertEqual(lcp.negotiated.authMethod, .msChapV2)
    }

    // MARK: - ★ 何度提案されても PAP で開かない

    /// 1 回だけ Nak して 2 回目に諦める実装だと平文に落ちる。
    func testRepeatedPAPOffersNeverOpenWithPAP() throws {
        var lcp = makeLCP()
        _ = lcp.start()
        for round in 0 ..< 6 {
            let actions = lcp.receive(frame: peerConfigure(.configureRequest,
                                                           id: UInt8(0x50 + round),
                                                           [papOption, .magicNumber(peerMagic)]))
            for f in sent(actions) {
                let (code, _) = try decodeConfigure(f)
                XCTAssertNotEqual(code, .configureAck, "round \(round): PAP を Ack してはいけない")
            }
            XCTAssertNil(lcp.negotiated.authMethod, "round \(round)")
        }
    }

    /// PAP → EAP → PAP と揺さぶられても開かない。
    func testAlternatingUnsupportedOffersNeverOpen() throws {
        var lcp = makeLCP()
        _ = lcp.start()
        for (i, option) in [papOption, eapOption, papOption, eapOption].enumerated() {
            let actions = lcp.receive(frame: peerConfigure(.configureRequest,
                                                           id: UInt8(0x60 + i),
                                                           [option, .magicNumber(peerMagic)]))
            for f in sent(actions) {
                let (code, _) = try decodeConfigure(f)
                XCTAssertNotEqual(code, .configureAck, "i=\(i)")
            }
            XCTAssertNil(lcp.negotiated.authMethod, "i=\(i)")
        }
    }

    // MARK: - ★ 型レベルの pin: PAP を表す値が存在しない

    /// `LCPAuthMethod` に PAP が無いこと。**将来 `.pap` を足したらここが落ちる。**
    /// 平文の経路は「選ばない」のではなく「存在しない」ことを、列挙の全数で固定する。
    func testLCPAuthMethodHasNoPlaintextCase() {
        // 全ケースを手で列挙し、それが全部であることを switch の網羅性で保証する。
        let all: [LCPAuthMethod] = [.msChapV2]
        for m in all {
            switch m {
            case .msChapV2: break      // `.pap` を足すとここがコンパイルエラーになる
            }
        }
        XCTAssertEqual(all.count, 1, "受理できる認証方式は MS-CHAPv2 のみ")
    }

    /// `RequestedAuthMethod` も同様。CLI や UI から PAP を要求できない。
    func testRequestedAuthMethodHasNoPlaintextCase() {
        XCTAssertEqual(RequestedAuthMethod.allCases.map(\.rawValue), ["mschapv2"],
                       "要求できる方式は MS-CHAPv2 のみ（PAP を足したらここが落ちる）")
    }

    /// PAP は「配信する」プロトコルの allowlist にも入っていない
    /// （実装していないものを受け取らない）。
    func testPAPIsNotDeliverable() {
        XCTAssertFalse(LCP.deliverableProtocols.contains(.pap),
                       "PAP フレームを受け取る経路があってはいけない")
        XCTAssertTrue(LCP.deliverableProtocols.contains(.chap))
    }
}
