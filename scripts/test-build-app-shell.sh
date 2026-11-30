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
# Gate-rejection fixtures must model the unresolved record that the verification
# lane is expected to consume. Keep this checkout separate from the resolved
# checked-in record and never add an environment override for its path.
GATE_ROOT="$TMP_ROOT/gate-checkout"
mkdir -p "$GATE_ROOT/scripts" "$GATE_ROOT/docs" || exit 1
cp "$BUILD_APP" "$GATE_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$GATE_ROOT/scripts/release-security-gate.sh" || exit 1
printf '%s\n' 'VERDICT: READABLE' 'RESOLUTION: UNRESOLVED' \
  > "$GATE_ROOT/docs/security-measurements.md"
# ★ 実 build/ を汚さないことを、テストの前後で実際に比べて確かめる。
#   「汚さないつもり」ではなく「汚していない」を観測する。
REAL_BUILD_BEFORE=$(ls -lR "$REPO/build" 2>/dev/null | shasum | awk '{print $1}')

# 既定のゲート用チェックアウト。KEYCHAIN_LANE の記録を持つ別 fixture を使う
# ケースだけが、呼び出しの直前にこれを差し替える（差し替えたら必ず戻す）。
GATE_CASE_ROOT=""

gate_case() {
  local NAME="$1" EXPECT="$2"; shift 2
  local LOG="$TMP_ROOT/gate-$NAME.log"
  local ROOT="${GATE_CASE_ROOT:-$GATE_ROOT}"
  # adhoc などゲート対象外の組み合わせはビルドまで進むので、alarm で切る。
  # 判定に必要な印字はゲート段（ビルドより前）で終わっている。
  # ★ 出力先を退避する。ここを固定のままにすると build-app.sh が
  #   **利用者の build/SSTP Client.app を上書きする**（実測で潰した）。
  ( cd "$ROOT" && env "$@" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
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

# ── WP4: SSTP_PACKAGING（appex）の組合せ規則と App Store 出荷ゲート ──────────
#
# ★ ゲート段より前で die させたいケースは gate_case では測れない
#   （gate_case は「release gate: 対象/対象外」の印字を読む）。
#   die の**理由**まで固定するために、専用のヘルパで exit と文言を見る。
EXPECT_DIE_LEFT=""
expect_die() {
  local NAME="$1" PATTERN="$2" ROOT="$3"; shift 3
  local LOG="$TMP_ROOT/gate-$NAME.log"
  ( cd "$ROOT" && env "$@" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
      SSTP_SCRATCH_PATH="$GATE_SCRATCH" SSTP_OUT_DIR="$GATE_OUT_DIR" \
      perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh ) >"$LOG" 2>&1
  local RC=$?
  # ★ WP21: die した経路で作業ファイル（.pp-* / .ent-* / .dev-identities / .nm-* …）を
  #   出力先に残さない（EXIT trap が消す）。全ケース分を集め、末尾で 1 回だけ判定する。
  local LEFT_F
  for LEFT_F in "$GATE_OUT_DIR"/.pp-* "$GATE_OUT_DIR"/.ent-* "$GATE_OUT_DIR"/.dev-identities \
                "$GATE_OUT_DIR"/.nm-* "$GATE_OUT_DIR"/.probe-type-names "$GATE_OUT_DIR"/.probe-name-bad \
                "$GATE_OUT_DIR"/.probe-count "$GATE_OUT_DIR"/.symbol-catalog-count "$GATE_OUT_DIR"/.ts-*; do
    [ -e "$LEFT_F" ] && EXPECT_DIE_LEFT="$EXPECT_DIE_LEFT$NAME:$(basename "$LEFT_F")
"
  done
  if [ "$RC" -ne 0 ] && grep -qF "$PATTERN" "$LOG"; then
    echo "PASS $NAME: 名指しの理由で die した（${PATTERN}）"
  else
    echo "FAIL $NAME: die しない、または理由が違う (rc=$RC, 期待文言 '$PATTERN')"
    grep -E 'BUILD FAILED|release gate|SSTP_PACKAGING|KEYCHAIN_LANE' "$LOG" \
      | head -6 | sed 's/^/     | /'
    FAILED=$((FAILED + 1))
  fi
}

# appex は adhoc / dev では notarize 可能な配布署名ではない ⇒ ゲート対象外。
gate_case appex_adhoc skipped \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=adhoc SSTP_PROBES=0
gate_case appex_dev   skipped \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=dev   SSTP_PROBES=0

# ── WP4b P1: appex + Developer ID 署名は明示的に拒否する ────────────────────
# ★ 監査指摘: SSTP_SIGN を指定しない appex ビルドは、この Mac が Developer ID の
#   署名 ID と profile 2 本を持つ（F6）ため自動判定で devid に落ち、下流の profile
#   検査で**偶然**止まるだけだった。SSTP_SIGN=devid を明示しても同じ組合せに
#   到達することを固定する。
expect_die appex_devid 'Developer ID では署名できません' "$GATE_ROOT" \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=devid SSTP_PROBES=0

# ★ WP21: M1 の tracked-diff 一時ファイルは mktemp（予測可能な /tmp/…$$ ではない）で作り、
#   die した経路でも EXIT trap が消す。TMPDIR を空のディレクトリに向けて、die 後に何も残らないことを見る。
if grep -qF 'M1_TRACKED_DIFF_FILE=$(mktemp ' "$BUILD_APP"; then
  echo "PASS M1_TRACKED_DIFF_FILE は mktemp で作る"
else
  echo "FAIL M1_TRACKED_DIFF_FILE が mktemp で作られていない（予測可能な名前）"
  FAILED=$((FAILED + 1))
fi
M1_TMPDIR="$TMP_ROOT/m1-tmpdir"
mkdir -p "$M1_TMPDIR" || exit 1
expect_die appex_devid_tmpdir 'Developer ID では署名できません' "$GATE_ROOT" \
  TMPDIR="$M1_TMPDIR" SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=devid SSTP_PROBES=0
if [ -z "$(ls -A "$M1_TMPDIR")" ]; then
  echo "PASS die 後に TMPDIR へ一時ファイルが残らない"
else
  echo "FAIL die 後に TMPDIR へ一時ファイルが残った: $(ls -A "$M1_TMPDIR" | tr '\n' ' ')"
  FAILED=$((FAILED + 1))
fi

# ★ App Store 成果物は keychain-reference lane の cross-user 実測が済むまで作らせない。
#   記録が無いのに .pkg を作れる状態は「未測定を測定済みに見せる」経路になる。
expect_die appex_appstore_without_record 'private-v2' "$GATE_ROOT" \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=appstore SSTP_PROBES=0

# 記録があれば KEYCHAIN_LANE の検査は通り、通常の出荷ゲートの対象になる
# （この fixture の記録は UNRESOLVED なので、そこで止まるのが正しい）。
KEYCHAIN_ROOT="$TMP_ROOT/gate-checkout-keychain"
mkdir -p "$KEYCHAIN_ROOT/scripts" "$KEYCHAIN_ROOT/docs" || exit 1
cp "$BUILD_APP" "$KEYCHAIN_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$KEYCHAIN_ROOT/scripts/release-security-gate.sh" || exit 1
printf '%s\n' 'VERDICT: READABLE' 'RESOLUTION: UNRESOLVED' \
  'KEYCHAIN_LANE: MEASURED-DENIED' > "$KEYCHAIN_ROOT/docs/security-measurements.md"
expect_die appex_appstore_legacy_record_only 'private-v2' "$KEYCHAIN_ROOT" \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=appstore SSTP_PROBES=0
# Synthetic fixture only; never change the live release verification record.
printf '%s\n' 'PRIVATE_V2_RELEASE: VERIFIED' > "$KEYCHAIN_ROOT/docs/appstore-credential-implementation.md"
GATE_CASE_ROOT="$KEYCHAIN_ROOT"
gate_case appex_appstore_with_record applied \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=appstore SSTP_PROBES=0
GATE_CASE_ROOT=""
# 観測床: with_record 側で KEYCHAIN_LANE の die を**踏んでいない**こと
# （踏んでいたら applied の判定が別理由で通っている可能性がある）。
if grep -qF 'KEYCHAIN_LANE: MEASURED-DENIED の記録が' "$TMP_ROOT/gate-appex_appstore_with_record.log"; then
  echo "FAIL appex_appstore_with_record: 記録があるのに KEYCHAIN_LANE で die している"
  FAILED=$((FAILED + 1))
else
  echo "PASS appex_appstore_with_record: KEYCHAIN_LANE の記録が受理された"
fi

# ── WP4b P3: appstore + SSTP_TIMESTAMP=off は明示的に拒否する ───────────────
# ★ 監査指摘: MODE=appstore で SSTP_TIMESTAMP=off を選ぶと DISTRIBUTABLE=0 に
#   なり、M1 の VERDICT/RESOLUTION 出荷ゲートを素通りする（KEYCHAIN_LANE 検査は
#   別に走るが、それだけでは M1 ゲートの代わりにならない）。この die は
#   KEYCHAIN_LANE 検査より前（TIMESTAMP_MODE 決定直後）で発火するので、
#   $GATE_ROOT（KEYCHAIN_LANE の記録を持たない fixture）で確認できる。
expect_die appstore_no_timestamp 'SSTP_TIMESTAMP=off' "$GATE_ROOT" \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=appstore \
  SSTP_TIMESTAMP=off SSTP_PROBES=0
if grep -qF 'KEYCHAIN_LANE' "$TMP_ROOT/gate-appstore_no_timestamp.log"; then
  echo "FAIL appstore_no_timestamp: KEYCHAIN_LANE 検査まで到達してから拒否している（もっと早く拒否すべき）"
  FAILED=$((FAILED + 1))
else
  echo "PASS appstore_no_timestamp: KEYCHAIN_LANE 検査より前で拒否した"
fi

# 組合せ違反は**ゲートより前**で拒否する（appstore entitlements は appex 専用）。
expect_die sysex_with_appstore_entitlements 'SSTP_ENTITLEMENTS=appstore' "$GATE_ROOT" \
  SSTP_PACKAGING=sysex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=devid SSTP_PROBES=0
if grep -qF 'release gate:' "$TMP_ROOT/gate-sysex_with_appstore_entitlements.log"; then
  echo "FAIL sysex_with_appstore_entitlements: 組合せ検査がゲートより後ろにある"
  FAILED=$((FAILED + 1))
else
  echo "PASS sysex_with_appstore_entitlements: 組合せ検査はゲートより前で発火する"
fi

# appex は appstore entitlements 以外を受け付けない（逆向きの組合せ違反）。
expect_die appex_with_distribution_entitlements 'SSTP_PACKAGING=appex' "$GATE_ROOT" \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=distribution SSTP_SIGN=adhoc SSTP_PROBES=0

# 未知の値は黙って既定へ倒さない（fail-closed）。
expect_die packaging_invalid_value 'SSTP_PACKAGING' "$GATE_ROOT" \
  SSTP_PACKAGING=maybe SSTP_SIGN=adhoc SSTP_PROBES=0
expect_die sign_invalid_value 'SSTP_SIGN' "$GATE_ROOT" \
  SSTP_SIGN=maybe SSTP_PROBES=0

# ── WP7: アプリ Info.plist の SSTPTunnelBundleIdentifier と TUNNEL_ID の照合 ─────────
# ★ アプリは拡張の ID を plist の `SSTPTunnelBundleIdentifier` から読む（読めなければ
#   TunnelBundle.identifier）。`build-app.sh` の `TUNNEL_ID` と食い違うと、アプリは
#   存在しない ID の拡張を有効化しようとして失敗する（原因が画面から分からない）。
#   preflight が plist を読んで照合する。fixture は **実 plist のコピー**に
#   食い違う値を書いたもの（Resources/ を持つ最小のチェックアウト）。
#   adhoc + SSTP_PROBES=0 なので署名 ID・profile には到達しない。
PLISTID_ROOT="$TMP_ROOT/gate-checkout-plist-id"
mkdir -p "$PLISTID_ROOT/scripts" "$PLISTID_ROOT/docs" "$PLISTID_ROOT/Resources" || exit 1
cp "$BUILD_APP" "$PLISTID_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$PLISTID_ROOT/scripts/release-security-gate.sh" || exit 1
cp "$GATE_ROOT/docs/security-measurements.md" "$PLISTID_ROOT/docs/security-measurements.md" || exit 1
# Resources/ は plist と entitlements だけの小さな木。丸ごと写す（preflight が
# entitlements も読むので、plist だけだと別の preflight で先に死ぬ）。
cp -R "$REPO/Resources/." "$PLISTID_ROOT/Resources/" || exit 1
# 観測床: 実 plist の値が TUNNEL_ID と一致している（= 食い違いは下の書き換えだけが作る）。
REAL_PLIST_ID=$(plutil -extract SSTPTunnelBundleIdentifier raw -o - "$REPO/Resources/SSTPApp/Info.plist" 2>/dev/null)
REAL_TUNNEL_ID=$(sed -n 's/^TUNNEL_ID="\([^"]*\)".*/\1/p' "$BUILD_APP")
if [ -n "$REAL_PLIST_ID" ] && [ "$REAL_PLIST_ID" = "$REAL_TUNNEL_ID" ]; then
  echo "PASS plist_tunnel_id baseline: 実 plist と TUNNEL_ID が一致 ($REAL_PLIST_ID)"
else
  echo "FAIL plist_tunnel_id baseline: 実 plist '$REAL_PLIST_ID' と TUNNEL_ID '$REAL_TUNNEL_ID' が一致しない"
  FAILED=$((FAILED + 1))
fi
plutil -replace SSTPTunnelBundleIdentifier -string "com.example.wrong.tunnel" \
  "$PLISTID_ROOT/Resources/SSTPApp/Info.plist" || exit 1
expect_die plist_tunnel_id_mismatch 'SSTPTunnelBundleIdentifier' "$PLISTID_ROOT" \
  SSTP_SIGN=adhoc SSTP_PROBES=0
# 観測床: 別の preflight で先に死んでいない（照合の die に**到達して**死んだ）。
if grep -qF 'com.example.wrong.tunnel' "$TMP_ROOT/gate-plist_tunnel_id_mismatch.log"; then
  echo "PASS plist_tunnel_id_mismatch: 食い違った値を名指しして die した"
else
  echo "FAIL plist_tunnel_id_mismatch: 食い違った値が die の文言に出ていない"
  FAILED=$((FAILED + 1))
fi

# ── 拡張の Info.plist の資格情報の場所（SSTPRootCredentialDirectories / SSTPKeychain*）──
# ★ 拡張は資格情報の場所を自分の Info.plist から読み、無ければ接続しない。swift test も
#   local-e2e も拡張の plist を読まないので、preflight の die が効くことをここで実際に走らせて確かめる。
for LANE_CASE in sysex_dirs_missing appex_service_wrong; do
  LANE_ROOT="$TMP_ROOT/gate-checkout-$LANE_CASE"
  mkdir -p "$LANE_ROOT/scripts" "$LANE_ROOT/docs" "$LANE_ROOT/Resources" || exit 1
  cp "$BUILD_APP" "$LANE_ROOT/scripts/build-app.sh" || exit 1
  cp "$REPO/scripts/release-security-gate.sh" "$LANE_ROOT/scripts/release-security-gate.sh" || exit 1
  cp "$GATE_ROOT/docs/security-measurements.md" "$LANE_ROOT/docs/security-measurements.md" || exit 1
  cp -R "$REPO/Resources/." "$LANE_ROOT/Resources/" || exit 1
done
# 観測床: 実 plist には両方のキーがある（欠損・食い違いは下の書き換えだけが作る）。
if plutil -extract SSTPRootCredentialDirectories json -o - "$REPO/Resources/SSTPTunnel/Info.plist" >/dev/null 2>&1 \
   && [ "$(plutil -extract SSTPKeychainService raw -o - "$REPO/Resources/SSTPTunnelAppex/Info.plist" 2>/dev/null)" = "com.ratrun.sstpclient.vpn" ]; then
  echo "PASS lane_keys baseline: 実 plist に資格情報の場所のキーがある"
else
  echo "FAIL lane_keys baseline: 実 plist に資格情報の場所のキーが無い"
  FAILED=$((FAILED + 1))
fi
plutil -remove SSTPRootCredentialDirectories "$TMP_ROOT/gate-checkout-sysex_dirs_missing/Resources/SSTPTunnel/Info.plist" || exit 1
expect_die sysex_dirs_missing 'SSTPRootCredentialDirectories = None' "$TMP_ROOT/gate-checkout-sysex_dirs_missing" \
  SSTP_SIGN=adhoc SSTP_PROBES=0
plutil -replace SSTPKeychainService -string "com.example.wrong.service" \
  "$TMP_ROOT/gate-checkout-appex_service_wrong/Resources/SSTPTunnelAppex/Info.plist" || exit 1
expect_die appex_service_wrong "SSTPKeychainService = 'com.example.wrong.service'" "$TMP_ROOT/gate-checkout-appex_service_wrong" \
  SSTP_PACKAGING=appex SSTP_ENTITLEMENTS=appstore SSTP_SIGN=adhoc SSTP_PROBES=0
# PYTHONOPTIMIZE でも検査が消えない（assert に頼らない）。
expect_die sysex_dirs_missing_optimized 'SSTPRootCredentialDirectories = None' \
  "$TMP_ROOT/gate-checkout-sysex_dirs_missing" PYTHONOPTIMIZE=1 SSTP_SIGN=adhoc SSTP_PROBES=0

# ── M1 local-verification lane ───────────────────────────────────────────────
# The explicit lane may continue past the unresolved gate for local
# notarized verification, but leaves durable non-distributable evidence and
# never alters the checked-in measurement record.
OVERRIDE_OUT_DIR="$TMP_ROOT/gate-out-m1-override"
OVERRIDE_LOG="$TMP_ROOT/gate-m1-override.log"
RECORD_BEFORE="$TMP_ROOT/security-measurements.before"
cp "$REPO/docs/security-measurements.md" "$RECORD_BEFORE" || exit 1
UNRESOLVED_RECORD="$TMP_ROOT/security-measurements.unresolved"
printf '%s\n' 'VERDICT: READABLE' 'RESOLUTION: UNRESOLVED' > "$UNRESOLVED_RECORD"
OVERRIDE_ROOT="$TMP_ROOT/m1-override-checkout"
mkdir -p "$OVERRIDE_ROOT/scripts" "$OVERRIDE_ROOT/docs" || exit 1
cp "$REPO/scripts/build-app.sh" "$OVERRIDE_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$OVERRIDE_ROOT/scripts/release-security-gate.sh" || exit 1
cp "$UNRESOLVED_RECORD" "$OVERRIDE_ROOT/docs/security-measurements.md" || exit 1
(
  cd "$OVERRIDE_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    SSTP_SCRATCH_PATH="$TMP_ROOT/m1-scratch" SSTP_OUT_DIR="$OVERRIDE_OUT_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$OVERRIDE_LOG" 2>&1
OVERRIDE_RC=$?
if grep -qF 'release gate: 対象（' "$OVERRIDE_LOG" \
   && grep -qF 'release security gate: BLOCKED' "$OVERRIDE_LOG" \
   && grep -qF 'SSTP_M1_LOCAL_VERIFICATION=1' "$OVERRIDE_LOG" \
   && ! grep -qF 'release security gate が出荷を拒否した' "$OVERRIDE_LOG"; then
  echo "PASS M1 override: gate ran, printed its BLOCKED result, and continued"
else
  echo "FAIL M1 override: gate/continuation evidence is missing (rc=$OVERRIDE_RC)"
  grep -E 'release gate|release security gate|M1_LOCAL|BUILD FAILED' "$OVERRIDE_LOG" \
    | head -12 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi
M1_MARKER="$OVERRIDE_OUT_DIR/M1-OVERRIDE-DO-NOT-DISTRIBUTE"
if [ -s "$M1_MARKER" ] \
   && grep -qF 'built-at: ' "$M1_MARKER" \
   && grep -qF 'gate-exit: 1' "$M1_MARKER" \
   && grep -qF 'artifact: ' "$M1_MARKER" \
   && grep -qF 'configuration: sign=devid entitlements=distribution probes=0 timestamp=on' "$M1_MARKER" \
   && grep -qF 'bundle-version: ' "$M1_MARKER" \
   && grep -qF 'git-commit: ' "$M1_MARKER" \
   && grep -qF 'git-dirty: ' "$M1_MARKER" \
   && grep -qF 'tracked-diff-sha256: ' "$M1_MARKER" \
   && grep -qF 'measurement-record-sha256-before-gate: ' "$M1_MARKER" \
   && grep -qF 'measurement-record-sha256-after-gate: ' "$M1_MARKER" \
   && grep -qF 'release security gate: BLOCKED' "$M1_MARKER"; then
  echo "PASS M1 override: durable non-distributable marker was written"
else
  echo "FAIL M1 override: durable marker is missing or incomplete: $M1_MARKER"
  [ -f "$M1_MARKER" ] && sed 's/^/     | /' "$M1_MARKER"
  FAILED=$((FAILED + 1))
fi
EXPECTED_RECORD_LINES="$TMP_ROOT/expected-record-lines"
MARKER_RECORD_LINES="$TMP_ROOT/marker-record-lines"
grep -E '^[[:space:]]*(VERDICT|RESOLUTION): ' "$UNRESOLVED_RECORD" > "$EXPECTED_RECORD_LINES"
grep -E '^[[:space:]]*(VERDICT|RESOLUTION): ' "$M1_MARKER" > "$MARKER_RECORD_LINES"
if [ -s "$EXPECTED_RECORD_LINES" ] \
   && cmp -s "$EXPECTED_RECORD_LINES" "$MARKER_RECORD_LINES" \
   && cmp -s "$UNRESOLVED_RECORD" "$OVERRIDE_ROOT/docs/security-measurements.md" \
   && cmp -s "$RECORD_BEFORE" "$REPO/docs/security-measurements.md"; then
  echo "PASS M1 override: exact VERDICT/RESOLUTION lines copied and record unchanged"
else
  echo "FAIL M1 override: record lines were not copied exactly or record changed"
  echo "     expected:"; sed 's/^/       /' "$EXPECTED_RECORD_LINES"
  echo "     marker:"; sed 's/^/       /' "$MARKER_RECORD_LINES"
  FAILED=$((FAILED + 1))
fi
if grep -qF 'SSTP Client (M1 verification)' "$OVERRIDE_LOG" \
   && grep -qF 'Contents/Resources/M1-OVERRIDE-DO-NOT-DISTRIBUTE.txt' "$OVERRIDE_LOG"; then
  echo "PASS M1 override: verification output has a distinct app name"
else
  echo "FAIL M1 override: verification output is not visibly distinct"
  FAILED=$((FAILED + 1))
fi
GLOBAL_LOCK="$OVERRIDE_ROOT/build/M1-LOCAL-VERIFICATION-ACTIVE-DO-NOT-DISTRIBUTE"
if [ -d "$GLOBAL_LOCK" ] \
   && [ -s "$GLOBAL_LOCK/LOCK" ] \
   && grep -qF 'DO NOT DISTRIBUTE' "$GLOBAL_LOCK/LOCK"; then
  echo "PASS M1 override: repo-wide global lock directory and marker were created"
else
  echo "FAIL M1 override: repo-wide global lock directory/marker is missing: $GLOBAL_LOCK"
  FAILED=$((FAILED + 1))
fi

# The global lock must stop a later passing-gate build even when it selects a
# different, isolated output directory.
printf '%s\n' 'VERDICT: READABLE' 'RESOLUTION: RESOLVED' > "$OVERRIDE_ROOT/docs/security-measurements.md"
GLOBAL_LOCK_LOG="$TMP_ROOT/m1-global-lock.log"
(
  cd "$OVERRIDE_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_OUT_DIR="$TMP_ROOT/isolated-shipping-out" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$GLOBAL_LOCK_LOG" 2>&1
GLOBAL_LOCK_RC=$?
if [ "$GLOBAL_LOCK_RC" -ne 0 ] \
   && grep -qF 'release security gate: PASS' "$GLOBAL_LOCK_LOG" \
   && grep -qF 'M1 検証の global lock が残っています' "$GLOBAL_LOCK_LOG"; then
  echo "PASS M1 global lock: isolated shipping output is still blocked"
else
  echo "FAIL M1 global lock: isolated shipping output bypassed the lock (rc=$GLOBAL_LOCK_RC)"
  grep -E 'release security gate|global lock|BUILD FAILED' "$GLOBAL_LOCK_LOG" | head -12 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# A second distributable build must fail closed while the first holds the
# transient mutex, even when both choose different output directories.
CONCURRENT_ROOT="$TMP_ROOT/m1-concurrent-checkout"
mkdir -p "$CONCURRENT_ROOT/scripts" "$CONCURRENT_ROOT/docs" || exit 1
cp "$REPO/scripts/build-app.sh" "$CONCURRENT_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$CONCURRENT_ROOT/scripts/release-security-gate-real.sh" || exit 1
cp "$UNRESOLVED_RECORD" "$CONCURRENT_ROOT/docs/security-measurements.md" || exit 1
cat > "$CONCURRENT_ROOT/scripts/release-security-gate.sh" <<'EOF'
#!/bin/bash
sleep 2
exec "$(dirname "$0")/release-security-gate-real.sh" "$@"
EOF
chmod +x "$CONCURRENT_ROOT/scripts/release-security-gate.sh" || exit 1
CONCURRENT_FIRST_LOG="$TMP_ROOT/m1-concurrent-first.log"
(
  cd "$CONCURRENT_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_OUT_DIR="$TMP_ROOT/concurrent-first-out" \
    SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$CONCURRENT_FIRST_LOG" 2>&1 &
CONCURRENT_FIRST_PID=$!
CONCURRENT_MUTEX="$CONCURRENT_ROOT/build/.sstp-distributable-build-mutex"
CONCURRENT_READY=0
for _ in $(seq 1 20); do
  if [ -d "$CONCURRENT_MUTEX" ]; then CONCURRENT_READY=1; break; fi
  sleep 0.1
done
CONCURRENT_SECOND_LOG="$TMP_ROOT/m1-concurrent-second.log"
(
  cd "$CONCURRENT_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_OUT_DIR="$TMP_ROOT/concurrent-second-out" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$CONCURRENT_SECOND_LOG" 2>&1
CONCURRENT_SECOND_RC=$?
wait "$CONCURRENT_FIRST_PID" 2>/dev/null
if [ "$CONCURRENT_READY" -eq 1 ] \
   && [ "$CONCURRENT_SECOND_RC" -ne 0 ] \
   && grep -qF 'transient mutex' "$CONCURRENT_SECOND_LOG" \
   && [ ! -e "$CONCURRENT_MUTEX" ]; then
  echo "PASS M1 concurrency: second distributable build fails closed on transient mutex"
else
  echo "FAIL M1 concurrency: concurrent build was not blocked (rc=$CONCURRENT_SECOND_RC ready=$CONCURRENT_READY)"
  grep -E 'mutex|release security gate|BUILD FAILED' "$CONCURRENT_SECOND_LOG" | head -10 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# An invalid/non-explicit value is not an override and must preserve normal
# blocking behavior.
gate_case m1_not_explicit applied SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution \
  SSTP_PROBES=0 SSTP_M1_LOCAL_VERIFICATION=0

INVALID_M1_LOG="$TMP_ROOT/m1-invalid-env.log"
(
  cd "$REPO" && env SSTP_SIGN=adhoc SSTP_PROBES=0 SSTP_M1_LOCAL_VERIFICATION=maybe \
    SSTP_OUT_DIR="$TMP_ROOT/m1-invalid-env-out" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$INVALID_M1_LOG" 2>&1
INVALID_M1_RC=$?
if [ "$INVALID_M1_RC" -ne 0 ] \
   && grep -qF 'SSTP_M1_LOCAL_VERIFICATION must be 0 or 1' "$INVALID_M1_LOG" \
   && ! grep -qF 'release gate:' "$INVALID_M1_LOG"; then
  echo "PASS M1 env: values other than 0/1 are explicitly rejected"
else
  echo "FAIL M1 env: invalid value was accepted (rc=$INVALID_M1_RC)"
  sed -n '1,8p' "$INVALID_M1_LOG" | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

LANE_CONFIG_LOG="$TMP_ROOT/m1-lane-config.log"
(
  cd "$REPO" && env SSTP_SIGN=adhoc SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_OUT_DIR="$TMP_ROOT/m1-lane-config-out" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$LANE_CONFIG_LOG" 2>&1
LANE_CONFIG_RC=$?
if [ "$LANE_CONFIG_RC" -ne 0 ] \
   && grep -qF 'Developer ID 署名でのみ使えます' "$LANE_CONFIG_LOG" \
   && ! grep -qF 'release gate: 対象' "$LANE_CONFIG_LOG"; then
  echo "PASS M1 lane: non-notarizable signing configuration is refused"
else
  echo "FAIL M1 lane: non-notarizable signing configuration was accepted (rc=$LANE_CONFIG_RC)"
  grep -E 'M1|release gate|BUILD FAILED' "$LANE_CONFIG_LOG" | head -10 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# The verification lane is only allowed to consume the canonical rc=1 block.
# An invalid record yields rc=2 and must never be converted into a build.
RC2_ROOT="$TMP_ROOT/rc2-checkout"
mkdir -p "$RC2_ROOT/scripts" "$RC2_ROOT/docs" || exit 1
cp "$REPO/scripts/build-app.sh" "$RC2_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$RC2_ROOT/scripts/release-security-gate.sh" || exit 1
printf '%s\n' 'VERDICT: READABLE' 'RESOLUTION: BOGUS' > "$RC2_ROOT/docs/security-measurements.md"
RC2_OUT_DIR="$TMP_ROOT/rc2-out"
RC2_LOG="$TMP_ROOT/rc2.log"
(
  cd "$RC2_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_OUT_DIR="$RC2_OUT_DIR" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$RC2_LOG" 2>&1
RC2_RC=$?
if [ "$RC2_RC" -ne 0 ] \
   && grep -qF 'release security gate: invalid directive line' "$RC2_LOG" \
   && grep -qF 'release security gate が予期しない rc=2' "$RC2_LOG" \
   && [ ! -e "$RC2_OUT_DIR/M1-OVERRIDE-DO-NOT-DISTRIBUTE" ]; then
  echo "PASS M1 rc2: invalid gate record remains blocked"
else
  echo "FAIL M1 rc2: invalid gate record entered verification lane (rc=$RC2_RC)"
  grep -E 'release security gate|M1|BUILD FAILED' "$RC2_LOG" | head -12 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# Marker targets must be regular files.  In particular, never follow a
# symlink supplied at the marker path.
cp "$UNRESOLVED_RECORD" "$OVERRIDE_ROOT/docs/security-measurements.md" || exit 1
SYMLINK_OUT="$TMP_ROOT/m1-symlink-out"
mkdir -p "$SYMLINK_OUT" || exit 1
SYMLINK_TARGET="$TMP_ROOT/m1-symlink-target"
ln -s "$SYMLINK_TARGET" "$SYMLINK_OUT/M1-OVERRIDE-DO-NOT-DISTRIBUTE" || exit 1
SYMLINK_LOG="$TMP_ROOT/m1-symlink.log"
(
  cd "$OVERRIDE_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_OUT_DIR="$SYMLINK_OUT" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$SYMLINK_LOG" 2>&1
SYMLINK_RC=$?
if [ "$SYMLINK_RC" -ne 0 ] \
   && grep -qF 'M1 検証印を書けない' "$SYMLINK_LOG" \
   && [ ! -e "$SYMLINK_TARGET" ]; then
  echo "PASS M1 marker: symlink target is rejected without following it"
else
  echo "FAIL M1 marker: symlink target was accepted/followed (rc=$SYMLINK_RC)"
  grep -E 'M1|BUILD FAILED' "$SYMLINK_LOG" | head -10 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

NONREGULAR_OUT="$TMP_ROOT/m1-nonregular-out"
mkdir -p "$NONREGULAR_OUT/M1-OVERRIDE-DO-NOT-DISTRIBUTE" || exit 1
NONREGULAR_LOG="$TMP_ROOT/m1-nonregular.log"
(
  cd "$OVERRIDE_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_OUT_DIR="$NONREGULAR_OUT" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$NONREGULAR_LOG" 2>&1
NONREGULAR_RC=$?
if [ "$NONREGULAR_RC" -ne 0 ] \
   && grep -qF 'M1 検証印を書けない' "$NONREGULAR_LOG" \
   && [ -d "$NONREGULAR_OUT/M1-OVERRIDE-DO-NOT-DISTRIBUTE" ]; then
  echo "PASS M1 marker: non-regular marker target is rejected"
else
  echo "FAIL M1 marker: non-regular target was accepted (rc=$NONREGULAR_RC)"
  grep -E 'M1|BUILD FAILED' "$NONREGULAR_LOG" | head -10 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# A passing gate must not make a stale verification marker disappear.  Use a
# tiny temporary checkout because the production script intentionally pins the
# measurement path and must not be made env-overridable just for this test.
PASS_ROOT="$TMP_ROOT/pass-gate-checkout"
mkdir -p "$PASS_ROOT/scripts" "$PASS_ROOT/docs" || exit 1
cp "$REPO/scripts/build-app.sh" "$PASS_ROOT/scripts/build-app.sh" || exit 1
cp "$REPO/scripts/release-security-gate.sh" "$PASS_ROOT/scripts/release-security-gate.sh" || exit 1
printf '%s\n' 'VERDICT: READABLE' 'RESOLUTION: RESOLVED' > "$PASS_ROOT/docs/security-measurements.md"
PASS_OUT_DIR="$TMP_ROOT/pass-gate-out"
mkdir -p "$PASS_OUT_DIR" || exit 1
printf '%s\n' 'stale M1 verification marker' > "$PASS_OUT_DIR/M1-OVERRIDE-DO-NOT-DISTRIBUTE"
PASS_LOG="$TMP_ROOT/pass-gate-stale-marker.log"
(
  cd "$PASS_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_OUT_DIR="$PASS_OUT_DIR" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    SSTP_SCRATCH_PATH="$TMP_ROOT/pass-scratch" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$PASS_LOG" 2>&1
PASS_RC=$?
if [ "$PASS_RC" -ne 0 ] \
   && grep -qF 'release security gate: PASS' "$PASS_LOG" \
   && grep -qF '過去の M1 検証ビルドの印が残っています' "$PASS_LOG" \
   && grep -qF 'M1 検証ビルドの印が残っているため、配布版の作成を拒否した' "$PASS_LOG"; then
  echo "PASS stale M1 marker: gate-pass shipping build is loudly blocked"
else
  echo "FAIL stale M1 marker: gate-pass shipping build was not blocked (rc=$PASS_RC)"
  grep -E 'release security gate|M1|BUILD FAILED' "$PASS_LOG" | head -12 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# Gate pass + explicit lane is still a no-op: no override marker is created
# and ordinary preflight behavior remains in force.
PASS_NO_MARKER_OUT="$TMP_ROOT/pass-gate-no-marker-out"
PASS_NO_MARKER_LOG="$TMP_ROOT/pass-gate-no-marker.log"
(
  cd "$PASS_ROOT" && env SSTP_SIGN=devid SSTP_ENTITLEMENTS=distribution SSTP_PROBES=0 \
    SSTP_M1_LOCAL_VERIFICATION=1 SSTP_OUT_DIR="$PASS_NO_MARKER_OUT" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
    perl -e 'alarm 25; exec @ARGV' bash scripts/build-app.sh
) >"$PASS_NO_MARKER_LOG" 2>&1
PASS_NO_MARKER_RC=$?
if [ "$PASS_NO_MARKER_RC" -ne 0 ] \
   && grep -qF 'release security gate: PASS' "$PASS_NO_MARKER_LOG" \
   && ! grep -qF 'M1 が未解決のまま続行します' "$PASS_NO_MARKER_LOG" \
   && [ ! -e "$PASS_NO_MARKER_OUT/M1-OVERRIDE-DO-NOT-DISTRIBUTE" ]; then
  echo "PASS M1 gate-pass: explicit lane does not widen a passing gate"
else
  echo "FAIL M1 gate-pass: explicit lane changed passing-gate behavior (rc=$PASS_NO_MARKER_RC)"
  grep -E 'release security gate|M1|BUILD FAILED' "$PASS_NO_MARKER_LOG" | head -12 | sed 's/^/     | /'
  FAILED=$((FAILED + 1))
fi

# Execution pin for the signed-resource placement: a Resources marker must be
# listed by CodeResources and tampering with it must fail independent verify.
if command -v codesign >/dev/null 2>&1; then
  SEAL_APP="$TMP_ROOT/signature-seal-fixture.app"
  mkdir -p "$SEAL_APP/Contents/MacOS" "$SEAL_APP/Contents/Resources" || exit 1
  cp /usr/bin/true "$SEAL_APP/Contents/MacOS/SSTPApp" || exit 1
  cp "$REPO/Resources/SSTPApp/Info.plist" "$SEAL_APP/Contents/Info.plist" || exit 1
  printf '%s\n' 'M1 marker' > "$SEAL_APP/Contents/Resources/M1-OVERRIDE-DO-NOT-DISTRIBUTE.txt"
  codesign --force --sign - "$SEAL_APP" >/dev/null 2>&1
  SEAL_SIGN_RC=$?
  if [ "$SEAL_SIGN_RC" -eq 0 ]; then
    plutil -p "$SEAL_APP/Contents/_CodeSignature/CodeResources" 2>/dev/null \
      | grep -qF 'Resources/M1-OVERRIDE-DO-NOT-DISTRIBUTE.txt'
    SEAL_RESOURCE_STATUS=("${PIPESTATUS[@]}")
    if [ "${SEAL_RESOURCE_STATUS[0]}" -eq 0 ] \
       && [ "${SEAL_RESOURCE_STATUS[1]}" -eq 0 ]; then
      printf '%s\n' 'tampered' > "$SEAL_APP/Contents/Resources/M1-OVERRIDE-DO-NOT-DISTRIBUTE.txt"
      codesign --verify --deep --strict "$SEAL_APP" >/dev/null 2>&1
      SEAL_VERIFY_RC=$?
      if [ "$SEAL_VERIFY_RC" -ne 0 ]; then
        echo "PASS signature seal fixture: Resources marker is sealed"
      else
        echo "FAIL signature seal fixture: modified Resources marker verified"
        FAILED=$((FAILED + 1))
      fi
    else
      echo "FAIL signature seal fixture: marker is absent from CodeResources"
      FAILED=$((FAILED + 1))
    fi
  else
    echo "FAIL signature seal fixture: codesign failed (rc=$SEAL_SIGN_RC)"
    FAILED=$((FAILED + 1))
  fi
else
  echo "FAIL signature seal fixture: codesign is unavailable"
  FAILED=$((FAILED + 1))
fi

# Keep the final verification immediately before the success epilogue.  The
# executable fixture above checks sealing behavior; this pin protects against
# accidentally moving/removing the production final checks.
FINAL_VERIFY_PIN=$(sed -n '/step "最終署名検証（app + system extension）"/,/^echo "OK  \$APP"/p' "$BUILD_APP")
if printf '%s\n' "$FINAL_VERIFY_PIN" | grep -qF 'codesign --verify --deep --strict --verbose=2 "$FINAL_TARGET"' \
   && printf '%s\n' "$FINAL_VERIFY_PIN" | grep -qF 'M1_CODE_RESOURCES="$APP/Contents/_CodeSignature/CodeResources"' \
   && printf '%s\n' "$FINAL_VERIFY_PIN" | grep -qF 'secure timestamp が無い' \
   && [ "$(printf '%s\n' "$FINAL_VERIFY_PIN" | grep -c 'codesign --verify --deep --strict --verbose=2')" -ge 1 ]; then
  echo "PASS final signature verification pin: app/sysex, timestamp, and CodeResources checks are present"
else
  echo "FAIL final signature verification pin: required final checks are missing or misplaced"
  FAILED=$((FAILED + 1))
fi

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

# ── WP21: die した実行が出力先に作業ファイルを残していないこと ────────────────────
if [ -z "$EXPECT_DIE_LEFT" ]; then
  echo "PASS die した実行（expect_die 全ケース）は出力先に作業ファイルを残さない"
else
  echo "FAIL die した実行が作業ファイルを残した:"
  printf '%s\n' "$EXPECT_DIE_LEFT" | sed 's/^/     | /'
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

# Execute the production label guard, without invoking signing or compilation.
LABEL_FRAGMENT=$(sed -n '/^# BEGIN TEST LABEL VALIDATION$/,/^# END TEST LABEL VALIDATION$/p' "$BUILD_APP")
if [ -z "$LABEL_FRAGMENT" ]; then
  echo "FAIL test-label validation fragment missing"
  FAILED=$((FAILED + 1))
else
  for LABEL_MODE in dev adhoc devid appstore; do
    for LABEL_VALUE in '' v7 'v7 beta'; do
      LABEL_EXPECTED=1
      if [ -z "$LABEL_VALUE" ]; then LABEL_EXPECTED=0; fi
      if [ "$LABEL_VALUE" = v7 ] && { [ "$LABEL_MODE" = dev ] || [ "$LABEL_MODE" = adhoc ]; }; then
        LABEL_EXPECTED=0
      fi
      MODE="$LABEL_MODE" SSTP_TEST_LABEL="$LABEL_VALUE" "$PROD_SHELL" -uc "$LABEL_FRAGMENT" >/dev/null 2>&1
      LABEL_RC=$?
      if [ "$LABEL_RC" -eq "$LABEL_EXPECTED" ]; then
        echo "PASS test-label guard: mode=$LABEL_MODE label='$LABEL_VALUE'"
      else
        echo "FAIL test-label guard: mode=$LABEL_MODE label='$LABEL_VALUE' rc=$LABEL_RC expected=$LABEL_EXPECTED"
        FAILED=$((FAILED + 1))
      fi
    done
  done
fi

# ── WP20: entitlement 検査は**完全一致**（部分一致で通さない）─────────────────
#   verify_ent / verify_ent_absent を build-app.sh の実ファイルから切り出し、
#   偽 codesign（fixture plist を cat するだけ）で実行する。
#   ★ 以前は `grep -qF "$KEY"` の部分一致で、`packet-tunnel-provider` の期待が
#     `packet-tunnel-provider-systemextension` だけの成果物でも PASS だった。
PRES_FRAGMENT=$(sed -n '/^# BEGIN PRESENCE HELPERS$/,/^# END PRESENCE HELPERS$/p' "$BUILD_APP")
export PRES_FRAGMENT_SRC="$PRES_FRAGMENT"
# 本物の EXIT trap（cleanup_m1_record）。die した経路で一時ファイルが消えることを、
# 本番と同じ関数で確かめるために使う（偽の cleanup を書くと別物を測る）。
CLEANUP_FRAGMENT=$(sed -n '/^cleanup_m1_record() {/,/^}/p' "$BUILD_APP")
export CLEANUP_FRAGMENT_SRC="$CLEANUP_FRAGMENT"
# cleanup_m1_record が参照する変数の足場（set -u で未定義だと trap 自体が死ぬ）。
CLEANUP_SCAFFOLD=$(cat <<'SCAFFOLD_EOF'
  M1_GATE_RECORD_LINES="$OUT_DIR/.a"; M1_GATE_OUTPUT="$OUT_DIR/.b"
  M1_HASH_BEFORE_FILE="$OUT_DIR/.c"; M1_HASH_AFTER_FILE="$OUT_DIR/.d"
  M1_TRACKED_DIFF_FILE="$OUT_DIR/.e"; M1_TRANSIENT_MUTEX_HELD=0; M1_TRANSIENT_MUTEX=""
  eval "$CLEANUP_FRAGMENT_SRC"
  trap cleanup_m1_record EXIT
SCAFFOLD_EOF
)
export CLEANUP_SCAFFOLD
ENT_FRAGMENT=$(sed -n '/^# BEGIN ENTITLEMENT VERIFY$/,/^# END ENTITLEMENT VERIFY$/p' "$BUILD_APP")
if [ -z "$ENT_FRAGMENT" ] || [ -z "$PRES_FRAGMENT" ] || ! printf '%s\n' "$ENT_FRAGMENT" | grep -q '^verify_ent_absent() {' \
   || ! printf '%s\n' "$ENT_FRAGMENT" | grep -q '^verify_ent() {'; then
  echo "FAIL entitlement verify fragment を build-app.sh から切り出せない（アンカーが変わった可能性）"
  FAILED=$((FAILED + 1))
else
  ENT_STUB="$TMP_ROOT/ent-stub"
  mkdir -p "$ENT_STUB" || exit 1
  # ENT_CODESIGN_RC を設定すると、fixture を出力したうえでその rc で終わる（途中で死んだ codesign）。
  cat > "$ENT_STUB/codesign" <<'ENT_STUB_EOF'
#!/bin/bash
cat "$ENT_FIXTURE"
exit "${ENT_CODESIGN_RC:-0}"
ENT_STUB_EOF
  # 偽 grep: ENT_GREP_RC が設定されていれば**存在判定の `grep -q` だけ**、ENT_GREPC_RC なら
  # **件数の `grep -c` だけ**その rc で終わる（観測床のキー数え `grep -o` は本物に委ねる）。無ければ本物の grep。
  cat > "$ENT_STUB/grep" <<'ENT_GREP_EOF'
#!/bin/bash
case "$*" in
  *-q*) [ -n "${ENT_GREP_RC:-}" ] && exit "$ENT_GREP_RC" ;;
  *-c*) [ -n "${ENT_GREPC_RC:-}" ] && exit "$ENT_GREPC_RC" ;;
esac
exec /usr/bin/grep "$@"
ENT_GREP_EOF
  chmod +x "$ENT_STUB/codesign" "$ENT_STUB/grep" || exit 1
  ENT_HEAD='<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>'
  ENT_TAIL='</dict></plist>'
  # codesign --xml は 1 行で出す。実物と同じ形にする。
  ENT_NE_SYSEX="$TMP_ROOT/ent-ne-sysex.plist"
  printf '%s' "${ENT_HEAD}<key>com.apple.developer.networking.networkextension</key><array><string>packet-tunnel-provider-systemextension</string></array>${ENT_TAIL}" > "$ENT_NE_SYSEX"
  ENT_NE_PLAIN="$TMP_ROOT/ent-ne-plain.plist"
  printf '%s' "${ENT_HEAD}<key>com.apple.developer.networking.networkextension</key><array><string>packet-tunnel-provider</string></array>${ENT_TAIL}" > "$ENT_NE_PLAIN"
  # キー名の部分一致用: `keychain-access-groups` を接頭辞に持つ**別の**キーだけ。
  ENT_KEY_LONGER="$TMP_ROOT/ent-key-longer.plist"
  printf '%s' "${ENT_HEAD}<key>keychain-access-groups-extra</key><array><string>x</string></array>${ENT_TAIL}" > "$ENT_KEY_LONGER"
  # app group の完全一致用: 値が `…sstpclient.tunnel` だけ（`…sstpclient` ではない）。
  ENT_GROUP_LONGER="$TMP_ROOT/ent-group-longer.plist"
  printf '%s' "${ENT_HEAD}<key>com.apple.security.application-groups</key><array><string>2U5G544JTD.com.ratrun.sstpclient.tunnel</string></array>${ENT_TAIL}" > "$ENT_GROUP_LONGER"

  # run_ent_case <label> <fixture> <expected-rc> <expected-FAILED> <fn> <args...>
  #   expected-rc=9 は die（曖昧な引数）。FAILED は関数が数えた bad の数。
  run_ent_case() {
    local ENT_LABEL="$1" ENT_FIX="$2" ENT_EXP_RC="$3" ENT_EXP_FAILED="$4"; shift 4
    local ENT_OUT ENT_RC ENT_GOT
    ENT_OUT=$(ENT_FIXTURE="$ENT_FIX" PATH="$ENT_STUB:$PATH" "$PROD_SHELL" -uc '
      FAILED=0
      ok()  { echo "  PASS $*"; }
      bad() { echo "  FAIL $*"; FAILED=$((FAILED+1)); }
      die() { echo "die: $*"; exit 9; }
      OUT_DIR="$1"; MIN_KEYS=1; FN="$2"; shift 2
      eval "$PRES_FRAGMENT_SRC"
      eval "$ENT_FRAGMENT_SRC"
      "$FN" /dev/null probe "$@"
      echo "FAILED=$FAILED"
    ' _ "$TMP_ROOT" "$@" 2>&1)
    ENT_RC=$?
    ENT_GOT=$(printf '%s\n' "$ENT_OUT" | sed -n 's/^FAILED=//p')
    if [ "$ENT_RC" -ne "$ENT_EXP_RC" ]; then
      echo "FAIL entitlement verify [$ENT_LABEL]: rc=$ENT_RC expected=$ENT_EXP_RC"
      printf '%s\n' "$ENT_OUT" | sed 's/^/     | /'
      FAILED=$((FAILED + 1))
    elif [ "$ENT_EXP_RC" -eq 0 ] && [ "$ENT_GOT" != "$ENT_EXP_FAILED" ]; then
      echo "FAIL entitlement verify [$ENT_LABEL]: FAILED=$ENT_GOT expected=$ENT_EXP_FAILED"
      printf '%s\n' "$ENT_OUT" | sed 's/^/     | /'
      FAILED=$((FAILED + 1))
    else
      echo "PASS entitlement verify [$ENT_LABEL]"
    fi
  }
  export ENT_FRAGMENT_SRC="$ENT_FRAGMENT"

  # 部分一致の欠陥そのもの: 期待 `packet-tunnel-provider` に対し sysex 値だけの成果物。
  run_ent_case "value: 部分一致で通らない（sysex 値のみ × packet-tunnel-provider）" \
    "$ENT_NE_SYSEX" 0 1 verify_ent value:packet-tunnel-provider
  # 陽性対照: 同じ fixture に**正確な**値を要求すれば PASS（完全一致が空振りでないこと）。
  run_ent_case "value: 完全一致は通る（sysex 値のみ × sysex 値）" \
    "$ENT_NE_SYSEX" 0 0 verify_ent value:packet-tunnel-provider-systemextension
  run_ent_case "value: 完全一致は通る（plain 値のみ × packet-tunnel-provider）" \
    "$ENT_NE_PLAIN" 0 0 verify_ent value:packet-tunnel-provider
  run_ent_case "key: 完全一致は通る" \
    "$ENT_NE_PLAIN" 0 0 verify_ent key:com.apple.developer.networking.networkextension
  run_ent_case "key: 前方一致で通らない（keychain-access-groups-extra × keychain-access-groups）" \
    "$ENT_KEY_LONGER" 0 1 verify_ent key:keychain-access-groups
  run_ent_case "value: app group の前方一致で通らない（…sstpclient.tunnel × …sstpclient）" \
    "$ENT_GROUP_LONGER" 0 1 verify_ent value:2U5G544JTD.com.ratrun.sstpclient
  run_ent_case "key: と value: は取り違えられない（キー名を value: で要求）" \
    "$ENT_NE_PLAIN" 0 1 verify_ent value:com.apple.developer.networking.networkextension
  # 接頭辞の無い引数は曖昧なので die（rc=9）。
  run_ent_case "接頭辞なしは die（verify_ent）" \
    "$ENT_NE_PLAIN" 9 0 verify_ent packet-tunnel-provider
  run_ent_case "接頭辞なしは die（verify_ent_absent）" \
    "$ENT_NE_PLAIN" 9 0 verify_ent_absent packet-tunnel-provider-systemextension
  # 不在検査: sysex 値の**不在**を完全一致で。plain 値だけなら不在（PASS）、sysex 値が在れば FAIL。
  run_ent_case "absent value: plain 値のみ → sysex 値は無い（PASS）" \
    "$ENT_NE_PLAIN" 0 0 verify_ent_absent value:packet-tunnel-provider-systemextension
  run_ent_case "absent value: sysex 値が在れば FAIL" \
    "$ENT_NE_SYSEX" 0 1 verify_ent_absent value:packet-tunnel-provider-systemextension
  run_ent_case "absent value: 部分一致で誤検出しない（sysex 値のみ × packet-tunnel-provider の不在）" \
    "$ENT_NE_SYSEX" 0 0 verify_ent_absent value:packet-tunnel-provider
  run_ent_case "absent key: 完全一致（networkextension が在れば FAIL）" \
    "$ENT_NE_PLAIN" 0 1 verify_ent_absent key:com.apple.developer.networking.networkextension
  run_ent_case "absent key: 別キー（keychain-access-groups-extra）は keychain-access-groups の在りに数えない" \
    "$ENT_KEY_LONGER" 0 0 verify_ent_absent key:keychain-access-groups

  # ── WP21: 存在判定の grep 自体が壊れたら（rc 2）「無い」にも「在る」にも倒さず die ──
  ENT_GREP_RC=2 run_ent_case "grep が rc 2 → die（verify_ent）" \
    "$ENT_NE_PLAIN" 9 0 verify_ent key:com.apple.developer.networking.networkextension
  ENT_GREP_RC=2 run_ent_case "grep が rc 2 → die（verify_ent_absent: 無いに倒さない）" \
    "$ENT_NE_PLAIN" 9 0 verify_ent_absent value:packet-tunnel-provider-systemextension
  # 陽性対照: grep -q が rc 1（本当に無い）なら従来どおり「無い」の判定（die しない）。
  ENT_GREP_RC=1 run_ent_case "grep が rc 1 → 無い（verify_ent_absent は PASS）" \
    "$ENT_NE_PLAIN" 0 0 verify_ent_absent value:packet-tunnel-provider-systemextension

  # ── WP21: 早期 return でも一時ファイル（.ent-*.plist）を残さない ────────────────
  ENT_EMPTY="$TMP_ROOT/ent-empty.plist"
  : > "$ENT_EMPTY"
  ENT_NOKEYS="$TMP_ROOT/ent-nokeys.plist"
  printf '%s' "${ENT_HEAD}${ENT_TAIL}" > "$ENT_NOKEYS"
  for LEFT_CASE in "verify_ent:$ENT_EMPTY:空の読み出し" "verify_ent:$ENT_NOKEYS:キー数が観測床未満" \
                   "verify_ent_absent:$ENT_EMPTY:空の読み出し" "verify_ent_absent:$ENT_NOKEYS:キー数が観測床未満"; do
    LEFT_FN="${LEFT_CASE%%:*}"; LEFT_REST="${LEFT_CASE#*:}"
    LEFT_FIX="${LEFT_REST%%:*}"; LEFT_WHY="${LEFT_REST#*:}"
    rm -f "$TMP_ROOT"/.ent-*.plist
    run_ent_case "$LEFT_FN の早期 return（${LEFT_WHY}）は FAIL を数える" \
      "$LEFT_FIX" 0 1 "$LEFT_FN" key:com.apple.developer.networking.networkextension
    if ls "$TMP_ROOT"/.ent-*.plist >/dev/null 2>&1; then
      echo "FAIL $LEFT_FN の早期 return（${LEFT_WHY}）が .ent-*.plist を残した"
      FAILED=$((FAILED + 1))
    else
      echo "PASS $LEFT_FN の早期 return（${LEFT_WHY}）は一時ファイルを残さない"
    fi
  done

  # ── WP21: signature_timestamp_count（`codesign -dvvv … | grep -c` の置き換え）─────
  #   `SSTP_TIMESTAMP=off` の検査は「Timestamp= が 0 件」を PASS とするので、codesign が
  #   死んで 0 件になったものを PASS にしてはならない（die）。件数は TS_COUNT に入る。
  #   偽 codesign: ENT_TS_BODY を出力して ENT_CODESIGN_RC で終わる（-dvvv は stderr に書くので 2>&1 側）。
  run_ts_case() {
    local TS_LABEL="$1" TS_BODY="$2" TS_EXP="$3"; shift 3
    local TS_OUT TS_RC TS_GOT
    TS_OUT=$(env ENT_FIXTURE="$TS_BODY" "$@" PATH="$ENT_STUB:$PATH" "$PROD_SHELL" -uc '
      die() { echo "die: $*"; exit 9; }
      OUT_DIR="$1"
      eval "$CLEANUP_SCAFFOLD"
      eval "$PRES_FRAGMENT_SRC"
      signature_timestamp_count /x/Probe.app
      echo "TS_COUNT=$TS_COUNT"
    ' _ "$TMP_ROOT" 2>&1)
    TS_RC=$?
    TS_GOT=$(printf '%s\n' "$TS_OUT" | sed -n 's/^TS_COUNT=//p')
    if [ "$TS_EXP" = die ] && [ "$TS_RC" -eq 9 ]; then
      echo "PASS signature_timestamp_count [$TS_LABEL]: die"
    elif [ "$TS_EXP" != die ] && [ "$TS_RC" -eq 0 ] && [ "$TS_GOT" = "$TS_EXP" ]; then
      echo "PASS signature_timestamp_count [$TS_LABEL]: $TS_EXP"
    else
      echo "FAIL signature_timestamp_count [$TS_LABEL]: process rc=$TS_RC count=$TS_GOT 期待=$TS_EXP"
      printf '%s\n' "$TS_OUT" | sed 's/^/     | /'
      FAILED=$((FAILED + 1))
    fi
    if ls "$TMP_ROOT"/.ts-*.txt >/dev/null 2>&1; then
      echo "FAIL signature_timestamp_count [$TS_LABEL]: .ts-*.txt が残った"
      rm -f "$TMP_ROOT"/.ts-*.txt
      FAILED=$((FAILED + 1))
    fi
  }
  ENT_TS_ONE="$TMP_ROOT/ts-one.txt"
  printf '%s\n' 'Identifier=x' 'Timestamp=Oct 4, 2026 at 12:00:00' > "$ENT_TS_ONE"
  ENT_TS_NONE="$TMP_ROOT/ts-none.txt"
  printf '%s\n' 'Identifier=x' 'Signature=adhoc' > "$ENT_TS_NONE"
  run_ts_case "Timestamp= が 1 行 → 1" "$ENT_TS_ONE" 1
  run_ts_case "Timestamp= が無い（本当に 0 件）→ 0" "$ENT_TS_NONE" 0
  run_ts_case "codesign が出力して exit 1 → die（0 件に倒さない）" "$ENT_TS_NONE" die ENT_CODESIGN_RC=1
  run_ts_case "codesign が Timestamp= を出して exit 1 → die" "$ENT_TS_ONE" die ENT_CODESIGN_RC=1
  ENT_GREPC_RC=2 run_ts_case "grep -c が rc 2 → die" "$ENT_TS_ONE" die

  # ── WP21: bundle_has_ent_key（`codesign … | grep -q` の置き換え）─────────────────
  #   0=在る / 1=無い / codesign の失敗・空の出力・grep の失敗は die（rc 9）。
  #   「無い」を主張する経路なので、producer の失敗を「無い」に倒さないことが本体。
  run_has_case() {
    local HAS_LABEL="$1" HAS_FIX="$2" HAS_EXP="$3"; shift 3
    local HAS_OUT HAS_RC HAS_GOT=""
    HAS_OUT=$(env ENT_FIXTURE="$HAS_FIX" "$@" PATH="$ENT_STUB:$PATH" "$PROD_SHELL" -uc '
      die() { echo "die: $*"; exit 9; }
      OUT_DIR="$1"
      eval "$CLEANUP_SCAFFOLD"
      eval "$PRES_FRAGMENT_SRC"
      eval "$ENT_FRAGMENT_SRC"
      bundle_has_ent_key /x/Probe.app com.apple.developer.system-extension.install
      echo "HAS=$?"
    ' _ "$TMP_ROOT" 2>&1)
    HAS_RC=$?
    HAS_GOT=$(printf '%s\n' "$HAS_OUT" | sed -n 's/^HAS=//p')
    if [ "$HAS_EXP" = die ] && [ "$HAS_RC" -eq 9 ]; then
      echo "PASS bundle_has_ent_key [$HAS_LABEL]: die"
    elif [ "$HAS_EXP" != die ] && [ "$HAS_RC" -eq 0 ] && [ "$HAS_GOT" = "$HAS_EXP" ]; then
      echo "PASS bundle_has_ent_key [$HAS_LABEL]: rc=$HAS_EXP"
    else
      echo "FAIL bundle_has_ent_key [$HAS_LABEL]: process rc=$HAS_RC result=$HAS_GOT 期待=$HAS_EXP"
      printf '%s\n' "$HAS_OUT" | sed 's/^/     | /'
      FAILED=$((FAILED + 1))
    fi
    if ls "$TMP_ROOT"/.ent-has-*.plist >/dev/null 2>&1; then
      echo "FAIL bundle_has_ent_key [$HAS_LABEL]: .ent-has-*.plist が残った"
      rm -f "$TMP_ROOT"/.ent-has-*.plist
      FAILED=$((FAILED + 1))
    fi
  }
  ENT_INSTALL="$TMP_ROOT/ent-install.plist"
  printf '%s' "${ENT_HEAD}<key>com.apple.developer.system-extension.install</key><true/>${ENT_TAIL}" > "$ENT_INSTALL"
  run_has_case "キーが在る → 0" "$ENT_INSTALL" 0
  run_has_case "キーが無い → 1" "$ENT_NE_PLAIN" 1
  run_has_case "codesign が出力して exit 1 → die（無いに倒さない）" "$ENT_NE_PLAIN" die ENT_CODESIGN_RC=1
  run_has_case "codesign の出力が空 → die" "$ENT_EMPTY" die
  run_has_case "grep が rc 2 → die" "$ENT_NE_PLAIN" die ENT_GREP_RC=2
fi

# ── WP21: 「無い」判定は producer の失敗を「無い」に倒さない ────────────────────
#   profile preflight（`security cms -D` → system-extension.install の有無）を実ファイルから
#   切り出し、偽 security / 偽 grep で実行する。
#   ★ 以前は `security cms -D … | grep -q` を 2 回呼び、2 回目（extension profile）が
#     失敗（SIGPIPE・keychain エラー）すると grep の rc 1 が「無い（正しい）」の PASS になった。
#     いまは 1 回だけファイルへデコードし、grep の rc（0=在る / 1=無い / それ以外=die）で分ける。
PP_FRAGMENT=$(sed -n '/^[[:space:]]*# BEGIN PROFILE PREFLIGHT$/,/^[[:space:]]*# END PROFILE PREFLIGHT$/p' "$BUILD_APP")
if [ -z "$PP_FRAGMENT" ] || [ -z "$PRES_FRAGMENT" ] || [ -z "$CLEANUP_FRAGMENT" ]; then
  echo "FAIL profile preflight / presence helper / cleanup fragment を build-app.sh から切り出せない（アンカーが変わった可能性）"
  FAILED=$((FAILED + 1))
else
  PP_STUB="$TMP_ROOT/pp-stub"
  mkdir -p "$PP_STUB" || exit 1
  # 偽 security: `security cms -D -i <file>` は <file> をそのまま cat する（= 復号済み profile）。
  # PP_FAIL_FROM=N なら N 回目以降の呼び出しは stdout に書いてから exit 1（途中で死んだ producer）。
  cat > "$PP_STUB/security" <<'PP_SEC_EOF'
#!/bin/bash
n=0
[ -f "$PP_COUNT" ] && n=$(cat "$PP_COUNT")
n=$((n + 1))
echo "$n" > "$PP_COUNT"
if [ -n "${PP_FAIL_FROM:-}" ] && [ "$n" -ge "$PP_FAIL_FROM" ]; then
  echo "partial output networking.networkextension"
  exit 1
fi
cat "$4"
PP_SEC_EOF
  # 偽 grep: PP_GREP_RC が設定されていればその rc（2 = 読めない・正規表現不正）で終わり、
  # 無ければ本物の grep に委ねる（ほかのケースの判定を歪めない）。
  cat > "$PP_STUB/grep" <<'PP_GREP_EOF'
#!/bin/bash
[ -n "${PP_GREP_RC:-}" ] && exit "$PP_GREP_RC"
exec /usr/bin/grep "$@"
PP_GREP_EOF
  chmod +x "$PP_STUB/security" "$PP_STUB/grep" || exit 1

  PP_NE_ONLY="$TMP_ROOT/pp-ne-only.txt"
  printf '%s\n' '<key>com.apple.developer.networking.networkextension</key>' > "$PP_NE_ONLY"
  PP_NE_INSTALL="$TMP_ROOT/pp-ne-install.txt"
  printf '%s\n' '<key>com.apple.developer.networking.networkextension</key>' \
    '<key>com.apple.developer.system-extension.install</key>' > "$PP_NE_INSTALL"
  export PP_FRAGMENT_SRC="$PP_FRAGMENT"

  # run_pp_case <label> <expected-rc> <expected-FAILED> <expected-security-calls|-> <app-profile> <tunnel-profile> <packaging> <env...>
  #   rc=9 は die。security calls は偽 security が呼ばれた回数（"-" なら見ない）。
  #   die / 正常終了のどちらでも EXIT trap（本物の cleanup_m1_record）が走り、
  #   $OUT_DIR に `.pp-*` が残らないことも毎回確かめる。
  run_pp_case() {
    local PP_LABEL="$1" PP_EXP_RC="$2" PP_EXP_FAILED="$3" PP_EXP_CALLS="$4" PP_APP="$5" PP_TUN="$6" PP_PKG="$7"; shift 7
    local PP_OUT_DIR="$TMP_ROOT/pp-out-$$-$RANDOM"
    mkdir -p "$PP_OUT_DIR" || exit 1
    local PP_COUNT_FILE="$TMP_ROOT/pp-count-$RANDOM"
    local PP_OUT PP_RC PP_GOT PP_CALLS=0 PP_LEFT PP_BAD=""
    PP_OUT=$(env PP_COUNT="$PP_COUNT_FILE" "$@" PATH="$PP_STUB:$PATH" "$PROD_SHELL" -uc '
      FAILED=0
      ok()  { echo "  PASS $*"; }
      bad() { echo "  FAIL $*"; FAILED=$((FAILED+1)); }
      die() { echo "die: $*"; exit 9; }
      OUT_DIR="$1"; APP_PROFILE="$2"; TUNNEL_PROFILE="$3"; PACKAGING="$4"
      eval "$CLEANUP_SCAFFOLD"
      eval "$PRES_FRAGMENT_SRC"
      eval "$PP_FRAGMENT_SRC"
      echo "FAILED=$FAILED"
    ' _ "$PP_OUT_DIR" "$PP_APP" "$PP_TUN" "$PP_PKG" 2>&1)
    PP_RC=$?
    PP_GOT=$(printf '%s\n' "$PP_OUT" | sed -n 's/^FAILED=//p')
    [ -f "$PP_COUNT_FILE" ] && PP_CALLS=$(cat "$PP_COUNT_FILE")
    PP_LEFT=$(ls -A "$PP_OUT_DIR" | tr '\n' ' ')
    if [ "$PP_RC" -ne "$PP_EXP_RC" ]; then
      PP_BAD="rc=$PP_RC expected=$PP_EXP_RC"
    elif [ "$PP_EXP_RC" -eq 0 ] && [ "$PP_GOT" != "$PP_EXP_FAILED" ]; then
      PP_BAD="FAILED=$PP_GOT expected=$PP_EXP_FAILED"
    elif [ "$PP_EXP_CALLS" != "-" ] && [ "$PP_CALLS" != "$PP_EXP_CALLS" ]; then
      PP_BAD="security が $PP_CALLS 回呼ばれた（期待 $PP_EXP_CALLS = profile ごとに 1 回だけデコード）"
    elif [ -n "${PP_WANT_MSG:-}" ] && ! printf '%s\n' "$PP_OUT" | grep -qF "$PP_WANT_MSG"; then
      PP_BAD="die の理由が違う（期待文言 '$PP_WANT_MSG'）"
    elif [ -n "$PP_LEFT" ]; then
      PP_BAD="一時ファイルが残った: $PP_LEFT"
    fi
    if [ -z "$PP_BAD" ]; then
      echo "PASS profile preflight [$PP_LABEL]"
    else
      echo "FAIL profile preflight [$PP_LABEL]: $PP_BAD"
      printf '%s\n' "$PP_OUT" | sed 's/^/     | /'
      FAILED=$((FAILED + 1))
    fi
    rm -rf "$PP_OUT_DIR" "$PP_COUNT_FILE"
  }

  # 陽性対照: 正しい形（sysex: app は install あり / extension は無し）→ 全 PASS、decode は 2 回。
  run_pp_case "sysex 正しい形（app に install・ext に無し）" 0 0 2 "$PP_NE_INSTALL" "$PP_NE_ONLY" sysex
  run_pp_case "sysex: app に install が無ければ FAIL" 0 1 2 "$PP_NE_ONLY" "$PP_NE_ONLY" sysex
  run_pp_case "sysex: extension に install が在れば FAIL" 0 1 2 "$PP_NE_INSTALL" "$PP_NE_INSTALL" sysex
  run_pp_case "appex: app 側の install は preflight で見ない（ext に無ければ PASS）" 0 0 2 "$PP_NE_INSTALL" "$PP_NE_ONLY" appex
  run_pp_case "networkextension が無い profile は die" 9 0 - "$PP_NE_INSTALL" /dev/null sysex
  # 途中で死んだ producer: 1 回目から失敗（stdout に書いて exit 1）→ die（PASS に倒さない）。
  run_pp_case "security が stdout に書いて exit 1 → die" 9 0 - "$PP_NE_INSTALL" "$PP_NE_ONLY" sysex PP_FAIL_FROM=1
  # ★ 赤→緑の本体: 3 回目以降の呼び出しだけ失敗する producer。旧実装は install の有無を
  #   別呼び出し（3・4 回目）で調べていたので、4 回目の失敗が「ext に無い（正しい）」の PASS になった。
  #   新実装は profile ごとに 1 回しかデコードしない（= 2 回で足りる）ので、3 回目は存在しない。
  run_pp_case "decode は profile ごとに 1 回だけ（3 回目以降の失敗が判定に混ざらない）" 0 0 2 "$PP_NE_INSTALL" "$PP_NE_ONLY" sysex PP_FAIL_FROM=3
  # grep 自体の失敗（rc 2）は「無い」ではなく die。
  PP_WANT_MSG="grep が判定できなかった"
  run_pp_case "grep が rc 2 → die（無いに倒さない）" 9 0 - "$PP_NE_INSTALL" "$PP_NE_ONLY" sysex PP_GREP_RC=2
  PP_WANT_MSG=""
fi

[ "$FAILED" -eq 0 ] || { echo "build-app.sh shell tests: $FAILED 件失敗"; exit 1; }
echo "build-app.sh shell tests passed"
exit 0
