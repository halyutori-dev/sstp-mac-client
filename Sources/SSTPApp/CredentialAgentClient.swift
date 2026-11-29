import Foundation
import SSTPCredentialAgentSupport

@MainActor
final class CredentialAgentClient: ObservableObject {
    enum Availability: Equatable {
        case notConnected
        case available
        case unavailable
    }

    @Published private(set) var availability: Availability = .notConnected
    private var connection: NSXPCConnection?
    private var probeGeneration: UInt64 = 0
    private var availabilityProbe: (() async throws -> CredentialAgentXPCResult)?

    init(availabilityProbe: (() async throws -> CredentialAgentXPCResult)? = nil) {
        self.availabilityProbe = availabilityProbe
    }
    private let timeout: Duration = .seconds(5)

    func markNotConnected() {
        probeGeneration &+= 1
        connection?.invalidate()
        connection = nil
        availability = .notConnected
    }

    func refreshAvailability() async {
        probeGeneration &+= 1
        let generation = probeGeneration
        do {
            // A random valid UUID makes status a read-only availability probe;
            // it cannot create or mutate an item.
            let result: CredentialAgentXPCResult
            if let availabilityProbe { result = try await availabilityProbe() }
            else { result = try await status(profileID: UUID()) }
            guard generation == probeGeneration else { return }
            availability = (result == .missing || result == .available)
                ? .available : .unavailable
        } catch {
            guard generation == probeGeneration else { return }
            availability = .unavailable
        }
    }

    func status(profileID: UUID) async throws -> CredentialAgentXPCResult {
        let (raw, _): (String, Data?) = try await request { proxy, reply in
            proxy.status(profileID: profileID.uuidString,
                         apiVersion: CredentialAgentXPC.apiVersion) { raw, reference in
                reply((raw, reference))
            }
        }
        return try Self.result(raw)
    }

    /// Returns the persistent reference only to an explicit Gate A caller;
    /// callers must keep it private and never publish or log its bytes.
    func statusWithReference(profileID: UUID) async throws
        -> (CredentialAgentXPCResult, Data?) {
        let (raw, reference): (String, Data?) = try await request { proxy, reply in
            proxy.status(profileID: profileID.uuidString,
                         apiVersion: CredentialAgentXPC.apiVersion) { raw, reference in
                reply((raw, reference))
            }
        }
        return (try Self.result(raw), reference)
    }

    /// The returned reference is retained only by this caller for the explicit
    /// Gate A flow; it is never published to UI state or logs.
    func save(profileID: UUID, secret: [UInt8]) async throws -> Data {
        var buffer = secret
        defer { buffer.zeroize() }
        var payload = Data(buffer)
        defer { payload.zeroize() }
        let (raw, reference): (String, Data?) = try await request { proxy, reply in
            proxy.save(profileID: profileID.uuidString, secret: payload,
                       apiVersion: CredentialAgentXPC.apiVersion) { raw, reference in
                reply((raw, reference))
            }
        }
        guard try Self.result(raw) == .available, let reference, !reference.isEmpty else {
            throw CredentialAgentClientError.rejected
        }
        return reference
    }

    func delete(profileID: UUID) async throws {
        let raw: String = try await request { proxy, reply in
            proxy.delete(profileID: profileID.uuidString,
                         apiVersion: CredentialAgentXPC.apiVersion, reply: reply)
        }
        guard try Self.result(raw) == .deleted else {
            throw CredentialAgentClientError.rejected
        }
    }

    private func request<T: Sendable>(
        _ body: @escaping (CredentialAgentXPCProtocol, @escaping (T) -> Void) -> Void
    ) async throws -> T {
        let connection = try makeConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once<T>(continuation: continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                once.fail(CredentialAgentClientError.interrupted)
            }
            guard let proxy = proxy as? CredentialAgentXPCProtocol else {
                once.fail(CredentialAgentClientError.invalidResponse)
                return
            }
            body(proxy) { value in once.succeed(value) }
            Task {
                try? await Task.sleep(for: timeout)
                once.fail(CredentialAgentClientError.timeout)
            }
        }
    }

    private func makeConnection() throws -> NSXPCConnection {
        if let connection { return connection }
        let connection = NSXPCConnection(machServiceName: CredentialAgentXPC.machServiceName,
                                          options: [])
        connection.setCodeSigningRequirement(CredentialAgentXPC.agentRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: CredentialAgentXPCProtocol.self)
        connection.interruptionHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.connection === connection else { return }
                self.probeGeneration &+= 1
                self.availability = .unavailable
            }
        }
        connection.invalidationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.connection === connection else { return }
                self.probeGeneration &+= 1
                self.connection = nil
                self.availability = .unavailable
            }
        }
        // Requirement is installed before this call by construction.
        connection.resume()
        self.connection = connection
        return connection
    }

    private static func result(_ raw: String) throws -> CredentialAgentXPCResult {
        guard let result = CredentialAgentXPCResult(rawValue: raw) else {
            throw CredentialAgentClientError.invalidResponse
        }
        return result
    }
}

enum CredentialAgentClientError: Error, Equatable {
    case timeout
    case interrupted
    case rejected
    case invalidResponse
}

private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let continuation: CheckedContinuation<T, Error>

    init(continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func succeed(_ value: T) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        lock.unlock()
        continuation.resume(returning: value)
    }

    func fail(_ error: Error) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        lock.unlock()
        continuation.resume(throwing: error)
    }
}

private extension Array where Element == UInt8 {
    mutating func zeroize() {
        for index in indices { self[index] = 0 }
    }
}

private extension Data {
    mutating func zeroize() {
        _ = withUnsafeMutableBytes { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
        }
    }
}
