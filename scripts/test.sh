#!/bin/bash
# 実行件数の下限を assert する（CONTEXT §14: swift test は swift-testing の
# 「0 tests passed」行も出すので、そちらだけ読むと 0 件実行が緑に見える）
set -uo pipefail
FLOOR="${TEST_FLOOR:-22}"
cd "$(dirname "$0")/.."
OUT="$(swift test 2>&1)"; RC=$?
echo "$OUT"
LINE=$(echo "$OUT" | grep -E "^\s*Executed [0-9]+ tests, with [0-9]+ failures" | tail -1)
if [ -z "$LINE" ]; then echo "FAIL: XCTest の実行件数行が見つからない（0 件実行の緑を禁止）"; exit 1; fi
N=$(echo "$LINE" | sed -E 's/.*Executed ([0-9]+) tests.*/\1/')
F=$(echo "$LINE" | sed -E 's/.*with ([0-9]+) failures.*/\1/')
echo "TESTS_EXECUTED=$N TESTS_FAILED=$F FLOOR=$FLOOR"
[ "$F" -ne 0 ] && { echo "FAIL: 失敗が $F 件"; exit 1; }
[ "$N" -lt "$FLOOR" ] && { echo "FAIL: 実行件数 $N が下限 $FLOOR 未満"; exit 1; }
[ $RC -ne 0 ] && { echo "FAIL: swift test が非 0 終了"; exit 1; }
echo "OK"; exit 0
