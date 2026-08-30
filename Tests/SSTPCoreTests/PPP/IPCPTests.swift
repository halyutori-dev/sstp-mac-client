// IPCPTests.swift — W1-8. IPCP (RFC 1332 + RFC 1877) negotiation transcripts.
//
// Every transcript here MUST actually reach `.opened`, or assert a named
// failure: a transcript that stops in the middle is a fixture that never
// reaches the code under test.
//
// FIXTURE PROVENANCE (docs/fixture-provenance.md):
//
//   * The EXPECTED byte strings are (a) RFC. RFC 1332 §2 says IPCP reuses LCP's
//     packet exchange machinery, so RFC 1661 §5 fixes the code/identifier/length
//     layout; RFC 1332 §3.3 fixes the IP-Address option (type 3, length 6, a
//     4-octet address); RFC 1877 §1.1/§1.3 fix Primary-DNS-Server (129) and
//     Secondary-DNS-Server (131) with the same shape. The encoder those bytes
//     exercise is the same `PPPControlHeader` + `PPPOptionCodec` that
//     PPPOptionTests proves byte-identical against a real third-party frame
//     (category (c), src/sstp-fcs.c:205-210) — so if the header or TLV layout
//     were wrong, that test would be red first.
//
//   * The three option NUMBERS are additionally pinned (c) against the reference
//     implementation, because the RFC 1877 subsection numbering is cited from
//     memory here while the (c) citation is verifiable in this checkout:
//         Tree:  SoftEtherVPN 5.x (Apache-2.0, outside repo)
//                commit 84069c1238bcd53822a930a292560f58266958e6
//         Cite:  src/Cedar/Proto_PPP.h:95-99
//                  PPP_IPCP_OPTION_IP    3
//                  PPP_IPCP_OPTION_DNS1  129
//                  PPP_IPCP_OPTION_DNS2  131
//                  PPP_IPCP_OPTION_WINS1 130   (we never offer these two)
//                  PPP_IPCP_OPTION_WINS2 132
//     That commit is also the `org.opencontainers.image.revision` of the pinned
//     image the W0-1 local server runs (docs/local-server.md), so the numbers we
//     send are the numbers that server's code compares against.
//     `testIPCPOptionNumbers_matchTheReferenceHeader` re-reads those lines from
//     the out-of-repo tree when it is present, so a re-pin that moves them shows
//     up here instead of drifting silently.
//
//   * The SHAPE of the SecureNAT transcript is (c) reference implementation:
//         Cite:  src/Cedar/Proto_PPP.c:2129-2216  (server fills its own values
//                into the options WE sent, `only_modify = true`)
//                src/Cedar/Proto_PPP.c:3407-3482  (a value it has -> AltData +
//                IsAccepted=false -> Configure-Nak; a value it does NOT have,
//                i.e. 0.0.0.0 -> IsSupported=false -> Configure-Reject)
//                src/Cedar/Proto_PPP.c:2378-2429  (Reject pass, runs first)
//                src/Cedar/Proto_PPP.c:2430-2477  (Nak pass, runs second)
//                src/Cedar/Proto_PPP.c:2225-2245  ("delay this packet ACK and
//                send the server IP first" — the peer's own Configure-Request
//                carrying only option 3 = its ServerAddress)
//     and the VALUES are (c) SecureNAT's shipped defaults:
//         Cite:  src/Cedar/Nat.c:1304-1319
//                  Ip                     192.168.30.1
//                  DhcpLeaseIPStart        192.168.30.10
//                  DhcpSubnetMask          255.255.255.0   (never sent by IPCP)
//                  DhcpGatewayAddress      192.168.30.1
//                  DhcpDnsServerAddress    192.168.30.1
//                  (DhcpDnsServerAddress2  left zero by default)
//
//   * FIXTURE INPUT (not oracles), marked individually below: every peer
//     identifier we choose, and the SECOND DNS server 8.8.8.8 — SecureNAT's
//     default leaves DNS2 zero (Nat.c:1319 sets only DnsServer1), so a
//     two-DNS-server Nak requires an admin-configured DNS2. 8.8.8.8 stands for
//     that configured value.
//
// VERIFICATION LEVEL (be precise about this — see the project's audit guide):
//   * the packet/option byte layout matches the reference implementation's byte
//     layout (option numbers re-read from Proto_PPP.h; TLV encoder proved against
//     a real captured frame in PPPOptionTests);
//   * the negotiation SHAPE matches the reference implementation as read at the
//     pinned commit that the local container actually runs;
//   * NOTHING here has been negotiated against the running server. Driving a
//     real handshake is W2-1. These are fixture inputs built from the spec and
//     the reference, not captures.

import XCTest
@testable import SSTPCore

// MARK: - Fixture values

/// (c) Nat.c:1310 `DhcpLeaseIPStart` — the first address SecureNAT leases.
private let clientAddress = PPPIPv4Address(192, 168, 30, 10)
/// (c) Nat.c:1304/1317 `Ip` / `DhcpGatewayAddress` — the SecureNAT host itself,
/// which is also what Proto_PPP.c:2229 puts in the peer's own Configure-Request.
private let serverAddress = PPPIPv4Address(192, 168, 30, 1)
/// (c) Nat.c:1318 `DhcpDnsServerAddress` — SecureNAT's own DNS proxy.
private let primaryDNS = PPPIPv4Address(192, 168, 30, 1)
/// FIXTURE INPUT (not an oracle): SecureNAT's default DNS2 is zero
/// (Nat.c:1319 sets DnsServer1 only), so a second server only appears when an
/// administrator configures one. This value stands for that configured server.
private let secondaryDNS = PPPIPv4Address(8, 8, 8, 8)

// MARK: - Helpers

private func makeIPCP(firstIdentifier: UInt8 = 1) -> IPCP {
    IPCP(config: IPCPConfig(firstIdentifier: firstIdentifier))
}

/// Only the `.send` payloads, in order.
private func sent(_ actions: [IPCPAction]) -> [[UInt8]] {
    actions.compactMap { if case .send(let f) = $0 { return f } else { return nil } }
}

/// A peer IPCP frame (a complete raw-framed PPP frame) built from options.
private func peerIPCP(_ code: LCPCode, id: UInt8, _ options: [IPCPOption]) -> [UInt8] {
    try! IPCPPacket.configure(code: code, identifier: id, options: options).frame()
}

private func discardReasons(_ actions: [IPCPAction]) -> [String] {
    actions.compactMap { if case .discarded(let r) = $0 { return r } else { return nil } }
}

/// The single frame these actions put on the wire. Fails (rather than trapping on
/// an empty array) so a red test reports what happened instead of killing the
/// whole test process — and asserts "exactly one", so an unexpected extra frame
/// is a failure too.
private func onlySent(_ actions: [IPCPAction],
                      file: StaticString = #filePath, line: UInt = #line) -> [UInt8] {
    let frames = sent(actions)
    guard frames.count == 1 else {
        XCTFail("expected exactly 1 emitted frame, got \(frames.count); "
                + "discards: \(discardReasons(actions))", file: file, line: line)
        return []
    }
    return frames[0]
}

// MARK: - The LCP + IPCP seam (used by the IPv6CP check)

/// FIXTURE INPUT: an IPv6CP Configure-Request. Layout oracle: RFC 5072 §4.1
/// (Interface-Identifier, type 1, length 10). Byte-identical to the fixture in
/// LCPRejectTests, deliberately: this check must exercise the same LCP path that
/// lane's own test pins, not a private variant of it.
private let ipv6cpConfigureRequest = bytes("ff03 8057 0101000e 010a 0000000000000001")

/// (c) src/sstp-fcs.c:207-209 Magic-Number, reused so LCP's frames are
/// byte-deterministic (see LCPOpenTests for the digest).
private let ourLCPMagic: UInt32 = 0x3767_24C2
/// FIXTURE INPUT: a value standing for the peer's Magic-Number.
private let peerLCPMagic: UInt32 = 0x1122_3344

/// The real wiring, not a fake of it: inbound frames go to LCP, and LCP is what
/// decides whether a frame is answered, Protocol-Rejected, or delivered to IPCP.
/// Driving IPCP directly would prove nothing about IPv6CP.
private struct PPPStack {
    var lcp: LCP
    var ipcp: IPCP
    var lcpFrames: [[UInt8]] = []
    var ipcpFrames: [[UInt8]] = []
    var ipcpActionCount = 0

    mutating func receive(_ frame: [UInt8]) {
        for action in lcp.receive(frame: frame) {
            switch action {
            case .send(let f):
                lcpFrames.append(f)
            case .deliver(protocol: .ipcp, let payload):
                let inner = ipcp.receive(payload: payload)
                ipcpActionCount += inner.count
                ipcpFrames += sent(inner)
            default:
                break
            }
        }
    }
}

/// Drive a fresh LCP all the way to `.opened` — RFC 1661 §5.7 only permits
/// Protocol-Reject there. Mirrors the helper in LCPRejectTests (that lane owns
/// LCP; this is a local fixture, not a second implementation).
/// Identifier trace: `start()` takes 1, so the next allocation is 2.
private func openedLCP() throws -> LCP {
    var lcp = LCP(config: LCPConfig(magicNumber: ourLCPMagic, mru: 1400, firstIdentifier: 1))
    _ = lcp.start()
    _ = lcp.receive(frame: try LCPPacket.configure(code: .configureRequest, identifier: 0x30,
        options: [.mru(1400),
                  .authenticationProtocol(protocol: LCPAuthProtocol.chap,
                                          data: [LCPCHAPAlgorithm.msCHAPv2]),
                  .magicNumber(peerLCPMagic)]).frame())
    _ = lcp.receive(frame: try LCPPacket.configure(code: .configureAck, identifier: 1,
        options: [.mru(1400), .magicNumber(ourLCPMagic)]).frame())
    guard lcp.state == .opened else {
        XCTFail("the LCP fixture must actually reach Opened, got \(lcp.state)")
        throw NSError(domain: "IPCPTests", code: 1)
    }
    return lcp
}

final class IPCPTests: XCTestCase {

    /// Our Configure-Request bytes for identifier `id` with the three offered
    /// options carrying `ip` / `dns1` / `dns2`.
    private func ourRequest(id: UInt8,
                            ip: PPPIPv4Address = .unspecified,
                            dns1: PPPIPv4Address? = .unspecified,
                            dns2: PPPIPv4Address? = .unspecified) -> String {
        var options = "03" + "06" + hex(ip.bytes)
        if let dns1 { options += "81" + "06" + hex(dns1.bytes) }
        if let dns2 { options += "83" + "06" + hex(dns2.bytes) }
        let length = 4 + options.count / 2
        return "ff038021" + "01" + String(format: "%02x", id)
            + String(format: "%04x", length) + options
    }

    // MARK: - 1. The bytes we put on the wire

    /// DoD 1: our initial Configure-Request, asserted exactly — IPCP over the
    /// frozen envelope, the three options, all zeros ("please tell me",
    /// RFC 1332 §3.3: 0.0.0.0 requests that the peer supply the address).
    func testStart_offersIPAddressAndBothDNSServers_allZeros() throws {
        var ipcp = makeIPCP()
        let actions = ipcp.start()

        XCTAssertEqual(ipcp.state, .reqSent)
        XCTAssertEqual(sent(actions).count, 1)
        XCTAssertEqual(hex(onlySent(actions)),
                       "ff038021" + "01" + "01" + "0016"
                       + "030600000000" + "810600000000" + "830600000000")
        XCTAssertEqual(hex(onlySent(actions)), ourRequest(id: 1))
        XCTAssertTrue(actions.contains(.armRestartTimer(ipcp.config.restartInterval)))

        // Explicitly: exactly {3, 129, 131}, and nothing else — no WINS (130/132),
        // no IP-Compression-Protocol (2), no deprecated IP-Addresses (1).
        let (proto, payload) = try PPPFramer.sstp.decode(onlySent(actions))
        XCTAssertEqual(proto, .ipcp)
        guard case .configure(let code, let id, let options) = try IPCPPacket.decode(payload) else {
            return XCTFail("not a configure packet")
        }
        XCTAssertEqual(code, .configureRequest)
        XCTAssertEqual(id, 1)
        XCTAssertEqual(options.map(\.typeCode), [3, 129, 131])
        XCTAssertEqual(options, [.ipAddress(.unspecified),
                                 .primaryDNS(.unspecified),
                                 .secondaryDNS(.unspecified)])
    }

    /// Enum-mirror pin (the option numbers exist here, in `Proto_PPP.h`, and in
    /// the RFCs): the whole set, so adding a case forces this line into the diff.
    func testIPCPOptionTypeSet_isExactlyRFC1332PlusRFC1877() {
        XCTAssertEqual(IPCPOptionType.allCases.map(\.rawValue), [1, 2, 3, 129, 130, 131, 132])
        // No subnet-mask option exists to add — see IPv4Config.netmask.
        XCTAssertFalse(IPCPOptionType.allCases.contains { $0.rawValue == 4 })
    }

    /// Re-read the three option numbers from the reference header, so a re-pin of
    /// the tree that moves or changes them lands here instead of drifting.
    /// The tree lives outside the repo (D11), so its absence is reported, never
    /// silently passed over.
    /// 参照ツリーの場所。**絶対パスをソースに書かない**
    /// （コミットすると開発機のユーザー名とディレクトリ構成が履歴に残る。
    /// このリポジトリの規律でもある）。
    /// 既定はリポジトリの隣、`SSTP_REFERENCE_TREES` で上書きできる。
    static var referenceTreesRoot: URL {
        if let override = ProcessInfo.processInfo.environment["SSTP_REFERENCE_TREES"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        // .../Tests/SSTPCoreTests/PPP/IPCPTests.swift → リポジトリ root → その隣
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PPP/
            .deletingLastPathComponent()   // SSTPCoreTests/
            .deletingLastPathComponent()   // Tests/
            .deletingLastPathComponent()   // repository root
            .deletingLastPathComponent()   // その親
            .appendingPathComponent("sstp-reference-trees", isDirectory: true)
    }

    /// ★ 既定パスが**正しい場所を指していること**を、ツリーの有無に関係なく固定する。
    ///
    ///   下の pin はツリーが無いと `XCTSkip` する。だから
    ///   `deletingLastPathComponent()` の回数を間違えても
    ///   「ファイルが見つからない ⇒ skip」で緑になり、**壊れたパスが skip に隠れる**
    ///   （このリポジトリが繰り返し踏んだ「0 件実行の緑」と同じ形）。
    ///   `repoRoot()` は自分の計算結果を実在確認して大声で落ちる作りなので、それを基準に比べる。
    func testTheReferenceTreeDefaultPathIsTheRepositorySibling() throws {
        if let override = ProcessInfo.processInfo.environment["SSTP_REFERENCE_TREES"],
           !override.isEmpty {
            throw XCTSkip("SSTP_REFERENCE_TREES で上書きされているため既定パスは検証しない")
        }
        let expected = try repoRoot()
            .deletingLastPathComponent()
            .appendingPathComponent("sstp-reference-trees", isDirectory: true)
        XCTAssertEqual(Self.referenceTreesRoot.standardizedFileURL.path,
                       expected.standardizedFileURL.path,
                       "既定の参照ツリーパスがリポジトリの隣を指していない"
                       + "（deletingLastPathComponent の回数を間違えると、下の pin は"
                       + "「ツリーが無い」として skip し、壊れたパスが隠れる）")
    }

    func testIPCPOptionNumbers_matchTheReferenceHeader() throws {
        let header = Self.referenceTreesRoot
            .appendingPathComponent("softether-5x/src/Cedar/Proto_PPP.h")
        guard let text = try? String(contentsOf: header, encoding: .utf8) else {
            throw XCTSkip("reference tree absent at \(header.path)"
                          + " — SSTP_REFERENCE_TREES で場所を指定できる。"
                          + " docs/reference-trees.md を参照")
        }
        let expected: [(String, UInt8)] = [
            ("PPP_IPCP_OPTION_IP", IPCPOptionType.ipAddress.rawValue),
            ("PPP_IPCP_OPTION_DNS1", IPCPOptionType.primaryDNS.rawValue),
            ("PPP_IPCP_OPTION_DNS2", IPCPOptionType.secondaryDNS.rawValue),
            ("PPP_IPCP_OPTION_WINS1", IPCPOptionType.primaryNBNS.rawValue),
            ("PPP_IPCP_OPTION_WINS2", IPCPOptionType.secondaryNBNS.rawValue),
        ]
        var checked = 0
        for (macro, value) in expected {
            guard let line = text.components(separatedBy: "\n")
                .first(where: { $0.contains("#define") && $0.contains(macro) }) else {
                XCTFail("\(macro) not found in \(header.lastPathComponent)")
                continue
            }
            let digits = line.components(separatedBy: CharacterSet.decimalDigits.inverted)
                .filter { !$0.isEmpty }
            XCTAssertEqual(digits.last, String(value), "\(macro): \(line)")
            checked += 1
        }
        XCTAssertEqual(checked, expected.count, "a zero-observation grep is not a pass")
    }

    /// PLAN W1-8's done-definition requires the DNS result to NAME its consumer:
    /// **decision D1 (W3-2)**, the `NEDNSSettings.matchDomains` scoping. That
    /// requirement is satisfied by a doc comment, and prose rots in the opposite
    /// direction from code — nothing fails when it is deleted — so read the source
    /// instead of trusting review. The claim must sit on the `dnsServers`
    /// declaration itself, not merely somewhere in the file.
    func testDNSResult_namesDecisionD1AndTheSearchDomainGapAsItsContract() throws {
        let url = try repoRoot()
            .appendingPathComponent("Sources/SSTPCore/PPP/IPCPStateMachine.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let declaration = text.range(of: "public var dnsServers") else {
            return XCTFail("IPv4Config.dnsServers declaration not found in \(url.path)")
        }
        // The doc comment is whatever immediately precedes the declaration.
        let docComment = String(text[text.startIndex..<declaration.lowerBound].suffix(1800))
        for phrase in ["D1", "W3-2", "NEDNSSettings", "matchDomains", "search domain", "W4-4a"] {
            XCTAssertTrue(docComment.contains(phrase),
                          "the doc comment on IPv4Config.dnsServers must still name "
                          + "'\(phrase)' — PLAN W1-8 requires the consumer of the DNS "
                          + "list, and the servers/search-domains distinction, to be stated")
        }
    }

    // MARK: - 2. The SecureNAT-shaped transcript

    /// DoD 2: our zeros -> Configure-Nak carrying a real address and two DNS
    /// servers -> our re-request with those values -> Configure-Ack -> `Opened`,
    /// yielding the address and both DNS servers.
    ///
    /// The peer's own Configure-Request sits between the Nak and the Ack because
    /// that is the order the reference implementation actually uses: it delays
    /// acknowledging our request until it has had its own address acknowledged
    /// (src/Cedar/Proto_PPP.c:2225-2245, "We will delay this packet ACK and send
    /// the server IP first").
    func testSecureNATTranscript_yieldsTheAddressAndBothDNSServers() throws {
        var ipcp = makeIPCP()
        XCTAssertEqual(hex(onlySent(ipcp.start())), ourRequest(id: 1))

        // Configure-Nak with the values SecureNAT would substitute.
        // FIXTURE INPUT: identifier 1 is ours (RFC 1661 §5.3 requires the Nak to
        // carry the identifier of the request it answers).
        let nak = ipcp.receive(frame: peerIPCP(.configureNak, id: 1, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        XCTAssertEqual(ipcp.state, .reqSent)
        XCTAssertEqual(sent(nak).count, 1, "a Nak carrying values must produce a re-request")
        XCTAssertEqual(hex(onlySent(nak)),
                       ourRequest(id: 2, ip: clientAddress,
                                  dns1: primaryDNS, dns2: secondaryDNS))
        XCTAssertEqual(hex(onlySent(nak)),
                       "ff038021" + "01" + "02" + "0016"
                       + "0306c0a81e0a" + "8106c0a81e01" + "830608080808")
        XCTAssertTrue(nak.contains(.armRestartTimer(ipcp.config.restartInterval)))

        // The peer's own Configure-Request: only option 3, carrying its address.
        // FIXTURE INPUT: identifier 0x40 is the peer's choice, so ours.
        let peerReq = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x40,
                                                   [.ipAddress(serverAddress)]))
        XCTAssertEqual(ipcp.state, .ackSent)
        XCTAssertEqual(sent(peerReq).count, 1)
        // RFC 1661 §5.2: the Ack echoes the received options unchanged.
        XCTAssertEqual(hex(onlySent(peerReq)),
                       "ff038021" + "02" + "40" + "000a" + "0306c0a81e01")

        // The peer acknowledges our re-request.
        let ack = ipcp.receive(frame: peerIPCP(.configureAck, id: 2, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(sent(ack), [], "opening must not put another frame on the wire")
        XCTAssertTrue(ack.contains(.cancelRestartTimer))

        let expected = IPv4Config(address: clientAddress, netmask: nil,
                                  dnsServers: [primaryDNS, secondaryDNS],
                                  peerAddress: serverAddress)
        XCTAssertTrue(ack.contains(.opened(expected)),
                      "actions were \(ack), result is \(ipcp.result)")
        XCTAssertEqual(ipcp.result, expected)
        // Named explicitly: IPCP cannot supply a mask (IPv4Config.netmask).
        XCTAssertNil(ipcp.result.netmask)
        XCTAssertEqual(ipcp.configureRequestsSent, 2)
    }

    /// Fail-closed pin: the address we use is the one WE asked for, taken from our
    /// own state, not read out of the peer's Configure-Ack body. RFC 1661 §5.2
    /// requires the Ack to echo our options exactly, so a differing body is the
    /// peer violating the protocol — and a confirmation packet must not be able
    /// to change what was confirmed.
    func testConfigureAck_takesNoValuesFromTheAckBody() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        _ = ipcp.receive(frame: peerIPCP(.configureNak, id: 1, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        // FIXTURE INPUT: an Ack whose body disagrees with what we sent.
        _ = ipcp.receive(frame: peerIPCP(.configureAck, id: 2, [
            .ipAddress(PPPIPv4Address(10, 0, 0, 99)),
            .primaryDNS(PPPIPv4Address(10, 0, 0, 98)),
            .secondaryDNS(PPPIPv4Address(10, 0, 0, 97)),
        ]))
        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x41,
                                        [.ipAddress(serverAddress)]))
        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(ipcp.result.address, clientAddress)
        XCTAssertEqual(ipcp.result.dnsServers, [primaryDNS, secondaryDNS])
    }

    // MARK: - 3. A Nak that says nothing about DNS

    /// DoD 3: a Configure-Nak that omits the DNS options yields an address and an
    /// EMPTY DNS list, without hanging.
    ///
    /// RFC 1661 §5.3: options the Nak does not mention were acceptable as sent —
    /// so we keep offering 0.0.0.0 for them, the peer Acks, and we end up with no
    /// DNS servers. 0.0.0.0 is not a DNS server, so the list is empty rather than
    /// containing two useless entries.
    func testConfigureNakWithoutDNSOptions_yieldsAnEmptyDNSList_andOpens() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()

        let nak = ipcp.receive(frame: peerIPCP(.configureNak, id: 1,
                                              [.ipAddress(clientAddress)]))
        XCTAssertEqual(hex(onlySent(nak)), ourRequest(id: 2, ip: clientAddress))

        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x42,
                                        [.ipAddress(serverAddress)]))
        let ack = ipcp.receive(frame: peerIPCP(.configureAck, id: 2, [
            .ipAddress(clientAddress), .primaryDNS(.unspecified),
            .secondaryDNS(.unspecified),
        ]))

        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(ipcp.result.address, clientAddress)
        XCTAssertEqual(ipcp.result.dnsServers, [], "0.0.0.0 is not a DNS server")
        XCTAssertTrue(ack.contains(.opened(IPv4Config(address: clientAddress, netmask: nil,
                                                      dnsServers: [],
                                                      peerAddress: serverAddress))))
        // "Without hanging": it converged inside the Restart budget, the timer was
        // cancelled, and a stray expiry afterwards puts nothing on the wire.
        XCTAssertEqual(ipcp.configureRequestsSent, 2)
        XCTAssertLessThan(ipcp.configureRequestsSent, ipcp.config.maxConfigure)
        XCTAssertTrue(ack.contains(.cancelRestartTimer))
        XCTAssertEqual(sent(ipcp.restartTimerExpired()), [])
        XCTAssertEqual(ipcp.state, .opened)
    }

    // MARK: - 4. Configure-Reject of the DNS options must not abort

    /// DoD 4: a Configure-Reject of option 129 does not abort; IPCP still reaches
    /// `Opened`. Reaching `Opened` with an address and no DNS servers is a valid
    /// outcome — the reference implementation rejects DNS options for exactly
    /// this reason in the other direction (IpcpClient.kt:33-35, "client doesn't
    /// have dns server").
    func testConfigureRejectOfPrimaryDNS_doesNotAbort_andStillOpens() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()

        let reject = ipcp.receive(frame: peerIPCP(.configureReject, id: 1,
                                                 [.primaryDNS(.unspecified)]))
        XCTAssertEqual(ipcp.state, .reqSent, "a DNS reject must not fail IPCP")
        // Option 129 is gone from the offer for good; 3 and 131 remain.
        XCTAssertEqual(hex(onlySent(reject)), ourRequest(id: 2, dns1: nil))
        XCTAssertEqual(hex(onlySent(reject)),
                       "ff038021" + "01" + "02" + "0010"
                       + "030600000000" + "830600000000")

        let nak = ipcp.receive(frame: peerIPCP(.configureNak, id: 2, [
            .ipAddress(clientAddress), .secondaryDNS(secondaryDNS),
        ]))
        XCTAssertEqual(hex(onlySent(nak)),
                       ourRequest(id: 3, ip: clientAddress, dns1: nil, dns2: secondaryDNS))

        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x43,
                                        [.ipAddress(serverAddress)]))
        _ = ipcp.receive(frame: peerIPCP(.configureAck, id: 3, [
            .ipAddress(clientAddress), .secondaryDNS(secondaryDNS),
        ]))
        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(ipcp.result.address, clientAddress)
        XCTAssertEqual(ipcp.result.dnsServers, [secondaryDNS],
                       "the rejected option must not come back as a result")
    }

    /// A Configure-Reject of BOTH DNS options: `Opened` with an address and an
    /// empty DNS list is the documented valid outcome.
    func testConfigureRejectOfBothDNSOptions_opensWithNoDNSServers() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        let reject = ipcp.receive(frame: peerIPCP(.configureReject, id: 1, [
            .primaryDNS(.unspecified), .secondaryDNS(.unspecified),
        ]))
        // Only the IP-Address option is left. It is never dropped: without it
        // there is nothing to negotiate (RFC 1332 §3.3).
        XCTAssertEqual(hex(onlySent(reject)), ourRequest(id: 2, dns1: nil, dns2: nil))
        XCTAssertEqual(hex(onlySent(reject)),
                       "ff038021" + "01" + "02" + "000a" + "030600000000")

        _ = ipcp.receive(frame: peerIPCP(.configureNak, id: 2, [.ipAddress(clientAddress)]))
        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x44,
                                        [.ipAddress(serverAddress)]))
        _ = ipcp.receive(frame: peerIPCP(.configureAck, id: 3,
                                        [.ipAddress(clientAddress)]))
        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(ipcp.result.address, clientAddress)
        XCTAssertEqual(ipcp.result.dnsServers, [])
    }

    /// The shape SecureNAT's SHIPPED DEFAULT produces, which is a Reject and a Nak
    /// for the SAME identifier: DNS2 defaults to zero (Nat.c:1319 sets DnsServer1
    /// only), so option 131 is "not supported" and goes into a Configure-Reject
    /// (Proto_PPP.c:3443-3449 -> 2378-2429), while options 3 and 129 have real
    /// values and go into a Configure-Nak (Proto_PPP.c:2430-2477). The Reject pass
    /// runs first.
    ///
    /// We answer the Reject immediately with a new identifier, so the Nak that
    /// follows it answers a request we are no longer waiting on. RFC 1661 §5.3
    /// says to discard that, which costs one extra round trip and still converges
    /// — asserted here rather than assumed, because "it converges anyway" is
    /// exactly the kind of claim that is wrong in the hanging direction.
    func testSecureNATDefaultShape_rejectThenStaleNak_stillConverges() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()

        _ = ipcp.receive(frame: peerIPCP(.configureReject, id: 1,
                                        [.secondaryDNS(.unspecified)]))
        XCTAssertEqual(ipcp.currentRequestIdentifier, 2)

        // The Nak the server sent in the same pass, for identifier 1.
        let stale = ipcp.receive(frame: peerIPCP(.configureNak, id: 1, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS),
        ]))
        XCTAssertEqual(sent(stale), [], "a stale reply must not trigger a re-request")
        XCTAssertTrue(discardReasons(stale).contains { $0.contains("1") && $0.contains("2") },
                      "the discard must name both identifiers, got \(discardReasons(stale))")
        XCTAssertEqual(ipcp.result.address, .unspecified,
                       "a stale Nak must not be applied")

        // The server re-Naks the new request; from here it is the normal path.
        _ = ipcp.receive(frame: peerIPCP(.configureNak, id: 2, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS),
        ]))
        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x45,
                                        [.ipAddress(serverAddress)]))
        _ = ipcp.receive(frame: peerIPCP(.configureAck, id: 3, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS),
        ]))
        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(ipcp.result.address, clientAddress)
        XCTAssertEqual(ipcp.result.dnsServers, [primaryDNS])
        XCTAssertEqual(ipcp.configureRequestsSent, 3)
        XCTAssertLessThanOrEqual(ipcp.configureRequestsSent, ipcp.config.maxConfigure,
                                 "the extra round trip must stay inside the Restart budget")
    }

    /// The other half of the DNS-reject rule: rejecting the ADDRESS is fatal.
    /// Without an address there is no tunnel, so continuing would mean reporting
    /// an opened layer that assigned us nothing.
    func testConfigureRejectOfIPAddress_isFatal() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        let actions = ipcp.receive(frame: peerIPCP(.configureReject, id: 1,
                                                  [.ipAddress(.unspecified)]))
        XCTAssertEqual(ipcp.state, .failed(.addressOptionRejected))
        XCTAssertTrue(actions.contains(.failed(.addressOptionRejected)))
        XCTAssertTrue(actions.contains(.cancelRestartTimer))
        XCTAssertEqual(sent(actions), [])
    }

    /// Fail-closed: a peer that Acks our zeros has assigned us nothing. Opening
    /// there would hand W3-2 the address 0.0.0.0 to configure a tunnel with.
    func testConfigureAckOfAllZeros_failsClosedInsteadOfOpening() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x46,
                                        [.ipAddress(serverAddress)]))
        let actions = ipcp.receive(frame: peerIPCP(.configureAck, id: 1, [
            .ipAddress(.unspecified), .primaryDNS(.unspecified),
            .secondaryDNS(.unspecified),
        ]))
        XCTAssertEqual(ipcp.state, .failed(.noAddressOffered))
        XCTAssertTrue(actions.contains(.failed(.noAddressOffered)))
        XCTAssertFalse(actions.contains { if case .opened = $0 { return true } else { return false } })
    }

    /// The peer's Configure-Request is answered with an allowlist, not a denylist:
    /// option 3 is acknowledged, everything else is Configure-Rejected verbatim.
    /// Mirrors IpcpClient.kt:29-46 (unknown options + DNS options rejected).
    func testPeerConfigureRequestWithOptionsWeDoNotServe_isConfigureRejected() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        // FIXTURE INPUT: a peer request asking us for DNS (129) and offering an
        // option nobody assigned (200). Layout oracle: RFC 1661 §6 TLV.
        let unknown = PPPOption(type: 200, value: [0xDE, 0xAD])
        let actions = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x47, [
            .ipAddress(serverAddress), .primaryDNS(.unspecified), .unrecognized(unknown),
        ]))
        XCTAssertEqual(sent(actions).count, 1)
        XCTAssertEqual(hex(onlySent(actions)),
                       "ff038021" + "04" + "47" + "000e"
                       + "810600000000" + "c804dead")
        XCTAssertEqual(ipcp.state, .reqSent, "a Reject is not an Ack: the peer must re-request")
        XCTAssertNil(ipcp.result.peerAddress, "nothing was acknowledged, so nothing is learned")
    }

    /// RFC 1332 §2 admits codes 1-7 only. An Echo-Request (code 9) arriving on
    /// IPCP is not an echo — answering it as one would invent a liveness oracle
    /// at the wrong layer. It must be Code-Rejected.
    func testLCPOnlyCodesOnIPCP_areCodeRejected() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        for code in [LCPCode.protocolReject, .echoRequest, .echoReply, .discardRequest] {
            XCTAssertFalse(IPCPPacket.validCodes.contains(code))
            // FIXTURE INPUT: a 4-byte body; layout oracle RFC 1661 §5.8.
            let packet = PPPControlHeader(code: code.rawValue, identifier: 0x50,
                                          payload: bytes("00000000")).encoded()
            let actions = ipcp.receive(frame: try PPPFramer.sstp.encode(.ipcp, payload: packet))
            guard let frame = sent(actions).first else {
                return XCTFail("code \(code) produced no Code-Reject")
            }
            let (_, payload) = try PPPFramer.sstp.decode(frame)
            guard case .codeReject(_, let rejected) = try IPCPPacket.decode(payload) else {
                return XCTFail("not a Code-Reject: \(hex(frame))")
            }
            XCTAssertEqual(rejected, packet, "the rejected packet must be echoed")
        }
        XCTAssertEqual(ipcp.state, .reqSent)
    }

    /// A malformed IPCP packet must be named and dropped, not swallowed and not
    /// crashed on, and must not move the state machine.
    func testMalformedPackets_areDiscardedWithAReason_andDoNotMoveTheMachine() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        // FIXTURE INPUT, each malformed in a different place. Layout oracle:
        // RFC 1661 §5 (header) and §6 (option TLV).
        let malformed: [(String, [UInt8])] = [
            ("shorter than the 4-byte header", bytes("0101")),
            ("Length larger than the packet", bytes("010100ff0306000000")),
            ("option Length 0 (would not terminate a decode loop)", bytes("0101000803000000")),
            ("option Length past the end of the option field", bytes("01010008030a0000")),
        ]
        for (why, packet) in malformed {
            let before = ipcp.state
            let actions = ipcp.receive(frame: try PPPFramer.sstp.encode(.ipcp, payload: packet))
            XCTAssertEqual(sent(actions), [], "\(why): nothing may go on the wire")
            XCTAssertEqual(discardReasons(actions).count, 1,
                           "\(why): must be discarded with exactly one named reason, "
                           + "got \(actions)")
            XCTAssertEqual(ipcp.state, before, "\(why): the machine must not move")
        }
    }

    /// The other half of malformed input, and the more dangerous half: an option
    /// that IS a well-formed TLV but whose VALUE has the wrong shape — here
    /// IP-Address (3) with 3 octets instead of 4. Coercing it (padding, truncating,
    /// or reading 4 bytes anyway) would invent an address. It must surface as
    /// `.unrecognized` with its bytes intact and be Configure-Rejected verbatim.
    func testIPAddressOptionWithTheWrongLength_isRejectedNotCoerced() throws {
        XCTAssertEqual(IPCPOption(PPPOption(type: 3, value: [0, 0, 0])),
                       .unrecognized(PPPOption(type: 3, value: [0, 0, 0])))
        XCTAssertNil(PPPIPv4Address(bytes: [0, 0, 0]))
        XCTAssertNil(PPPIPv4Address(bytes: [1, 2, 3, 4, 5]))

        var ipcp = makeIPCP()
        _ = ipcp.start()
        // FIXTURE INPUT: a Configure-Request (id 1) whose only option is
        // `03 05 00 00 00`. Layout oracle: RFC 1661 §6 TLV, RFC 1332 §3.3.
        let actions = ipcp.receive(frame: try PPPFramer.sstp.encode(
            .ipcp, payload: bytes("010100090305000000")))
        XCTAssertEqual(hex(onlySent(actions)),
                       "ff038021" + "04" + "01" + "0009" + "0305000000")
        XCTAssertNil(ipcp.result.peerAddress, "no address may be invented from 3 octets")
        XCTAssertEqual(ipcp.state, .reqSent)
    }

    /// `requestDNS: false` asks for the address only. Nothing in this lane needs
    /// it yet, but the knob exists (the reference implementation has the same
    /// preference, `IpcpClient.kt:20`), so it is exercised rather than assumed.
    func testRequestDNSDisabled_offersTheAddressAlone_andStillOpens() throws {
        var ipcp = IPCP(config: IPCPConfig(requestDNS: false))
        XCTAssertEqual(hex(onlySent(ipcp.start())),
                       "ff038021" + "01" + "01" + "000a" + "030600000000")
        _ = ipcp.receive(frame: peerIPCP(.configureNak, id: 1, [
            // A peer that volunteers DNS anyway: we did not ask, so we must not
            // start asking, and the servers must not appear in the result.
            .ipAddress(clientAddress), .primaryDNS(primaryDNS),
        ]))
        XCTAssertEqual(hex(onlySent(ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x49,
                                                                [.ipAddress(serverAddress)])))),
                       "ff038021" + "02" + "49" + "000a" + "0306c0a81e01")
        _ = ipcp.receive(frame: peerIPCP(.configureAck, id: 2, [.ipAddress(clientAddress)]))
        XCTAssertEqual(ipcp.state, .opened)
        XCTAssertEqual(ipcp.result.address, clientAddress)
        XCTAssertEqual(ipcp.result.dnsServers, [])
    }

    // MARK: - 5. Max-Configure is bounded, inside the connect deadline

    /// DoD 5: the restart timer firing `lcpMaxConfigure` times ends in a named
    /// failure, and the total elapsed time is inside
    /// `SSTPTiming.connectAttemptDeadline`.
    ///
    /// This is the opposite assertion to
    /// LCPOpenTests.testMaxConfigureBudget_exceedsConnectAttemptDeadline, which
    /// pins that RFC 1661's own defaults (3 s x 10 = 30 s) do NOT fit. This lane
    /// takes the seam's values instead (2 s x 5 = 10 s), which do.
    func testMaxConfigure_isBoundedWithinTheConnectAttemptDeadline() {
        var ipcp = makeIPCP()
        XCTAssertEqual(ipcp.config.restartInterval, SSTPTiming.lcpRestartInterval)
        XCTAssertEqual(ipcp.config.restartInterval, .seconds(2))
        XCTAssertEqual(ipcp.config.maxConfigure, SSTPTiming.lcpMaxConfigure)
        XCTAssertEqual(ipcp.config.maxConfigure, 5)

        var frames = sent(ipcp.start())
        var armings = 1
        for _ in 0..<(ipcp.config.maxConfigure - 1) {
            let a = ipcp.restartTimerExpired()
            frames += sent(a)
            XCTAssertTrue(a.contains(.armRestartTimer(ipcp.config.restartInterval)))
            armings += 1
            XCTAssertEqual(ipcp.state, .reqSent)
        }
        XCTAssertEqual(frames.count, ipcp.config.maxConfigure)
        XCTAssertEqual(Set(frames.map(hex)), [ourRequest(id: 1)],
                       "retransmissions must be byte-identical (RFC 1661 §5.1)")
        XCTAssertEqual(ipcp.configureRequestsSent, 5)

        // The next expiry has no budget left.
        let last = ipcp.restartTimerExpired()
        XCTAssertEqual(sent(last), [])
        XCTAssertEqual(ipcp.state, .failed(.maxConfigureExceeded(sent: 5)))
        XCTAssertTrue(last.contains(.failed(.maxConfigureExceeded(sent: 5))))
        XCTAssertTrue(last.contains(.cancelRestartTimer))

        // Wall-clock cost of that whole sequence: one Restart interval per arming.
        let elapsed = ipcp.config.restartInterval * armings
        XCTAssertEqual(elapsed, .seconds(10))
        XCTAssertLessThan(elapsed, SSTPTiming.connectAttemptDeadline,
                          "IPCP must be able to exhaust Max-Configure and report a "
                          + "named failure before the connect attempt is abandoned")
    }

    // MARK: - Termination (both directions)

    /// Drive a fresh machine to `.opened` through the SecureNAT shape.
    /// Identifier trace: `start()` takes 1, the Nak-driven re-request takes 2, our
    /// Ack of the peer's request reuses the peer's identifier — so the next
    /// allocation is 3.
    private func openedIPCP() throws -> IPCP {
        var ipcp = makeIPCP()
        _ = ipcp.start()
        _ = ipcp.receive(frame: peerIPCP(.configureNak, id: 1, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        _ = ipcp.receive(frame: peerIPCP(.configureRequest, id: 0x4F,
                                        [.ipAddress(serverAddress)]))
        _ = ipcp.receive(frame: peerIPCP(.configureAck, id: 2, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        guard ipcp.state == .opened else {
            XCTFail("the fixture must actually reach Opened, got \(ipcp.state)")
            throw NSError(domain: "IPCPTests", code: 2)
        }
        return ipcp
    }

    /// RFC 1661 §5.5 in both directions, and Max-Terminate bounding the local one.
    func testTermination_answersThePeerAndIsBoundedLocally() throws {
        // FIXTURE INPUT: identifier 0x60 is the peer's choice.
        var peerClosed = try openedIPCP()
        let answer = peerClosed.receive(frame: try IPCPPacket.terminate(
            code: .terminateRequest, identifier: 0x60, data: []).frame())
        XCTAssertEqual(hex(onlySent(answer)), "ff038021" + "06" + "60" + "0004")
        XCTAssertEqual(peerClosed.state, .closed(.peerRequest))
        XCTAssertTrue(answer.contains(.layerDown))
        XCTAssertTrue(answer.contains(.closed(.peerRequest)))
        XCTAssertEqual(sent(peerClosed.receive(frame: peerIPCP(.configureRequest, id: 0x61,
                                                              [.ipAddress(serverAddress)]))), [],
                       "a closed layer must not answer anything")

        var local = try openedIPCP()
        let close = local.closeLocally()
        XCTAssertEqual(local.state, .closing)
        XCTAssertTrue(close.contains(.layerDown))
        XCTAssertEqual(hex(onlySent(close)), "ff038021" + "05" + "03" + "0004")
        // Max-Terminate from the seam: one retransmission, then closed.
        XCTAssertEqual(local.config.maxTerminate, SSTPTiming.lcpMaxTerminate)
        XCTAssertEqual(local.config.maxTerminate, 2)
        XCTAssertEqual(hex(onlySent(local.restartTimerExpired())),
                       "ff038021" + "05" + "04" + "0004")
        let giveUp = local.restartTimerExpired()
        XCTAssertEqual(sent(giveUp), [])
        XCTAssertEqual(local.state, .closed(.localRequest))
        XCTAssertTrue(giveUp.contains(.closed(.localRequest)))
    }

    // MARK: - 6. IPv6CP is LCP's problem, and IPCP still opens

    /// DoD 6: an IPv6CP Configure-Request driven THROUGH the LCP machine produces
    /// a Protocol-Reject, while IPCP still reaches `Opened`. Driven through the
    /// real LCP rather than faked, so this also proves IPv6CP never reaches IPCP.
    func testIPv6CPThroughLCP_isProtocolRejected_whileIPCPStillOpens() throws {
        var stack = PPPStack(lcp: try openedLCP(), ipcp: makeIPCP())
        XCTAssertEqual(hex(onlySent(stack.ipcp.start())), ourRequest(id: 1))

        let ipcpActionsBefore = stack.ipcpActionCount
        stack.receive(ipv6cpConfigureRequest)
        XCTAssertEqual(stack.lcpFrames.count, 1, "LCP must have answered the IPv6CP request")
        XCTAssertEqual(hex(stack.lcpFrames[0]),
                       "ff03c021" + "0802" + "0014" + "8057"
                       + "0101000e010a0000000000000001")
        XCTAssertEqual(stack.lcp.state, .opened)
        XCTAssertEqual(stack.ipcpActionCount, ipcpActionsBefore,
                       "IPv6CP must not reach IPCP at all")
        XCTAssertEqual(stack.ipcp.state, .reqSent)

        // The same LCP machine now carries IPCP to Opened.
        stack.receive(peerIPCP(.configureNak, id: 1, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        stack.receive(peerIPCP(.configureRequest, id: 0x48, [.ipAddress(serverAddress)]))
        stack.receive(peerIPCP(.configureAck, id: 2, [
            .ipAddress(clientAddress), .primaryDNS(primaryDNS), .secondaryDNS(secondaryDNS),
        ]))
        XCTAssertEqual(stack.ipcp.state, .opened)
        XCTAssertEqual(stack.ipcp.result,
                       IPv4Config(address: clientAddress, netmask: nil,
                                  dnsServers: [primaryDNS, secondaryDNS],
                                  peerAddress: serverAddress))
        // The IPCP frames went out via IPCP, and LCP put nothing more on the wire.
        XCTAssertEqual(stack.ipcpFrames.count, 2)
        XCTAssertEqual(stack.lcpFrames.count, 1)
        // CCP (0x80FD) is refused by the same LCP allowlist; asserted in
        // LCPRejectTests, which owns that layer. Nothing here handles either.
    }

    // MARK: - 7. Nothing we emit can exceed the N1 frame ceiling

    /// DoD 7: the emitted IPCP frame never exceeds `SSTPLimits.maxPPPFrame`.
    ///
    /// The longest frame this machine can be provoked into emitting is a
    /// Configure-Reject, which echoes the peer's unacceptable options verbatim.
    /// A peer using ACFC (no `FF 03`, which N4 says we must accept) gets 2 more
    /// bytes of option room than we have, and we re-add `FF 03` on the way out —
    /// so a maximal all-rejectable request does not fit and options must be
    /// dropped. N1: an over-long frame's length field is masked to 12 bits and
    /// read as zero by the peer, i.e. silent corruption, so this must be a
    /// dropped option and not an over-long frame.
    func testEveryEmittedFrame_fitsTheN1FrameCeiling() throws {
        var ipcp = makeIPCP()
        _ = ipcp.start()

        // FIXTURE INPUT: filler options nobody assigned, sized to fill an ACFC
        // frame exactly to the N1 ceiling. Layout oracle: RFC 1661 §6 TLV.
        let fillerCount = 680
        var options: [IPCPOption] = (0..<fillerCount).map {
            .unrecognized(PPPOption(type: 200, value: [UInt8($0 & 0xFF), 0, 0, 0]))
        }
        options.append(.unrecognized(PPPOption(type: 201, value: [0, 0, 0])))
        // Built by hand rather than with PPPEnvelope.encode, which always adds
        // `FF 03` — the point of the fixture is the ACFC form that does not have
        // it, and which therefore fits 2 more option bytes than we can echo.
        let acfcFrame = [UInt8(PPPProtocol.ipcp.rawValue >> 8),
                         UInt8(PPPProtocol.ipcp.rawValue & 0xFF)]
            + IPCPPacket.configure(code: .configureRequest, identifier: 0x51,
                                   options: options).encoded()
        XCTAssertEqual(acfcFrame.count, SSTPLimits.maxPPPFrame,
                       "the fixture must actually sit on the ceiling")

        let actions = ipcp.receive(frame: acfcFrame)
        guard let reject = sent(actions).first else {
            return XCTFail("the maximal request produced no Configure-Reject: "
                           + "\(discardReasons(actions))")
        }
        XCTAssertLessThanOrEqual(reject.count, SSTPLimits.maxPPPFrame)
        let (_, payload) = try PPPFramer.sstp.decode(reject)
        guard case .configure(.configureReject, _, let rejected) =
                try IPCPPacket.decode(payload) else {
            return XCTFail("not a Configure-Reject: \(hex(Array(reject.prefix(16))))")
        }
        XCTAssertGreaterThan(rejected.count, 0)
        XCTAssertLessThan(rejected.count, options.count,
                          "the frame ceiling must have forced at least one option out")

        // A maximal unknown-code packet takes the Code-Reject path, which echoes
        // raw bytes rather than options; it must be clamped too.
        // FIXTURE INPUT: code 0x0E is unassigned in RFC 1661 §5 / RFC 1332 §2.
        let maximalUnknown = PPPControlHeader(
            code: 0x0E, identifier: 0x52,
            payload: [UInt8](repeating: 0xAA,
                             count: SSTPLimits.maxPPPFrame - 2 - 4)).encoded()
        let codeRejectFrame = [UInt8(PPPProtocol.ipcp.rawValue >> 8),
                               UInt8(PPPProtocol.ipcp.rawValue & 0xFF)] + maximalUnknown
        XCTAssertEqual(codeRejectFrame.count, SSTPLimits.maxPPPFrame)
        let codeRejectActions = ipcp.receive(frame: codeRejectFrame)
        XCTAssertFalse(sent(codeRejectActions).isEmpty,
                       "the unknown code produced no Code-Reject: "
                       + "\(discardReasons(codeRejectActions))")

        XCTAssertGreaterThanOrEqual(ipcp.emittedFrames.count, 3,
                                    "this transcript must actually have emitted frames")
        for frame in ipcp.emittedFrames {
            XCTAssertLessThanOrEqual(frame.count, SSTPLimits.maxPPPFrame,
                                     "emitted \(frame.count) bytes")
        }
    }
}
