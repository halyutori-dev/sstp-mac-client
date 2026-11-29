#!/bin/bash
# Explicit, development-only signed measurement. Never run by ordinary test.sh.
# Requires two existing development profiles; installs no app and starts no VPN.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
: "${SSTP_DEV_IDENTITY:?Specify the exact Apple Development identity}"
: "${SSTP_PROFILE_DIR:?Directory with SSTPClient_Dev and SSTPClient_Tunnel_Dev profiles}"
: "${SSTP_AUDIT_LIB_DIR:?SwiftPM debug bin path, containing Modules and static libraries}"
: "${SSTP_AUDIT_OUT_PARENT:?Existing output parent directory}"
AUDIT_OUT=$(mktemp -d "$SSTP_AUDIT_OUT_PARENT/keychain-isolation.XXXXXX")
echo "audit-artifacts: $AUDIT_OUT"
OWNER="$AUDIT_OUT/Owner.app"
READER="$AUDIT_OUT/Reader.app"
for role in Owner Reader; do
  bundle="$AUDIT_OUT/$role.app"
  mkdir -p "$bundle/Contents/MacOS"
  if [ "$role" = Owner ]; then
    identifier=com.ratrun.sstpclient
    profile="$SSTP_PROFILE_DIR/SSTPClient_Dev.provisionprofile"
    group=2U5G544JTD.com.ratrun.sstpclient
  else
    identifier=com.ratrun.sstpclient.tunnel
    profile="$SSTP_PROFILE_DIR/SSTPClient_Tunnel_Dev.provisionprofile"
    group=2U5G544JTD.com.ratrun.sstpclient.tunnel
  fi
  # The reader's identity uses the existing tunnel development profile, but its
  # entitlement deliberately excludes the real extension's shared credential group.
  # These are stand-alone test apps, not extensions, and are never registered.
  /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $identifier" "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :CFBundleExecutable string Audit' "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :CFBundlePackageType string APPL' "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :CFBundleVersion string 1' "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 0.0.1' "$bundle/Contents/Info.plist"
  entitlements="$AUDIT_OUT/$role.entitlements"
  /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$entitlements"
  /usr/libexec/PlistBuddy -c "Add :keychain-access-groups:0 string $group" "$entitlements"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string 2U5G544JTD.$identifier" "$entitlements"
  cp "$profile" "$bundle/Contents/embedded.provisionprofile"
done
xcrun swiftc -swift-version 6 -I "$SSTP_AUDIT_LIB_DIR/Modules" \
  "$REPO/scripts/keychain-isolation-audit.swift" \
  "$SSTP_AUDIT_LIB_DIR/libSSTPKeychain.a" "$SSTP_AUDIT_LIB_DIR/libSSTPCore.a" \
  -o "$OWNER/Contents/MacOS/Audit"
cp "$OWNER/Contents/MacOS/Audit" "$READER/Contents/MacOS/Audit"
for role in Owner Reader; do
  bundle="$AUDIT_OUT/$role.app"
  codesign --force --sign "$SSTP_DEV_IDENTITY" --options runtime \
    --entitlements "$AUDIT_OUT/$role.entitlements" "$bundle"
  codesign --verify --deep --strict "$bundle"
done
"$OWNER/Contents/MacOS/Audit" owner "$READER/Contents/MacOS/Audit"
