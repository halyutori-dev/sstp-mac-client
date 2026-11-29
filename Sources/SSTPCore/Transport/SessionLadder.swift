// SessionLadder.swift — W2-1. The observable output of a session attempt.
//
// The five ladder lines ARE the done-definition of W2-1, so their text is pinned
// here as pure functions and asserted by LadderFormattingTests. `scripts/local-e2e.sh`
// greps for these exact prefixes, in this exact order; if the wording moves, the
// script must move with it, and the ordering constant below is what makes that a
// single edit instead of a scattered one.
//
// Everything printed here is a length, a count, an IP address, or a nonce. No
// path carries credential bytes: `reason` strings are built from typed errors,
// never from received payloads, and there is a test that the words of a
// synthetic password never appear in any rendered line.

import Foundation

/// Where an attempt was when it failed. Printed as `FAILED at=<stage>`.
public enum SSTPSessionStage: String, Sendable, CaseIterable {
    case tls
    case http
    case ack
    case lcp
    case auth
    case ipcp
    case callConnected = "call_connected"
    case echo
    /// The per-attempt budget (D5, `SSTPTiming.connectAttemptDeadline`) ran out.
    case deadline
}

public enum SSTPSessionEvent: Sendable, Equatable {
    case ack(nonce: [UInt8])
    case lcpOpened(mru: UInt16, auth: String)
    case authOK(method: String)
    case ipcpOpened(address: String, dns: [String])
    case callConnectedSent
    /// One completed LCP Echo round trip — D10's PRIMARY liveness oracle, not the
    /// SSTP-layer echo (which N11 shows is solicited and therefore not an
    /// independent witness of peer health).
    case echoOK(count: Int)
}

public struct SSTPSessionFailure: Error, Equatable, Sendable {
    public let stage: SSTPSessionStage
    public let reason: String
    /// MS-CHAPv2 の `E=<n>`（`AuthFailure.badCredentials(msChapError:)` の番号）。
    /// ★ 691 の判定は `reason`（160 字で切られる診断文字列）ではなくこの値で行う。
    public let msChapError: Int?
    public init(stage: SSTPSessionStage, reason: String, msChapError: Int? = nil) {
        self.stage = stage
        self.reason = SSTPLadder.sanitize(reason)
        self.msChapError = msChapError
    }
}

public enum SSTPLadder {

    /// The five lines, in the order W2-1 requires them. `scripts/local-e2e.sh`
    /// asserts the run produced them in exactly this sequence.
    public static let requiredOrder: [String] = [
        "ACK nonce=",
        "LCP opened mru=",
        "AUTH ok method=",
        "IPCP opened addr=",
        "CALL_CONNECTED sent",
    ]

    public static func line(for event: SSTPSessionEvent) -> String {
        switch event {
        case .ack(let nonce):
            return "ACK nonce=\(hex(nonce))"
        case .lcpOpened(let mru, let auth):
            return "LCP opened mru=\(mru) auth=\(auth)"
        case .authOK(let method):
            return "AUTH ok method=\(method)"
        case .ipcpOpened(let address, let dns):
            return "IPCP opened addr=\(address) dns=[\(dns.joined(separator: ","))]"
        case .callConnectedSent:
            return "CALL_CONNECTED sent"
        case .echoOK(let count):
            return "ECHO ok n=\(count)"
        }
    }

    public static func failureLine(_ failure: SSTPSessionFailure) -> String {
        "FAILED at=\(failure.stage.rawValue) reason=\(failure.reason)"
    }

    /// One line, bounded, no control characters. A reason is a diagnostic, so it
    /// must never be able to smuggle a newline (which would forge a ladder line
    /// in the script's grep) or an unbounded blob into stdout.
    public static func sanitize(_ reason: String) -> String {
        let collapsed = reason.unicodeScalars.map { scalar -> Character in
            if scalar == " " { return " " }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return "_" }
            if CharacterSet.controlCharacters.contains(scalar) { return "_" }
            return Character(scalar)
        }
        var text = String(collapsed).trimmingCharacters(in: .whitespaces)
        if text.isEmpty { text = "unspecified" }
        let limit = 160
        if text.count > limit { text = String(text.prefix(limit)) + "…" }
        return text
    }

    public static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Name used in `auth=` / `method=`. Single source for the two lines so they
    /// cannot disagree.
    public static func name(_ method: LCPAuthMethod?) -> String {
        switch method {
        case .msChapV2: return "mschapv2"
        case nil: return "none"
        }
    }
}
