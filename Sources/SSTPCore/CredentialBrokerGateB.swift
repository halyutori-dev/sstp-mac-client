import Foundation

/// Explicit, non-production Gate B measurement marker. The broker lane never
/// becomes a CredentialStrategy case and therefore cannot affect normal connect.
public enum CredentialBrokerGateB {
    public static let strategyValue = "credential-agent-broker"
    public static let configurationVersion = "credential-broker.v1"
    public static let profileIDKey = CredentialAgentGateA.profileIDKey
    public static let probeMarkerKey = "gateBProbe"
    public static let userUIDKey = "gateBUserUID"

    public static func isExplicit(configuration: [String: Any]) -> Bool {
        configuration[CredentialStrategy.configurationKey] as? String == strategyValue
            && configuration[CredentialAgentGateA.providerVersionKey] as? String == configurationVersion
            && configuration[probeMarkerKey] as? Bool == true
            && ((configuration[userUIDKey] as? NSNumber)?.uint32Value ?? 0) > 0
    }

    public static func providerConfiguration(profileID: UUID, host: String, port: Int,
                                             sni: String, routes: String,
                                             userUID: UInt32) -> [String: Any] {
        [
            "host": host,
            "port": NSNumber(value: port),
            "sni": sni.isEmpty ? host : sni,
            "auth": "mschapv2",
            "routes": routes,
            CredentialStrategy.configurationKey: strategyValue,
            CredentialAgentGateA.profileIDKey: profileID.uuidString,
            CredentialAgentGateA.providerVersionKey: configurationVersion,
            probeMarkerKey: true,
            userUIDKey: NSNumber(value: userUID),
        ]
    }
}
