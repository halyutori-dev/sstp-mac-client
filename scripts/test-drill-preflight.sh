#!/bin/bash
# test-drill-preflight.sh — reconnect-drop-drill.sh が「出荷版を指している」ことに
# 気づけるかを実測する。
#
# ★ なぜ必要か（監査で見つけた形、2026-08-30）:
#
#   R4-3 で probe 入口を `#if SSTP_PROBES` の内側へ移した。通常版に probe フラグを
#   渡すと `main.swift` は素通りして `SSTPClientApp.main()` に落ちる —
#   つまり **GUI イベントループに入って終了しない**（実測: 7 フラグすべて
#   6 秒 alarm で rc=142、出力なし）。
#   ところが drill は `/Applications/SSTP Client.app` を指したまま probe フラグを
#   使っており、しかも build-app.sh の probe 版エピローグは
#   「probe 版をそのパスに置くな」と指示している。
#   ⇒ 指示に従うと drill は**無言でハングする**（FAIL も出ない）。
#
#   ここでは probe フラグに応答しないスタブ（= 出荷版の挙動）を drill に食わせて、
#   **速やかに非 0 で落ちること**を固定する。
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
DRILL="$REPO/scripts/reconnect-drop-drill.sh"
[ -f "$DRILL" ] || { echo "FAIL reconnect-drop-drill.sh が無い"; exit 1; }

FAILED=0
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/sstp-drill-preflight.XXXXXX") || exit 1
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

# ── スタブ 1: 出荷版のふるまい。probe フラグを無視して終了しない（GUI 相当）。─────
SHIPPING="$TMP_ROOT/shipping-app"
cat > "$SHIPPING" <<'STUB'
#!/bin/bash
# 出荷版の再現: probe フラグには何も出さず、終了しない。
if [ "${1:-}" = "--verify-symbols" ]; then exit 0; fi
sleep 600
STUB
chmod +x "$SHIPPING" || exit 1

# ── スタブ 2: probe 版のふるまい。probe フラグに応答して即 exit 0。────────────────
PROBE="$TMP_ROOT/probe-app"
cat > "$PROBE" <<'STUB'
#!/bin/bash
case "${1:-}" in
  --profile-list) echo "PROFILES 0"; exit 0 ;;
  --profile-set-auto|--profile-select) echo "OK $*"; exit 0 ;;
  *) echo "STUB $*"; exit 0 ;;
esac
STUB
chmod +x "$PROBE" || exit 1

# 出荷版スタブを指した drill は、ハングせず非 0 で落ちること。
START=$(date +%s)
SSTP_DRILL_APP="$SHIPPING" bash "$DRILL" テスト用 >"$TMP_ROOT/shipping.out" 2>&1
RC=$?
END=$(date +%s)
ELAPSED=$((END - START))

if [ "$RC" -ne 0 ]; then
  echo "PASS 出荷版を指した drill は非 0 で落ちる (rc=$RC, ${ELAPSED}s)"
else
  echo "FAIL 出荷版を指した drill が rc=0 を返した（無言で通っている）"
  FAILED=$((FAILED + 1))
fi

# 「速やかに」の下限も固定する。60 秒待つ実装は実質ハングと同じ。
if [ "$ELAPSED" -le 30 ]; then
  echo "PASS 判定に ${ELAPSED}s（30s 以内）"
else
  echo "FAIL 判定に ${ELAPSED}s かかった（ハングと区別できない）"
  FAILED=$((FAILED + 1))
fi

# 理由を名指ししていること（「FAIL」だけでは原因が分からない）。
if grep -qF 'probe' "$TMP_ROOT/shipping.out"; then
  echo "PASS 失敗理由が probe 入口の不在を名指ししている"
else
  echo "FAIL 失敗理由が probe 入口の不在を名指ししていない"
  sed 's/^/     | /' "$TMP_ROOT/shipping.out" | head -5
  FAILED=$((FAILED + 1))
fi

# ── 逆方向の観測床: probe 版スタブなら preflight を通過すること ─────────────────
#   これが無いと「常に落ちる」実装でも上の 3 つが緑になる。
#   ★ 判定は「preflight 通過を示す行」で行う。`probe 入口` だけを探すと
#     preflight の**告知行**に一致して常に FAIL になる（実際にそう書いて踏んだ）。
#   このスタブは READY を出さないので、drill 自体はその後で落ちる。ここで見るのは
#   preflight を通過したかどうかだけ（sudo へは到達しない）。
SSTP_DRILL_APP="$PROBE" bash "$DRILL" テスト用 >"$TMP_ROOT/probe.out" 2>&1
if grep -qF 'PASS probe 入口は応答した' "$TMP_ROOT/probe.out"; then
  echo "PASS probe 版スタブは preflight を通過する"
else
  echo "FAIL probe 版スタブでも preflight が落ちた（常に落ちる実装になっている）"
  sed 's/^/     | /' "$TMP_ROOT/probe.out" | head -5
  FAILED=$((FAILED + 1))
fi
# ★ 誤診の検査は**失敗文そのもの**に固定する。`出荷版` だけを探すと preflight の
#   告知行（「応答しなければ出荷版を指している」）に一致して常に FAIL になる
#   — 直前の PASS 判定でも同じ誤りをして踏んだので、2 回目は語ではなく文で見る。
if grep -qF 'は出荷版（SSTP_PROBES=0）と思われる' "$TMP_ROOT/probe.out"; then
  echo "FAIL probe 版スタブに対して「出荷版と思われる」と誤診している"
  FAILED=$((FAILED + 1))
else
  echo "PASS probe 版スタブを出荷版と誤診しない"
fi
# 検出力の自己確認: この文が実際に出る側（出荷版スタブ）では一致すること。
if grep -qF 'は出荷版（SSTP_PROBES=0）と思われる' "$TMP_ROOT/shipping.out"; then
  echo "PASS 誤診検査の検出語は出荷版スタブ側で実際に一致する"
else
  echo "FAIL 誤診検査の検出語がどこにも一致しない（空振りしている）"
  FAILED=$((FAILED + 1))
fi

[ "$FAILED" -eq 0 ] || { echo "drill preflight tests: $FAILED 件失敗"; exit 1; }
echo "drill preflight tests passed"
exit 0
