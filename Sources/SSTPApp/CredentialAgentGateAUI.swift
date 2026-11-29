import Foundation

/// UI-independent Gate A readiness model. Keeping this separate from SwiftUI
/// makes the registration/XPC gating testable without a window or Keychain.
enum CredentialAgentGateAUIState: Equatable {
    case ready
    case registrationRequired
    case approvalRequired
    case xpcUnavailable

    static func resolve(registration: CredentialAgentRegistration.State,
                        availability: CredentialAgentClient.Availability) -> Self {
        guard registration == .enabled else {
            return registration == .requiresApproval ? .approvalRequired : .registrationRequired
        }
        return availability == .available ? .ready : .xpcUnavailable
    }

    var canOperate: Bool { self == .ready }
}
