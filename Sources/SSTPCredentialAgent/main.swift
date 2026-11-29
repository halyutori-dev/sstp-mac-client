// SSTPCredentialAgent — per-user SMAppService agent.
// Only the authenticated, versioned XPC listener is exposed.
// The XPC transport carries only versioned operations and safe classifications.

import Foundation
import SSTPCredentialAgentSupport
import SSTPCredentialBrokerSupport

private final class BrokerAgentService: NSObject, CredentialBrokerAgentXPCProtocol {
    private let connection: NSXPCConnection

    init(connection: NSXPCConnection) { self.connection = connection }

    func deliverPing(apiVersion: String, profileID: String, requestingUID: UInt32,
                     generation: UInt64, sessionID: String, nonce: Data, expiresAt: Date,
                     reply: @escaping (String, String, UInt32, UInt64, String, Data, Date) -> Void) {
        guard connection.effectiveUserIdentifier == 0,
              requestingUID == UInt32(getuid()),
              CredentialBrokerXPC.validatePing(
                apiVersion: apiVersion, profileID: profileID,
                requestingUID: requestingUID, generation: generation,
                sessionID: sessionID, nonce: nonce, expiresAt: expiresAt) == .valid else {
            reply("rejected", profileID, requestingUID, generation, sessionID, nonce, expiresAt)
            return
        }
        // The Agent never receives a credential in Gate B. It only proves the
        // authenticated, user-bound round trip by echoing the envelope.
        reply("available", profileID, requestingUID, generation, sessionID, nonce, expiresAt)
    }
}

private final class BrokerRegistrationClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ratrun.sstpclient.credential-agent.broker-registration")
    private var state = CredentialBrokerRegistrationState()
    private var connection: NSXPCConnection?
    private var service: BrokerAgentService?
    private var attempts = 0
    private var timeoutWorkItem: DispatchWorkItem?
    private var retryWorkItem: DispatchWorkItem?

    func start() { queue.async { [weak self] in self?.connectOnQueue() } }

    private func connectOnQueue() {
        dispatchPrecondition(condition: .onQueue(queue))
        attempts += 1
        let token = state.beginConnection()

        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil

        // A replacement owns the registration lifecycle. Retire the old
        // transport before installing handlers on the new one.
        let retired = connection
        connection = nil
        service = nil
        retired?.interruptionHandler = nil
        retired?.invalidationHandler = nil
        retired?.invalidate()

        let connection = NSXPCConnection(
            machServiceName: CredentialBrokerXPC.machServiceName, options: [.privileged])
        connection.setCodeSigningRequirement(CredentialBrokerXPC.brokerRequirement)
        connection.remoteObjectInterface = NSXPCInterface(
            with: CredentialBrokerXPCProtocol.self)
        let service = BrokerAgentService(connection: connection)
        self.connection = connection
        self.service = service
        connection.exportedInterface = NSXPCInterface(
            with: CredentialBrokerAgentXPCProtocol.self)
        connection.exportedObject = service
        connection.interruptionHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.queue.async { self.failure(connection: connection, token: token) }
        }
        connection.invalidationHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.queue.async { self.failure(connection: connection, token: token) }
        }
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.failure(connection: connection, token: token) }
        }
        guard let broker = proxy as? CredentialBrokerXPCProtocol else {
            failure(connection: connection, token: token); return
        }
        broker.registerAgent(apiVersion: CredentialBrokerXPC.apiVersion,
                             requestingUID: UInt32(getuid())) { status, brokerUID in
            // Registration is considered complete only when the broker both
            // accepts the exact contract and identifies as root.
            self.queue.async {
                guard self.isCurrent(connection, token: token) else { return }
                if status == "registered" && brokerUID == 0 {
                    self.timeoutWorkItem?.cancel()
                    self.timeoutWorkItem = nil
                    self.retryWorkItem?.cancel()
                    self.retryWorkItem = nil
                    self.state.success(token: token)
                    self.attempts = 0
                } else {
                    self.failure(connection: connection, token: token)
                }
            }
        }
        // A broker that is alive but never answers must not strand the Agent.
        // The timeout is bounded and the identity check prevents an older
        // connection's callback from disrupting a newer registration.
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.timeout(connection: connection, token: token)
        }
        timeoutWorkItem = timeout
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    private func failure(connection: NSXPCConnection, token: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isCurrent(connection, token: token) else { return }
        state.disconnected(token: token)
        scheduleRetry(token: token)
    }

    private func timeout(connection: NSXPCConnection, token: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isCurrent(connection, token: token) else { return }
        state.timeout(token: token)
        scheduleRetry(token: token)
    }

    private func scheduleRetry(token: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isCurrent(token: token), state.retryPending, retryWorkItem == nil else { return }
        let delay = min(30, 1 << min(5, max(0, attempts - 1)))
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            // A cancelled work item may still run its body. Token-check
            // before clearing the slot so an old timer cannot erase a newer
            // retry scheduled for a replacement connection.
            guard self.isCurrent(token: token) else { return }
            self.retryWorkItem = nil
            guard self.state.consumeRetry(token: token) else { return }
            self.connectOnQueue()
        }
        retryWorkItem = retry
        queue.asyncAfter(deadline: .now() + .seconds(delay), execute: retry)
    }

    private func isCurrent(_ candidate: NSXPCConnection, token: UInt64) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return connection === candidate && state.token == token
    }

    private func isCurrent(token: UInt64) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return connection != nil && state.token == token
    }
}

private final class CredentialAgentService: NSObject, CredentialAgentXPCProtocol {
    func status(profileID: String, apiVersion: String,
                reply: @escaping (String, Data?) -> Void) {
        let validation = CredentialAgentXPC.validate(profileID: profileID, apiVersion: apiVersion)
        guard case let .valid(id) = validation else {
            reply(Self.validationResult(validation).rawValue, nil); return
        }
        let reference: Data
        do {
            reference = try CredentialAgentKeychain.persistentReference(profileID: id)
        } catch let error as CredentialAgentError {
            reply(Self.errorResult(error).rawValue, nil); return
        } catch {
            reply(CredentialAgentXPCResult.internalFailure.rawValue, nil); return
        }
        let result = Self.probeResult(CredentialAgentKeychain.probe(reference: reference))
        reply(result.rawValue, result == .available ? reference : nil)
    }

    func save(profileID: String, secret: Data, apiVersion: String,
              reply: @escaping (String, Data?) -> Void) {
        let validation = CredentialAgentXPC.validate(profileID: profileID, apiVersion: apiVersion)
        guard case let .valid(id) = validation else {
            reply(Self.validationResult(validation).rawValue, nil); return
        }
        guard !secret.isEmpty else {
            reply(CredentialAgentXPCResult.emptySecret.rawValue, nil); return
        }
        guard secret.count <= CredentialAgentXPC.maxSecret else {
            reply(CredentialAgentXPCResult.secretTooLarge.rawValue, nil); return
        }
        // The receiver cannot erase every XPC Data copy. Clear this mutable
        // buffer immediately after the Keychain call; the limitation is in
        // docs/credential-agent-migration-plan.md.
        var bytes = Array(secret)
        defer { bytes.zeroize() }
        do {
            let reference = try CredentialAgentKeychain.save(profileID: id, secret: &bytes)
            reply(CredentialAgentXPCResult.available.rawValue, reference)
        } catch let error as CredentialAgentError {
            reply(Self.errorResult(error).rawValue, nil)
        } catch {
            reply(CredentialAgentXPCResult.internalFailure.rawValue, nil)
        }
    }

    func delete(profileID: String, apiVersion: String, reply: @escaping (String) -> Void) {
        let validation = CredentialAgentXPC.validate(profileID: profileID, apiVersion: apiVersion)
        guard case let .valid(id) = validation else {
            reply(Self.validationResult(validation).rawValue); return
        }
        do {
            try CredentialAgentKeychain.delete(profileID: id)
            reply(CredentialAgentXPCResult.deleted.rawValue)
        } catch let error as CredentialAgentError {
            reply(Self.errorResult(error).rawValue)
        } catch {
            reply(CredentialAgentXPCResult.internalFailure.rawValue)
        }
    }

    private static func probeResult(_ result: CredentialAgentProbeResult) -> CredentialAgentXPCResult {
        switch result {
        case .available: return .available
        case .missing: return .missing
        case .locked: return .locked
        case .permissionDenied: return .permissionDenied
        case .securityServiceUnavailable: return .securityServiceUnavailable
        case .unsupportedConfiguration: return .unsupportedConfiguration
        case .internalFailure: return .internalFailure
        }
    }

    private static func errorResult(_ error: CredentialAgentError) -> CredentialAgentXPCResult {
        switch error {
        case .invalidProfile: return .invalidProfile
        case .emptySecret: return .emptySecret
        case .secretTooLarge: return .secretTooLarge
        case .missing: return .missing
        case .locked: return .locked
        case .permissionDenied: return .permissionDenied
        case .securityServiceUnavailable: return .securityServiceUnavailable
        case .conflict: return .conflict
        case .unsupportedConfiguration: return .unsupportedConfiguration
        case .internalFailure: return .internalFailure
        }
    }

    private static func validationResult(
        _ validation: CredentialAgentXPC.RequestValidation
    ) -> CredentialAgentXPCResult {
        switch validation {
        case .valid: return .internalFailure
        case .unsupportedVersion: return .unsupportedConfiguration
        case .invalidProfile: return .invalidProfile
        }
    }
}

private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service = CredentialAgentService()

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard CredentialAgentXPCSecurity.acceptsPeer(
            uid: UInt32(connection.effectiveUserIdentifier), effectiveUID: UInt32(getuid())) else {
            return false
        }
        // Install the peer requirement before exporting or resuming.
        connection.setCodeSigningRequirement(CredentialAgentXPC.appRequirement)
        connection.exportedInterface = NSXPCInterface(with: CredentialAgentXPCProtocol.self)
        connection.exportedObject = service
        connection.invalidationHandler = {}
        connection.interruptionHandler = {}
        connection.resume()
        return true
    }
}

private let delegate = ListenerDelegate()
private let brokerRegistration = BrokerRegistrationClient()
brokerRegistration.start()
let listener = NSXPCListener(machServiceName: CredentialAgentXPC.machServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()

private extension Array where Element == UInt8 {
    mutating func zeroize() {
        for index in indices { self[index] = 0 }
    }
}
