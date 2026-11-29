import Foundation
import SSTPCore

/// The versioned contract shared by the per-user Agent and App.
/// Save carries secret bytes only for the authenticated CRUD operation; all
/// responses and diagnostics remain non-secret. Keep identifiers here so
/// listener, client, plist, and signing gates cannot drift independently.
public enum CredentialAgentXPC {
    public static let apiVersion = "credential-agent.xpc.v1"
    /// The sandbox-safe Mach service name is an application-group child.
    /// Keeping the child suffix prevents the listener name from drifting away
    /// from the shared group used by the app and agent.
    public static let machServiceName = "2U5G544JTD.com.ratrun.sstpclient.credential-agent.xpc"
    public static let appBundleIdentifier = "com.ratrun.sstpclient"
    public static let agentBundleIdentifier = "com.ratrun.sstpclient.credential-agent"
    public static let teamIdentifier = "2U5G544JTD"
    /// Product-wide credential payload limit, shared with the legacy framing.
    /// This bounds authenticated XPC memory use as well as the provider path.
    public static let maxSecret = ProviderMessage.maxSecret

    public static let appRequirement =
        "anchor apple generic and identifier \"\(appBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    public static let agentRequirement =
        "anchor apple generic and identifier \"\(agentBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""

    public static func profileID(_ raw: String, apiVersion: String) -> UUID? {
        guard apiVersion == Self.apiVersion else { return nil }
        return UUID(uuidString: raw)
    }

    public static func acceptsSecret(_ secret: Data) -> Bool {
        !secret.isEmpty && secret.count <= maxSecret
    }

    public enum RequestValidation: Equatable, Sendable {
        case valid(UUID)
        case unsupportedVersion
        case invalidProfile
    }

    public static func validate(profileID raw: String, apiVersion: String) -> RequestValidation {
        guard apiVersion == Self.apiVersion else { return .unsupportedVersion }
        guard let id = UUID(uuidString: raw) else { return .invalidProfile }
        return .valid(id)
    }
}

@objc public protocol CredentialAgentXPCProtocol {
    func status(profileID: String, apiVersion: String,
                reply: @escaping (String, Data?) -> Void)
    func save(profileID: String, secret: Data, apiVersion: String,
              reply: @escaping (String, Data?) -> Void)
    func delete(profileID: String, apiVersion: String,
                reply: @escaping (String) -> Void)
}

public enum CredentialAgentXPCResult: String, Equatable, Sendable {
    case available
    case missing
    case locked
    case permissionDenied
    case securityServiceUnavailable
    case unsupportedConfiguration
    case invalidProfile
    case emptySecret
    case secretTooLarge
    case conflict
    case deleted
    case internalFailure
}

public enum CredentialAgentXPCSecurity {
    public static func acceptsPeer(uid: UInt32, effectiveUID: UInt32) -> Bool {
        uid == effectiveUID
    }
}
