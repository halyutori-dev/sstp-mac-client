#!/bin/bash
# release-security-gate.sh — distribution 署名前の M1 出荷判定。
#
# 入力ファイルは、次の機械判定行をそれぞれ 1 行だけ持つ:
#   VERDICT: READABLE|DENIED|INCONCLUSIVE
#   RESOLUTION: RESOLVED|UNRESOLVED
#
# DENIED、または READABLE + RESOLUTION: RESOLVED だけを通す。
# READABLE 未解決と INCONCLUSIVE は、Developer ID / distribution の成果物を
# 出荷させない。未知の VERDICT/RESOLUTION directive も記録不正として止める。
set -uo pipefail

MEASUREMENTS="${1:-}"
if [ -z "$MEASUREMENTS" ]; then
  echo "release security gate: measurement record path is required" >&2
  exit 2
fi
if [ ! -f "$MEASUREMENTS" ] || [ ! -r "$MEASUREMENTS" ]; then
  echo "release security gate: measurement record is missing or unreadable: $MEASUREMENTS" >&2
  exit 2
fi

VERDICT=""
VERDICT_COUNT=0
RESOLUTION=""
RESOLUTION_COUNT=0
INVALID_RECORD=0

while IFS= read -r LINE || [ -n "$LINE" ]; do
  case "$LINE" in
    "VERDICT: READABLE") VERDICT="READABLE"; VERDICT_COUNT=$((VERDICT_COUNT + 1)) ;;
    "VERDICT: DENIED") VERDICT="DENIED"; VERDICT_COUNT=$((VERDICT_COUNT + 1)) ;;
    "VERDICT: INCONCLUSIVE") VERDICT="INCONCLUSIVE"; VERDICT_COUNT=$((VERDICT_COUNT + 1)) ;;
    "RESOLUTION: RESOLVED") RESOLUTION="RESOLVED"; RESOLUTION_COUNT=$((RESOLUTION_COUNT + 1)) ;;
    "RESOLUTION: UNRESOLVED") RESOLUTION="UNRESOLVED"; RESOLUTION_COUNT=$((RESOLUTION_COUNT + 1)) ;;
    "VERDICT:"*)
      echo "release security gate: invalid VERDICT directive: $LINE" >&2
      INVALID_RECORD=1 ;;
    "RESOLUTION:"*)
      echo "release security gate: invalid RESOLUTION directive: $LINE" >&2
      INVALID_RECORD=1 ;;
  esac
done < "$MEASUREMENTS"
READ_RC=$?
[ "$READ_RC" -eq 0 ] || {
  echo "release security gate: failed to read measurement record: $MEASUREMENTS" >&2
  exit 2
}

if [ "$VERDICT_COUNT" -ne 1 ]; then
  echo "release security gate: expected exactly one VERDICT line (found $VERDICT_COUNT)" >&2
  INVALID_RECORD=1
fi
if [ "$RESOLUTION_COUNT" -gt 1 ]; then
  echo "release security gate: expected at most one RESOLUTION line (found $RESOLUTION_COUNT)" >&2
  INVALID_RECORD=1
fi
[ "$INVALID_RECORD" -eq 0 ] || exit 2

if [ "$VERDICT" = "DENIED" ]; then
  echo "release security gate: PASS — VERDICT=DENIED${RESOLUTION:+ RESOLUTION=$RESOLUTION}"
  exit 0
fi

if [ "$VERDICT" = "READABLE" ] && [ "$RESOLUTION" = "RESOLVED" ]; then
  echo "release security gate: PASS — VERDICT=READABLE RESOLUTION=RESOLVED"
  exit 0
fi

if [ "$VERDICT" = "INCONCLUSIVE" ]; then
  echo "release security gate: BLOCKED — M1 is INCONCLUSIVE" >&2
else
  echo "release security gate: BLOCKED — M1 is READABLE and has no RESOLUTION: RESOLVED" >&2
fi
echo "  Resolve the cross-user System Keychain exposure before shipping Developer ID distribution." >&2
  exit 1
