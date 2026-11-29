#!/bin/bash
# test-gitignore-shell.sh — keep credential-like files ignored without making
# a broad fixture exception that could become a secret-commit bypass.
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
cd "$REPO" || exit 1

FAILED=0
assert_ignored() {
  local path="$1"
  if git check-ignore -q --no-index "$path"; then
    echo "PASS ignored: $path"
  else
    echo "FAIL not ignored: $path"
    FAILED=$((FAILED + 1))
  fi
}

assert_visible() {
  local path="$1"
  if git check-ignore -q --no-index "$path"; then
    echo "FAIL unexpectedly ignored: $path"
    FAILED=$((FAILED + 1))
  else
    echo "PASS visible template: $path"
  fi
}

# Use hypothetical paths so this test is read-only and does not create or
# remove operator files in the shared checkout.
for path in \
  release/signing-key.p8 \
  release/signing-certificate.p12 \
  release/app.provisionprofile \
  release/app.mobileprovision \
  release/signing-key.key \
  release/signing-certificate.pem \
  release/SSTPClient.xcarchive \
  release/SSTPClient.app.dSYM \
  release/SSTPClient.app.dSYM.zip \
  release/AuthKey_SSTP.p8 \
  .env \
  .env.local \
  private/credential.bin; do
  assert_ignored "$path"
done

# Only conventional, explicitly non-secret environment templates are allowed.
for path in .env.example .env.sample .env.template; do
  assert_visible "$path"
done
assert_ignored .env.example.local
assert_ignored Tests/Fixtures/.env
assert_ignored Tests/Fixtures/.env.local
assert_visible Tests/Fixtures/.env.example

# Fixture directories receive no bypass for protected-looking names. A future
# synthetic fixture must use an encoded/non-secret representation or be
# individually reviewed and force-added.
for path in \
  Tests/Fixtures/example.p8 \
  Tests/Fixtures/example.p12 \
  Tests/Fixtures/example.provisionprofile \
  Tests/Fixtures/example.mobileprovision \
  Tests/Fixtures/example.key \
  Tests/Fixtures/example.pem \
  Tests/Fixtures/example.xcarchive \
  Tests/Fixtures/example.dSYM \
  Tests/Fixtures/example.dSYM.zip \
  Tests/Fixtures/AuthKey_example.p8 \
  Tests/Fixtures/credential.bin \
  Sources/SSTPCore/Fixtures/example.p8; do
  assert_ignored "$path"
done

[ "$FAILED" -eq 0 ] || { echo "gitignore shell tests: $FAILED failure(s)"; exit 1; }
echo "gitignore shell tests passed"
