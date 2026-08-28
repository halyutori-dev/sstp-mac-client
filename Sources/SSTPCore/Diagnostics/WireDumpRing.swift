// WireDumpRing.swift — W0-4: the size-capped ring of formatted wire-dump
// records. See WireDump.swift for the SSTP_WIRE_DUMP gating rationale.
//
// Bounded by COUNT of records held (a true circular buffer over a
// fixed-size backing array: O(1) push, no `removeFirst()` shuffling).
// Once full, pushing evicts the oldest record and increments
// `droppedCount` -- resident size never exceeds `capacity`, no matter how
// many records are pushed.

#if SSTP_WIRE_DUMP

import Foundation

/// One formatted entry in the ring: a timestamp, a label, and its
/// rendered fields.
///
/// Timestamps are `ContinuousClock.Instant`, not `Date`/wall clock, for
/// the same reason `SSTPTiming`/`LivenessSample` in the seam use it
/// (Seam.swift): a wall clock jumps when the lid closes, which would
/// corrupt exactly the kind of before/after ordering a wire trace exists
/// to support. `SSTPTiming` remains the single source of the package's
/// timing *constants*; this type introduces no new constant, only a
/// per-record instant supplied by the caller.
public struct WireDumpRecord: Sendable {
    public let at: ContinuousClock.Instant
    public let label: String
    public let fields: [WireDumpField]

    public init(at: ContinuousClock.Instant, label: String, fields: [WireDumpField]) {
        self.at = at
        self.label = label
        self.fields = fields
    }

    /// One rendered, multi-line block. Never includes raw secret bytes:
    /// every `redacted*` field renders to `<redacted ... len=N>` (see
    /// `WireDumpField.rendered`), so this string is always safe to
    /// persist or hand to a human.
    public func rendered(relativeTo origin: ContinuousClock.Instant) -> String {
        let elapsed = origin.duration(to: at)
        var line = "[+\(elapsed)] \(label)"
        for f in fields {
            line += "\n    \(f.rendered)"
        }
        return line
    }
}

/// Thread-safe, capacity-bounded ring of `WireDumpRecord`s.
public final class WireDumpRing: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [WireDumpRecord?]
    private var head = 0        // index of the OLDEST resident record
    private var resident = 0    // number of resident records, <= capacity
    private let capacity: Int
    private var _droppedCount = 0

    /// Reference instant every rendered record's timestamp is shown
    /// relative to.
    public let origin: ContinuousClock.Instant

    public init(capacity: Int, origin: ContinuousClock.Instant = ContinuousClock.now) {
        precondition(capacity > 0, "a zero-capacity ring can never hold evidence")
        self.capacity = capacity
        self.origin = origin
        self.storage = Array(repeating: nil, count: capacity)
    }

    /// Push one record. If already at capacity, overwrites the oldest
    /// slot and advances `head`, incrementing `droppedCount` by exactly
    /// one per push while full -- resident size stays pinned at
    /// `capacity` no matter how many more records arrive.
    public func push(_ record: WireDumpRecord) {
        lock.lock(); defer { lock.unlock() }
        let writeIndex = (head + resident) % capacity
        storage[writeIndex] = record
        if resident == capacity {
            head = (head + 1) % capacity
            _droppedCount += 1
        } else {
            resident += 1
        }
    }

    public var droppedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _droppedCount
    }

    /// Number of records currently resident (<= capacity).
    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return resident
    }

    /// Rendered snapshot of everything currently resident, oldest first.
    public func renderedSnapshot() -> String {
        lock.lock(); defer { lock.unlock() }
        var lines: [String] = []
        lines.reserveCapacity(resident)
        for i in 0..<resident {
            let idx = (head + i) % capacity
            if let r = storage[idx] { lines.append(r.rendered(relativeTo: origin)) }
        }
        return lines.joined(separator: "\n")
    }
}

#endif
