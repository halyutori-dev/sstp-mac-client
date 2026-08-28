#!/bin/bash
# 実行件数の下限を assert する（CONTEXT §14: swift test は swift-testing の
# 「0 tests passed」行も出すので、そちらだけ読むと 0 件実行が緑に見える）
set -uo pipefail
FLOOR="${TEST_FLOOR:-22}"
cd "$(dirname "$0")/.."
OUT="$(swift test 2>&1)"; RC=$?
echo "$OUT"
# 'All tests' スイートの行に固定する（サブスイートの行を tail -1 で拾うと
# 失敗しているのに TESTS_FAILED=0 と報告されうる。実測で確認済み）
LINE=$(echo "$OUT" | grep -A2 "Test Suite 'All tests'" | grep -E "Executed [0-9]+ tests, with (([0-9]+) tests? skipped and )?[0-9]+ failures?" | tail -1)
[ -z "$LINE" ] && LINE=$(echo "$OUT" | grep -E "^\s*Executed [0-9]+ tests, with (([0-9]+) tests? skipped and )?[0-9]+ failures?" | tail -1)
if [ -z "$LINE" ]; then echo "FAIL: XCTest の実行件数行が見つからない（0 件実行の緑を禁止）"; exit 1; fi
N=$(echo "$LINE" | sed -E 's/.*Executed ([0-9]+) tests.*/\1/')
F=$(echo "$LINE" | sed -E 's/.*[^0-9]([0-9]+) failures?.*/\1/')
echo "TESTS_EXECUTED=$N TESTS_FAILED=$F FLOOR=$FLOOR"
# クラッシュ検出: ランナーが落ちると失敗数に計上されないまま緑に見える
if echo "$OUT" | grep -qE "Fatal error|Crash|signal [0-9]+|Index out of range"; then
  echo "FAIL: テストランナーがクラッシュした（失敗数には計上されない）"; exit 1
fi
[ $RC -ne 0 ] && { echo "FAIL: swift test が非 0 終了 (rc=$RC)"; exit 1; }
[ "$F" -ne 0 ] && { echo "FAIL: 失敗が $F 件"; exit 1; }
[ "$N" -lt "$FLOOR" ] && { echo "FAIL: 実行件数 $N が下限 $FLOOR 未満"; exit 1; }
echo "OK"; exit 0
