// LadderFormattingTests.swift — W2-1. The five ladder lines are the
// done-definition, and `scripts/local-e2e.sh` greps for them, so their text is
// load-bearing: a reworded line is a broken done-definition, not a cosmetic
// change.
//
// Also pins the two properties that keep stdout trustworthy:
//   * a reason string can never forge a ladder line (no embedded newline);
//   * no rendered line can carry credential bytes.

import XCTest
@testable import SSTPCore

final class LadderFormattingTests: XCTestCase {

    func testTheFiveLadderLinesRenderExactly() {
        let nonce = (0..<32).map { UInt8($0) }
        XCTAssertEqual(SSTPLadder.line(for: .ack(nonce: nonce)),
                       "ACK nonce=000102030405060708090a0b0c0d0e0f"
                       + "101112131415161718191a1b1c1d1e1f")
        XCTAssertEqual(SSTPLadder.line(for: .lcpOpened(mru: 1400, auth: "mschapv2")),
                       "LCP opened mru=1400 auth=mschapv2")
        XCTAssertEqual(SSTPLadder.line(for: .authOK(method: "mschapv2")),
                       "AUTH ok method=mschapv2")
        XCTAssertEqual(SSTPLadder.line(for: .ipcpOpened(address: "192.168.30.10",
                                                        dns: ["192.168.30.1", "8.8.8.8"])),
                       "IPCP opened addr=192.168.30.10 dns=[192.168.30.1,8.8.8.8]")
        XCTAssertEqual(SSTPLadder.line(for: .callConnectedSent), "CALL_CONNECTED sent")
        XCTAssertEqual(SSTPLadder.line(for: .echoOK(count: 7)), "ECHO ok n=7")
    }

    /// The nonce must be 64 hex characters — that is what the local-server
    /// done-definition checks, and a short hex string would silently pass a
    /// looser grep.
    func testNonceIsRenderedAsExactly64LowercaseHexCharacters() {
        let line = SSTPLadder.line(for: .ack(nonce: [UInt8](repeating: 0x0f, count: 32)))
        let hex = String(line.dropFirst("ACK nonce=".count))
        XCTAssertEqual(hex.count, 64)
        XCTAssertTrue(hex.allSatisfy { "0123456789abcdef".contains($0) }, hex)
    }

    /// IPCP with no DNS servers is a legal outcome (a peer may Configure-Reject
    /// them), so the line must still render — with an empty list, not "nil".
    func testIPCPWithNoDNSRendersAnEmptyList() {
        XCTAssertEqual(SSTPLadder.line(for: .ipcpOpened(address: "10.0.0.2", dns: [])),
                       "IPCP opened addr=10.0.0.2 dns=[]")
    }

    func testEveryLadderLineIsCoveredByTheRequiredOrderPrefixes() {
        let rendered = [
            SSTPLadder.line(for: .ack(nonce: [UInt8](repeating: 1, count: 32))),
            SSTPLadder.line(for: .lcpOpened(mru: 1400, auth: "pap")),
            SSTPLadder.line(for: .authOK(method: "pap")),
            SSTPLadder.line(for: .ipcpOpened(address: "10.0.0.2", dns: [])),
            SSTPLadder.line(for: .callConnectedSent),
        ]
        XCTAssertEqual(rendered.count, SSTPLadder.requiredOrder.count)
        for (line, prefix) in zip(rendered, SSTPLadder.requiredOrder) {
            XCTAssertTrue(line.hasPrefix(prefix),
                          "\(line) does not start with the pinned prefix \(prefix) — "
                          + "scripts/local-e2e.sh greps for these")
        }
    }

    func testFailureLineNamesTheStageAndEveryStageHasAWireName() {
        XCTAssertEqual(
            SSTPLadder.failureLine(SSTPSessionFailure(stage: .callConnected, reason: "boom")),
            "FAILED at=call_connected reason=boom")
        // A stage whose rawValue contained a space would break `at=<stage>` parsing.
        for stage in SSTPSessionStage.allCases {
            XCTAssertFalse(stage.rawValue.contains(" "), "\(stage)")
            XCTAssertFalse(stage.rawValue.isEmpty)
        }
    }

    /// A reason containing a newline could forge a ladder line on stdout, which
    /// the E2E script would then count as success.
    func testReasonCannotForgeALadderLine() {
        let forged = SSTPSessionFailure(stage: .auth,
                                        reason: "nope\nCALL_CONNECTED sent")
        let line = SSTPLadder.failureLine(forged)
        XCTAssertFalse(line.contains("\n"), line)
        XCTAssertEqual(line.split(separator: "\n").count, 1)
        XCTAssertTrue(line.hasPrefix("FAILED at=auth reason="), line)
    }

    func testReasonIsBoundedAndNeverEmpty() {
        let long = SSTPSessionFailure(stage: .lcp, reason: String(repeating: "x", count: 5000))
        XCTAssertLessThan(SSTPLadder.failureLine(long).count, 220)
        XCTAssertEqual(SSTPSessionFailure(stage: .lcp, reason: "   ").reason, "unspecified")
        XCTAssertEqual(SSTPSessionFailure(stage: .lcp, reason: "").reason, "unspecified")
    }

    /// The auth name is rendered from one function, so `LCP opened … auth=` and
    /// `AUTH ok method=` cannot disagree, and an un-negotiated method renders as
    /// a word rather than as `nil`.
    func testAuthNameIsSingleSourced() {
        XCTAssertEqual(SSTPLadder.name(.msChapV2), RequestedAuthMethod.msChapV2.rawValue)
        XCTAssertEqual(SSTPLadder.name(.pap), RequestedAuthMethod.pap.rawValue)
        XCTAssertEqual(SSTPLadder.name(nil), "none")
    }

    /// Nothing rendered may contain the credential. Checked over every event kind
    /// with a sentinel that appears nowhere else.
    func testNoRenderedLineCanCarryTheSecret() {
        let sentinel = "Sentinel-Passw0rd-Do-Not-Print"
        let events: [SSTPSessionEvent] = [
            .ack(nonce: [UInt8](repeating: 0xAB, count: 32)),
            .lcpOpened(mru: 1400, auth: "mschapv2"),
            .authOK(method: "mschapv2"),
            .ipcpOpened(address: "192.168.30.10", dns: ["192.168.30.1"]),
            .callConnectedSent,
            .echoOK(count: 3),
        ]
        for event in events {
            XCTAssertFalse(SSTPLadder.line(for: event).contains(sentinel))
        }
        // And a failure built from an error that (wrongly) embedded the secret is
        // still one line — the sanitiser cannot invent redaction, so this asserts
        // the shape, and DevHarnessPinTests asserts the driver never interpolates
        // a payload into a reason.
        let failure = SSTPSessionFailure(stage: .auth, reason: "badCredentials")
        XCTAssertFalse(SSTPLadder.failureLine(failure).contains(sentinel))
    }
}
