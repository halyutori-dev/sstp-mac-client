#!/bin/bash
# 実行件数の下限を assert する（CONTEXT §14: swift test は swift-testing の
# 「0 tests passed」行も出すので、そちらだけ読むと 0 件実行が緑に見える）
set -uo pipefail
FLOOR="${TEST_FLOOR:-22}"
cd "$(dirname "$0")/.."
bash scripts/test-release-security-gate.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: R4-1 release security gate test が非 0 終了 (rc=$RC)"; exit 1; }
# sstpctl の引数解析（PAP 削除時の取り残しの回帰）。
bash scripts/test-sstpctl-args.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: sstpctl args test が非 0 終了 (rc=$RC)"; exit 1; }
# build-app.sh のシェル方言（bash 3.2 × set -u × 空配列）。ソース grep では
# 捕まらない形なので、実フラグメントを実行して見張る。
bash scripts/test-build-app-shell.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: build-app.sh shell test が非 0 終了 (rc=$RC)"; exit 1; }
# reconnect drill が「出荷版を指している」ことに気づけるか（無言ハングの回帰）。
bash scripts/test-drill-preflight.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: drill preflight test が非 0 終了 (rc=$RC)"; exit 1; }
# sstpcred --install が保存の前に露出の性質を告げるか（実バイナリを非 root で走らせる）。
bash scripts/test-sstpcred-warning.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: sstpcred warning test が非 0 終了 (rc=$RC)"; exit 1; }
# 環境変数で走る macOS アプリの自動試験（scripts/app-e2e.sh）の判定と後始末。
# 道具はすべて偽物に差し替える（VPN にもキーチェーンにも触れない）。
bash scripts/test-app-e2e.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: app-e2e test が非 0 終了 (rc=$RC)"; exit 1; }
# M1 測定スクリプトの判定表（root 不要・キーチェーンに触らない）。
# 「非 root が読めなかった」を無条件に DENIED と読み替えない性質を固定する。
bash scripts/measure-m1-keychain-acl.sh --self-check
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: M1 measure self-check が非 0 終了 (rc=$RC)"; exit 1; }
# 報告経路の空走（root が要る側の印字を root なしで通す）。
# ここを通していなかったせいで、UTF-8 ロケールでだけ死ぬ行を出荷した。
bash scripts/measure-m1-keychain-acl.sh --dry-run
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: M1 measure dry-run が非 0 終了 (rc=$RC)"; exit 1; }
# rootFile 実機測定スクリプトの全boolean/negative-detection fixture。
# 実測モードは root と接続中のVPNを要求するが、self-test は host state に触れない。
ROOTFILE_AUDIT_OUT="$(python3 scripts/measure-m1-rootfile-cross-user.py --self-test 2>&1)"; RC=$?
echo "$ROOTFILE_AUDIT_OUT"
[ $RC -eq 0 ] || { echo "FAIL: rootFile measure self-test が非 0 終了 (rc=$RC)"; exit 1; }
for ROOTFILE_CHECK in fixture_positive identity_drop_failure disconnected old_key marker secret duplicate_equal duplicate_mismatch result; do
  echo "$ROOTFILE_AUDIT_OUT" | grep -q "^${ROOTFILE_CHECK}=true$" \
    || { echo "FAIL: rootFile measure self-test の ${ROOTFILE_CHECK} がtrueではない"; exit 1; }
done
# ★ 利用者のロケール（UTF-8）でシェルが死なないこと。
#   bash 3.2 は UTF-8 で `$VAR` の直後の多バイト文字を変数名に食う。
#   検証シェルはロケール未設定（C）だったので、この壊れ方を一度も踏まなかった。
bash scripts/test-shell-locale.sh
RC=$?
[ $RC -eq 0 ] || { echo "FAIL: shell locale test が非 0 終了 (rc=$RC)"; exit 1; }
# ★ `TEST_SCRATCH_PATH` は逃げ道。リポジトリを移動すると `.build` の module cache に
#   旧絶対パスが残り、素の `swift test` が
#   `missing required module 'SwiftShims'` で即死する（実測）。
#   これは stale 成果物であってコードの不備ではないので、`.build` を消さずに
#   別 scratch で走らせられるようにしておく。
#   配列展開は `${A[@]+"${A[@]}"}`（bash 3.2 の set -u は空配列を殺す。build-app.sh で踏んだ）。
SWIFT_TEST_ARGS=()
if [ -n "${TEST_SCRATCH_PATH:-}" ]; then
  SWIFT_TEST_ARGS=(--scratch-path "$TEST_SCRATCH_PATH")
  echo "swift test scratch: $TEST_SCRATCH_PATH"
fi
# ★ SSTP_SDK_ROOT は pin に手元の SDK の木を読ませる逃げ道（swift package edit の作業中）。
#   その間はビルドした SDK と走査した SDK の一致を確かめられないので、黙って緑にせず目立たせる。
if [ -n "${SSTP_SDK_ROOT:-}" ]; then
  echo "⚠️  SSTP_SDK_ROOT=${SSTP_SDK_ROOT} — SDK の pin は手元の木を読む（Package.resolved の版との一致は確かめない）"
fi
OUT="$(swift test ${SWIFT_TEST_ARGS[@]+"${SWIFT_TEST_ARGS[@]}"} 2>&1)"; RC=$?
# ★ swift test は走る前に解決し直し、古い Package.resolved を黙って書き換える。コミットされた
#   lockfile が manifest と食い違っていたら、ここで捕まえる（書き換え・削除を FAIL にする）。
if [ -z "${SSTP_SDK_ROOT:-}" ] && ! git diff --quiet -- Package.resolved 2>/dev/null; then
  echo "$OUT"
  echo "FAIL: swift test が Package.resolved を書き換えた（コミットされた lockfile が manifest と食い違っている）"
  git diff --stat -- Package.resolved
  exit 1
fi
echo "$OUT"
# 'All tests' スイートの行に固定する（サブスイートの行を tail -1 で拾うと
# 失敗しているのに TESTS_FAILED=0 と報告されうる。実測で確認済み）
# ★ テストバンドルごとに 'All tests' の行が出る。全バンドルを合計する（最後の 1 行だけ読まない）。
ALL_LINES=$(echo "$OUT" | grep -A2 "Test Suite 'All tests'" | grep -E "Executed [0-9]+ tests, with (([0-9]+) tests? skipped and )?[0-9]+ failures?")
LINE=$(echo "$ALL_LINES" | tail -1)
# ★ stale scratch を名指しする。語は build-app.sh と同じ 1 種類
#   （リポジトリを移動すると module cache に旧絶対パスが残り、ソースが正しくても
#   `missing required module 'SwiftShims'` で死ぬ。実測で 2 回踏んだ）。
STALE_SCRATCH_PATTERN="was compiled with module cache path|missing required module"
if [ $RC -ne 0 ] && echo "$OUT" | grep -qE "$STALE_SCRATCH_PATTERN"; then
  echo "FAIL: scratch にこのリポジトリの旧パスが残っています（派生物の問題。ソースは無関係）"
  echo "  対処: rm -rf .build   または   TEST_SCRATCH_PATH=/tmp/sstp-test bash scripts/test.sh"
  exit 1
fi
if [ -z "$LINE" ]; then echo "FAIL: XCTest の実行件数行が見つからない（0 件実行の緑を禁止）"; exit 1; fi
N=$(echo "$ALL_LINES" | sed -E 's/.*Executed ([0-9]+) tests.*/\1/' | awk '{s+=$1} END{print s+0}')
F=$(echo "$ALL_LINES" | sed -E 's/.*[^0-9]([0-9]+) failures?.*/\1/' | awk '{s+=$1} END{print s+0}')
echo "TESTS_EXECUTED=$N TESTS_FAILED=$F FLOOR=$FLOOR"
# クラッシュ検出: ランナーが落ちると失敗数に計上されないまま緑に見える。
#
# ★ 誤爆に注意（実測で踏んだ）: 素朴に "Crash" を grep すると、**テスト名**に
#   その語が含まれるだけで発火する（`testDrainOfEmptyQueueReturnsEmptyAndDoesNotCrash`
#   で誤爆した）。テスト名は `Test Case '-[...]'` 行に出るので、その行を除いてから
#   探す。併せて語をランナー出力の実際の形に寄せる（`Fatal error:` はコロン付き、
#   `received signal`、`Crashed:` など）。
#
# ★ パターンは**1 箇所だけ**で宣言する。以前は同じ列挙を 3 箇所へ書いていたので、
#   語を足したときに片方だけ更新される形だった（多重ミラーはドリフトする）。
#   `unexpected signal code` は実測で追加: SwiftPM が SIGSEGV を
#   `exited with unexpected signal code 11` と出し、既存の語のどれにも
#   一致していなかった（main.swift のトップレベル global を読んで落ちたとき）。
CRASH_PATTERN="Fatal error:|Crashed:|received signal|signal SIG|unexpected signal code|Index out of range|Thread [0-9]+: EXC_"
CRASH_HITS=$(echo "$OUT" | grep -v "^Test Case '" | grep -vE "^\s*Test Case '" \
  | grep -nE "$CRASH_PATTERN")
if [ -n "$CRASH_HITS" ]; then
  echo "FAIL: テストランナーがクラッシュした（失敗数には計上されない）"
  echo "$CRASH_HITS" | head -5 | sed 's/^/  | /'
  exit 1
fi

# ★ 検出力の自己確認: 上のパターンが**実際に発火する**ことを合成入力で確かめる。
#   パターンを絞りすぎて何にも一致しなくなると、クラッシュを黙って通す。
#   語を足したら、その語の合成入力もここに足すこと。
for SYNTH in 'Fatal error: something' \
             "error: Process '/x/xctest' exited with unexpected signal code 11" \
             'Thread 3: EXC_BAD_ACCESS'; do
  if ! printf '%s\n' "$SYNTH" | grep -qE "$CRASH_PATTERN"; then
    echo "FAIL: クラッシュ検出パターンが合成入力に一致しない（検査が空振り）: $SYNTH"; exit 1
  fi
done
# 併せて、テスト名だけでは発火しないことも確かめる（誤爆の再発防止）。
if printf "Test Case '-[X testDoesNotCrash]' passed\n" | grep -v "^Test Case '" \
   | grep -qE "$CRASH_PATTERN"; then
  echo "FAIL: テスト名だけでクラッシュ検出が発火する（誤爆）"; exit 1
fi
[ $RC -ne 0 ] && { echo "FAIL: swift test が非 0 終了 (rc=$RC)"; exit 1; }
[ "$F" -ne 0 ] && { echo "FAIL: 失敗が $F 件"; exit 1; }
[ "$N" -lt "$FLOOR" ] && { echo "FAIL: 実行件数 $N が下限 $FLOOR 未満"; exit 1; }
echo "OK"; exit 0
