import Foundation

/// Fail-closed selection policy for the app-owned NetworkExtension manager.
/// Unknown and unrelated managers are ignored; more than one exact owner is
/// ambiguous and must never be resolved by array order.
public enum ProviderManagerSelection: Equatable, Sendable {
    case create
    case useExisting
    case ambiguous

    public static func choose(providerBundleIdentifiers: [String?], expected: String) -> Self {
        let matches = providerBundleIdentifiers.compactMap { $0 }
            .filter { $0 == expected }.count
        switch matches {
        case 0: return .create
        case 1: return .useExisting
        default: return .ambiguous
        }
    }
}
