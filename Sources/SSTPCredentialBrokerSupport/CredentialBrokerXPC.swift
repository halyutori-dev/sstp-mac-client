import Foundation
import SSTPCore

/// Gate B's non-secret broker contract. This target deliberately has no
/// Keychain API dependency; it carries only the bounded ping
/// envelope shared by App, provider, broker, and Agent.
public enum CredentialBrokerXPC {
    public static let apiVersion = "credential-broker.xpc.v1"
    public static let machServiceName = "2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc"
    public static let brokerBundleIdentifier = "com.ratrun.sstpclient.credential-broker"
    public static let providerBundleIdentifier = "com.ratrun.sstpclient.tunnel"
    public static let agentBundleIdentifier = "com.ratrun.sstpclient.credential-agent"
    public static let teamIdentifier = "2U5G544JTD"
    public static let brokerRequirement =
        "anchor apple generic and identifier \"\(brokerBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    public static let providerRequirement =
        "anchor apple generic and identifier \"\(providerBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    public static let agentRequirement =
        "anchor apple generic and identifier \"\(agentBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    public static let peerRequirement =
        "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and (identifier \"\(providerBundleIdentifier)\" or identifier \"\(agentBundleIdentifier)\")"
    public static let nonceLength = 32
    public static let maximumLifetime: TimeInterval = 30

    /// Use the shared injectable CSPRNG seam; no deterministic or
    /// caller-provided nonce is accepted.
    public static func makeNonce() throws -> Data {
        Data(try SecRandomSource().randomBytes(nonceLength))
    }

    public enum PingValidation: Equatable, Sendable {
        case valid
        case invalidVersion
        case invalidProfile
        case invalidUID
        case invalidGeneration
        case invalidSession
        case invalidNonce
        case expired
    }

    public static func validatePing(apiVersion: String, profileID: String,
                                    requestingUID: UInt32, generation: UInt64,
                                    sessionID: String, nonce: Data, expiresAt: Date,
                                    now: Date = Date()) -> PingValidation {
        guard apiVersion == Self.apiVersion else { return .invalidVersion }
        guard UUID(uuidString: profileID) != nil else { return .invalidProfile }
        guard requestingUID > 0 else { return .invalidUID }
        guard generation > 0 else { return .invalidGeneration }
        guard UUID(uuidString: sessionID) != nil else { return .invalidSession }
        guard nonce.count == nonceLength else { return .invalidNonce }
        guard expiresAt > now,
              expiresAt.timeIntervalSince(now) <= maximumLifetime else { return .expired }
        return .valid
    }

    public static func matches(apiVersion: String, profileID: String,
                               requestingUID: UInt32, generation: UInt64,
                               sessionID: String, nonce: Data, expiresAt: Date,
                               expectedProfileID: String, expectedUID: UInt32,
                               expectedGeneration: UInt64, expectedSessionID: String,
                               expectedNonce: Data, expectedExpiry: Date) -> Bool {
        apiVersion == Self.apiVersion && profileID == expectedProfileID
            && requestingUID == expectedUID && generation == expectedGeneration
            && sessionID == expectedSessionID && nonce == expectedNonce
            && expiresAt == expectedExpiry
    }

    public static func matchesFresh(apiVersion: String, profileID: String,
                                    requestingUID: UInt32, generation: UInt64,
                                    sessionID: String, nonce: Data, expiresAt: Date,
                                    expectedProfileID: String, expectedUID: UInt32,
                                    expectedGeneration: UInt64, expectedSessionID: String,
                                    expectedNonce: Data, expectedExpiry: Date,
                                    now: Date = Date()) -> Bool {
        expiresAt > now && matches(apiVersion: apiVersion, profileID: profileID,
                                   requestingUID: requestingUID, generation: generation,
                                   sessionID: sessionID, nonce: nonce, expiresAt: expiresAt,
                                   expectedProfileID: expectedProfileID, expectedUID: expectedUID,
                                   expectedGeneration: expectedGeneration,
                                   expectedSessionID: expectedSessionID,
                                   expectedNonce: expectedNonce, expectedExpiry: expectedExpiry)
    }
}

@objc public protocol CredentialBrokerXPCProtocol {
    func registerAgent(apiVersion: String, requestingUID: UInt32,
                       reply: @escaping (String, UInt32) -> Void)
    func ping(apiVersion: String, profileID: String, requestingUID: UInt32,
              generation: UInt64, sessionID: String, nonce: Data, expiresAt: Date,
              reply: @escaping (String, String, UInt32, UInt64, String, Data, Date) -> Void)
}

@objc public protocol CredentialBrokerAgentXPCProtocol {
    func deliverPing(apiVersion: String, profileID: String, requestingUID: UInt32,
                     generation: UInt64, sessionID: String, nonce: Data, expiresAt: Date,
                     reply: @escaping (String, String, UInt32, UInt64, String, Data, Date) -> Void)
}

public enum CredentialBrokerPingResult: String, Equatable, Sendable {
    case available
    case brokerUnavailable
    case agentUnavailable
    case rejected
    case timeout
    case invalidConfiguration
    case internalFailure
}
