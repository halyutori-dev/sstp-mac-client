#!/bin/bash
# R4-1 の release gate 専用テスト。実際の署名やキーチェーンには触れない。
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
GATE="$REPO/scripts/release-security-gate.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/sstp-release-gate.XXXXXX")
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

FAILED=0
if grep -qF 'if [ "$MODE" = "devid" ] && [ "$VARIANT" = "distribution" ] && [ "$PROBES" = "0" ]; then' \
   "$REPO/scripts/build-app.sh" \
   && grep -qF 'bash "$RELEASE_SECURITY_GATE" "$SECURITY_MEASUREMENTS"' \
   "$REPO/scripts/build-app.sh" \
   && ! grep -qF 'SSTP_SECURITY_MEASUREMENTS' "$REPO/scripts/build-app.sh" \
   && grep -qF 'SWIFT_PROBE_ARGS=(-Xswiftc -DSSTP_PROBES)' "$REPO/scripts/build-app.sh" \
   && grep -qF 'APP="$OUT_DIR/$APP_NAME (probes).app"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'PROBE_MARKER="$OUT_DIR/PROBE-BUILD-DO-NOT-DISTRIBUTE"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'TIMESTAMP_MODE="off"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'nm "$BIN_DIR/$EXECUTABLE" > "$NM_RAW"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'sed -E' "$REPO/scripts/build-app.sh" \
   && grep -qF '"$NM_RAW" > "$NM_DUMP"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'if [ "$PROBES" = "1" ]; then' "$REPO/scripts/build-app.sh"; then
  echo "PASS build-app.sh gates only devid + distribution using the checked-in record"
else
  echo "FAIL build-app.sh release-gate integration pin"
  FAILED=$((FAILED + 1))
fi

run_case() {
  local NAME="$1" EXPECTED="$2" CONTENT="$3"
  local FILE="$TMP_ROOT/$NAME.md"
  printf '%s\n' "$CONTENT" > "$FILE"
  bash "$GATE" "$FILE" >/dev/null 2>&1
  local ACTUAL=$?
  if [ "$ACTUAL" -eq "$EXPECTED" ]; then
    echo "PASS $NAME (rc=$ACTUAL)"
  else
    echo "FAIL $NAME (expected rc=$EXPECTED, got rc=$ACTUAL)"
    FAILED=$((FAILED + 1))
  fi
}

run_case readable_unresolved 1 $'VERDICT: READABLE\nRESOLUTION: UNRESOLVED'
run_case readable_without_resolution 1 'VERDICT: READABLE'
run_case readable_resolved 0 $'VERDICT: READABLE\nRESOLUTION: RESOLVED'
run_case denied_unresolved 0 $'VERDICT: DENIED\nRESOLUTION: UNRESOLVED'
run_case inconclusive_unresolved 1 $'VERDICT: INCONCLUSIVE\nRESOLUTION: UNRESOLVED'
run_case missing_verdict 2 'RESOLUTION: RESOLVED'
run_case duplicate_verdict 2 $'VERDICT: DENIED\nVERDICT: READABLE\nRESOLUTION: RESOLVED'
run_case duplicate_resolution 2 $'VERDICT: DENIED\nRESOLUTION: RESOLVED\nRESOLUTION: UNRESOLVED'
run_case unknown_verdict 2 $'VERDICT: DENIED\nVERDICT: STALE\nRESOLUTION: RESOLVED'
run_case decorated_verdict 2 $'VERDICT: READABLE # stale\nRESOLUTION: RESOLVED'
run_case unknown_resolution 2 $'VERDICT: DENIED\nRESOLUTION: STALE'
run_case decorated_resolution 2 $'VERDICT: DENIED\nRESOLUTION: RESOLVED # stale'

[ "$FAILED" -eq 0 ] || exit 1
echo "R4-1 release gate tests passed"
exit 0
