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

# SMAppService.agent(plistName:) uses the embedded LaunchAgent basename as its
# lookup key. The source fixture intentionally remains LaunchAgent.plist, so
# exercise the packaging contract at the script level: copy to the canonical
# name, never derive the destination from basename, and reject the old output.
CANONICAL_AGENT_LAUNCH_PLIST_NAME="com.ratrun.sstpclient.credential-agent.plist"
if grep -qF "AGENT_LAUNCH_PLIST_NAME=\"$CANONICAL_AGENT_LAUNCH_PLIST_NAME\"" "$BUILD_APP" \
   && grep -qF 'AGENT_LAUNCH_PLIST="$APP/Contents/Library/LaunchAgents/$AGENT_LAUNCH_PLIST_NAME"' "$BUILD_APP" \
   && grep -qF 'cp "$AGENT_LAUNCH_PLIST_SRC" "$AGENT_LAUNCH_PLIST"' "$BUILD_APP" \
   && grep -qF 'legacy LaunchAgent.plist basename is not bundled' "$BUILD_APP" \
   && ! grep -qF 'Contents/Library/LaunchAgents/$(basename "$AGENT_LAUNCH_PLIST_SRC")' "$BUILD_APP" \
   && ! grep -qF 'cp "$AGENT_LAUNCH_PLIST_SRC" "$APP/Contents/Library/LaunchAgents/LaunchAgent.plist"' "$BUILD_APP"; then
  echo "PASS credential-agent LaunchAgent: canonical basename is copied and legacy basename is rejected"
else
  echo "FAIL credential-agent LaunchAgent: basename/packaging contract drifted"
  grep -nE 'AGENT_LAUNCH_PLIST|LaunchAgent\.plist' "$BUILD_APP" | sed 's/^/     | /'
  exit 1
fi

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
printf '%s\n' 'stub swift build'
exit 0
STUB
chmod +x "$STUB_DIR/swift" || exit 1
cat > "$STUB_DIR/tee" <<'TEE_STUB'
#!/bin/bash
parent=$(dirname "$1")
if [ -d "$parent" ]; then
  printf '%s\n' ready > "$TEE_PARENT_CHECK"
else
  printf '%s\n' missing > "$TEE_PARENT_CHECK"
fi
exec /usr/bin/tee "$@"
TEE_STUB
chmod +x "$STUB_DIR/tee" || exit 1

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

# Credential Agent の profile entitlement は macOS の prefixed key を正と
# する。build-app.sh の実関数を切り出し、成功値だけでなく wrong/missing
# を実行して fail-closed を観測する。legacy key は明示 opt-in のときだけ
# 通ることも固定する。
PROFILE_VALIDATOR="$TMP_ROOT/profile-validator.sh"
sed -n '/^validate_agent_profile_identifier()/,/^}/p' "$BUILD_APP" > "$PROFILE_VALIDATOR"
PROFILE_VALIDATOR_LINES=$(grep -c . "$PROFILE_VALIDATOR" | tr -d ' ')
if [ "$PROFILE_VALIDATOR_LINES" -lt 15 ]; then
  echo "FAIL build-app.sh から Credential Agent profile validator を切り出せない"
  FAILED=$((FAILED + 1))
else
  echo "PASS Credential Agent profile validator を実コードから切り出した"
fi

write_profile_fixture() {
  local path="$1" key="$2" value="$3"
  cat > "$path" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Entitlements</key><dict>
<key>${key}</key><string>${value}</string>
</dict></dict></plist>
PLIST
}

run_profile_validator() {
  local allow="$1" fixture="$2"
  env SSTP_ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER="$allow" \
    "$PROD_SHELL" -c '
      set -uo pipefail
      AGENT_PROFILE_IDENTIFIER_KEY="com.apple.application-identifier"
      AGENT_PROFILE_LEGACY_IDENTIFIER_KEY="application-identifier"
      AGENT_PROFILE_IDENTIFIER_PLUTIL_PATH="Entitlements.com\.apple\.application-identifier"
      AGENT_PROFILE_LEGACY_IDENTIFIER_PLUTIL_PATH="Entitlements.application-identifier"
      ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER="${SSTP_ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER:-0}"
      . "$1"
      validate_agent_profile_identifier "$2" "2U5G544JTD.com.ratrun.sstpclient.credential-agent"
    ' _ "$PROFILE_VALIDATOR" "$fixture" >/dev/null 2>&1
}

MAC_PROFILE="$TMP_ROOT/agent-mac.plist"
write_profile_fixture "$MAC_PROFILE" "com.apple.application-identifier" \
  "2U5G544JTD.com.ratrun.sstpclient.credential-agent"
if run_profile_validator 0 "$MAC_PROFILE"; then
  echo "PASS agent profile: exact macOS application identifier passes"
else
  echo "FAIL agent profile: exact macOS application identifier rejected"
  FAILED=$((FAILED + 1))
fi

WRONG_PROFILE="$TMP_ROOT/agent-wrong.plist"
write_profile_fixture "$WRONG_PROFILE" "com.apple.application-identifier" \
  "2U5G544JTD.com.ratrun.sstpclient.other"
if ! run_profile_validator 0 "$WRONG_PROFILE"; then
  echo "PASS agent profile: wrong macOS application identifier fails closed"
else
  echo "FAIL agent profile: wrong macOS application identifier passed"
  FAILED=$((FAILED + 1))
fi

MISSING_PROFILE="$TMP_ROOT/agent-missing.plist"
write_profile_fixture "$MISSING_PROFILE" "keychain-access-groups" \
  "2U5G544JTD.com.ratrun.sstpclient"
if ! run_profile_validator 0 "$MISSING_PROFILE"; then
  echo "PASS agent profile: missing application identifier fails closed"
else
  echo "FAIL agent profile: missing application identifier passed"
  FAILED=$((FAILED + 1))
fi

LEGACY_PROFILE="$TMP_ROOT/agent-legacy.plist"
write_profile_fixture "$LEGACY_PROFILE" "application-identifier" \
  "2U5G544JTD.com.ratrun.sstpclient.credential-agent"
if ! run_profile_validator 0 "$LEGACY_PROFILE" \
   && run_profile_validator 1 "$LEGACY_PROFILE"; then
  echo "PASS agent profile: legacy spelling requires explicit fallback"
else
  echo "FAIL agent profile: legacy spelling was not explicitly controlled"
  FAILED=$((FAILED + 1))
fi

# Exercise the exact post-signing broker entitlement validators from the
# production script against typed plist fixtures.  A codesign stub emits each
# fixture as if it were the signed entitlement payload; this keeps the test
# local while proving wrong types, missing values, wildcard values, and extra
# grants fail closed.
BROKER_VALIDATORS="$TMP_ROOT/broker-validators.sh"
sed -n '/^verify_signed_entitlement_bool()/,/^}/p' "$BUILD_APP" > "$BROKER_VALIDATORS"
sed -n '/^verify_signed_entitlement_array_exact()/,/^}/p' "$BUILD_APP" >> "$BROKER_VALIDATORS"
cat > "$STUB_DIR/codesign" <<'CODESIGN_STUB'
#!/bin/bash
cat "$CODESIGN_FIXTURE"
CODESIGN_STUB
chmod +x "$STUB_DIR/codesign" || exit 1

write_broker_signed_fixture() {
  local path="$1" sandbox="$2" mach_body="$3"
  cat > "$path" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key>${sandbox}
<key>com.apple.security.temporary-exception.mach-register.global-name</key>${mach_body}
</dict></plist>
PLIST
}

run_broker_validators() {
  local fixture="$1"
  mkdir -p "$TMP_ROOT/validator-out" || return 1
  CODESIGN_FIXTURE="$fixture" PATH="$STUB_DIR:$PATH" "$PROD_SHELL" -c '
    set -uo pipefail
    OUT_DIR="$1"
    FAILED=0
    ok() { :; }
    bad() { FAILED=$((FAILED + 1)); }
    . "$2"
    verify_signed_entitlement_bool /tmp/broker "broker" "com.apple.security.app-sandbox" "true"
    verify_signed_entitlement_array_exact /tmp/broker "broker" \
      "com.apple.security.temporary-exception.mach-register.global-name" \
      "2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc"
    [ "$FAILED" -eq 0 ]
  ' _ "$TMP_ROOT/validator-out" "$BROKER_VALIDATORS" >/dev/null 2>&1
}

VALID_BROKER="$TMP_ROOT/broker-valid.plist"
write_broker_signed_fixture "$VALID_BROKER" '<true/>' \
  '<array><string>2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc</string></array>'
if run_broker_validators "$VALID_BROKER"; then
  echo "PASS broker entitlement validators: valid sandbox and exact Mach grant pass"
else
  echo "FAIL broker entitlement validators: valid fixture rejected"
  FAILED=$((FAILED + 1))
fi

for CASE in false missing stringtrue; do
  case "$CASE" in
    false) SANDBOX='<false/>' ;;
    missing) SANDBOX='' ;;
    stringtrue) SANDBOX='<string>true</string>' ;;
  esac
  FIXTURE="$TMP_ROOT/broker-sandbox-$CASE.plist"
  write_broker_signed_fixture "$FIXTURE" "$SANDBOX" \
    '<array><string>2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc</string></array>'
  if ! run_broker_validators "$FIXTURE"; then
    echo "PASS broker entitlement validators: sandbox $CASE fails closed"
  else
    echo "FAIL broker entitlement validators: sandbox $CASE passed"
    FAILED=$((FAILED + 1))
  fi
done

for CASE in extra-string wildcard extra-bool extra-dict; do
  case "$CASE" in
    extra-string) MACH='<array><string>2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc</string><string>other.service</string></array>' ;;
    wildcard) MACH='<array><string>2U5G544JTD.com.ratrun.sstpclient.*</string></array>' ;;
    extra-bool) MACH='<array><string>2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc</string><true/></array>' ;;
    extra-dict) MACH='<array><string>2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc</string><dict><key>extra</key><true/></dict></array>' ;;
  esac
  FIXTURE="$TMP_ROOT/broker-mach-$CASE.plist"
  write_broker_signed_fixture "$FIXTURE" '<true/>' "$MACH"
  if ! run_broker_validators "$FIXTURE"; then
    echo "PASS broker entitlement validators: Mach grant $CASE fails closed"
  else
    echo "FAIL broker entitlement validators: Mach grant $CASE passed"
    FAILED=$((FAILED + 1))
  fi
done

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
    AGENT_TARGET="SSTPCredentialAgent"
    BROKER_TARGET="SSTPCredentialBroker"
    die() { echo "die: $*" >&2; exit 9; }
    ok()  { :; }
    . "$3"
  ' _ "$PROBES_VALUE" "$TMP_ROOT/scratch" "$FRAGMENT" >/dev/null 2>"$TMP_ROOT/err-$PROBES_VALUE"
  echo $?
}

# ── 出力先 preflight: 新規 SSTP_OUT_DIR でも最初の swift ログを書けること ────
# build-app.sh は後段の build/検査をすべて OUT_DIR 配下へ出す。実際の本体を
# 別出力先で起動し、swift はスタブにして、ビルドログが作られるところまでを
# 観測する。失敗しても後段のバンドル検査へ進めないため、終了コードではなく
# 「新規ディレクトリが tee の呼び出し時点で存在すること」をこの回帰の判定に使う。
NEW_OUT_DIR="$TMP_ROOT/new-out"
NEW_OUT_LOG="$TMP_ROOT/new-out-run.log"
TEE_PARENT_CHECK="$TMP_ROOT/tee-parent-check"
(
  cd "$REPO" && env SSTP_SIGN=adhoc SSTP_ENTITLEMENTS=distribution \
    SSTP_PROBES=0 SSTP_OUT_DIR="$NEW_OUT_DIR" \
    SSTP_SCRATCH_PATH="$TMP_ROOT/new-scratch" \
    SWIFT_STUB_LOG="$TMP_ROOT/new-out-swift.log" \
    TEE_PARENT_CHECK="$TEE_PARENT_CHECK" PATH="$STUB_DIR:$PATH" \
    "$PROD_SHELL" scripts/build-app.sh
) >"$NEW_OUT_LOG" 2>&1
if [ -d "$NEW_OUT_DIR" ] && [ "$(sed -n '1p' "$TEE_PARENT_CHECK" 2>/dev/null)" = "ready" ]; then
  echo "PASS SSTP_OUT_DIR: 新規出力先を作成してから swift build log を tee できる"
else
  echo "FAIL SSTP_OUT_DIR: tee 時点で新規出力先が存在しない"
  sed 's/^/     | /' "$NEW_OUT_LOG"
  FAILED=$((FAILED + 1))
fi

# adhoc は restricted entitlement plist を codesign に渡さないことを、
# build script の実コードの分岐として固定する。Developer ID の分岐は
# entitlements を渡す形を維持し、release gate の弱体化を検出する。
if grep -qF 'if [ "$MODE" = "devid" ]; then' "$BUILD_APP" \
   && grep -qF 'codesign "${SIGN_ARGS[@]}" --entitlements "$entitlements" "$target"' "$BUILD_APP" \
   && grep -qF 'codesign "${SIGN_ARGS[@]}" "$target"' "$BUILD_APP"; then
  echo "PASS signing lanes: devid は full entitlements、adhoc は無付与"
else
  echo "FAIL signing lanes: adhoc/devid の entitlement 分岐を確認できない"
  FAILED=$((FAILED + 1))
fi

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
  if [ "$N" -eq 4 ]; then
    echo "PASS SSTP_PROBES=0: swift build が 4 プロダクト分呼ばれた"
  else
    echo "FAIL SSTP_PROBES=0: swift build の呼び出しが $N 回（期待 3）"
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
  PROBES=0; SCRATCH=/tmp; EXECUTABLE=A; TUNNEL_TARGET=B; AGENT_TARGET=C; BROKER_TARGET=D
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

gate_case() {
  local NAME="$1" EXPECT="$2"; shift 2
  local LOG="$TMP_ROOT/gate-$NAME.log"
  # adhoc などゲート対象外の組み合わせはビルドまで進むので、alarm で切る。
  # 判定に必要な印字はゲート段（ビルドより前）で終わっている。
  # ★ 出力先を退避する。ここを固定のままにすると build-app.sh が
  #   **利用者の build/SSTP Client.app を上書きする**（実測で潰した）。
  ( cd "$GATE_ROOT" && env "$@" SSTP_PROFILE_DIR="$EMPTY_PROFILE_DIR" \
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

# ── Developer ID release handoff pin ────────────────────────────────────────
# The build script only prints the operator runbook. Pin the destructive
# ordering here so a future edit cannot make the pre-staple submission ZIP the
# public artifact, or omit the independent stapler/Gatekeeper checks.
RELEASE_GUIDANCE=$(sed -n '/^elif \[ "\$MODE" = "devid" \]; then$/,/^else$/p' "$BUILD_APP")
if [ -z "$RELEASE_GUIDANCE" ]; then
  echo "FAIL Developer ID guidance: devid branch was not found"
  FAILED=$((FAILED + 1))
else
  for TOKEN in \
    'SUBMISSION_ZIP="$OUT_DIR/SSTPClient-notarization-submission.zip"' \
    'FINAL_ZIP="$OUT_DIR/SSTPClient-final-distribution.zip"' \
    'notarytool submit' \
    'stapler staple' \
    'stapler validate' \
    'spctl --assess --type execute' \
    '配布しない'; do
    if printf '%s\n' "$RELEASE_GUIDANCE" | grep -qF "$TOKEN"; then
      echo "PASS Developer ID guidance: contains $TOKEN"
    else
      echo "FAIL Developer ID guidance: missing $TOKEN"
      FAILED=$((FAILED + 1))
    fi
  done
  SUBMIT_LINE=$(printf '%s\n' "$RELEASE_GUIDANCE" | grep -nF 'notarytool submit' | head -1 | cut -d: -f1)
  STAPLE_LINE=$(printf '%s\n' "$RELEASE_GUIDANCE" | grep -nF 'stapler staple' | head -1 | cut -d: -f1)
  STAPLE_VALIDATE_LINE=$(printf '%s\n' "$RELEASE_GUIDANCE" | grep -nF 'stapler validate' | head -1 | cut -d: -f1)
  GATEKEEPER_LINE=$(printf '%s\n' "$RELEASE_GUIDANCE" | grep -nF 'spctl --assess --type execute' | head -1 | cut -d: -f1)
  FINAL_ZIP_LINE=$(printf '%s\n' "$RELEASE_GUIDANCE" \
    | grep -nF 'ditto -c -k --keepParent' \
    | grep -F 'FINAL_ZIP' | head -1 | cut -d: -f1)
  if [ -n "$SUBMIT_LINE" ] && [ -n "$STAPLE_LINE" ] \
     && [ -n "$STAPLE_VALIDATE_LINE" ] && [ -n "$GATEKEEPER_LINE" ] \
     && [ -n "$FINAL_ZIP_LINE" ] \
     && [ "$SUBMIT_LINE" -lt "$STAPLE_LINE" ] \
     && [ "$STAPLE_LINE" -lt "$STAPLE_VALIDATE_LINE" ] \
     && [ "$STAPLE_VALIDATE_LINE" -lt "$GATEKEEPER_LINE" ] \
     && [ "$GATEKEEPER_LINE" -lt "$FINAL_ZIP_LINE" ]; then
    echo "PASS Developer ID guidance: submit -> staple -> validate -> Gatekeeper -> NEW final ZIP"
  else
    echo "FAIL Developer ID guidance: notarization/stapling/validation/final-ZIP order is unsafe"
    FAILED=$((FAILED + 1))
  fi
  if printf '%s\n' "$RELEASE_GUIDANCE" | grep -qF 'notarytool submit "$FINAL_ZIP"'; then
    echo "FAIL Developer ID guidance: final distribution ZIP is submitted instead of the submission ZIP"
    FAILED=$((FAILED + 1))
  elif printf '%s\n' "$RELEASE_GUIDANCE" | grep -qF '配布するのは' \
       && printf '%s\n' "$RELEASE_GUIDANCE" | grep -qF 'FINAL_ZIP'; then
    echo "PASS Developer ID guidance: only the post-staple final ZIP is marked distributable"
  else
    echo "FAIL Developer ID guidance: distributable archive is not explicitly protected"
    FAILED=$((FAILED + 1))
  fi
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
