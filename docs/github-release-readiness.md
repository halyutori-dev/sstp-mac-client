# GitHub release readiness

This is the operator checklist for a future public GitHub release. It records
what is supported today and what still blocks release; it is not a claim that
GitHub publication or notarization is automated.

## Current support and installation

- Supported platform: **arm64 Apple Silicon**, **macOS 14 or later**.
- On a fresh Mac, download the **final distribution ZIP** (the ZIP created
  after stapling and validation), extract it, and put `SSTP Client.app` in
  `/Applications`. System-extension activation from another location is not
  supported.
- Open the app from `/Applications`, choose the system-extension activation
  action, then approve it in **System Settings > General > Login Items &
  Extensions**. Reopen the app and confirm that the extension is enabled before
  connecting.
- Install the current production credential through the documented `sstpcred`
  root-file setup. The root-file lane is the supported production lane; it is
  not silently replaced by another strategy.

## Credential strategy and Gate A

Gate A (the per-user Credential Agent / Data Protection Keychain experiment) is
scaffold and test material only. It has not been promoted to production and
must not change the release credential strategy. Production remains the
root-file lane: one `(username, secret)` pair in `credential.bin`, protected by
root ownership and mode `0600`. Switching usernames requires reinstalling the
file, and the file is not encrypted at rest. There is no implicit fallback.

## Signing material and expiry

The currently issued Developer ID certificate and provisioning profiles are
recorded as expiring on **2027-02-01**. Confirm the actual certificate/profile
dates before every release; an expired or mismatched item blocks the release.
Signing and notarization credentials are operator or CI secrets, never source
files.

## Updates

Updates are **manual only**. No updater, update feed, or automatic replacement
channel is shipped. Users download a new GitHub release and replace the app in
`/Applications`; when the system extension changes, its `CFBundleVersion` must
also be bumped so macOS does not retain the old staged extension.

## Repository publication gaps

- A root-level `README.md` has not been created. Its product description,
  setup instructions, and usage guidance must be written and reviewed before
  public publication; this checklist does not invent that content.
- GitHub Actions workflows and automatic GitHub release publishing have not
  been implemented. Releases therefore remain an operator-driven, manual
  process until a workflow is designed, reviewed, and added.

## Secrets and GitHub Actions

- Never commit `*.p8`, `*.p12`, `*.provisionprofile`, `*.mobileprovision`,
  `AuthKey_*.p8`, `*.key`, `*.pem`, `*.xcarchive`, `*.dSYM`, `*.dSYM.zip`,
  `.env`, `.env.*`, or `credential.bin`. There are no fixture exceptions for
  these protected-looking names: synthetic fixtures must use a non-secret
  extension/encoded representation or be individually force-added after
  review. Only `.env.example`, `.env.sample`, and `.env.template` are
  explicitly allowed as conventional non-secret templates.
- GitHub Actions may receive signing, profile, and App Store Connect values only
  through GitHub encrypted secrets or environment variables. Materialize files
  only in a job-local temporary directory, keep them out of logs and artifacts,
  and remove them after signing/notarization.
- Do not print keychain profiles, private keys, provisioning-profile contents,
  VPN credentials, or `notarytool` authentication output. A failed secret
  lookup must fail the job; it must not fall back to ad-hoc signing.
- The build script prints manual notarization commands. It does not submit to
  Apple, staple, or publish a GitHub release automatically.

## Checksums and release archives

The notarization submission ZIP is temporary and must never be distributed.
After `xcrun stapler staple`, `xcrun stapler validate`, and Gatekeeper
assessment succeed, create a **new** `SSTPClient-final-distribution.zip` from
the stapled app. Publish its SHA-256 checksum beside the GitHub asset:

```sh
shasum -a 256 SSTPClient-final-distribution.zip \
  > SSTPClient-final-distribution.zip.sha256
```

The checksum file must be generated from the exact final ZIP uploaded to the
release, not from the submission ZIP or the app directory.

## Release gate checklist

- [ ] The root project license choice is documented and approved. There is no
      root `LICENSE` in this repository today; this is a **release blocker**.
- [ ] `THIRD-PARTY-NOTICES.md` is present, complete, and matches the pinned
      MIT notice for `third_party/open-sstp-client`.
- [ ] The supported target is arm64 Apple Silicon on macOS 14+ and the app
      version/build and system-extension version are intentionally bumped.
- [ ] Developer ID certificate and all provisioning profiles are valid and do
      not expire before the release; current recorded expiry is 2027-02-01.
- [ ] `scripts/release-security-gate.sh` passes for the distributable build;
      Gate A remains non-production and rootFile remains the production lane.
- [ ] The app, system extension, and credential agent have valid signatures,
      secure timestamps, and no unintended secrets or debug/probe markers.
- [ ] Apple notarization returns `Accepted` / `Ready for distribution`.
- [ ] The app is stapled, `xcrun stapler validate` succeeds, and
      `spctl --assess --type execute` succeeds.
- [ ] A new final distribution ZIP is made from that stapled app; the
      pre-staple submission ZIP is excluded from GitHub assets.
- [ ] The final ZIP's SHA-256 checksum is generated and uploaded beside it.
- [ ] A fresh-Mac install test confirms `/Applications` placement, system
      extension approval, enablement, and a connection using rootFile.
- [ ] Manual-update instructions and the absence of an automatic updater are
      stated in the release notes.
- [ ] Secrets are absent from Git history, logs, artifacts, and release assets.
- [ ] About/Acknowledgements UI displays the required third-party copyright
      line. No safe existing hook was found in the current app, so this remains
      a **release blocker** until an explicit UI decision is made.
