#!/bin/bash
# 実行件数の下限を assert する（CONTEXT §14: swift test は swift-testing の
# 「0 tests passed」行も出すので、そちらだけ読むと 0 件実行が緑に見える）
set -uo pipefail
FLOOR="${TEST_FLOOR:-22}"
cd "$(dirname "$0")/.."
bash scripts/test-release-security-gate.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: R4-1 release security gate test が非 0 終了 (rc=$RC)"; exit 1; }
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
# クラッシュ検出: ランナーが落ちると失敗数に計上されないまま緑に見える。
#
# ★ 誤爆に注意（実測で踏んだ）: 素朴に "Crash" を grep すると、**テスト名**に
#   その語が含まれるだけで発火する（`testDrainOfEmptyQueueReturnsEmptyAndDoesNotCrash`
#   で誤爆した）。テスト名は `Test Case '-[...]'` 行に出るので、その行を除いてから
#   探す。併せて語をランナー出力の実際の形に寄せる（`Fatal error:` はコロン付き、
#   `received signal`、`Crashed:` など）。
CRASH_HITS=$(echo "$OUT" | grep -v "^Test Case '" | grep -vE "^\s*Test Case '" \
  | grep -nE "Fatal error:|Crashed:|received signal|signal SIG|Index out of range|Thread [0-9]+: EXC_")
if [ -n "$CRASH_HITS" ]; then
  echo "FAIL: テストランナーがクラッシュした（失敗数には計上されない）"
  echo "$CRASH_HITS" | head -5 | sed 's/^/  | /'
  exit 1
fi

# ★ 検出力の自己確認: 上のパターンが**実際に発火する**ことを合成入力で確かめる。
#   パターンを絞りすぎて何にも一致しなくなると、クラッシュを黙って通す。
if ! printf 'Fatal error: something\n' | grep -qE "Fatal error:|Crashed:|received signal|signal SIG|Index out of range|Thread [0-9]+: EXC_"; then
  echo "FAIL: クラッシュ検出パターンが合成入力にも一致しない（検査が空振り）"; exit 1
fi
# 併せて、テスト名だけでは発火しないことも確かめる（誤爆の再発防止）。
if printf "Test Case '-[X testDoesNotCrash]' passed\n" | grep -v "^Test Case '" \
   | grep -qE "Fatal error:|Crashed:|received signal|signal SIG|Index out of range|Thread [0-9]+: EXC_"; then
  echo "FAIL: テスト名だけでクラッシュ検出が発火する（誤爆）"; exit 1
fi
[ $RC -ne 0 ] && { echo "FAIL: swift test が非 0 終了 (rc=$RC)"; exit 1; }
[ "$F" -ne 0 ] && { echo "FAIL: 失敗が $F 件"; exit 1; }
[ "$N" -lt "$FLOOR" ] && { echo "FAIL: 実行件数 $N が下限 $FLOOR 未満"; exit 1; }
echo "OK"; exit 0
