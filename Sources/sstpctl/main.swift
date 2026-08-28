// sstpctl — W2-1. The dev-only harness that drives SSTPCore against a real
// MS-SSTP server. NOT part of the product (W3-1's verify-packaging.sh checks that
// none of these symbols reach a shipped bundle).
//
// stdout is the contract: the five ladder lines, in order, then `ECHO ok n=` while
// the session is held, or one `FAILED at=<stage> reason=<short>` and a non-zero
// exit. Everything else — protocol chatter, discards, liveness notes — goes to
// stderr, so `scripts/local-e2e.sh` can assert on stdout without filtering.
//
// Credential discipline:
//   * live: Keychain via `SecItemCopyMatching` (KeychainCredentials.swift). Never
//     `security find-generic-password` — command substitution would put the
//     password in `ps`, in shell traces, and in this session's transcript.
//   * synthetic: `--synthetic-user/--synthetic-password`, refused unless the
//     target is a loopback literal. That gate is what structurally prevents a
//     real password from ever being passed in argv.

import Foundation
import SSTPCore

// MARK: - Usage

let usage = """
usage: sstpctl --host <host> [options]

  --host <host>                  TCP destination (name or IP). Required.
  --port <n>                     Default 443.
  --sni <name>                   TLS server_name. Required when --host is an IP
                                 literal (RFC 6066 forbids an IP in SNI, and the
                                 VPN Azure relay routes BY SNI).
  --auth mschapv2|pap            Default mschapv2.
  --keychain-item <service>      Generic-password service. Default sstp-live.
  --keychain-account <account>   Default test.
  --synthetic-user <name>        Loopback targets only.
  --synthetic-password <value>   Loopback targets only.
  --password-stdin               Read the password from stdin (never argv, never a
                                 file). Allowed for real endpoints. Use with --user.
                                 Operational form:
                                   security find-generic-password -s sstp-live -w \\
                                     | sstpctl --password-stdin --user test ...
  --user <name>                  Username for --password-stdin.
  --insecure-local-anchor <pem>  Dev harness only. Pins TLS trust to this PEM and
                                 runs a real SecTrustEvaluateWithError against it.
                                 Refused unless --host is a loopback literal.
  --pap-consent-phrase <phrase>  Required for --auth pap against a NON-loopback
                                 target (D3: the relay reads plaintext).
  --timeout <seconds>            Per-attempt connect deadline. Default \
\(SSTPTiming.connectAttemptDeadline) (D5).
  --hold <seconds>               How long to hold an established session. Default 20.
  --ack-only                     Stop at CALL_CONNECT_ACK and disconnect. This is
                                 W5-1's M1 done-definition and needs NO credential
                                 (authentication is two rungs later), so it
                                 separates "the server refuses sessions" from "our
                                 credential is unavailable". Prints only the ACK
                                 rung; nothing below it is attempted or claimed.
"""

// MARK: - Argument parsing

struct Arguments {
    var host: String?
    var port = 443
    var sni: String?
    var auth = RequestedAuthMethod.msChapV2
    var keychainService = "sstp-live"
    var keychainAccount = "test"
    var syntheticUser: String?
    var syntheticPassword: String?
    var insecureLocalAnchor: String?
    var papConsentPhrase: String?
    var timeout: Duration?
    var hold: Duration = .seconds(20)
    var ackOnly = false
    /// 資格情報を stdin から読む。argv でもファイルでもないので実エンドポイントでも許可する
    /// （Apple 署名済みの `security` から pipe する運用。W2-1 が Keychain の
    /// 一回限りの承認ダイアログで詰まったため、規律を崩さずに解く経路）。
    var passwordFromStdin = false
    var explicitUser: String? = nil
}

func fail(_ stage: SSTPSessionStage, _ reason: String) -> Never {
    print(SSTPLadder.failureLine(SSTPSessionFailure(stage: stage, reason: reason)))
    exit(1)
}

func usageFailure(_ message: String) -> Never {
    warn(message)
    FileHandle.standardError.write(Data("\n\(usage)\n".utf8))
    exit(2)
}

/// Every diagnostic goes to stderr. stdout is reserved for the ladder.
func warn(_ message: String) {
    FileHandle.standardError.write(Data("sstpctl: \(message)\n".utf8))
}

func parseArguments(_ argv: [String]) -> Arguments {
    var args = Arguments()
    var index = 0
    func value(_ flag: String) -> String {
        index += 1
        guard index < argv.count else { usageFailure("\(flag) needs a value") }
        return argv[index]
    }
    while index < argv.count {
        let flag = argv[index]
        switch flag {
        case "--host": args.host = value(flag)
        case "--port":
            let raw = value(flag)
            guard let p = Int(raw), p > 0, p <= 65535 else { usageFailure("bad --port \(raw)") }
            args.port = p
        case "--sni": args.sni = value(flag)
        case "--auth":
            let raw = value(flag)
            guard let method = RequestedAuthMethod(rawValue: raw) else {
                usageFailure("--auth must be mschapv2 or pap, got \(raw)")
            }
            args.auth = method
        case "--keychain-item": args.keychainService = value(flag)
        case "--keychain-account": args.keychainAccount = value(flag)
        case "--synthetic-user": args.syntheticUser = value(flag)
        case "--synthetic-password": args.syntheticPassword = value(flag)
        case "--insecure-local-anchor": args.insecureLocalAnchor = value(flag)
        case "--pap-consent-phrase": args.papConsentPhrase = value(flag)
        case "--timeout":
            let raw = value(flag)
            guard let seconds = Double(raw), seconds > 0 else {
                usageFailure("bad --timeout \(raw)")
            }
            args.timeout = .milliseconds(Int(seconds * 1000))
        case "--hold":
            let raw = value(flag)
            guard let seconds = Double(raw), seconds >= 0 else { usageFailure("bad --hold \(raw)") }
            args.hold = .milliseconds(Int(seconds * 1000))
        case "--ack-only": args.ackOnly = true
        case "--password-stdin": args.passwordFromStdin = true
        case "--user": args.explicitUser = value(flag)
        case "-h", "--help":
            print(usage)
            exit(0)
        default:
            usageFailure("unknown argument \(flag)")
        }
        index += 1
    }
    return args
}

// MARK: - PAP consent (dev harness mint path)

/// D3's capability, minted by the harness. This is the harness's own consent
/// surface; the product's single mint path is W4-4b's disclosure screen.
struct HarnessPAPConsent: PAPConsentProviding {
    func withConsent<R>(forServer server: String,
                        _ body: (borrowing PlaintextPasswordUse) throws -> R) throws -> R {
        guard let grant = PAPConsent.grant(server: server,
                                           typedPhrase: PAPConsent.requiredPhrase) else {
            throw KeychainCredentialError.notFound(service: "pap-consent", account: server)
        }
        return try body(grant)
    }
}

// MARK: - Main

let args = parseArguments(Array(CommandLine.arguments.dropFirst()))
guard let host = args.host else { usageFailure("--host is required") }
let isLoopback = LocalAnchorTrust.isLoopbackLiteral(host)

// --- gates, before anything touches the network or the Keychain ---------------

if args.insecureLocalAnchor != nil, !isLoopback {
    usageFailure("--insecure-local-anchor is refused unless --host is a loopback literal "
                 + "(got \(host)); the shipping path has no trust override at all")
}
if args.syntheticUser != nil || args.syntheticPassword != nil {
    guard isLoopback else {
        usageFailure("--synthetic-user/--synthetic-password are refused unless --host is a "
                     + "loopback literal (got \(host)); a real password must never appear in argv")
    }
    guard args.syntheticUser != nil, args.syntheticPassword != nil else {
        usageFailure("--synthetic-user and --synthetic-password must be given together")
    }
}
if args.auth == .pap, !isLoopback {
    guard args.papConsentPhrase == PAPConsent.requiredPhrase else {
        usageFailure("""
            --auth pap against a non-loopback target needs
              --pap-consent-phrase "\(PAPConsent.requiredPhrase)"
            D3: the relay terminates TLS, so PAP hands the plaintext password to a third party.
            """)
    }
}

// --- credentials -------------------------------------------------------------

let credentials: KeychainCredentialProvider?
do {
    if args.ackOnly {
        // The ACK rung needs no secret, so do not touch the Keychain: reading it
        // can block on a one-time macOS authorization, which would make an M1
        // check fail for a reason that has nothing to do with the server.
        credentials = nil
        warn("--ack-only: no credential will be read, and no authentication attempted")
    } else if args.passwordFromStdin {
        // stdin から読む。argv に出ないので実エンドポイントでも許可する。
        // 読み終えたらローカル変数を潰し、SecretBytes 側の memset_s に委ねる。
        guard let user = args.explicitUser ?? args.syntheticUser else {
            usageFailure("--password-stdin requires --user <name>")
        }
        var raw = FileHandle.standardInput.readDataToEndOfFile()
        // 末尾の改行を落とす（`security -w` は改行を付ける）
        while let last = raw.last, last == 0x0A || last == 0x0D { raw.removeLast() }
        guard !raw.isEmpty else { usageFailure("--password-stdin: stdin was empty") }
        var bytes = [UInt8](raw)
        raw.resetBytes(in: 0..<raw.count)
        credentials = KeychainCredentialProvider(username: user, syntheticSecret: bytes)
        for i in bytes.indices { bytes[i] = 0 }
        warn("credential read from stdin (\(user)); the value never appeared in argv")
    } else if let user = args.syntheticUser, let password = args.syntheticPassword {
        credentials = KeychainCredentialProvider(username: user,
                                                 syntheticSecret: Array(password.utf8))
    } else {
        // MEASURED: reading a file-based Keychain item from this binary blocks
        // inside SecItemCopyMatching until macOS's authorization is answered, and
        // the "Always Allow" decision is stored in the ITEM's ACL — so a freshly
        // created item prompts again even though the binary is unchanged. Say so
        // BEFORE blocking; otherwise the operator sees a silent hang.
        warn("reading Keychain item service=\(args.keychainService) "
             + "account=\(args.keychainAccount) — macOS may show a one-time "
             + "authorization dialog for this binary; approve it to continue")
        credentials = try KeychainCredentialProvider(service: args.keychainService,
                                                    account: args.keychainAccount)
    }
} catch {
    fail(.tls, "credential:\(error)")
}
if let credentials { warn(credentials.redactedSummary) }

// --- endpoint ----------------------------------------------------------------

let endpoint: TLSEndpoint
do {
    endpoint = try TLSEndpoint(host: host, port: args.port, sniOverride: args.sni)
} catch {
    fail(.tls, "endpoint:\(error)")
}

var securityOptions: TLSSecurityOptionsCustomizer?
if let pem = args.insecureLocalAnchor {
    do {
        securityOptions = try LocalAnchorTrust.customizer(pemPath: pem, host: host)
        warn("DEV TRUST OVERRIDE — TLS pinned to \(pem), real SecTrustEvaluateWithError, "
             + "loopback only")
    } catch {
        fail(.tls, "anchor:\(error)")
    }
}

// --- run ---------------------------------------------------------------------

let attemptStartedAt = ContinuousClock.now
let deadline = args.timeout ?? SSTPTiming.connectAttemptDeadline
if args.timeout != nil {
    warn("NOTE connect deadline overridden to \(deadline) "
         + "(seam default is \(SSTPTiming.connectAttemptDeadline), D5)")
}

let transport = NWTLSTransport(endpoint: endpoint,
                               handshakeTimeout: deadline,
                               securityOptions: securityOptions)

let handshake: NWTLSTransport.Handshake
do {
    handshake = try await transport.connect()
} catch {
    fail(.tls, "\(error)")
}
warn("TLS up sni=\(handshake.serverName) "
     + "leaf.der.len=\(handshake.leafCertificateDER.count)")

let driver = SSTPSessionDriver(
    transport: transport,
    certificateSource: CapturedLeafCertificateSource(der: handshake.leafCertificateDER),
    credentials: credentials,
    consentProvider: HarnessPAPConsent(),
    options: SSTPSessionOptions(host: endpoint.serverName,
                               requestedAuth: args.auth,
                               connectDeadline: deadline,
                               holdDuration: args.hold,
                               stopAfterACK: args.ackOnly),
    attemptStartedAt: attemptStartedAt,
    onEvent: { event in
        print(SSTPLadder.line(for: event))
        // Line-buffered stdout would batch the ladder behind the hold window, so
        // a watching script (or operator) would see nothing for 20 s.
        fflush(stdout)
    },
    onNote: { message in warn(message) })

do {
    let summary = try await driver.run()
    warn("summary lcpEchoRoundTrips=\(summary.lcpEchoRoundTrips) "
         + "inboundLCPEchoAnswered=\(summary.inboundLCPEchoRequestsAnswered) "
         + "ownSSTPEchoes=\(summary.ownSSTPEchoesSent) "
         + "inboundSSTPEchoAnswered=\(summary.inboundSSTPEchoRequestsAnswered) "
         + "heldFor=\(summary.heldFor) liveness=\(summary.livenessVerdict)")
    transport.cancel()
    exit(0)
} catch let failure as SSTPSessionFailure {
    print(SSTPLadder.failureLine(failure))
    fflush(stdout)
    transport.cancel()
    exit(1)
} catch {
    print(SSTPLadder.failureLine(SSTPSessionFailure(stage: .echo, reason: "\(error)")))
    fflush(stdout)
    transport.cancel()
    exit(1)
}
