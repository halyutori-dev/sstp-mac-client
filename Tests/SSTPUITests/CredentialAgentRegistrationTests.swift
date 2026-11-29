import ServiceManagement
import SSTPCredentialAgentSupport
import XCTest
@testable import SSTPApp

final class CredentialAgentRegistrationTests: XCTestCase {
    func testRegistrationStateMapsEachSafeServiceStatus() {
        XCTAssertEqual(CredentialAgentRegistration.State.from(.enabled), .enabled)
        XCTAssertEqual(CredentialAgentRegistration.State.from(.requiresApproval), .requiresApproval)
        XCTAssertEqual(CredentialAgentRegistration.State.from(.notRegistered), .notRegistered)
        XCTAssertEqual(CredentialAgentRegistration.State.from(.notFound), .notFound)
    }

    @MainActor
    func testClientIgnoresLateProbeAfterMarkNotConnected() async {
        let gate = AsyncGate()
        let client = CredentialAgentClient(availabilityProbe: {
            await gate.wait()
            return .missing
        })
        let probe = Task { await client.refreshAvailability() }
        await Task.yield()
        client.markNotConnected()
        gate.open()
        await probe.value
        XCTAssertEqual(client.availability, .notConnected)
    }

    @MainActor
    func testRecoveryAwaitsUnregisterAndSerializesSecondRecovery() async {
        let gate = AsyncGate()
        var registerCalls = 0
        let registration = CredentialAgentRegistration(
            statusProvider: { .enabled },
            registerOperation: { registerCalls += 1 },
            unregisterOperation: { await gate.wait() })
        let first = Task { await registration.recover() }
        await gate.waitUntilEntered()
        let second = Task { await registration.recover() }
        await Task.yield()
        XCTAssertTrue(registration.isBusy)
        XCTAssertEqual(registerCalls, 0)
        gate.open()
        await first.value
        await second.value
        XCTAssertFalse(registration.isBusy)
        XCTAssertEqual(registerCalls, 1)
    }

    @MainActor
    func testRecoveryDoesNotRegisterWhenUnregisterFails() async {
        var registerCalls = 0
        let registration = CredentialAgentRegistration(
            statusProvider: { .enabled },
            registerOperation: { registerCalls += 1 },
            unregisterOperation: { throw TestError.failed })
        await registration.recover()
        XCTAssertEqual(registerCalls, 0)
        XCTAssertTrue(registration.lastError?.contains("登録解除") == true)
    }

    @MainActor
    func testRegisterThrownApprovalErrorReconcilesRequiresApproval() {
        var status: CredentialAgentRegistration.State = .notRegistered
        let registration = CredentialAgentRegistration(
            statusProvider: { status },
            registerOperation: {
                status = .requiresApproval
                throw TestError.failed
            })
        registration.register()
        XCTAssertEqual(registration.state, .requiresApproval)
        XCTAssertFalse(registration.state == .failed)
    }

    func testAppStartupOnlyRefreshesAndDoesNotAutoRegister() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/SSTPClientApp.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("credentialAgent.refresh()"))
        XCTAssertFalse(source.contains("if credentialAgent.state != .enabled"))
    }

    @MainActor func testBrokerUsesExplicitDaemonRegistration() throws {
        XCTAssertEqual(CredentialBrokerRegistration.launchDaemonPlistName,
                       "com.ratrun.sstpclient.credential-broker.plist")
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/CredentialBrokerRegistration.swift"),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("SMAppService.daemon(plistName:"))
        XCTAssertFalse(source.contains("SMAppService.agent(plistName:"))
        XCTAssertTrue(source.contains("safeErrorDomains"))
        XCTAssertTrue(source.contains("SMAppServiceErrorDomain"))
        XCTAssertTrue(source.contains("NSOSStatusErrorDomain"))
        XCTAssertFalse(source.contains("error.localizedDescription"))
        XCTAssertFalse(source.contains("error as NSError).userInfo"))
    }
}

private enum TestError: Error { case failed }

private final class AsyncGate: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var opened = false
    private let lock = NSLock()

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            self.entered = true
            let enteredContinuation = self.enteredContinuation
            self.enteredContinuation = nil
            if self.opened { continuation.resume() }
            else { self.continuation = continuation }
            lock.unlock()
            enteredContinuation?.resume()
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if entered { lock.unlock(); continuation.resume() }
            else { enteredContinuation = continuation; lock.unlock() }
        }
    }

    func open() {
        lock.lock(); opened = true; let continuation = self.continuation; self.continuation = nil; lock.unlock()
        continuation?.resume()
    }
}
