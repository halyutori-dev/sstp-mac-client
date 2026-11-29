import Foundation

/// Pure replay guard used by the broker. Live entries are never evicted.
public struct CredentialBrokerReplayCache: Sendable {
    public let capacity: Int
    private var entries: [Data: Date] = [:]

    public init(capacity: Int = 256) { self.capacity = capacity }

    public mutating func accept(_ nonce: Data, expiresAt: Date, now: Date) -> Bool {
        entries = entries.filter { $0.value > now }
        guard entries[nonce] == nil, entries.count < capacity else { return false }
        entries[nonce] = expiresAt
        return true
    }
}

/// Pure registration lifecycle transitions. A token identifies the connection
/// that owns the transition, making stale callbacks harmless.
public struct CredentialBrokerRegistrationState: Equatable, Sendable {
    public private(set) var token: UInt64 = 0
    public private(set) var registered = false
    public private(set) var retryPending = false

    public init() {}

    public mutating func beginConnection() -> UInt64 {
        token &+= 1; registered = false; retryPending = false; return token
    }
    public mutating func success(token: UInt64) {
        guard token == self.token else { return }
        registered = true; retryPending = false
    }
    public mutating func fail(token: UInt64) {
        guard token == self.token, !registered else { return }
        retryPending = true
    }
    public mutating func timeout(token: UInt64) {
        guard token == self.token, !registered else { return }
        retryPending = true
    }
    /// The transport can disappear after a successful registration (for
    /// example when the broker restarts). This is distinct from a rejected
    /// registration: the current connection is no longer registered and must
    /// be retried under the same token.
    public mutating func disconnected(token: UInt64) {
        guard token == self.token else { return }
        registered = false
        retryPending = true
    }
    public mutating func consumeRetry(token: UInt64) -> Bool {
        guard token == self.token, retryPending, !registered else { return false }
        retryPending = false; return true
    }
}
