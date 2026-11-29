import Foundation
import SSTPCredentialBrokerSupport

/// Provider-side Gate B client. It is reachable only from the explicit
/// experiment branch; normal rootFile sessions never instantiate it.
enum CredentialBrokerProviderClient {
    static func ping(profileID: UUID, userUID: UInt32, generation: UInt64,
                     sessionID: UUID) async -> CredentialBrokerPingResult {
        guard userUID > 0, generation > 0 else { return .invalidConfiguration }
        guard let nonce = try? CredentialBrokerXPC.makeNonce() else {
            return .internalFailure
        }
        let expiry = Date(timeIntervalSinceNow: 10)
        let connection = NSXPCConnection(
            machServiceName: CredentialBrokerXPC.machServiceName, options: [.privileged])
        connection.setCodeSigningRequirement(CredentialBrokerXPC.brokerRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: CredentialBrokerXPCProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        return await withCheckedContinuation { continuation in
            let once = BrokerPingOnce(continuation: continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                once.finish(.brokerUnavailable)
            }
            guard let broker = proxy as? CredentialBrokerXPCProtocol else {
                once.finish(.internalFailure)
                return
            }
            broker.ping(apiVersion: CredentialBrokerXPC.apiVersion,
                        profileID: profileID.uuidString,
                        requestingUID: userUID,
                        generation: generation,
                        sessionID: sessionID.uuidString,
                        nonce: nonce,
                        expiresAt: expiry) { status, returnedProfile, returnedUID,
                                            returnedGeneration, returnedSession,
                                            returnedNonce, returnedExpiry in
                guard status == "available",
                      CredentialBrokerXPC.matchesFresh(
                        apiVersion: CredentialBrokerXPC.apiVersion,
                        profileID: returnedProfile, requestingUID: returnedUID,
                        generation: returnedGeneration, sessionID: returnedSession,
                        nonce: returnedNonce, expiresAt: returnedExpiry,
                        expectedProfileID: profileID.uuidString, expectedUID: userUID,
                        expectedGeneration: generation, expectedSessionID: sessionID.uuidString,
                        expectedNonce: nonce, expectedExpiry: expiry) else {
                    switch status {
                    case "agentUnavailable": once.finish(.agentUnavailable)
                    case "timeout": once.finish(.timeout)
                    case "brokerUnavailable": once.finish(.brokerUnavailable)
                    default: once.finish(.rejected)
                    }
                    return
                }
                once.finish(.available)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                once.finish(.timeout)
            }
        }
    }
}

private final class BrokerPingOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let continuation: CheckedContinuation<CredentialBrokerPingResult, Never>

    init(continuation: CheckedContinuation<CredentialBrokerPingResult, Never>) {
        self.continuation = continuation
    }

    func finish(_ result: CredentialBrokerPingResult) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        lock.unlock()
        continuation.resume(returning: result)
    }
}
