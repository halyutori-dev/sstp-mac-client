// WireDumpField.swift — W0-4: redaction-safe field vocabulary for the wire
// dump. See WireDump.swift for why essentially this entire directory is
// gated behind `SSTP_WIRE_DUMP` (a compile flag, not an env var or a
// `providerConfiguration` key).
//
// Redaction is structural, not a naming convention: every case that could
// carry credential-derived material has its OWN name (matching the list in
// the W0-4 brief: password bytes, NT hash, MPPE keys, HLAK, nonces,
// challenges, responses) and stores ONLY an Int length -- never bytes.
// There is no generic "trust me, this one is secret" case that a careless
// or malicious caller could point at the wrong value under a relabeled
// name, mirroring why W1-7a's crypto-boundary check is an API-surface
// golden rather than a string grep for the word "secret": a label is not a
// type. The only decoy this file's own test needs to demonstrate is the
// opposite direction -- using `.raw` (correctly, non-secret data's own
// case) on something that should have gone through one of the `redacted*`
// constructors below turns the test red. See WireDumpTests.

#if SSTP_WIRE_DUMP

/// One field of one wire-dump record.
public enum WireDumpField: Sendable {
    /// Non-secret raw bytes: SSTP header bytes, the PPP address/control
    /// pair, a protocol number, an LCP option tag, an IP header -- data
    /// that is not itself credential-derived. Rendered as a hex dump.
    case raw([UInt8])
    /// Non-secret descriptive text (a message-type name, a state name).
    case text(String)
    /// A plain non-secret integer (a length, a counter, an identifier).
    case count(Int)

    // Credential-derived material named explicitly in the W0-4 brief.
    // Every one of these stores a LENGTH ONLY -- there is deliberately no
    // constructor anywhere in this file that can put raw bytes into one.
    case redactedPassword(length: Int)
    case redactedNTHash(length: Int)
    case redactedMPPEKey(length: Int)
    case redactedHLAK(length: Int)
    case redactedNonce(length: Int)
    case redactedChallenge(length: Int)
    case redactedResponse(length: Int)
}

extension WireDumpField {
    /// The only way to describe password material in a wire dump. The
    /// seam's own `SecretBytes` (Seam.swift) never exposes its bytes by
    /// value -- `count` is a plain, non-secret `Int` property, and that is
    /// the only thing this extracts.
    public static func password(_ secret: borrowing SecretBytes) -> WireDumpField {
        .redactedPassword(length: secret.count)
    }

    /// NT hash. The seam's `NTHash` type is plain `Sendable`/`Equatable`
    /// (Seam.swift explicitly calls it "no longer secret" for the crypto
    /// boundary's own typing purposes -- W1-7a's boundary is about where
    /// `~Copyable` protection starts, not about what belongs in a debug
    /// trace). A wire dump is a more conservative context than that
    /// boundary: PLAN.md §0 records that the relay in front of this
    /// server can read the entire session, so nothing that traces back to
    /// a credential belongs in a diagnostics dump even at one remove.
    /// Hence NT hash is redacted here even though it is not `SecretBytes`.
    public static func ntHash(_ hash: NTHash) -> WireDumpField {
        .redactedNTHash(length: hash.bytes.count)
    }

    public static func mppeKey(_ bytes: [UInt8]) -> WireDumpField { .redactedMPPEKey(length: bytes.count) }
    public static func hlak(_ bytes: [UInt8]) -> WireDumpField { .redactedHLAK(length: bytes.count) }
    public static func nonce(_ bytes: [UInt8]) -> WireDumpField { .redactedNonce(length: bytes.count) }
    public static func challenge(_ bytes: [UInt8]) -> WireDumpField { .redactedChallenge(length: bytes.count) }
    public static func response(_ bytes: [UInt8]) -> WireDumpField { .redactedResponse(length: bytes.count) }
}

extension WireDumpField {
    /// Rendered text for one field. `.raw` becomes a hex dump; every
    /// `redacted*` case becomes `<redacted kind len=N>` and cannot touch
    /// the original bytes -- this enum never stored them in the first
    /// place, so there is nothing here for a rendering bug to leak.
    var rendered: String {
        switch self {
        case .raw(let bytes): return WireDumpHex.format(bytes)
        case .text(let s): return s
        case .count(let n): return String(n)
        case .redactedPassword(let n): return "<redacted password len=\(n)>"
        case .redactedNTHash(let n): return "<redacted ntHash len=\(n)>"
        case .redactedMPPEKey(let n): return "<redacted mppeKey len=\(n)>"
        case .redactedHLAK(let n): return "<redacted hlak len=\(n)>"
        case .redactedNonce(let n): return "<redacted nonce len=\(n)>"
        case .redactedChallenge(let n): return "<redacted challenge len=\(n)>"
        case .redactedResponse(let n): return "<redacted response len=\(n)>"
        }
    }
}

/// Plain hex formatting, self-contained (no Foundation `String(format:)`,
/// no dependency on the Crypto/ lanes' own helpers -- this module has no
/// business depending on code owned by other lanes).
enum WireDumpHex {
    private static let digits: [Character] = Array("0123456789ABCDEF")

    static func format(_ bytes: [UInt8]) -> String {
        guard !bytes.isEmpty else { return "" }
        var out = String()
        out.reserveCapacity(bytes.count * 3)
        for (i, b) in bytes.enumerated() {
            if i > 0 { out.append(" ") }
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return out
    }
}

#endif
