# Fixture provenance rule

W0-7 deliverable. Applies to **every test fixture in this project** — any
hard-coded byte string, hex literal, transcript, golden value or expected packet
used as an oracle.

## The rule

> Every fixture states, in a header comment, where its bytes came from — and
> that origin is exactly one of three kinds.

| Kind | Meaning | What the header must name |
|---|---|---|
| **(a) RFC** | Published test vector or a value derivable from a spec | RFC number **and** section, e.g. `RFC 2759 §9.2` |
| **(b) capture** | Observed on the wire against the W0-1 local server | date, `docs/local-server.md` server identity, and how to re-capture |
| **(c) reference** | Read from a reference implementation | tree, `file:line`, **and the pinned SHA** from `docs/reference-trees.md` |

No fourth kind. In particular there is **no "synthesised by us" kind** for
anything used as an oracle. A fixture we invented tests that our encoder agrees
with our decoder — it is a wiring check, not a correctness check, and the plan
(§6.1) and this project's accumulated lessons both treat it as a false green.
If a value genuinely has no external origin, it is an *input* to a test, not an
expectation, and the header must say so explicitly (see "Inputs" below).

## Why the header, and not a spreadsheet

The failure this prevents is silent: a reference tree gets re-pinned, the cited
line moves, and a golden value that no longer corresponds to anything keeps
passing forever. The provenance has to live next to the bytes so that re-pinning
(rule 3 in `docs/reference-trees.md`) forces the headers into the diff.

## Templates

### (a) RFC

```swift
// FIXTURE PROVENANCE: (a) RFC
// Source: RFC 2759 §9.2 "NtPasswordHash" test vector
// Verbatim from the RFC; no transformation applied.
```

### (b) capture against the W0-1 local server

```swift
// FIXTURE PROVENANCE: (b) capture — W0-1 local server
// Captured: 2026-08-29
// Server:   SoftEther 5.02 Build 5187, commit 84069c1238bcd53822a930a292560f58266958e6
//           (image digest sha256:b4967bb2…; see docs/local-server.md)
// Re-capture: scripts/local-server/up.sh, then <the harness invocation>
// Note: values that vary per session (nonce, magic number, challenge) are
//       redacted or parameterised below, not pinned.
```

A capture header **must** name the server commit. "Captured against the local
server" without a version is not provenance — SoftEther's behaviour is exactly
what is in question (**I7**), so an unversioned capture cannot be re-derived or
invalidated.

### (c) reference implementation

```swift
// FIXTURE PROVENANCE: (c) reference implementation
// Tree:  sstp-client 1.0.20 (GPL-2.0, outside repo — D11)
//        digest b28df8f0ede7657835188d737e5801da9bdf087055928a544e77fe9980049b2d
// Cite:  src/sstp-fcs.c:205-210
// These are NUMERIC TEST VECTORS, not code. See W0-6 and open input I8.
```

or, for SoftEther:

```swift
// FIXTURE PROVENANCE: (c) reference implementation
// Tree:  SoftEtherVPN 5.x (Apache-2.0, outside repo)
//        commit 84069c1238bcd53822a930a292560f58266958e6
// Cite:  src/Cedar/Proto_PPP.c:90-108  (LCP Echo-Request -> Echo-Response)
// Behaviour documented in docs/softether-ppp-liveness.md
```

### Inputs (not oracles)

Values we chose ourselves, where the *expectation* comes from elsewhere:

```swift
// FIXTURE INPUT (not an oracle): arbitrary value chosen by us.
// The oracle for this test is <RFC / capture / reference citation>.
```

This keeps "we made this up" visible instead of letting it drift into looking
like a golden.

## Extra requirements for GPL-derived vectors

Per **C11** and open input **I8**, numeric vectors copied from a GPL reference
(today: `sstp-chap.c`, `sstp-cmac.c`, `sstp-fcs.c`) are treated as facts rather
than expression. Those fixtures additionally must:

1. carry the **(c)** header above, naming tree, digest and `file:line`;
2. say plainly that the copied material is **numeric vectors, not code**;
3. be replaced by an **(a)** RFC vector wherever an equivalent exists — the
   preference order is always (a) > (b) > (c);
4. reference **I8** as an unresolved legal question, so the exposure stays
   visible.

CMAC is the known permanent case: no official vectors exist (CONTEXT §10), so
`sstp-cmac.c`-derived goldens stay category (c) indefinitely. Do not describe
them as "spec-verified".

Also correct on sight: any spike comment claiming a file "mirrors `sstp-chap.c`
exactly" describes *code* provenance and contradicts the vectors-not-code
position. W0-6 owns that edit.

## Enforcement

W0-6's `LicenseLedgerTests` is the natural home for the mechanical check. To be
worth having it must:

- **walk the source tree** rather than compare against a hand-written list of
  fixture files — a manual list stops catching new fixtures the day someone
  forgets to add one;
- **assert a non-zero count** of fixtures inspected, so a broken glob cannot
  pass as "no violations";
- **go red on a decoy**: add a fixture with no header, and one whose header cites
  a SHA that does not match `docs/reference-trees.md`.

Until that test exists this document is a convention, not a gate. Say so
honestly in review rather than treating the rule as enforced.
