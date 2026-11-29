// Gate B global LaunchDaemon broker. It carries only the authenticated,
// bounded ping envelope; it never opens Keychain or receives credentials.

import Foundation
import SSTPCredentialBrokerSupport

private final class BrokerState: @unchecked Sendable {
    final class Agent: @unchecked Sendable {
        let uid: UInt32
        let connection: NSXPCConnection
        init(uid: UInt32, connection: NSXPCConnection) {
            self.uid = uid
            self.connection = connection
        }
    }

    private let lock = NSLock()
    private var agents: [UInt32: Agent] = [:]
    private var replayCache = CredentialBrokerReplayCache()

    func register(uid: UInt32, connection: NSXPCConnection) {
        lock.lock(); defer { lock.unlock() }
        agents[uid]?.connection.invalidate()
        agents[uid] = Agent(uid: uid, connection: connection)
    }

    func agent(for uid: UInt32) -> Agent? {
        lock.lock(); defer { lock.unlock() }
        return agents[uid]
    }

    func remove(connection: NSXPCConnection) {
        lock.lock(); defer { lock.unlock() }
        for (uid, agent) in agents where agent.connection === connection {
            agents.removeValue(forKey: uid)
        }
    }

    func acceptNonce(_ nonce: Data, expiresAt: Date, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return replayCache.accept(nonce, expiresAt: expiresAt, now: now)
    }
}

private final class BrokerService: NSObject, CredentialBrokerXPCProtocol {
    private let connection: NSXPCConnection
    private let state: BrokerState

    init(connection: NSXPCConnection, state: BrokerState) {
        self.connection = connection
        self.state = state
    }

    func registerAgent(apiVersion: String, requestingUID: UInt32,
                       reply: @escaping (String, UInt32) -> Void) {
        guard apiVersion == CredentialBrokerXPC.apiVersion,
              connection.effectiveUserIdentifier > 0,
              requestingUID == UInt32(connection.effectiveUserIdentifier) else {
            reply("rejected", 0)
            return
        }
        state.register(uid: requestingUID, connection: connection)
        // Returning the broker's observed euid lets the Agent apply its own
        // fail-closed broker identity check before it reports registration.
        reply("registered", UInt32(geteuid()))
    }

    func ping(apiVersion: String, profileID: String, requestingUID: UInt32,
              generation: UInt64, sessionID: String, nonce: Data, expiresAt: Date,
              reply: @escaping (String, String, UInt32, UInt64, String, Data, Date) -> Void) {
        let now = Date()
        guard connection.effectiveUserIdentifier == 0 else {
            replyEnvelope("rejected", profileID, requestingUID, generation, sessionID, nonce,
                          expiresAt, reply: reply)
            return
        }
        guard CredentialBrokerXPC.validatePing(
            apiVersion: apiVersion, profileID: profileID, requestingUID: requestingUID,
            generation: generation, sessionID: sessionID, nonce: nonce,
            expiresAt: expiresAt, now: now) == .valid else {
            replyEnvelope("rejected", profileID, requestingUID, generation, sessionID, nonce,
                          expiresAt, reply: reply)
            return
        }
        guard state.acceptNonce(nonce, expiresAt: expiresAt, now: now) else {
            replyEnvelope("rejected", profileID, requestingUID, generation, sessionID, nonce,
                          expiresAt, reply: reply)
            return
        }
        guard let agent = state.agent(for: requestingUID),
              agent.connection.effectiveUserIdentifier == Int(requestingUID) else {
            replyEnvelope("agentUnavailable", profileID, requestingUID, generation, sessionID,
                          nonce, expiresAt, reply: reply)
            return
        }
        let once = BrokerReplyOnce { status, responseProfile, responseUID, responseGeneration,
                                     responseSession, responseNonce, responseExpiry in
            let valid = status == "available"
                && CredentialBrokerXPC.matchesFresh(
                    apiVersion: CredentialBrokerXPC.apiVersion,
                    profileID: responseProfile, requestingUID: responseUID,
                    generation: responseGeneration, sessionID: responseSession,
                    nonce: responseNonce, expiresAt: responseExpiry,
                    expectedProfileID: profileID, expectedUID: requestingUID,
                    expectedGeneration: generation, expectedSessionID: sessionID,
                    expectedNonce: nonce, expectedExpiry: expiresAt,
                    now: Date())
            let safeStatus: String
            if valid { safeStatus = "available" }
            else if status == "agentUnavailable" || status == "timeout" {
                safeStatus = status
            } else { safeStatus = "rejected" }
            self.replyEnvelope(safeStatus, profileID, requestingUID,
                               generation, sessionID, nonce, expiresAt, reply: reply)
        }
        let proxy = agent.connection.remoteObjectProxyWithErrorHandler { _ in
            once.finish("agentUnavailable", profileID, requestingUID, generation, sessionID,
                        nonce, expiresAt)
        }
        guard let agentProxy = proxy as? CredentialBrokerAgentXPCProtocol else {
            once.finish("internalFailure", profileID, requestingUID, generation, sessionID,
                        nonce, expiresAt)
            return
        }
        agentProxy.deliverPing(apiVersion: apiVersion, profileID: profileID,
                               requestingUID: requestingUID, generation: generation,
                               sessionID: sessionID, nonce: nonce, expiresAt: expiresAt) {
            status, p, uid, gen, session, returnedNonce, expiry in
            once.finish(status, p, uid, gen, session, returnedNonce, expiry)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            once.finish("timeout", profileID, requestingUID, generation, sessionID, nonce, expiresAt)
        }
    }

    private func replyEnvelope(
        _ status: String, _ profileID: String, _ uid: UInt32, _ generation: UInt64,
        _ sessionID: String, _ nonce: Data, _ expiry: Date,
        reply: @escaping (String, String, UInt32, UInt64, String, Data, Date) -> Void
    ) {
        reply(status, profileID, uid, generation, sessionID, nonce, expiry)
    }
}

private final class BrokerReplyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let body: (String, String, UInt32, UInt64, String, Data, Date) -> Void

    init(body: @escaping (String, String, UInt32, UInt64, String, Data, Date) -> Void) {
        self.body = body
    }

    func finish(_ status: String, _ profileID: String, _ uid: UInt32, _ generation: UInt64,
                _ sessionID: String, _ nonce: Data, _ expiry: Date) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        lock.unlock()
        body(status, profileID, uid, generation, sessionID, nonce, expiry)
    }
}

private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    let state = BrokerState()

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == 0
                || connection.effectiveUserIdentifier > 0 else { return false }
        // The listener admits only the two exact Developer ID identities. The
        // operation then applies the role-specific euid and envelope checks.
        connection.setCodeSigningRequirement(CredentialBrokerXPC.peerRequirement)
        connection.remoteObjectInterface = NSXPCInterface(
            with: CredentialBrokerAgentXPCProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: CredentialBrokerXPCProtocol.self)
        connection.exportedObject = BrokerService(connection: connection, state: state)
        connection.invalidationHandler = { [weak self, weak connection] in
            if let connection { self?.state.remove(connection: connection) }
        }
        connection.interruptionHandler = {}
        connection.resume()
        return true
    }
}

private let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: CredentialBrokerXPC.machServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
