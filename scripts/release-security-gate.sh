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

LINES_READ=0

while IFS= read -r LINE || [ -n "$LINE" ]; do
  LINES_READ=$((LINES_READ + 1))
  # ★ 行頭の空白・タブだけを落として判定する（実測で見つけた穴、2026-08-30）。
  #   旧実装は `case` が行頭固定だったので、**インデントされた判定行を
  #   カウントも不正判定もせず黙って無視**していた。その結果
  #   「インデントされた VERDICT: READABLE + 行頭に残った古い VERDICT: DENIED」で
  #   PASS していた。何も見えなくなる経路を残してはならない。
  TRIMMED="${LINE#"${LINE%%[![:space:]]*}"}"
  case "$TRIMMED" in
    "VERDICT: READABLE") VERDICT="READABLE"; VERDICT_COUNT=$((VERDICT_COUNT + 1)) ;;
    "VERDICT: DENIED") VERDICT="DENIED"; VERDICT_COUNT=$((VERDICT_COUNT + 1)) ;;
    "VERDICT: INCONCLUSIVE") VERDICT="INCONCLUSIVE"; VERDICT_COUNT=$((VERDICT_COUNT + 1)) ;;
    "RESOLUTION: RESOLVED") RESOLUTION="RESOLVED"; RESOLUTION_COUNT=$((RESOLUTION_COUNT + 1)) ;;
    "RESOLUTION: UNRESOLVED") RESOLUTION="UNRESOLVED"; RESOLUTION_COUNT=$((RESOLUTION_COUNT + 1)) ;;
    *)
      # ★ 通す形は上の 5 つだけ。それ以外の行が `VERDICT:` / `RESOLUTION:` を
      #   **どこかに含んでいたら記録不正**にする。
      #   危険な字面を列挙する形（`VERDICT:*` だけを不正にする等）は、
      #   blockquote・見出し・文中言及のどれか 1 つを見落とすと黙って通す。
      #   ⇒ 列挙対象を「壊れた書き方」から「通す形」へ移す。
      #   この規約のため、doc の散文で `VERDICT:` / `RESOLUTION:` を書いてはならない
      #   （凡例は `VERDICT` = 値 の形で書く。test-release-security-gate.sh が
      #   チェックイン済み記録に対して rc=1 を固定しており、破ると rc=2 で落ちる）。
      case "$LINE" in
        *"VERDICT:"*|*"RESOLUTION:"*)
          echo "release security gate: invalid directive line: $LINE" >&2
          INVALID_RECORD=1 ;;
      esac ;;
  esac
done < "$MEASUREMENTS"

# 観測ゼロで緑にしない。空ファイルは VERDICT_COUNT=0 でも止まるが、
# 「読めたが 0 行だった」と「読めなかった」を区別して名指しする。
if [ "$LINES_READ" -eq 0 ]; then
  echo "release security gate: measurement record has no lines: $MEASUREMENTS" >&2
  exit 2
fi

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
