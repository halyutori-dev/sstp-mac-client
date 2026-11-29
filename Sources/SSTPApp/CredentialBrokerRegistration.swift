import Foundation
import ServiceManagement

/// Gate B broker registration is explicit and independent from production
/// credential strategy selection.
@MainActor
final class CredentialBrokerRegistration: ObservableObject {
    static let launchDaemonPlistName = "com.ratrun.sstpclient.credential-broker.plist"

    enum State: Equatable {
        case unknown
        case enabled
        case requiresApproval
        case notRegistered
        case notFound
        case failed

        static func from(_ status: SMAppService.Status) -> Self {
            switch status {
            case .enabled: return .enabled
            case .requiresApproval: return .requiresApproval
            case .notRegistered: return .notRegistered
            case .notFound: return .notFound
            @unknown default: return .unknown
            }
        }
    }

    @Published private(set) var state: State = .unknown
    @Published private(set) var lastError: String?
    @Published private(set) var isBusy = false

    private static let safeErrorDomains: Set<String> = [
        "SMAppServiceErrorDomain",
        "NSOSStatusErrorDomain",
    ]

    private var service: SMAppService {
        SMAppService.daemon(plistName: Self.launchDaemonPlistName)
    }

    func refresh() {
        guard !isBusy else { return }
        state = State.from(service.status)
        lastError = nil
    }

    func register() {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try service.register()
            state = State.from(service.status)
            lastError = nil
        } catch {
            state = State.from(service.status)
            if state == .unknown { state = .failed }
            lastError = Self.safeErrorMessage(prefix: "Credential Broker を登録できませんでした。", error: error)
        }
    }

    func unregister() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await service.unregister()
            state = State.from(service.status)
            lastError = nil
        } catch {
            state = State.from(service.status)
            if state == .unknown { state = .failed }
            lastError = Self.safeErrorMessage(prefix: "Credential Broker の登録解除に失敗しました。", error: error)
        }
    }

    /// Expose only a numeric code from known ServiceManagement domains. Never
    /// surface localizedDescription or arbitrary NSError userInfo to the UI.
    private static func safeErrorMessage(prefix: String, error: Error) -> String {
        let nsError = error as NSError
        guard safeErrorDomains.contains(nsError.domain) else { return prefix }
        return "\(prefix)（エラーコード: \(nsError.code)）"
    }
}
