// WireDump.swift — W0-4: the wire-dump facade. This is the one thing a
// future NetworkExtension provider (Wave 3) is expected to call once per
// SSTP/PPP frame it wants recorded.
//
// Inside a NetworkExtension provider, breakpoints are unusable (CONTEXT.md
// N3 / §0.2: the peer's own timer only runs when it receives something
// from us, and its `SSTP_TIMEOUT` is 20 seconds, so stopping to look
// destroys the very session being inspected). A redacted wire dump is the
// viable observation channel in that environment; this file is that
// channel's entry point.
//
// SSTP_WIRE_DUMP is a COMPILE flag, deliberately not:
//   - an environment variable: the OS launches the provider process: there
//     is no way for a developer to set its environment before that happens.
//   - a `providerConfiguration` key: a stale test key left behind in a
//     saved VPN profile would permanently wedge a production provider, and
//     `providerConfiguration` is stored in plaintext under
//     /Library/Preferences -- exactly the kind of surface this whole
//     Diagnostics module exists to keep credential-shaped data off of.
//
// `SSTP_WIRE_DUMP` gates essentially everything in this directory end to
// end -- the ring, the sink, and the field vocabulary alike -- not merely
// the call sites a future provider would wrap. `SSTPCore` is built as a
// STATIC library (Package.swift: `.library(..., type: .static, ...)`), and
// a static archive retains every compiled object's symbols regardless of
// whether anything in the archive calls them: there is no whole-program
// dead-stripping at library-build time (that only happens later, at final
// executable link time, and only for a linked executable, not for the
// archive itself). The only way to guarantee "a release build built
// without the flag has NONE of these symbols" is for the symbol-bearing
// declarations themselves not to exist unless the flag is passed -- hence
// the flag wraps the actual types and functions, not just their would-be
// callers.
//
// Package.swift is frozen (owned by the project lead) so the flag cannot
// be wired in there as a default. To build or test with it enabled:
//
//   swift build -Xswiftc -DSSTP_WIRE_DUMP
//   swift test  -Xswiftc -DSSTP_WIRE_DUMP --filter WireDumpTests
//
// A plain `swift test --filter WireDumpTests` (no -Xswiftc) is EXPECTED to
// match zero tests -- every test in that file lives inside the same
// `#if SSTP_WIRE_DUMP` guard as the code it exercises, so without the flag
// there is nothing there to run. That is the correct "you forgot the
// flag" signal, not a silent pass; `scripts/test.sh`'s own floor check
// (>=22, run with no extra flags) is unaffected either way, since a
// flag-less build simply contributes zero additional tests, never a
// negative count.

#if SSTP_WIRE_DUMP

import Foundation

/// Ties a bounded ring to a sink. `record(...)` formats one entry, pushes
/// it into the ring, and flushes the ring's current snapshot through the
/// sink.
public final class WireDump: @unchecked Sendable {
    public let ring: WireDumpRing
    private let sink: any WireDumpSink

    public init(capacity: Int, sink: any WireDumpSink, origin: ContinuousClock.Instant = ContinuousClock.now) {
        self.ring = WireDumpRing(capacity: capacity, origin: origin)
        self.sink = sink
    }

    /// Format one record, push it into the ring, and flush the current
    /// snapshot to the sink.
    ///
    /// `now` is caller-supplied rather than read internally (`ContinuousClock.now`
    /// at the call site), matching the seam's own discipline for
    /// `Liveness.verdict(_:now:)` (Seam.swift) and for the same reason: a
    /// function that reads the clock itself cannot be driven
    /// deterministically from a test.
    @discardableResult
    public func record(label: String, fields: [WireDumpField], at now: ContinuousClock.Instant) throws -> WireDumpRecord {
        let rec = WireDumpRecord(at: now, label: label, fields: fields)
        ring.push(rec)
        try sink.write(ring.renderedSnapshot())
        return rec
    }

    /// Convenience for production call sites that don't need to control
    /// the clock: samples `ContinuousClock.now` itself.
    @discardableResult
    public func record(label: String, fields: [WireDumpField]) throws -> WireDumpRecord {
        try record(label: label, fields: fields, at: ContinuousClock.now)
    }

    public var droppedCount: Int { ring.droppedCount }
}

#endif

/// Always compiled, regardless of `SSTP_WIRE_DUMP`: the positive control
/// for the release-build symbol-absence check (see
/// `WireDumpTests.testReleaseBuild_dumpSymbolsAbsent_withPositiveControl`).
/// If `nm`/`otool` cannot find even this in a compiled artifact, the
/// absence check for the *gated* symbols is vacuous -- it would be
/// inspecting an empty or fully-stripped artifact, not genuinely confirming
/// the gated symbols were compiled out. This lives outside every `#if` so
/// the check itself doesn't need conditional compilation to reason about.
public enum WireDumpBuildInfo {
    public static func isDiagnosticsModuleLinked() -> Bool { true }
}
