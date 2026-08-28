// LocalAnchorTrust.swift — sstpctl only. NEVER SHIPPED.
//
// The local W0-1 oracle presents a self-signed certificate (measured:
// `CN=<container hostname>`, no subjectAltName), so the OS default evaluation
// rejects it and there is no way to make a real client speak to it without a
// per-connection trust decision.
//
// The ruling this file implements (W2-1 brief):
//   * the override lives ONLY here, in the dev harness — `Sources/SSTPCore/` has
//     no custom verification at all, so the shipping core keeps OS-default trust;
//   * it must run a REAL `SecTrustEvaluateWithError`;
//   * against an anchor the operator injected EXPLICITLY, by path;
//   * it must never return success unconditionally;
//   * it is reachable only via `--insecure-local-anchor <pem>`, and `main.swift`
//     refuses that flag unless the target is a loopback address.
//
// What it is, precisely: certificate pinning to a PEM file. The presented chain
// must chain to a certificate in that file. A different self-signed certificate —
// including one from a machine-in-the-middle — fails. That is strictly stronger
// than the naive `complete(true)`, which accepts anything.
//
// What it deliberately is NOT: hostname verification. The container's
// certificate carries no SAN and a CN that is the container's hostname, so an
// SSL policy bound to the SNI we send (`localhost`) can never match it. The
// policy here is `SecPolicyCreateBasicX509` and the identity check is "chains to
// the pinned anchor". Loopback-only + explicit-path make that acceptable for a
// harness; it would not be acceptable for a product, which is why the product
// path does not exist.

import Foundation
import Network
import Security
import SSTPCore

enum LocalAnchorError: Error, CustomStringConvertible {
    case unreadable(path: String)
    case noCertificatesInPEM(path: String)
    case notLoopback(host: String)

    var description: String {
        switch self {
        case .unreadable(let path): return "anchor_unreadable(\(path))"
        case .noCertificatesInPEM(let path): return "anchor_pem_has_no_certificate(\(path))"
        case .notLoopback(let host): return "insecure_anchor_refused_for_non_loopback(\(host))"
        }
    }
}

enum LocalAnchorTrust {

    /// Loopback only, by value. Names are not accepted — `localhost` can be
    /// re-pointed in `/etc/hosts`, and the gate must not depend on resolution.
    static func isLoopbackLiteral(_ host: String) -> Bool {
        if host == "::1" || host == "[::1]" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let first = UInt16(parts[0]), first == 127 else { return false }
        return parts.dropFirst().allSatisfy { UInt16($0) != nil }
    }

    /// Parses every `CERTIFICATE` block in a PEM file. Non-empty or throw: an
    /// empty anchor set with `anchorCertificatesOnly` would fail every
    /// handshake, which is safe but would look like "the server is broken".
    static func loadAnchors(pemPath: String) throws -> [SecCertificate] {
        guard let text = try? String(contentsOfFile: pemPath, encoding: .utf8) else {
            throw LocalAnchorError.unreadable(path: pemPath)
        }
        var anchors: [SecCertificate] = []
        var current: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("-----BEGIN") && trimmed.contains("CERTIFICATE") {
                current = ""
            } else if trimmed.hasPrefix("-----END") && trimmed.contains("CERTIFICATE") {
                if let base64 = current, let der = Data(base64Encoded: base64),
                   let certificate = SecCertificateCreateWithData(nil, der as CFData) {
                    anchors.append(certificate)
                }
                current = nil
            } else if current != nil, !trimmed.isEmpty {
                current! += trimmed
            }
        }
        guard !anchors.isEmpty else { throw LocalAnchorError.noCertificatesInPEM(path: pemPath) }
        return anchors
    }

    /// Builds the customizer. `host` is checked here as well as in `main.swift`
    /// so the gate cannot be bypassed by a future caller that forgets it.
    static func customizer(pemPath: String,
                           host: String) throws -> TLSSecurityOptionsCustomizer {
        guard isLoopbackLiteral(host) else { throw LocalAnchorError.notLoopback(host: host) }
        let anchors = try loadAnchors(pemPath: pemPath)
        let queue = DispatchQueue(label: "com.example.sstpctl.devtrust")

        return { options in
            sec_protocol_options_set_verify_block(options, { _, secTrust, complete in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()

                // Rebuild the trust object with our own policy and ONLY our
                // anchors. Every step is checked; any failure means reject.
                guard let presented = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                      !presented.isEmpty else {
                    complete(false)
                    return
                }
                var rebuilt: SecTrust?
                guard SecTrustCreateWithCertificates(presented as CFArray,
                                                     SecPolicyCreateBasicX509(),
                                                     &rebuilt) == errSecSuccess,
                      let candidate = rebuilt,
                      SecTrustSetAnchorCertificates(candidate, anchors as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(candidate, true) == errSecSuccess else {
                    complete(false)
                    return
                }
                var error: CFError?
                // THE real evaluation. Its Bool is the answer; there is no path
                // through this block that reports success without it.
                let trusted = SecTrustEvaluateWithError(candidate, &error)
                if !trusted {
                    FileHandle.standardError.write(Data(
                        "sstpctl: pinned-anchor evaluation failed: \(error.map(String.init(describing:)) ?? "unknown")\n"
                            .utf8))
                }
                complete(trusted)
            }, queue)
        }
    }
}
