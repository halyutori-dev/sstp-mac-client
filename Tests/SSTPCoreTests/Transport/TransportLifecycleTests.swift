// TransportLifecycleTests.swift — W2-1. Connect/terminal-state bookkeeping.
//
// The regression in `testLateHandshakeTimeoutDoesNotKillAnOpenStream` is not
// hypothetical: it was MEASURED. The first working run against the local oracle
// held the session for exactly `--timeout` seconds and then printed
//
//     FAILED at=echo reason=transport_closed:handshakeTimedOut(seconds: 12.0)
//
// because the handshake-timeout timer still fires after a successful handshake and
// the old `finishConnect` recorded its failure unconditionally. A green unit suite
// did not catch it; a real 20-second hold did. This test replays the ordering so
// the next person does not have to.

import Network
import XCTest
@testable import SSTPCore

final class TransportLifecycleTests: XCTestCase {

    private func endpoint(port: Int = 1) throws -> TLSEndpoint {
        try TLSEndpoint(host: "127.0.0.1", port: port, sniOverride: "localhost")
    }

    /// A late failure callback must not be able to terminate a stream whose
    /// connect has already settled.
    func testLateHandshakeTimeoutDoesNotKillAnOpenStream() throws {
        let transport = NWTLSTransport(endpoint: try endpoint())
        // As if `.ready` had already been handled and the continuation resumed.
        transport.connectSettled = true

        transport.finishConnect(.failure(TLSTransportError.handshakeTimedOut(seconds: 12)))

        XCTAssertNil(transport.terminal,
                     "a handshake timeout arriving after the connect settled must be ignored; "
                     + "recording it terminates a live session at exactly --timeout seconds")
        XCTAssertEqual(try transport.takeAvailable(), [])
    }

    /// The other half of the pair: before the connect settles, a timeout MUST be
    /// recorded, or a hung handshake would never fail.
    func testHandshakeTimeoutBeforeSettlementIsRecorded() throws {
        let transport = NWTLSTransport(endpoint: try endpoint())
        XCTAssertFalse(transport.connectSettled)

        transport.finishConnect(.failure(TLSTransportError.handshakeTimedOut(seconds: 12)))

        XCTAssertEqual(transport.terminal, .handshakeTimedOut(seconds: 12))
        XCTAssertThrowsError(try transport.takeAvailable())
    }

    /// A genuine post-handshake failure still kills the stream — it arrives via
    /// `markTerminal`, not via the connect settlement.
    func testPostHandshakeFailureStillTerminatesTheStream() throws {
        let transport = NWTLSTransport(endpoint: try endpoint())
        transport.connectSettled = true

        transport.markTerminal(.closed("peer reset"))

        XCTAssertEqual(transport.terminal, .closed("peer reset"))
        XCTAssertThrowsError(try transport.takeAvailable())
    }

    /// `cancel()` is idempotent and does not overwrite a recorded reason with
    /// "local cancel" — otherwise the real failure is lost in the FAILED line.
    func testCancelDoesNotOverwriteAnEarlierReason() throws {
        let transport = NWTLSTransport(endpoint: try endpoint())
        transport.markTerminal(.closed("peer reset"))
        transport.cancel()
        transport.cancel()
        XCTAssertEqual(transport.terminal, .closed("peer reset"))
    }

    /// A real connect against a port nothing is listening on must fail with a
    /// named error inside the attempt budget, not hang.
    func testConnectToAClosedPortFailsPromptly() async throws {
        // Bind then immediately release, so the port is almost certainly free.
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let probe = try NWListener(using: parameters, on: .any)
        probe.stateUpdateHandler = { _ in }
        // NWListener fails to start without a newConnectionHandler, and then
        // `port` stays nil forever. Leaving it unset made this test skip, and a
        // skipped test is not a passing one.
        probe.newConnectionHandler = { $0.cancel() }
        probe.start(queue: DispatchQueue(label: "lifecycle.probe"))
        var bound: NWEndpoint.Port?
        for _ in 0..<100 {
            if let port = probe.port, port.rawValue != 0 { bound = port; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Red, not skipped: a check that cannot observe must not read as a pass.
        guard let port = bound else {
            return XCTFail("could not bind a loopback listener — nothing was observed")
        }
        probe.cancel()
        try await Task.sleep(for: .milliseconds(150))

        let transport = NWTLSTransport(endpoint: try endpoint(port: Int(port.rawValue)),
                                       handshakeTimeout: .seconds(3))
        let start = ContinuousClock.now
        do {
            _ = try await transport.connect()
            XCTFail("connect to a closed port must not succeed")
        } catch {
            XCTAssertTrue(error is TLSTransportError, "\(error)")
        }
        transport.cancel()
        XCTAssertLessThan(start.duration(to: ContinuousClock.now),
                          SSTPTiming.connectAttemptDeadline,
                          "a refused connect must fail well inside the D5 attempt budget")
    }
}
