// CredentialAgentGateA.swift — Phase 1 marker shared by App/Agent/Provider.
//
// Keep Security.framework out of SSTPCore: the core target is the frozen
// protocol library and existing security pins require it to have no Keychain
// access. The actual DP Keychain implementation lives in the dedicated
// SSTPCredentialAgentSupport target.

import Foundation

/// Explicit, non-production Gate A measurement marker.
public enum CredentialAgentGateA {
    public static let strategyValue = "user-keychain-agent"
    public static let configurationVersion = "credential-agent.v1"
    public static let profileIDKey = "profileID"
    public static let providerVersionKey = "credentialAgentVersion"
    public static let probeMarkerKey = "gateAProbe"

    public static func isExplicit(configuration: [String: Any]) -> Bool {
            configuration[CredentialStrategy.configurationKey] as? String == strategyValue
            && configuration[providerVersionKey] as? String == configurationVersion
            && configuration[probeMarkerKey] as? Bool == true
    }

    /// Build the public-only provider configuration for the explicit Gate A
    /// experiment. The persistent reference is deliberately not a plist value;
    /// it is assigned to NEVPNProtocol.passwordReference by the caller.
    public static func providerConfiguration(profileID: UUID, host: String, port: Int,
                                             sni: String, routes: String) -> [String: Any] {
        [
            "host": host,
            "port": NSNumber(value: port),
            "sni": sni.isEmpty ? host : sni,
            "auth": "mschapv2",
            "routes": routes,
            CredentialStrategy.configurationKey: strategyValue,
            profileIDKey: profileID.uuidString,
            providerVersionKey: configurationVersion,
            probeMarkerKey: true,
        ]
    }
}
