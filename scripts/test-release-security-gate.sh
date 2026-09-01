#!/bin/bash
# R4-1 の release gate 専用テスト。実際の署名やキーチェーンには触れない。
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
GATE="$REPO/scripts/release-security-gate.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/sstp-release-gate.XXXXXX")
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

FAILED=0
# ★ ここはソース文字列の pin。**ゲートの対象範囲そのものは
#   scripts/test-build-app-shell.sh が build-app.sh を実際に走らせて確かめる**
#   （以前はここで条件式を丸ごと grep していたが、条件が正しいかは文字列を見ても
#   分からないし、条件を直すたびに pin だけを書き換えることになっていた）。
#   残すのは「差し替え不能であること」「別成果物であること」など、
#   実行では確かめにくい構造的な性質だけに絞る。
if grep -qF 'SECURITY_MEASUREMENTS="$REPO/docs/security-measurements.md"' \
   "$REPO/scripts/build-app.sh" \
   && grep -qF 'bash "$RELEASE_SECURITY_GATE" "$SECURITY_MEASUREMENTS"' \
   "$REPO/scripts/build-app.sh" \
   && ! grep -qE 'SECURITY_MEASUREMENTS="\$\{' "$REPO/scripts/build-app.sh" \
   && ! grep -qF 'SSTP_SECURITY_MEASUREMENTS' "$REPO/scripts/build-app.sh" \
   && grep -qF 'APP="$OUT_DIR/$APP_NAME (probes).app"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'PROBE_MARKER="$OUT_DIR/PROBE-BUILD-DO-NOT-DISTRIBUTE"' "$REPO/scripts/build-app.sh" \
   && grep -qF 'nm "$BIN_DIR/$EXECUTABLE" > "$NM_RAW"' "$REPO/scripts/build-app.sh"; then
  echo "PASS build-app.sh: 測定記録はチェックイン済みの固定パスで、env で差し替えられない"
else
  echo "FAIL build-app.sh release-gate integration pin"
  FAILED=$((FAILED + 1))
fi

# 検出力の自己確認: 「env で差し替え可能な形」を合成入力に注入したら、
# 上の否定 grep が実際に一致すること（空振りしていないこと）。
if printf 'SECURITY_MEASUREMENTS="${SSTP_SECURITY_MEASUREMENTS:-x}"\n' \
   | grep -qE 'SECURITY_MEASUREMENTS="\$\{'; then
  echo "PASS 差し替え可能な形を検出する検査は合成入力に一致する"
else
  echo "FAIL 差し替え検査が空振りしている"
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

# ── 行頭が素でない directive（実測で見つけた穴、2026-08-30）─────────────────────
#   旧実装は `case` が行頭固定だったため、**インデントされた判定行を
#   カウントも不正判定もせず黙って無視**していた。その結果
#   「インデントされた READABLE + 行頭に残った古い DENIED」で PASS していた。
#   ⇒ 通す形（行頭空白を除いた完全一致）だけを列挙し、それ以外で
#     `VERDICT:` / `RESOLUTION:` を含む行はすべて記録不正として止める。
run_case indented_verdict          0 $'    VERDICT: DENIED'
run_case tab_indented_verdict      0 $'\tVERDICT: DENIED'
run_case indented_plus_stale_pass  2 $'    VERDICT: READABLE\nVERDICT: DENIED'
run_case indented_resolution       0 $'VERDICT: READABLE\n  RESOLUTION: RESOLVED'
run_case blockquoted_verdict       2 $'> VERDICT: DENIED'
run_case heading_verdict           2 $'## VERDICT: DENIED'
run_case inline_mention_verdict    2 $'旧: VERDICT: READABLE\nVERDICT: DENIED'
run_case trailing_mention_resolution 2 $'VERDICT: DENIED\nRESOLUTION: RESOLVED\n（旧 RESOLUTION: UNRESOLVED は破棄）'
run_case fenced_example_verdict    2 $'```\nVERDICT: DENIED\n```\nVERDICT: READABLE\nRESOLUTION: UNRESOLVED'

# ── 実際にチェックインされている記録が、ゲートから見て曖昧でないこと ────────────
#   doc の散文が `VERDICT:` / `RESOLUTION:` を増やすと記録不正 (rc=2) になる。
#   期待値は記録の directive の組み合わせから導出し、ゲートの実測値と照合する。
#   これにより、解決済みの READABLE (rc=0) も、判定による停止 (rc=1) も、
#   記録不正 (rc=2) も、期待値を固定せず検査できる。
EXPECTED_RC=1
if LC_ALL=C grep -qE '^[[:space:]]*VERDICT: DENIED$' \
   "$REPO/docs/security-measurements.md" \
   || { LC_ALL=C grep -qE '^[[:space:]]*VERDICT: READABLE$' \
          "$REPO/docs/security-measurements.md" \
        && LC_ALL=C grep -qE '^[[:space:]]*RESOLUTION: RESOLVED$' \
          "$REPO/docs/security-measurements.md"; }; then
  EXPECTED_RC=0
fi
bash "$GATE" "$REPO/docs/security-measurements.md" >/dev/null 2>&1
RC=$?
if [ "$RC" -eq "$EXPECTED_RC" ]; then
  echo "PASS checked-in record: ゲート rc=${RC}（記録から導出した期待値）"
else
  echo "FAIL checked-in record: rc=${RC}（記録から導出した期待値=${EXPECTED_RC}）"
  echo "     directive の組み合わせとゲート結果が一致していない"
  FAILED=$((FAILED + 1))
fi

[ "$FAILED" -eq 0 ] || exit 1
echo "R4-1 release gate tests passed"
exit 0
