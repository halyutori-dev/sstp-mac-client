// CredentialAgentRegistration.swift — per-user SMAppService registration.
//
// Registration is intentionally separate from the VPN credential strategy. The
// agent may be installed while Gate A is still unverified; that must not make
// user-keychain-agent a selectable/default production lane.

import Foundation
import ServiceManagement

@MainActor
final class CredentialAgentRegistration: ObservableObject {

    static let launchAgentPlistName = "com.ratrun.sstpclient.credential-agent.plist"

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

    private let statusProvider: () -> State
    private let registerOperation: () throws -> Void
    private let unregisterOperation: () async throws -> Void

    init(statusProvider: (() -> State)? = nil,
         registerOperation: (() throws -> Void)? = nil,
         unregisterOperation: (() async throws -> Void)? = nil) {
        let service = SMAppService.agent(plistName: Self.launchAgentPlistName)
        self.statusProvider = statusProvider ?? { State.from(service.status) }
        self.registerOperation = registerOperation ?? { try service.register() }
        self.unregisterOperation = unregisterOperation ?? { try await service.unregister() }
    }

    func refresh() {
        guard !isBusy else { return }
        state = statusProvider()
        lastError = nil
    }

    /// Register for the current login user. Safe error text is deliberately
    /// coarse: no OSStatus, account, username, or persistent reference escapes.
    func register() {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try registerOperation()
            state = statusProvider()
            lastError = nil
        } catch {
            state = statusProvider()
            if state == .unknown { state = .failed }
            lastError = (state == .enabled || state == .requiresApproval)
                ? "Credential Agent は登録済みです。System Settingsで承認を確認してください。"
                : "Credential Agent を登録できませんでした。"
        }
    }

    func unregister() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await unregisterOperation()
            state = statusProvider()
            lastError = nil
        } catch {
            state = statusProvider()
            if state == .unknown { state = .failed }
            lastError = "Credential Agent の登録解除に失敗しました。"
        }
    }

    func recover() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        var unregistered = false
        do {
            if statusProvider() != .notRegistered && statusProvider() != .notFound {
                try await unregisterOperation()
                unregistered = true
            }
            try registerOperation()
            state = statusProvider()
            lastError = nil
        } catch {
            state = statusProvider()
            if state == .unknown { state = .failed }
            lastError = !unregistered
                ? "Credential Agent の登録解除に失敗したため、回復を中止しました。"
                : ((state == .enabled || state == .requiresApproval)
                    ? "Credential Agent は登録済みです。System Settingsで承認を確認してください。"
                    : "Credential Agent を回復できませんでした。")
        }
    }
}
