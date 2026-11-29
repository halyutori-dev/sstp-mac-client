# Gate B Build 26 QA Record

## Post-install finding and Build 27 remediation

Build 26's notarized installation was valid, but GUI broker registration failed
on macOS 26.5. The unified log records `SMAppService target executable must be
sandboxed because the app is sandboxed`, followed by `Register ... error: 1`.
The daemon was therefore rejected before launch; `launchctl print
system/com.ratrun.sstpclient.credential-broker` returned service-not-found.

Build 27 addresses this packaging defect by sandboxing the broker and granting
only the exact `com.apple.security.temporary-exception.mach-register.global-name`
for its declared Mach service. It also verifies the signed entitlement and
reports a safe numeric ServiceManagement error code in the GUI. Build 27 has
completed fresh Developer ID signing and notarization; real-device broker ping
verification remains pending.

The Build 27 signed artifact was produced locally at
`/private/tmp/sstp-gate-b-v27-build-final1/SSTP Client.app`; deep-strict app and
broker verification passed, including the exact signed entitlement check. The
notarization submission ZIP is
`/private/tmp/sstp-gate-b-v27-build-final1/SSTPClient-notarization-submission.zip`
(SHA-256:
`c2a56dbeeba0defe2cbdaf1dc97daaa607061a8f693c0629e2a1ebb7754965a7`). It was
uploaded and accepted by Apple, then stapled and installed. No real
registration/ping has yet been performed.

## Final automated verification

- Full Swift test suite: **588 tests, 0 failures**.
- One test was skipped because the external reference tree was unavailable.
- Shell test suite: **passed**.
- Final suite log: `/private/tmp/sstp-gate-b-v26-final-tests.log`.

## Source review

- The production Agent broker registration client uses a serial queue for all
  connection, callback, timeout, interruption, invalidation, and retry state
  transitions.
- Connection identity tokens reject stale callbacks; successful registration
  cancels pending timeout and retry work.
- Retry backoff remains bounded at 30 seconds and continues indefinitely until
  registration succeeds.
- The broker replay cache has no live-entry eviction, and envelope expiry and
  identity checks remain enforced.
- Production credential strategy remains explicitly `rootFile`.

## Previously verified Gate A checks

- Build 25 negative path: `securityServiceUnavailable` classification.
- Synthetic deleted-credential and root-file connect/disconnect behavior.

These checks were not rerun during Build 26 QA.

## Build and manual verification status

- Build 26 signing completed at **2026-09-07 13:51:02**. Signed artifact:
  `/private/tmp/sstp-gate-b-v26-build-final1/SSTP Client.app`.
- `codesign --verify --deep --strict` passed with elevated verification.
  Separate Broker code-sign verification and the exact Team/bundle signing
  requirement also passed. (The initial sandbox certificate lookup was
  misleading and reported invalid.)
- Submission ZIP:
  `/private/tmp/sstp-gate-b-v26-build-final1/SSTPClient-notarization-submission.zip`
- Submission ZIP SHA-256:
  `b1f250cb674f505268ca1797f992d0a8b864928165a57f59352a21cc27f5a3b7`
- Apple notarization submission: **Accepted** (submission ID
  `bbc0ec82-c567-42ff-815d-a2e5d9e8e5d0`).
- Staple and staple validation passed. `codesign --verify --deep --strict`
  passed, and `spctl --assess --type execute --verbose=4` accepted the app as
  `source=Notarized Developer ID`.
- Final distribution ZIP (created after stapling):
  `/private/tmp/sstp-gate-b-v26-build-final1/SSTPClient-final-distribution.zip`
- Final distribution ZIP SHA-256:
  `58f0d2fc0751f91e138162ca26b69153290588e604dd19f2a7b4361dba040bb0`
- Build 26 is installed at `/Applications/SSTP Client.app` (verified `CFBundleVersion=26`, notarized Developer ID).
- The pre-update Build 25 backup is at `/private/tmp/sstp-pre-v26.7ShFaO/SSTP Client.build25.app` (ditto copy; the moved original is retained alongside it).

## Build 27 notarization and installation

- Apple notarization submission: **Accepted** (submission ID
  `c7309276-e68a-43d8-96cb-eae9d59ce356`).
- Final distribution ZIP (created after stapling):
  `/private/tmp/sstp-gate-b-v27-build-final1/SSTPClient-final-distribution.zip`
- Final distribution ZIP SHA-256:
  `7fd04c783fc87a929d64f06e6f4186046455ff48bce3135d31a1b40d48412145`
- Build 27 is installed at `/Applications/SSTP Client.app` (verified
  `CFBundleVersion=27`, strict signature, and notarized Developer ID).
- The pre-update Build 26 backup is at
  `/private/tmp/sstp-pre-v27.BKZDTX/SSTP Client.build26.app` (the original app
  was moved there before installation).
- A real broker ping has **not** been verified.
- `nm -u` on the Broker found no `SecItem` or `SecKeychain` symbols.
- No secret-transport readiness has been established.

## Next manual Gate B checklist

1. Confirm Agent 26 re-registers.
2. Confirm `sysex26` is available.
3. Register and approve the broker through the GUI.
4. Perform a ping without a password.
5. Confirm a safe classification and intentional tunnel completion.
6. Restore the root-file path afterward.
