#!/bin/bash
# test-build-app-shell.sh — build-app.sh の**シェル方言**に対する回帰テスト。
#
# ★ なぜ必要か（実測した失敗の形、2026-08-30）:
#
#   `swift build ... "${SWIFT_PROBE_ARGS[@]}" ...` と書いてあった。
#   `SSTP_PROBES=1` では配列が非空なので通る。`SSTP_PROBES=0`（既定）では空で、
#   **bash 3.2 の `set -u` は空配列の `"${A[@]}"` 展開を unbound variable として殺す。**
#   `#!/bin/bash` は macOS では 3.2.57 なので、**既定の出荷版ビルドが
#   swift build に到達せず死んでいた。** しかも死ぬ位置は probe シンボルの
#   不在検査より手前なので、**R4-3 の不在検査が一度も走っていなかった。**
#
#   このとき既存のテストは緑だった。理由は
#   `test-release-security-gate.sh` が `SWIFT_PROBE_ARGS=(-Xswiftc -DSSTP_PROBES)`
#   という**ソース文字列**を grep していただけで、空配列側の展開を
#   一度も実行していなかったから。
#   ⇒ だからここでは grep ではなく、**build-app.sh の当該フラグメントを
#     実ファイルから切り出して、本番と同じ /bin/bash で実行する。**
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
BUILD_APP="$REPO/scripts/build-app.sh"
[ -f "$BUILD_APP" ] || { echo "FAIL build-app.sh が無い: $BUILD_APP"; exit 1; }

FAILED=0
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/sstp-build-shell.XXXXXX") || exit 1
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

# 本番と同じシェルで測る。`bash` が PATH 上の別バージョンでも、build-app.sh の
# shebang が使うのは /bin/bash なので、それを名指しする。
PROD_SHELL="/bin/bash"
[ -x "$PROD_SHELL" ] || { echo "FAIL $PROD_SHELL が無い"; exit 1; }

# swift を呼ばせないためのスタブ。引数を記録して 0 で返る。
STUB_DIR="$TMP_ROOT/stub"
mkdir -p "$STUB_DIR" || exit 1
cat > "$STUB_DIR/swift" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$SWIFT_STUB_LOG"
exit 0
STUB
chmod +x "$STUB_DIR/swift" || exit 1

# build-app.sh から「probe 用 swiftc 引数の組み立て + swift build ループ」を
# **実ファイルのまま**切り出す。ここを書き換えると本番と別物を測ることになる。
FRAGMENT="$TMP_ROOT/fragment.sh"
sed -n '/^SWIFT_PROBE_ARGS=()/,/^done$/p' "$BUILD_APP" > "$FRAGMENT"
FRAG_LINES=$(grep -c . "$FRAGMENT" | tr -d ' ')
# 観測床: 切り出しが空振りしていないこと（範囲を見失うと「常に緑」になる）。
if [ "$FRAG_LINES" -lt 8 ]; then
  echo "FAIL build-app.sh から swift build ループを切り出せない（${FRAG_LINES} 行）"
  echo "     切り出しアンカー（SWIFT_PROBE_ARGS=() / done）が変わった可能性がある"
  exit 1
fi
grep -qF 'swift build' "$FRAGMENT" || {
  echo "FAIL 切り出したフラグメントに swift build が無い（測る対象を間違えている）"; exit 1; }
echo "PASS build-app.sh から swift build ループを切り出した（${FRAG_LINES} 行）"

# フラグメント実行に必要な最小の足場。build-app.sh 本体の他の判定には触らない。
run_fragment() {
  local PROBES_VALUE="$1"
  local LOG="$TMP_ROOT/swift-args-$PROBES_VALUE.log"
  : > "$LOG"
  SWIFT_STUB_LOG="$LOG" PATH="$STUB_DIR:$PATH" "$PROD_SHELL" -c '
    set -uo pipefail
    PROBES="$1"
    SCRATCH="$2"
    # build-app.sh のフラグメントが参照する変数はここで与える。
    # 足りないと rc=127 で死に、「空配列展開の欠陥」と区別できなくなる
    #   （実測で踏んだ: OUT_DIR を渡し忘れて 4 件が偽の赤になった）。
    OUT_DIR="$(dirname "$2")/out"
    mkdir -p "$OUT_DIR"
    EXECUTABLE="SSTPApp"
    TUNNEL_TARGET="SSTPTunnel"
    die() { echo "die: $*" >&2; exit 9; }
    ok()  { :; }
    . "$3"
  ' _ "$PROBES_VALUE" "$TMP_ROOT/scratch" "$FRAGMENT" >/dev/null 2>"$TMP_ROOT/err-$PROBES_VALUE"
  echo $?
}

# ── ケース 1: SSTP_PROBES=0（既定・出荷版）で空配列展開が死なないこと ──────────
RC=$(run_fragment 0)
if [ "$RC" -eq 0 ]; then
  echo "PASS SSTP_PROBES=0: 空配列の展開が $PROD_SHELL で死なない"
else
  echo "FAIL SSTP_PROBES=0: swift build ループが rc=$RC で死んだ"
  echo "     $PROD_SHELL は $($PROD_SHELL --version | head -1)"
  sed 's/^/     | /' "$TMP_ROOT/err-0"
  echo "     bash 3.2 の set -u は空配列の \"\${A[@]}\" を unbound variable にする。"
  echo "     \${A[@]+\"\${A[@]}\"} の形にすること。"
  FAILED=$((FAILED + 1))
fi

# 出荷版に -DSSTP_PROBES が**混ざっていない**ことも同時に確かめる。
if [ -s "$TMP_ROOT/swift-args-0.log" ]; then
  if grep -qF 'DSSTP_PROBES' "$TMP_ROOT/swift-args-0.log"; then
    echo "FAIL SSTP_PROBES=0 のビルドに -DSSTP_PROBES が渡っている"
    FAILED=$((FAILED + 1))
  else
    echo "PASS SSTP_PROBES=0: swift へ -DSSTP_PROBES が渡らない"
  fi
  N=$(grep -c . "$TMP_ROOT/swift-args-0.log" | tr -d ' ')
  if [ "$N" -eq 2 ]; then
    echo "PASS SSTP_PROBES=0: swift build が 2 プロダクト分呼ばれた"
  else
    echo "FAIL SSTP_PROBES=0: swift build の呼び出しが $N 回（期待 2）"
    FAILED=$((FAILED + 1))
  fi
else
  echo "FAIL SSTP_PROBES=0: swift が一度も呼ばれていない（観測ゼロで緑にしない）"
  FAILED=$((FAILED + 1))
fi

# ── ケース 2: SSTP_PROBES=1 では -DSSTP_PROBES が確かに渡ること ────────────────
RC=$(run_fragment 1)
if [ "$RC" -eq 0 ]; then
  echo "PASS SSTP_PROBES=1: swift build ループが通る"
else
  echo "FAIL SSTP_PROBES=1: swift build ループが rc=$RC で死んだ"
  sed 's/^/     | /' "$TMP_ROOT/err-1"
  FAILED=$((FAILED + 1))
fi
if grep -qF -- '-Xswiftc -DSSTP_PROBES' "$TMP_ROOT/swift-args-1.log"; then
  echo "PASS SSTP_PROBES=1: swift へ -Xswiftc -DSSTP_PROBES が渡る"
else
  echo "FAIL SSTP_PROBES=1: -Xswiftc -DSSTP_PROBES が渡っていない"
  sed 's/^/     | /' "$TMP_ROOT/swift-args-1.log"
  FAILED=$((FAILED + 1))
fi

# ── decoy: この検査が**実際に発火する**ことを合成入力で確かめる ────────────────
#   検査を絞りすぎて空振りすると、同じ欠陥を黙って通す。
DECOY="$TMP_ROOT/decoy.sh"
cat > "$DECOY" <<'DECOY_EOF'
SWIFT_PROBE_ARGS=()
if [ "$PROBES" = "1" ]; then
  SWIFT_PROBE_ARGS=(-Xswiftc -DSSTP_PROBES)
fi
for PROD in "$EXECUTABLE" "$TUNNEL_TARGET"; do
  swift build -c release --scratch-path "$SCRATCH" "${SWIFT_PROBE_ARGS[@]}" --product "$PROD"
  RC=$?
  [ $RC -eq 0 ] || die "swift build --product $PROD exited $RC"
  ok "swift build --product $PROD exit 0"
done
DECOY_EOF
SWIFT_STUB_LOG="$TMP_ROOT/decoy.log" PATH="$STUB_DIR:$PATH" "$PROD_SHELL" -c '
  set -uo pipefail
  PROBES=0; SCRATCH=/tmp; EXECUTABLE=A; TUNNEL_TARGET=B
  die() { exit 9; }; ok() { :; }
  . "$1"
' _ "$DECOY" >/dev/null 2>&1
DECOY_RC=$?
if [ "$DECOY_RC" -ne 0 ]; then
  echo "PASS decoy: 旧来の \"\${A[@]}\" 形は $PROD_SHELL で実際に死ぬ（rc=${DECOY_RC}）"
else
  echo "FAIL decoy: 旧来の形が死なない — この検査は空振りしている"
  echo "     （$PROD_SHELL が空配列展開を許す版に変わった可能性。検査を作り直すこと）"
  FAILED=$((FAILED + 1))
fi

# ── 出荷ゲートの対象範囲を、実際に build-app.sh を走らせて確かめる ───────────────
#
# ★ なぜソース grep ではなく実行か（監査で見つけた形、2026-08-30）:
#   以前の条件は `VARIANT = distribution` だったので、
#   `SSTP_ENTITLEMENTS=development SSTP_SIGN=devid` がゲートを素通りして
#   **notarize 可能な成果物**を作れた。条件は「配布可能性」で決まるべきで、
#   その判定はソース文字列を見ても正しさが分からない ⇒ 実際に走らせて印字を読む。
#
#   profile を空ディレクトリに向けると devid はゲート通過直後の profile 検査で
#   死ぬので、「ゲートが発火したか」を短時間で確定できる。
EMPTY_PROFILE_DIR="$TMP_ROOT/no-profiles"
mkdir -p "$EMPTY_PROFILE_DIR" || exit 1
GATE_SCRATCH="$TMP_ROOT/gate-scratch"
GATE_OUT_DIR="$TMP_ROOT/gate-out"
mkdir -p "$GATE_OUT_DIR" || exit 1
# ★ 実 build/ を汚さないことを、テストの前後で実際に比べて確かめる。
#   「汚さないつもり」ではなく「汚していない」を観測する。
REAL_BUILD_BEFORE=$(ls -lR "$REPO/build" 2>/dev/null | shasum | awk '{print $1}')

gate_case() {
  local NAME="$1" EXPECT="$2"; shift 2
  local LOG="$TMP_ROOT/gate-$NAME.log"
  # adhoc などゲート対象外の組み合わせはビルドまで進むので、alarm で切る。
  # 判定に必要な印字はゲート段（ビルドより前）で終わっている。
  # ★ 出力先を退避する。ここを固定のままにすると build-app.sh が
  #   **利用者の build/SSTP Client.app を上書きする**（実測で潰した）。
  ( cd "$REPO" && env "$@" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
      SSTP_SCRATCH_PATH="$GATE_SCRATCH" SSTP_OUT_DIR="$GATE_OUT_DIR" \
      perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh ) >"$LOG" 2>&1
  local ACTUAL="unknown"
  if grep -qF 'release gate: 対象（' "$LOG"; then ACTUAL="applied"; fi
  if grep -qF 'release gate: 対象外（' "$LOG"; then ACTUAL="skipped"; fi
  if [ "$ACTUAL" = "$EXPECT" ]; then
    echo "PASS gate $NAME: $ACTUAL"
  else
    echo "FAIL gate $NAME: ${ACTUAL}（期待 ${EXPECT}）"
    grep -E 'release gate|BUILD FAILED' "$LOG" | head -3 | sed 's/^/     | /'
    FAILED=$((FAILED + 1))
  fi
  # 対象なら、実際に出荷を止めていること（現在の記録は INCONCLUSIVE）。
  if [ "$EXPECT" = "applied" ]; then
    if grep -qF 'release security gate が出荷を拒否した' "$LOG"; then
      echo "PASS gate $NAME: 出荷を拒否した"
    else
      echo "FAIL gate $NAME: 対象なのに出荷を拒否していない"
      FAILED=$((FAILED + 1))
    fi
  fi
}

gate_case devid_distribution applied SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0
# ★ これが塞いだ抜け道。development でも notarize 可能なのでゲート対象。
gate_case devid_development  applied SSTP_SIGN=devid SSTP_ENTITLEMENTS=development  SSTP_PROBES=0
# probe ビルドは timestamp が強制的に外れるので配布不能 ⇒ 対象外。
gate_case devid_probes       skipped SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=1
# timestamp を自分で外した場合も notarize 不可 ⇒ 対象外（ローカル検証の逃げ道）。
gate_case devid_no_timestamp skipped SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 SSTP_TIMESTAMP=off
# adhoc は Developer ID 署名ではない ⇒ 対象外。
gate_case adhoc              skipped SSTP_SIGN=adhoc SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0

# ── stale scratch の検出語が、**実際のエラー文**に一致すること ──────────────────
#
# ★ 実測した失敗（2026-08-30）: リポジトリを移動したあと、scratch の module cache に
#   旧絶対パスが残り、ソースが正しいのに
#     <unknown>:0: error: precompiled file '…/ModuleCache/…/SwiftShims-….pcm' was
#       compiled with module cache path '…/brainstorming/…', but the path is currently '…'
#     <unknown>:0: error: missing required module 'SwiftShims'
#   で死んだ。この語を知らないと原因に辿り着けない（.build と build/swiftpm で 2 回踏んだ）。
#   ⇒ 検出語が本物のエラー文に一致することを、合成入力で毎回確かめる。
STALE_REAL_1="<unknown>:0: error: precompiled file '/x/build/swiftpm/arm64-apple-macosx/release/ModuleCache/A/SwiftShims-B.pcm' was compiled with module cache path '/old/path', but the path is currently '/new/path'"
STALE_REAL_2="<unknown>:0: error: missing required module 'SwiftShims'"
PATTERN_IN_BUILD=$(grep -oE 'STALE_SCRATCH_PATTERN="[^"]+"' "$BUILD_APP" | head -1 | sed 's/^STALE_SCRATCH_PATTERN="//; s/"$//')
if [ -z "$PATTERN_IN_BUILD" ]; then
  echo "FAIL build-app.sh に STALE_SCRATCH_PATTERN が無い"
  FAILED=$((FAILED + 1))
else
  echo "PASS build-app.sh の stale scratch 検出語を読み出せた"
  for SAMPLE in "$STALE_REAL_1" "$STALE_REAL_2"; do
    if printf '%s\n' "$SAMPLE" | grep -qE "$PATTERN_IN_BUILD"; then
      echo "PASS 検出語が実エラー文に一致する: $(printf '%s' "$SAMPLE" | cut -c1-52)…"
    else
      echo "FAIL 検出語が実エラー文に一致しない: $(printf '%s' "$SAMPLE" | cut -c1-52)…"
      FAILED=$((FAILED + 1))
    fi
  done
  # 逆方向の観測床: 普通のビルドエラーで誤爆しないこと。
  for BENIGN in "error: cannot find 'foo' in scope" \
                "warning: unused variable 'x'" \
                "error: use of unresolved identifier"; do
    if printf '%s\n' "$BENIGN" | grep -qE "$PATTERN_IN_BUILD"; then
      echo "FAIL 通常のビルドエラーで stale scratch と誤判定する: $BENIGN"
      FAILED=$((FAILED + 1))
    fi
  done
  echo "PASS 通常のビルドエラーでは誤爆しない"
fi
# test.sh 側も同じ語を持っていること（多重ミラーのドリフトを止める）。
if grep -qF "STALE_SCRATCH_PATTERN=\"$PATTERN_IN_BUILD\"" "$REPO/scripts/test.sh"; then
  echo "PASS test.sh も build-app.sh と同じ検出語を使っている"
else
  echo "FAIL test.sh の検出語が build-app.sh と食い違っている"
  FAILED=$((FAILED + 1))
fi

# ── 副作用の検査: 実 build/ が変わっていないこと ──────────────────────────────
REAL_BUILD_AFTER=$(ls -lR "$REPO/build" 2>/dev/null | shasum | awk '{print $1}')
if [ "$REAL_BUILD_BEFORE" = "$REAL_BUILD_AFTER" ]; then
  echo "PASS 実 build/ を汚していない（テスト前後で一致）"
else
  echo "FAIL 実 build/ が変わった。テストが利用者の成果物を上書きしている"
  echo "     before=$REAL_BUILD_BEFORE after=$REAL_BUILD_AFTER"
  FAILED=$((FAILED + 1))
fi

[ "$FAILED" -eq 0 ] || { echo "build-app.sh shell tests: $FAILED 件失敗"; exit 1; }
echo "build-app.sh shell tests passed"
exit 0
