import XCTest
import SSTPCore
@testable import SSTPTunnel

final class CredentialInboxTests: XCTestCase {

    func testStartMarkerOptionsAcceptsDataAndNSDataWithUnrelatedOptions() throws {
        let sender = EphemeralCredentialSender()
        let marker = sender.startMarker()

        let dataOptions: [String: NSObject] = [
            EphemeralCredentialSender.startMarkerKey: marker as NSObject,
            "com.apple.networkextension.added": NSString(string: "ignored"),
        ]
        let extractedData = try StartMarkerOptions.marker(from: dataOptions)
        XCTAssertEqual(extractedData, marker)
        XCTAssertNoThrow(try EphemeralCredentialReceiver(marker: extractedData))

        // Foundation may bridge the same option back as NSData.  Keep this
        // separate from the unrelated-option case so both accepted bridges
        // remain explicit in the test contract.
        let nsDataOptions: [String: NSObject] = [
            EphemeralCredentialSender.startMarkerKey: NSData(data: marker),
        ]
        let extractedNSData = try StartMarkerOptions.marker(from: nsDataOptions)
        XCTAssertEqual(extractedNSData, marker)
        XCTAssertNoThrow(try EphemeralCredentialReceiver(marker: extractedNSData))
    }

    func testStartMarkerOptionsMissingOrMalformedFailsClosed() throws {
        XCTAssertThrowsError(try StartMarkerOptions.marker(from: nil)) { error in
            XCTAssertEqual(error as? StartMarkerOptionsError, .missing)
        }
        XCTAssertThrowsError(try StartMarkerOptions.marker(from: [:])) { error in
            XCTAssertEqual(error as? StartMarkerOptionsError, .missing)
        }

        let wrongType: [String: NSObject] = [
            EphemeralCredentialSender.startMarkerKey: NSString(string: "not-a-marker"),
        ]
        XCTAssertThrowsError(try StartMarkerOptions.marker(from: wrongType)) { error in
            XCTAssertEqual(error as? StartMarkerOptionsError, .malformed)
        }
    }

    func testStartMarkerReceiverRejectsBadLengthVersionAndKind() throws {
        let sender = EphemeralCredentialSender()
        let valid = sender.startMarker()

        XCTAssertThrowsError(try EphemeralCredentialReceiver(marker: Data(valid.dropLast())))

        var wrongVersion = valid
        wrongVersion[0] = EphemeralCredentialSender.version &+ 1
        XCTAssertThrowsError(try EphemeralCredentialReceiver(marker: wrongVersion))

        var wrongKind = valid
        wrongKind[1] = EphemeralCredentialSender.markerKind &+ 1
        XCTAssertThrowsError(try EphemeralCredentialReceiver(marker: wrongKind))
    }

    func testLifecycleGenerationRejectsStaleSettlesAndAllowsRestart() {
        let state = ProviderLifecycleState()
        let first = state.begin()
        XCTAssertTrue(state.claimSettle(first))

        state.invalidate()
        let second = state.begin()
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(state.claimSettle(first), "old lifecycle settled the new start")
        XCTAssertTrue(state.claimSettle(second))
        XCTAssertFalse(state.claimSettle(second), "completion was delivered twice")
    }

    func testLifecycleGenerationRejectsOldPacketReadLoop() {
        let state = ProviderLifecycleState()
        let first = state.begin()
        XCTAssertTrue(state.claimReadLoop(first))

        let second = state.begin()
        XCTAssertFalse(state.claimReadLoop(first), "old read callback claimed the new lifecycle")
        XCTAssertTrue(state.claimReadLoop(second))
        XCTAssertFalse(state.claimReadLoop(second), "read loop was started twice")
    }

    func testStartedAtAndErrorSettlementAreBoundToTheirContext() async {
        let state = ProviderLifecycleState()
        let startedAt = ContinuousClock.now.advanced(by: .seconds(-5))
        let first = state.begin(startedAt: startedAt)
        XCTAssertEqual(first.startedAt, startedAt)
        first.inbox.deliver(InMemoryCredential(username: "stale-user", bytes: [1, 2, 3]))

        let second = state.begin(startedAt: ContinuousClock.now)
        second.inbox.deliver(InMemoryCredential(username: "current-user", bytes: [4, 5, 6]))

        // Restarting creates a new inbox; the old credential cannot be
        // observed by the new lifecycle.
        let stale = await first.inbox.wait(until: ContinuousClock.now)
        XCTAssertNil(stale)
        let current = await second.inbox.wait(until: ContinuousClock.now)
        XCTAssertEqual(current?.username, "current-user")

        second.inbox.deliver(InMemoryCredential(username: "must-clear", bytes: [7, 8]))
        XCTAssertNotNil(state.claimSettlement(second.generation, cleanup: true))
        let cleared = await second.inbox.wait(until: ContinuousClock.now)
        XCTAssertNil(cleared)
    }

    func testLifecycleGateSerializesSettlementAgainstRestart() {
        let state = ProviderLifecycleState()
        let first = state.begin()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let restartAttempted = DispatchSemaphore(value: 0)
        let restartFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            state.withSettledCurrent(first) {
                entered.signal()
                _ = release.wait(timeout: .now() + 1)
            }
        }

        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        DispatchQueue.global().async {
            // Signal immediately before begin so the timed-out assertion
            // cannot pass merely because this worker was not scheduled yet.
            restartAttempted.signal()
            _ = state.begin()
            restartFinished.signal()
        }

        XCTAssertEqual(restartAttempted.wait(timeout: .now() + 1), .success)
        // The restart cannot pass the lifecycle gate while the old provider-
        // wide settlement action is still in progress.
        XCTAssertEqual(restartFinished.wait(timeout: .now() + .milliseconds(50)), .timedOut)
        release.signal()
        XCTAssertEqual(restartFinished.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(state.isCurrent(first), "restart did not invalidate old generation")
    }

    func testClearRemovesCredentialFromAnAbortedLifecycle() async {
        let inbox = CredentialInbox()
        inbox.deliver(InMemoryCredential(username: "synthetic-user", bytes: [1, 2, 3]))

        inbox.clear()

        let result = await inbox.wait(until: ContinuousClock.now)
        XCTAssertNil(result, "stale credential survived lifecycle clear")
    }

    func testAReplacementAfterClearIsTheOnlyCredentialDelivered() async throws {
        let inbox = CredentialInbox()
        inbox.deliver(InMemoryCredential(username: "stale-user", bytes: [4, 5]))
        inbox.clear()
        inbox.deliver(InMemoryCredential(username: "current-user", bytes: [6, 7]))

        let result = await inbox.wait(until: ContinuousClock.now.advanced(by: .seconds(1)))
        XCTAssertEqual(result?.username, "current-user")
        let consumed = await inbox.wait(until: ContinuousClock.now)
        XCTAssertNil(consumed)
    }

    func testMessageOperationCapturesReceiverAndInboxInOneGenerationGate() throws {
        let state = ProviderLifecycleState()
        let first = state.begin(startedAt: .now)
        let markerSender = EphemeralCredentialSender()
        first.credentialReceiver = try EphemeralCredentialReceiver(marker: markerSender.startMarker())
        first.expectedUsername = "current-user"

        let generation = state.withCurrentContext { context -> UInt64 in
            XCTAssertTrue(context === first)
            context.inbox.deliver(InMemoryCredential(username: context.expectedUsername ?? "",
                                                     bytes: [1, 2, 3]))
            return context.generation
        }
        XCTAssertEqual(generation, first.generation)

        let second = state.begin(startedAt: .now)
        XCTAssertFalse(state.withCurrentContext { $0 === first } ?? true,
                       "old receiver/inbox escaped the lifecycle gate")
        XCTAssertTrue(state.withCurrentContext { $0 === second } ?? false)
    }
}
