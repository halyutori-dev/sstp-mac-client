#!/bin/bash
# build-app.sh — `SSTP Client.app` を組む。NetworkExtension のシステム拡張を同梱する。
#
# 出力: build/SSTP Client.app （build/ は .gitignore 済み）
# scratch: build/swiftpm （`.build` とは別ロック。SSTP_SCRATCH_PATH で上書き可）
#
# 署名モード（SSTP_SIGN で上書き可）:
#   devid  … Developer ID Application で署名し、app/tunnel/agent provisioning profile を埋め込む。
#            **システム拡張を実際に有効化できるのはこちらだけ。**
#   adhoc  … ad-hoc 署名。GUI の見た目確認用。拡張は有効化できない（entitlement が
#            認可されないため）。profile が無い環境でも通る。
#   既定は「Developer ID の署名 ID と app/tunnel/agent profile 3 本が揃っていれば devid、無ければ adhoc」。
#   SSTP_PROBES=1 は検証専用の別出力にし、secure timestamp を付けない。
#
# entitlements の変種（SSTP_ENTITLEMENTS で上書き可）:
#   distribution … `packet-tunnel-provider-systemextension`（Developer ID 配布用。既定）
#   development  … `packet-tunnel-provider`（Apple Development 署名での開発用）
#   ★ この付け替え忘れが「Profile doesn't support Network Extensions」の正体なので、
#     ファイルを 2 本に分け、どちらを使ったかを必ず印字する。
#
# ── シェル規律（このリポジトリで一度破られたので明文化してある）────────────────
#   * `set -uo pipefail`。`set -e` は使わず、**各ステップの exit を自分で読む**。
#   * パイプ・`&& echo`・コマンド置換は exit を握り潰すので、判定に使わない。
#   * 「成果物が実在すること」を直接確認する。空のバンドルで成功を印字しない。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"

SHIPPING_APP_NAME="SSTP Client"
# This is deliberately a purpose-specific switch.  Only the exact value 1
# activates the M1 verification lane; all other values retain the shipping
# behavior and its blocking gate.
M1_LOCAL_VERIFICATION="${SSTP_M1_LOCAL_VERIFICATION:-0}"
case "$M1_LOCAL_VERIFICATION" in
  0|1) ;;
  *) echo "SSTP_M1_LOCAL_VERIFICATION must be 0 or 1 (got '$M1_LOCAL_VERIFICATION')"; exit 1 ;;
esac
APP_NAME="$SHIPPING_APP_NAME"
if [ "$M1_LOCAL_VERIFICATION" = "1" ]; then
  # Never let a verification bundle replace the ordinary shipping artifact.
  APP_NAME="$SHIPPING_APP_NAME (M1 verification)"
fi
EXECUTABLE="SSTPApp"                     # Info.plist の CFBundleExecutable と一致
TUNNEL_TARGET="SSTPTunnel"               # SwiftPM のターゲット名（ドットは使えない）
AGENT_TARGET="SSTPCredentialAgent"       # per-user SMAppService agent
BROKER_TARGET="SSTPCredentialBroker"    # global Gate B SMAppService daemon
TUNNEL_ID="com.ratrun.sstpclient.tunnel" # bundle ID。**実行ファイル名もこれと同一**
APP_ID="com.ratrun.sstpclient"
AGENT_ID="com.ratrun.sstpclient.credential-agent"
BROKER_ID="com.ratrun.sstpclient.credential-broker"
TEAM="2U5G544JTD"
AGENT_APPLICATION_IDENTIFIER="$TEAM.$AGENT_ID"
# Developer ID provisioning profiles on macOS use the prefixed entitlement
# name.  The iOS spelling is retained only behind an explicit local opt-in so
# a malformed or unexpectedly-shaped profile cannot silently pass validation.
AGENT_PROFILE_IDENTIFIER_KEY="com.apple.application-identifier"
AGENT_PROFILE_LEGACY_IDENTIFIER_KEY="application-identifier"
# plutil key paths treat dots as separators, so the macOS entitlement's dots
# must be escaped when extracting it from a profile plist.
AGENT_PROFILE_IDENTIFIER_PLUTIL_PATH='Entitlements.com\.apple\.application-identifier'
AGENT_PROFILE_LEGACY_IDENTIFIER_PLUTIL_PATH='Entitlements.application-identifier'
ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER="${SSTP_ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER:-0}"

# ★ 出力先。`SSTP_OUT_DIR` で退避できる（実測で踏んだ、2026-08-31）。
#   テストが build-app.sh を実走させる際にここが固定だと、**利用者の署名済み
#   成果物を上書きする**。実際に scripts/test-build-app-shell.sh の
#   ゲート範囲テストが build/SSTP Client.app を ad-hoc 署名版で潰した。
#   検証が本番の成果物を汚してはならない。
OUT_DIR="${SSTP_OUT_DIR:-$REPO/build}"
PROBES="${SSTP_PROBES:-0}"
case "$PROBES" in
  0|1) ;;
  *) echo "SSTP_PROBES must be 0 or 1 (got '$PROBES')"; exit 1 ;;
esac
if [ "$PROBES" = "1" ]; then
  APP="$OUT_DIR/$APP_NAME (probes).app"
else
  APP="$OUT_DIR/$APP_NAME.app"
fi
echo "  output app        : $APP"
SCRATCH="${SSTP_SCRATCH_PATH:-$OUT_DIR/swiftpm}"
SYSEX_DIR="$APP/Contents/Library/SystemExtensions"
SYSEX="$SYSEX_DIR/$TUNNEL_ID.systemextension"

APP_PLIST_SRC="$REPO/Resources/SSTPApp/Info.plist"
TUNNEL_PLIST_SRC="$REPO/Resources/SSTPTunnel/Info.plist"
AGENT_PLIST_SRC="$REPO/Resources/SSTPCredentialAgent/Info.plist"
AGENT_LAUNCH_PLIST_SRC="$REPO/Resources/SSTPCredentialAgent/LaunchAgent.plist"
BROKER_PLIST_SRC="$REPO/Resources/SSTPCredentialBroker/Info.plist"
BROKER_LAUNCH_PLIST_SRC="$REPO/Resources/SSTPCredentialBroker/LaunchDaemon.plist"
# SMAppService.agent(plistName:) resolves the embedded LaunchAgent by this
# basename. The checked-in source asset may keep its historical name, but the
# bundle must contain the canonical service name.
AGENT_LAUNCH_PLIST_NAME="com.ratrun.sstpclient.credential-agent.plist"
BROKER_LAUNCH_PLIST_NAME="com.ratrun.sstpclient.credential-broker.plist"
BROKER_ENT="$REPO/Resources/SSTPCredentialBroker/broker.entitlements"
AGENT_ENT="$REPO/Resources/SSTPCredentialAgent/agent.entitlements"
PROFILE_DIR="${SSTP_PROFILE_DIR:-$REPO/tmp}"
APP_PROFILE="$PROFILE_DIR/SSTPClient_DevID.provisionprofile"
TUNNEL_PROFILE="$PROFILE_DIR/SSTPClient_Tunnel_DevID.provisionprofile"
AGENT_PROFILE="$PROFILE_DIR/SSTPClient_CredentialAgent_DevID.provisionprofile"
# Deliberately not environment-overridable: a release must be judged by the
# checked-in record, not by a caller-supplied "resolved" fixture.
SECURITY_MEASUREMENTS="$REPO/docs/security-measurements.md"
RELEASE_SECURITY_GATE="$REPO/scripts/release-security-gate.sh"

M1_OVERRIDE_ACTIVE=0
M1_OVERRIDE_MARKER="$OUT_DIR/M1-OVERRIDE-DO-NOT-DISTRIBUTE"
M1_GLOBAL_LOCK="$REPO/build/M1-LOCAL-VERIFICATION-ACTIVE-DO-NOT-DISTRIBUTE"
M1_TRANSIENT_MUTEX="$REPO/build/.sstp-distributable-build-mutex"
M1_MARKER_NAME="M1-OVERRIDE-DO-NOT-DISTRIBUTE"
M1_BUNDLE_MARKER="$APP/Contents/Resources/$M1_MARKER_NAME.txt"
M1_TRANSIENT_MUTEX_HELD=0
M1_BUILD_TIME="$(date '+%Y-%m-%d %H:%M:%S %Z')"
M1_GATE_RECORD_LINES="$OUT_DIR/.m1-gate-record-lines.$$"
M1_GATE_OUTPUT="$OUT_DIR/.m1-release-gate-output.$$"
M1_HASH_BEFORE_FILE="$OUT_DIR/.m1-record-hash-before.$$"
M1_HASH_AFTER_FILE="$OUT_DIR/.m1-record-hash-after.$$"
M1_TRACKED_DIFF_FILE="${TMPDIR:-/tmp}/sstp-m1-tracked-diff.$$"
cleanup_m1_record() {
  rm -f "$M1_GATE_RECORD_LINES" "$M1_GATE_OUTPUT" \
    "$M1_HASH_BEFORE_FILE" "$M1_HASH_AFTER_FILE" "$M1_TRACKED_DIFF_FILE"
  if [ "$M1_TRANSIENT_MUTEX_HELD" = "1" ]; then
    rmdir "$M1_TRANSIENT_MUTEX" >/dev/null 2>&1
    M1_TRANSIENT_MUTEX_HELD=0
  fi
}
trap cleanup_m1_record EXIT

VARIANT="${SSTP_ENTITLEMENTS:-distribution}"
case "$VARIANT" in
  distribution) APP_ENT="$REPO/Resources/SSTPApp/app.entitlements"
                TUNNEL_ENT="$REPO/Resources/SSTPTunnel/tunnel.entitlements" ;;
  development)  APP_ENT="$REPO/Resources/SSTPApp/app-development.entitlements"
                TUNNEL_ENT="$REPO/Resources/SSTPTunnel/tunnel-development.entitlements" ;;
  *) echo "SSTP_ENTITLEMENTS must be 'distribution' or 'development' (got '$VARIANT')"; exit 1 ;;
esac

FAILED=0
step() { echo; echo "==> $*"; }
ok()   { echo "  PASS $*"; }
bad()  { echo "  FAIL $*"; FAILED=$((FAILED+1)); }
die()  { echo; echo "BUILD FAILED: $*"; exit 1; }

case "$ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER" in
  0|1) ;;
  *) die "SSTP_ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER must be 0 or 1 (got '$ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER')" ;;
esac

# Validate a decoded Credential Agent provisioning profile.  The macOS key is
# authoritative; the legacy/iOS spelling is considered only when the caller
# explicitly enables SSTP_ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER=1, and only if
# the macOS key is absent.  A present-but-empty or wrong macOS value therefore
# cannot be rescued by the fallback.
validate_agent_profile_identifier() {
  local profile_plist="$1" expected="$2" actual
  if actual=$(plutil -extract "$AGENT_PROFILE_IDENTIFIER_PLUTIL_PATH" raw \
      -o - "$profile_plist" 2>/dev/null); then
    [ "$actual" = "$expected" ] || {
      echo "credential agent profile Entitlements.${AGENT_PROFILE_IDENTIFIER_KEY} が '$actual'（期待 ${expected}）" >&2
      return 1
    }
    return 0
  fi
  if [ "$ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER" = "1" ] \
     && actual=$(plutil -extract "$AGENT_PROFILE_LEGACY_IDENTIFIER_PLUTIL_PATH" raw \
       -o - "$profile_plist" 2>/dev/null); then
    [ "$actual" = "$expected" ] || {
      echo "credential agent profile Entitlements.${AGENT_PROFILE_LEGACY_IDENTIFIER_KEY}（明示 fallback）が '$actual'（期待 ${expected}）" >&2
      return 1
    }
    return 0
  fi
  echo "credential agent profile に Entitlements.${AGENT_PROFILE_IDENTIFIER_KEY} が無い" >&2
  return 1
}

# Every later diagnostic and build log is written below OUT_DIR.  Create the
# caller-selected directory before the first such write, including adhoc and
# probe builds which do not enter the release-gate branch.
mkdir -p "$OUT_DIR"
[ $? -eq 0 ] && [ -d "$OUT_DIR" ] \
  || die "出力先を作成できない: $OUT_DIR"

# ─────────────────────────────────────────────────────────────────────────
step "署名モードの決定"
IDENTITY="Developer ID Application: RYOSUKE KATO ($TEAM)"
HAVE_ID=0
security find-identity -v -p codesigning 2>/dev/null | grep -qF "$IDENTITY"
[ $? -eq 0 ] && HAVE_ID=1
HAVE_PROFILES=0
if [ -f "$APP_PROFILE" ] && [ -f "$TUNNEL_PROFILE" ] && [ -f "$AGENT_PROFILE" ]; then HAVE_PROFILES=1; fi

# Do not silently downgrade a machine that already has a signing identity and
# app/tunnel profiles just because the Agent profile was omitted. An explicit
# SSTP_SIGN=adhoc remains available for local, non-distributable work.
if [ -z "${SSTP_SIGN:-}" ] && [ "$HAVE_ID" = "1" ] \
   && [ -f "$APP_PROFILE" ] && [ -f "$TUNNEL_PROFILE" ] \
   && [ ! -f "$AGENT_PROFILE" ]; then
  die "Developer ID の app/tunnel profile はあるが Credential Agent profile が無い。明示 SSTP_SIGN=adhoc 以外は downgrade しない"
fi

if [ -n "${SSTP_SIGN:-}" ]; then
  MODE="$SSTP_SIGN"
elif [ "$HAVE_ID" = "1" ] && [ "$HAVE_PROFILES" = "1" ]; then
  MODE="devid"
else
  MODE="adhoc"
fi
echo "  署名 ID あり     : $HAVE_ID"
echo "  profile 3 本あり : $HAVE_PROFILES  ($PROFILE_DIR)"
echo "  → モード         : $MODE"
echo "  entitlements     : $VARIANT"
echo "    app    : $(basename "$APP_ENT")"
echo "    tunnel : $(basename "$TUNNEL_ENT")"

# ★ secure timestamp の実効値をここで決める（署名段より前）。出荷ゲートの対象判定に
#   使うため。同じ規則を 2 箇所に書くとドリフトするので、変数を後段と共有する。
#   probe ビルドは配布不能でなければならないので timestamp を強制的に外す。
TIMESTAMP_MODE="${SSTP_TIMESTAMP:-on}"
if [ "$PROBES" = "1" ]; then
  if [ "${SSTP_TIMESTAMP:-}" != "off" ] && [ "$MODE" = "devid" ]; then
    echo "  ⚠️  SSTP_PROBES=1 forces SSTP_TIMESTAMP=off (probe artifacts are not distributable)."
  fi
  TIMESTAMP_MODE="off"
fi

M1_BUNDLE_VERSION=$(plutil -extract CFBundleVersion raw -o - "$TUNNEL_PLIST_SRC" 2>/dev/null)
[ -n "$M1_BUNDLE_VERSION" ] || M1_BUNDLE_VERSION="unavailable"
M1_GIT_COMMIT=$(git -C "$REPO" rev-parse HEAD 2>/dev/null)
[ -n "$M1_GIT_COMMIT" ] || M1_GIT_COMMIT="unavailable"
M1_GIT_DIRTY="unknown"
git -C "$REPO" diff --quiet HEAD -- . >/dev/null 2>&1
GIT_DIRTY_RC=$?
if [ "$GIT_DIRTY_RC" -eq 0 ]; then
  M1_GIT_DIRTY="no"
elif [ "$GIT_DIRTY_RC" -eq 1 ]; then
  M1_GIT_DIRTY="yes"
fi
M1_TRACKED_DIFF_HASH="unavailable"
git -C "$REPO" diff HEAD -- . > "$M1_TRACKED_DIFF_FILE" 2>/dev/null
GIT_DIFF_RC=$?
if [ "$GIT_DIFF_RC" -eq 0 ]; then
  M1_TRACKED_DIFF_HASH=$(shasum -a 256 "$M1_TRACKED_DIFF_FILE" 2>/dev/null)
  HASH_RC=$?
  if [ "$HASH_RC" -eq 0 ]; then
    M1_TRACKED_DIFF_HASH="${M1_TRACKED_DIFF_HASH%% *}"
  else
    M1_TRACKED_DIFF_HASH="unavailable"
  fi
fi

# Write a durable audit marker without changing the measurement record.  The
# record lines are copied immediately after the gate runs and are kept byte
# for byte (including indentation) for later review.
write_m1_marker() {
  local DEST="$1"
  local TMP=""
  # Do not follow or silently replace an unexpected marker target.  A regular
  # existing marker is intentionally replaceable on a new verification run;
  # symlinks and other non-regular objects are an abort condition.
  if [ -L "$DEST" ] || { [ -e "$DEST" ] && [ ! -f "$DEST" ]; }; then
    return 1
  fi
  TMP=$(mktemp "${DEST}.tmp.XXXXXX" 2>/dev/null)
  local TMP_RC=$?
  [ "$TMP_RC" -eq 0 ] || return 1
  [ -f "$TMP" ] && [ ! -L "$TMP" ] || { rm -f "$TMP"; return 1; }
  {
    printf '%s\n' 'この成果物は M1 未解決のまま検証目的で作られた。配布してはならない。'
    printf '%s\n' 'DO NOT DISTRIBUTE — M1 local verification artifact'
    printf 'built-at: %s\n' "$M1_BUILD_TIME"
    printf 'gate-exit: %s\n' "$M1_GATE_RC"
    printf 'artifact: %s\n' "$APP"
    printf 'configuration: sign=%s entitlements=%s probes=%s timestamp=%s\n' \
      "$MODE" "$VARIANT" "$PROBES" "$TIMESTAMP_MODE"
    printf 'bundle-version: %s\n' "$M1_BUNDLE_VERSION"
    printf 'git-commit: %s\n' "$M1_GIT_COMMIT"
    printf 'git-dirty: %s\n' "$M1_GIT_DIRTY"
    printf 'tracked-diff-sha256: %s\n' "$M1_TRACKED_DIFF_HASH"
    printf 'measurement-record-sha256-before-gate: %s\n' "$M1_RECORD_HASH_BEFORE"
    printf 'measurement-record-sha256-after-gate: %s\n' "$M1_RECORD_HASH_AFTER_GATE"
    printf '%s\n' '--- gate stdout+stderr ---'
    cat "$M1_GATE_OUTPUT"
    printf '%s\n' '--- 記録の判定行（このビルド時点）---'
    cat "$M1_GATE_RECORD_LINES"
  } > "$TMP"
  local WRITE_RC=$?
  [ "$WRITE_RC" -eq 0 ] || { rm -f "$TMP"; return "$WRITE_RC"; }
  mv -f "$TMP" "$DEST"
  local MOVE_RC=$?
  [ "$MOVE_RC" -eq 0 ] || { rm -f "$TMP"; return "$MOVE_RC"; }
  if [ ! -s "$DEST" ]; then
    rm -f "$DEST"
    return 1
  fi
  return 0
}

create_m1_global_lock() {
  # The global lock is deliberately independent of SSTP_OUT_DIR.  A shipping
  # build using another output directory must still see it.
  if [ -L "$REPO/build" ] || { [ -e "$REPO/build" ] && [ ! -d "$REPO/build" ]; }; then
    return 1
  fi
  mkdir -p "$REPO/build" || return 1
  if [ -e "$M1_GLOBAL_LOCK" ] || [ -L "$M1_GLOBAL_LOCK" ]; then
    return 1
  fi
  mkdir "$M1_GLOBAL_LOCK" || return 1
  write_m1_marker "$M1_GLOBAL_LOCK/LOCK"
  local LOCK_RC=$?
  [ "$LOCK_RC" -eq 0 ] || return "$LOCK_RC"
  return 0
}

acquire_m1_transient_mutex() {
  if [ -L "$REPO/build" ] || { [ -e "$REPO/build" ] && [ ! -d "$REPO/build" ]; }; then
    return 1
  fi
  mkdir -p "$REPO/build" || return 1
  mkdir "$M1_TRANSIENT_MUTEX"
  local MUTEX_RC=$?
  if [ "$MUTEX_RC" -ne 0 ]; then
    echo "  ⚠️⚠️  別の配布可能ビルドが実行中、または stale mutex が残っています: $M1_TRANSIENT_MUTEX"
    echo "      fail closed。実行中でないことを確認してから、明示的に mutex directory を削除してください。"
    echo "      rmdir \"$M1_TRANSIENT_MUTEX\""
    return "$MUTEX_RC"
  fi
  M1_TRANSIENT_MUTEX_HELD=1
  return 0
}

# Install-time ACL behavior remains warning/continue in sstpcred.  This is a
# separate release gate: an unresolved READABLE or INCONCLUSIVE M1 result must
# not become a shipped Developer ID artifact.
#
# ★ 判定は entitlements の変種ではなく「**この成果物が notarize 可能か**」で行う。
#   以前は `VARIANT = distribution` を条件にしていたため、
#   `SSTP_ENTITLEMENTS=development SSTP_SIGN=devid` がゲートを素通りして
#   **Developer ID 署名 + secure timestamp 付き（= notarize 可能）** の成果物を
#   作れる抜け道が残っていた（監査で実測）。配布可能性は変種ではなく
#   「devid 署名 × secure timestamp あり × probe でない」で決まる。
#
#   `SSTP_TIMESTAMP=off` を選んだ場合はゲートを外すが、その成果物は
#   **notarize できない**ことを後段の署名検査が実際に確認する（意図と成果物の一致）。
#   これがローカル検証の逃げ道であり、配布経路にはならない。
DISTRIBUTABLE=0
if [ "$MODE" = "devid" ] && [ "$PROBES" = "0" ] && [ "$TIMESTAMP_MODE" != "off" ]; then
  DISTRIBUTABLE=1
fi
if [ "$M1_LOCAL_VERIFICATION" = "1" ]; then
  [ "$MODE" = "devid" ] || die "SSTP_M1_LOCAL_VERIFICATION=1 は Developer ID 署名でのみ使えます"
  [ "$VARIANT" = "distribution" ] || die "SSTP_M1_LOCAL_VERIFICATION=1 は distribution entitlements でのみ使えます"
  [ "$PROBES" = "0" ] || die "SSTP_M1_LOCAL_VERIFICATION=1 は probe なしでのみ使えます"
  [ "$TIMESTAMP_MODE" = "on" ] || die "SSTP_M1_LOCAL_VERIFICATION=1 は SSTP_TIMESTAMP=on でのみ使えます"
  [ "$DISTRIBUTABLE" = "1" ] || die "SSTP_M1_LOCAL_VERIFICATION=1 の成果物が notarize 可能な構成ではありません"
fi
if [ "$DISTRIBUTABLE" = "1" ]; then
  acquire_m1_transient_mutex
  [ $? -eq 0 ] || die "配布可能ビルドの transient mutex を取得できない: $M1_TRANSIENT_MUTEX"
fi
if [ "$DISTRIBUTABLE" = "1" ]; then
  echo "  release gate: 対象（devid 署名 + secure timestamp + 非 probe = notarize 可能）"
  [ -f "$RELEASE_SECURITY_GATE" ] || die "release security gate が無い: $RELEASE_SECURITY_GATE"
  mkdir -p "$OUT_DIR"
  [ $? -eq 0 ] || die "release security gate の出力先を作成できない: $OUT_DIR"
  shasum -a 256 "$SECURITY_MEASUREMENTS" > "$M1_HASH_BEFORE_FILE"
  HASH_RC=$?
  [ "$HASH_RC" -eq 0 ] || die "測定記録の SHA-256 を計算できない (rc=${HASH_RC})"
  M1_RECORD_HASH_BEFORE=$(sed -E 's/[[:space:]].*$//' "$M1_HASH_BEFORE_FILE" 2>/dev/null)
  [ -n "$M1_RECORD_HASH_BEFORE" ] || die "測定記録の SHA-256 が空（判定不能）"
  bash "$RELEASE_SECURITY_GATE" "$SECURITY_MEASUREMENTS" 2>&1 | tee "$M1_GATE_OUTPUT"
  GATE_STATUS=("${PIPESTATUS[@]}")
  RC="${GATE_STATUS[0]}"
  TEE_RC="${GATE_STATUS[1]}"
  [ "$TEE_RC" -eq 0 ] || die "release security gate の出力を保存できない (tee rc=${TEE_RC})"
  [ -s "$M1_GATE_OUTPUT" ] || die "release security gate の出力が空（判定不能）"
  shasum -a 256 "$SECURITY_MEASUREMENTS" > "$M1_HASH_AFTER_FILE"
  HASH_RC=$?
  [ "$HASH_RC" -eq 0 ] || die "測定記録の SHA-256 再計算に失敗 (rc=${HASH_RC})"
  M1_RECORD_HASH_AFTER_GATE=$(sed -E 's/[[:space:]].*$//' "$M1_HASH_AFTER_FILE" 2>/dev/null)
  [ -n "$M1_RECORD_HASH_AFTER_GATE" ] || die "ゲート後の測定記録 SHA-256 が空（判定不能）"
  [ "$M1_RECORD_HASH_BEFORE" = "$M1_RECORD_HASH_AFTER_GATE" ] \
    || die "測定記録がゲート前後で変化した（変更は禁止）"
  rm -f "$M1_HASH_BEFORE_FILE" "$M1_HASH_AFTER_FILE"
  if [ "$RC" -ne 0 ]; then
    # The gate always runs and prints its result.  This explicit, narrowly
    # named lane is only for local verification of the remediation itself;
    # it never edits VERDICT/RESOLUTION and leaves a durable marker.
    if [ "$RC" -eq 1 ] && [ "$M1_LOCAL_VERIFICATION" = "1" ]; then
      mkdir -p "$OUT_DIR"
      [ $? -eq 0 ] || die "M1 検証印の出力先を作成できない: $OUT_DIR"
      grep -E '^[[:space:]]*(VERDICT|RESOLUTION): ' "$SECURITY_MEASUREMENTS" > "$M1_GATE_RECORD_LINES"
      RECORD_RC=$?
      [ "$RECORD_RC" -eq 0 ] || [ "$RECORD_RC" -eq 1 ] \
        || die "M1 記録の判定行を読み出せない (rc=${RECORD_RC})"
      [ -s "$M1_GATE_RECORD_LINES" ] || die "M1 記録の判定行が空（判定不能）"
      M1_GATE_RC="$RC"
      grep -qF 'release security gate: BLOCKED' "$M1_GATE_OUTPUT"
      [ $? -eq 0 ] || die "release security gate rc=1 だが canonical BLOCKED 判定が出ていない"
      write_m1_marker "$M1_OVERRIDE_MARKER"
      [ $? -eq 0 ] || die "M1 検証印を書けない: $M1_OVERRIDE_MARKER"
      create_m1_global_lock
      [ $? -eq 0 ] || die "M1 検証の global lock を作れない: $M1_GLOBAL_LOCK"
      M1_OVERRIDE_ACTIVE=1
      echo
      echo "  SSTP_M1_LOCAL_VERIFICATION=1 — M1 が未解決のまま続行します。"
      echo "        この成果物は対処の検証専用です。第三者配布・公開・常用インストールは禁止です。"
      echo "        記録には触れていません（VERDICT/RESOLUTION は変更できません）。"
      echo "        印（外側）: $M1_OVERRIDE_MARKER"
      echo "        印（署名対象内）: $M1_BUNDLE_MARKER"
      echo "        global lock: $M1_GLOBAL_LOCK"
    else
      if [ "$RC" -ne 1 ]; then
        die "release security gate が予期しない rc=${RC} で出荷を拒否した"
      fi
      echo
      echo "  ★ 対処を検証するためのビルドなら、検証レーンを使ってください:"
      echo "       SSTP_M1_LOCAL_VERIFICATION=1 <同じコマンド>"
      echo "     （記録には触れません。成果物に配布禁止の印が残ります）"
      echo "     理由: 拡張の挙動は probe ビルドでは測れないため、検証には notarize 可能な版が必要です。"
      die "release security gate が出荷を拒否した（rc=${RC}）"
    fi
  else
    ok "release security gate: M1 の出荷条件を満たした"
    if [ -e "$M1_OVERRIDE_MARKER" ] || [ -L "$M1_OVERRIDE_MARKER" ]; then
      echo
      echo "  ⚠️⚠️  過去の M1 検証ビルドの印が残っています: $M1_OVERRIDE_MARKER"
      echo "      配布版を作る前に、検証成果物を撤去し、この印を意図的に削除してください。"
      echo "      （自動では削除しません。削除後に配布版を作り直してください。）"
      die "M1 検証ビルドの印が残っているため、配布版の作成を拒否した"
    fi
    if [ -e "$M1_GLOBAL_LOCK" ] || [ -L "$M1_GLOBAL_LOCK" ]; then
      echo
      echo "  ⚠️⚠️  M1 検証の global lock が残っています: $M1_GLOBAL_LOCK"
      echo "      別の SSTP_OUT_DIR を指定しても、配布版の作成は許可されません。"
      echo "      実測・記録更新・検証成果物の撤去後にだけ、内容を確認して明示的に削除してください。"
      die "M1 検証の global lock が残っているため、配布版の作成を拒否した"
    fi
  fi
else
  # なぜ対象外かを必ず名指しする（黙ってスキップすると「通った」と読める）。
  if [ "$MODE" != "devid" ]; then
    echo "  release gate: 対象外（署名モードが ${MODE}。Developer ID ではない）"
  elif [ "$PROBES" = "1" ]; then
    echo "  release gate: 対象外（probe ビルドは配布不能な別成果物）"
  else
    echo "  release gate: 対象外（SSTP_TIMESTAMP=off ⇒ notarize 不可。配布経路ではない）"
  fi
fi
if [ "$DISTRIBUTABLE" != "1" ] \
   && { [ -e "$M1_OVERRIDE_MARKER" ] || [ -L "$M1_OVERRIDE_MARKER" ]; }; then
  echo "  ⚠️⚠️  過去の M1 検証ビルドの印が残っています: $M1_OVERRIDE_MARKER"
  echo "      配布版を作る前に、検証成果物を撤去して印を意図的に削除してください。"
fi
PROBE_MARKER="$OUT_DIR/PROBE-BUILD-DO-NOT-DISTRIBUTE"
if [ "$PROBES" = "1" ]; then
  mkdir -p "$OUT_DIR"
  [ $? -eq 0 ] || die "probe marker の出力先を作成できない: $OUT_DIR"
  printf '%s\n' 'SSTP_PROBES=1 — この成果物は検証専用で、配布してはならない。' > "$PROBE_MARKER"
  [ $? -eq 0 ] || die "probe build marker を書けない: $PROBE_MARKER"
  ok "probe marker: $PROBE_MARKER"
elif [ -e "$PROBE_MARKER" ]; then
  echo "  ⚠️  probe marker が残っています: $PROBE_MARKER"
  echo "      probe 版を撤去し、配布版を復帰させたことを確認してください。"
fi

if [ "$MODE" = "devid" ]; then
  [ "$HAVE_ID" = "1" ]       || die "devid を要求されたが署名 ID '$IDENTITY' が無い"
  [ "$HAVE_PROFILES" = "1" ] || die "devid を要求されたが profile が揃っていない ($PROFILE_DIR)"
  # ★ 変種と profile の整合を先に確認する。profile が
  #   `-systemextension` を認可していないのに distribution を使う、の逆もある。
  for P in "$APP_PROFILE" "$TUNNEL_PROFILE"; do
    security cms -D -i "$P" 2>/dev/null > "$OUT_DIR/.pp.tmp"
    [ $? -eq 0 ] || die "profile をデコードできない: $P"
    grep -q "networking.networkextension" "$OUT_DIR/.pp.tmp"
    [ $? -eq 0 ] || die "profile に networkextension entitlement が無い: $(basename "$P")"
    ok "profile に networkextension あり: $(basename "$P")"
  done
  # system-extension.install は **アプリ側の profile にのみ** 在るのが正しい形。
  security cms -D -i "$APP_PROFILE" 2>/dev/null | grep -q "system-extension.install"
  [ $? -eq 0 ] && ok "app profile に system-extension.install あり" \
               || bad "app profile に system-extension.install が無い（App ID の capability 未設定）"
  security cms -D -i "$TUNNEL_PROFILE" 2>/dev/null | grep -q "system-extension.install"
  [ $? -ne 0 ] && ok "tunnel profile に system-extension.install が無い（正しい）" \
               || bad "tunnel profile に system-extension.install が在る（想定外）"
  rm -f "$OUT_DIR/.pp.tmp"
else
  echo
  echo "  ⚠️  adhoc モード: GUI の見た目は確認できるが、**システム拡張は有効化できない**"
  echo "      （entitlement が認可されないため）。拡張を試すには devid が必要。"
fi
[ "$FAILED" -eq 0 ] || die "$FAILED preflight assertion(s) failed"

# ─────────────────────────────────────────────────────────────────────────
step "preflight（ソース側の Info.plist）"
for P in "$APP_PLIST_SRC" "$TUNNEL_PLIST_SRC" "$AGENT_PLIST_SRC" "$AGENT_LAUNCH_PLIST_SRC" "$BROKER_PLIST_SRC" "$BROKER_LAUNCH_PLIST_SRC"; do
  [ -f "$P" ] || die "Info.plist が無い: $P"
  plutil -lint "$P" >/dev/null
  [ $? -eq 0 ] && ok "plutil -lint clean: $(basename "$(dirname "$P")")/$(basename "$P")" \
               || die "plutil -lint がソースの Info.plist を拒否した: $P"
done
[ -f "$BROKER_ENT" ] || die "credential-broker entitlements が無い: $BROKER_ENT"
plutil -lint "$BROKER_ENT" >/dev/null || die "credential-broker entitlements が壊れている: $BROKER_ENT"

[ "$AGENT_LAUNCH_PLIST_NAME" = "$AGENT_ID.plist" ] \
  && ok "credential-agent LaunchAgent basename = $AGENT_LAUNCH_PLIST_NAME" \
  || die "credential-agent LaunchAgent basename が '$AGENT_LAUNCH_PLIST_NAME'（期待 ${AGENT_ID}.plist）"
AGENT_LAUNCH_LABEL=$(plutil -extract Label raw -o - "$AGENT_LAUNCH_PLIST_SRC" 2>/dev/null)
[ "$AGENT_LAUNCH_LABEL" = "$AGENT_ID" ] \
  && ok "credential-agent LaunchAgent Label = $AGENT_ID" \
  || die "credential-agent LaunchAgent Label が '$AGENT_LAUNCH_LABEL'（期待 ${AGENT_ID}）"
BROKER_LAUNCH_LABEL=$(plutil -extract Label raw -o - "$BROKER_LAUNCH_PLIST_SRC" 2>/dev/null)
[ "$BROKER_LAUNCH_PLIST_NAME" = "$BROKER_ID.plist" ] \
  && ok "credential-broker LaunchDaemon basename = $BROKER_LAUNCH_PLIST_NAME" \
  || die "credential-broker LaunchDaemon basename が '$BROKER_LAUNCH_PLIST_NAME'（期待 ${BROKER_ID}.plist）"
[ "$BROKER_LAUNCH_LABEL" = "$BROKER_ID" ] \
  && ok "credential-broker LaunchDaemon Label = $BROKER_ID" \
  || die "credential-broker LaunchDaemon Label が '$BROKER_LAUNCH_LABEL'（期待 ${BROKER_ID}）"

PLIST_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$APP_PLIST_SRC")
[ "$PLIST_EXEC" = "$EXECUTABLE" ] \
  && ok "app CFBundleExecutable = $EXECUTABLE" \
  || die "app CFBundleExecutable は '$PLIST_EXEC' だがバイナリ名は '$EXECUTABLE'"

APP_ID_PLIST=$(plutil -extract CFBundleIdentifier raw -o - "$APP_PLIST_SRC")
[ "$APP_ID_PLIST" = "$APP_ID" ] && ok "app CFBundleIdentifier = $APP_ID" \
                               || die "app CFBundleIdentifier が '$APP_ID_PLIST'（期待 ${APP_ID}）"

# ★ 最重要: 拡張の実行ファイル名は bundle ID と**同一文字列**でなければならない。
#   ズレると有効化時に extensionNotFound になる（原因が分かりにくい）。
TUN_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$TUNNEL_PLIST_SRC")
TUN_ID=$(plutil -extract CFBundleIdentifier raw -o - "$TUNNEL_PLIST_SRC")
[ "$TUN_EXEC" = "$TUN_ID" ] && ok "tunnel CFBundleExecutable == CFBundleIdentifier ($TUN_ID)" \
                            || die "tunnel の実行ファイル名 '$TUN_EXEC' が bundle ID '$TUN_ID' と違う"
[ "$TUN_ID" = "$TUNNEL_ID" ] || die "tunnel CFBundleIdentifier が '$TUN_ID'（期待 ${TUNNEL_ID}）"

AGENT_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$AGENT_PLIST_SRC")
AGENT_PLIST_ID=$(plutil -extract CFBundleIdentifier raw -o - "$AGENT_PLIST_SRC")
[ "$AGENT_EXEC" = "$AGENT_TARGET" ] \
  && ok "agent CFBundleExecutable = $AGENT_TARGET" \
  || die "agent CFBundleExecutable は '$AGENT_EXEC'（期待 ${AGENT_TARGET}）"
[ "$AGENT_PLIST_ID" = "$AGENT_ID" ] \
  && ok "agent CFBundleIdentifier = $AGENT_ID" \
  || die "agent CFBundleIdentifier が '$AGENT_PLIST_ID'（期待 ${AGENT_ID}）"
AGENT_PKG=$(plutil -extract CFBundlePackageType raw -o - "$AGENT_PLIST_SRC")
[ "$AGENT_PKG" = "APPL" ] && ok "agent CFBundlePackageType = APPL" \
                         || die "agent CFBundlePackageType が '$AGENT_PKG'（期待 APPL）"
BROKER_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$BROKER_PLIST_SRC")
BROKER_PLIST_ID=$(plutil -extract CFBundleIdentifier raw -o - "$BROKER_PLIST_SRC")
[ "$BROKER_EXEC" = "$BROKER_TARGET" ] \
  && ok "broker CFBundleExecutable = $BROKER_TARGET" \
  || die "broker CFBundleExecutable は '$BROKER_EXEC'（期待 ${BROKER_TARGET}）"
[ "$BROKER_PLIST_ID" = "$BROKER_ID" ] \
  && ok "broker CFBundleIdentifier = $BROKER_ID" \
  || die "broker CFBundleIdentifier が '$BROKER_PLIST_ID'（期待 ${BROKER_ID}）"
BROKER_PKG=$(plutil -extract CFBundlePackageType raw -o - "$BROKER_PLIST_SRC")
[ "$BROKER_PKG" = "APPL" ] && ok "broker CFBundlePackageType = APPL" \
                         || die "broker CFBundlePackageType が '$BROKER_PKG'（期待 APPL）"

APP_BUNDLE_VERSION=$(plutil -extract CFBundleVersion raw -o - "$APP_PLIST_SRC")
TUNNEL_BUNDLE_VERSION=$(plutil -extract CFBundleVersion raw -o - "$TUNNEL_PLIST_SRC")
AGENT_BUNDLE_VERSION=$(plutil -extract CFBundleVersion raw -o - "$AGENT_PLIST_SRC")
BROKER_BUNDLE_VERSION=$(plutil -extract CFBundleVersion raw -o - "$BROKER_PLIST_SRC")
[ "$APP_BUNDLE_VERSION" = "$TUNNEL_BUNDLE_VERSION" ] \
  && [ "$TUNNEL_BUNDLE_VERSION" = "$AGENT_BUNDLE_VERSION" ] \
  && [ "$AGENT_BUNDLE_VERSION" = "$BROKER_BUNDLE_VERSION" ] \
  && ok "App/Tunnel/Agent/Broker CFBundleVersion は全て $APP_BUNDLE_VERSION" \
  || die "App/Tunnel/Agent/Broker CFBundleVersion が不一致: app=$APP_BUNDLE_VERSION tunnel=$TUNNEL_BUNDLE_VERSION agent=$AGENT_BUNDLE_VERSION broker=$BROKER_BUNDLE_VERSION"

# ★ 拡張の bundle ID はアプリの bundle ID を接頭辞に持たねばならない。
case "$TUNNEL_ID" in
  "$APP_ID".*) ok "tunnel の bundle ID は app の bundle ID を接頭辞に持つ" ;;
  *) die "tunnel '$TUNNEL_ID' が app '$APP_ID' の接頭辞関係を満たしていない" ;;
esac

# ★ `NSSystemExtensionUsageDescription` は **アプリと拡張の両方**に必要。
#   実測で踏んだ: アプリ側だけに入れて有効化すると
#   「extensions belonging to the com.apple.system_extension.network_extension
#    category require the presence of the 'NSSystemExtensionUsageDescription'
#    property.」で VALIDATION_FAILED になる。片方だけでは通らない。
for P in "$APP_PLIST_SRC" "$TUNNEL_PLIST_SRC"; do
  V=$(plutil -extract NSSystemExtensionUsageDescription raw -o - "$P" 2>/dev/null)
  if [ -n "$V" ]; then ok "NSSystemExtensionUsageDescription あり: $(basename "$(dirname "$P")")"
  else die "NSSystemExtensionUsageDescription が無い: ${P}（アプリと拡張の両方に必要）"; fi
done

TUN_PKG=$(plutil -extract CFBundlePackageType raw -o - "$TUNNEL_PLIST_SRC")
[ "$TUN_PKG" = "SYSX" ] && ok "tunnel CFBundlePackageType = SYSX" \
                        || die "tunnel CFBundlePackageType が '$TUN_PKG'（期待 SYSX）"

NEMACH=$(plutil -extract NetworkExtension.NEMachServiceName raw -o - "$TUNNEL_PLIST_SRC" 2>/dev/null)
[ "$NEMACH" = "$TEAM.$TUNNEL_ID" ] && ok "NEMachServiceName = $NEMACH" \
  || die "NEMachServiceName が '$NEMACH'（期待 $TEAM.${TUNNEL_ID}）"
NECLASS=$(plutil -extract NetworkExtension.NEProviderClasses.com\\.apple\\.networkextension\\.packet-tunnel raw -o - "$TUNNEL_PLIST_SRC" 2>/dev/null)
# ★ OS が実際に課す関係を pin する（実測で踏んだ）:
#   「NEMachServiceName キーは com.apple.security.application-groups エンタイトルメントに
#     あるアプリグループの内の 1 つが行頭についていなければなりません」
#     — NetworkExtensionErrorDomain Code=6
#   チーム ID 接頭辞だけでは不十分。App Group の宣言と、その接頭辞関係が必要。
#   plutil のキーパスはドットを escape しないと**空を返す**。空文字は case の
#   パターンとして何にでもマッチするので、そのままでは「OK」が空振りになる（踏んだ）。
APP_GROUPS_JSON=$(plutil -extract 'com\.apple\.security\.application-groups' json -o - "$TUNNEL_ENT" 2>/dev/null)
if [ -z "$APP_GROUPS_JSON" ]; then
  die "$TUNNEL_ENT に com.apple.security.application-groups が無い（NEMachServiceName の前提）"
fi
FIRST_GROUP=$(printf '%s' "$APP_GROUPS_JSON" \
  | python3 -c 'import json,sys; v=json.load(sys.stdin); assert isinstance(v,list) and v and v[0], "empty"; print(v[0])' 2>/dev/null)
if [ -z "$FIRST_GROUP" ]; then
  die "app group の値が空。空文字は接頭辞判定を無条件に通してしまう"
fi
ok "app group: $FIRST_GROUP"
case "$NEMACH" in
  "$FIRST_GROUP"*) ok "NEMachServiceName は app group を接頭辞に持つ" ;;
  *) die "NEMachServiceName '$NEMACH' が app group '$FIRST_GROUP' で始まっていない" ;;
esac
# macOS では app group 識別子はチーム ID で始まらなければならない。
case "$FIRST_GROUP" in
  "$TEAM".*) ok "app group はチーム ID で始まる" ;;
  *) die "app group '$FIRST_GROUP' がチーム ID '$TEAM' で始まっていない" ;;
esac
# アプリ側にも同じ group が要る（XPC の相手側）。
grep -qF "$FIRST_GROUP" "$APP_ENT"
[ $? -eq 0 ] && ok "アプリ側の entitlements にも同じ app group がある" \
             || die "アプリ側の entitlements に app group '$FIRST_GROUP' が無い"

if [ "$MODE" = "devid" ]; then
  security cms -D -i "$AGENT_PROFILE" 2>/dev/null > "$OUT_DIR/.agent-profile.plist"
  [ $? -eq 0 ] || die "credential agent profile をデコードできない: $AGENT_PROFILE"
  validate_agent_profile_identifier "$OUT_DIR/.agent-profile.plist" "$AGENT_APPLICATION_IDENTIFIER"
  [ $? -eq 0 ] \
    && ok "credential agent profile ${AGENT_PROFILE_IDENTIFIER_KEY} = $AGENT_APPLICATION_IDENTIFIER" \
    || die "credential agent profile application identifier の検証に失敗（期待 ${AGENT_APPLICATION_IDENTIFIER}）"
  plutil -extract 'Entitlements.keychain-access-groups' json \
    -o "$OUT_DIR/.agent-keychain-groups.json" "$OUT_DIR/.agent-profile.plist" 2>/dev/null
  [ $? -eq 0 ] || die "credential agent profile に keychain-access-groups が無い"
  python3 -c 'import json,sys; values=json.load(open(sys.argv[1])); expected=sys.argv[2]; wildcard=sys.argv[3]+".*"; assert isinstance(values,list) and any(v == expected or v == wildcard for v in values)' \
    "$OUT_DIR/.agent-keychain-groups.json" "$FIRST_GROUP" "$TEAM" 2>/dev/null
  [ $? -eq 0 ] \
    && ok "credential agent profile keychain-access-groups が exact/team wildcard を認可" \
    || die "credential agent profile keychain-access-groups が共有 group '$FIRST_GROUP' を exact/team wildcard で認可していない"
  rm -f "$OUT_DIR/.agent-keychain-groups.json"
  rm -f "$OUT_DIR/.agent-profile.plist"
fi

[ -n "$NECLASS" ] && ok "NEProviderClasses[packet-tunnel] = $NECLASS" \
                  || die "NEProviderClasses に packet-tunnel の写像が無い"

LSUI=$(plutil -extract LSUIElement raw -o - "$APP_PLIST_SRC" 2>/dev/null)
if [ -z "$LSUI" ] || [ "$LSUI" = "false" ] || [ "$LSUI" = "0" ]; then
  ok "LSUIElement is absent/false (window + Dock icon)"
else
  die "LSUIElement is '$LSUI'; the app must NOT be an accessory"
fi

for E in "$APP_ENT" "$TUNNEL_ENT" "$AGENT_ENT"; do
  [ -f "$E" ] || die "entitlements が無い: $E"
  plutil -lint "$E" >/dev/null
  [ $? -eq 0 ] && ok "plutil -lint clean: $(basename "$E")" || die "entitlements が壊れている: $E"
done
AGENT_SOURCE_APPLICATION_IDENTIFIER=$(plutil -extract 'com\.apple\.application-identifier' raw \
  -o - "$AGENT_ENT" 2>/dev/null)
[ "$AGENT_SOURCE_APPLICATION_IDENTIFIER" = "$AGENT_APPLICATION_IDENTIFIER" ] \
  && ok "credential-agent source com.apple.application-identifier = $AGENT_APPLICATION_IDENTIFIER" \
  || die "credential-agent source com.apple.application-identifier が '$AGENT_SOURCE_APPLICATION_IDENTIFIER'（期待 ${AGENT_APPLICATION_IDENTIFIER}）"
[ "$FAILED" -eq 0 ] || die "$FAILED preflight assertion(s) failed"

# ─────────────────────────────────────────────────────────────────────────
step "swift build -c release（${EXECUTABLE}、${TUNNEL_TARGET}、${AGENT_TARGET}、${BROKER_TARGET}）"
SWIFT_PROBE_ARGS=()
if [ "$PROBES" = "1" ]; then
  SWIFT_PROBE_ARGS=(-Xswiftc -DSSTP_PROBES)
  echo "  Swift probe 定義 : -DSSTP_PROBES"
fi
# ★ stale scratch の検出語。**1 箇所だけで宣言する**（scripts/test.sh も同じ語を使う）。
#   リポジトリを移動すると scratch の module cache に旧絶対パスが残り、
#   `missing required module 'SwiftShims'` で死ぬ。ソースは正しいのに死ぬので、
#   語を知らないと原因に辿り着けない（実測で 2 回踏んだ: .build と build/swiftpm）。
STALE_SCRATCH_PATTERN="was compiled with module cache path|missing required module"

# stale scratch と判明したときの案内。捨てるのは派生物だけ。
explain_stale_scratch() {
  echo
  echo "  原因: scratch（${SCRATCH}）に**このリポジトリの旧パス**が残っています。"
  echo "        リポジトリを移動すると module cache の絶対パスが合わなくなり、"
  echo "        ソースが正しくてもこのエラーで死にます（派生物の問題）。"
  echo
  echo "  対処（どちらでも）:"
  echo "    1) scratch を捨てて作り直す（gitignore 済みの派生物です）:"
  echo "         rm -rf \"$SCRATCH\""
  echo "    2) このスクリプトに捨てさせる:"
  echo "         SSTP_PURGE_STALE_SCRATCH=1 <同じコマンド>"
  echo
}

for PROD in "$EXECUTABLE" "$TUNNEL_TARGET" "$AGENT_TARGET" "$BROKER_TARGET"; do
  # ★ `${A[@]+"${A[@]}"}` でなければならない（実測で踏んだ、2026-08-30）。
  #   素の `"${A[@]}"` は **bash 3.2 の `set -u` が空配列を unbound variable として
  #   殺す**。`#!/bin/bash` は macOS では 3.2.57 なので、`SSTP_PROBES=0`（既定の
  #   出荷版）のビルドが swift build に到達せず死んでいた。しかも死ぬ位置は
  #   probe シンボルの不在検査より手前で、**その検査が一度も走っていなかった。**
  #   回帰は scripts/test-build-app-shell.sh が実フラグメントを実行して見張る。
  BUILD_LOG="$OUT_DIR/.build-$PROD.log"
  # ★ 出力は端末へ出しつつ捕まえる。判定は PIPESTATUS[0]（パイプは exit を握り潰す）。
  swift build -c release --scratch-path "$SCRATCH" ${SWIFT_PROBE_ARGS[@]+"${SWIFT_PROBE_ARGS[@]}"} --product "$PROD" 2>&1 | tee "$BUILD_LOG"
  RC=${PIPESTATUS[0]}
  if [ $RC -ne 0 ] && grep -qE "$STALE_SCRATCH_PATTERN" "$BUILD_LOG"; then
    if [ "${SSTP_PURGE_STALE_SCRATCH:-0}" = "1" ]; then
      echo
      echo "  stale scratch を検出。SSTP_PURGE_STALE_SCRATCH=1 なので捨てて再試行します。"
      rm -rf "$SCRATCH"
      [ $? -eq 0 ] || die "scratch を捨てられなかった: $SCRATCH"
      swift build -c release --scratch-path "$SCRATCH" ${SWIFT_PROBE_ARGS[@]+"${SWIFT_PROBE_ARGS[@]}"} --product "$PROD" 2>&1 | tee "$BUILD_LOG"
      RC=${PIPESTATUS[0]}
    else
      explain_stale_scratch
      rm -f "$BUILD_LOG"
      die "swift build --product $PROD exited ${RC}（stale scratch）"
    fi
  fi
  rm -f "$BUILD_LOG"
  [ $RC -eq 0 ] || die "swift build --product $PROD exited $RC"
  ok "swift build --product $PROD exit 0"
done

BIN_DIR=$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)
RC=$?
[ $RC -eq 0 ] || die "--show-bin-path exited $RC"
for B in "$BIN_DIR/$EXECUTABLE" "$BIN_DIR/$TUNNEL_TARGET" "$BIN_DIR/$AGENT_TARGET"; do
  [ -f "$B" ] || die "built binary not found at $B"
  [ -s "$B" ] || die "built binary is empty: $B"
  ok "built: $(basename "$B") ($(wc -c < "$B" | tr -d ' ') bytes)"
done

# ─────────────────────────────────────────────────────────────────────────
# WP5/R4-3: read the probe-name list, then inspect the actual executable.
# The list is the sole allowlist: shipping and probe builds only differ in the
# expected direction of this assertion.
#
# ★ 一覧は**テキストファイル**から読む（Swift を sed で解釈しない）。
#   以前は Swift 宣言を `sed -n '/static let probeTypeNames/,/]/p'` で切り出して
#   いたが、宣言を 1 行に書き直すと範囲が 9 行 → 55 行へ膨らみ（実測）、
#   散文中の 1 語の文字列リテラルが 1 つ入るだけで偽の probe 名が混じる形だった。
#   Swift テスト側も同じファイルを読むので、二重管理は生まれない。
step "probe symbol gate（nm + probe-type-names.txt）"
PROBE_NAME_LIST="$REPO/Tests/SSTPCoreTests/Diagnostics/probe-type-names.txt"
[ -s "$PROBE_NAME_LIST" ] || die "probe 型名の一覧が無い/空: $PROBE_NAME_LIST"
PROBE_NAMES_FILE="$OUT_DIR/.probe-type-names"
grep -vE '^[[:space:]]*(#|$)' "$PROBE_NAME_LIST" \
  | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' > "$PROBE_NAMES_FILE"
RC=${PIPESTATUS[0]}
[ $RC -eq 0 ] || die "probe 型名の読み出しに失敗した (rc=$RC)"
PROBE_TYPE_COUNT=$(grep -c . "$PROBE_NAMES_FILE" | tr -d ' ')
[ "$PROBE_TYPE_COUNT" -gt 0 ] || die "probe 型名の一覧が空（双方向検査が空振りする）"
# 名前に使えない文字が混ざっていたら、一覧の読み方が壊れている。
grep -vE '^[A-Za-z][A-Za-z0-9_]*$' "$PROBE_NAMES_FILE" > "$OUT_DIR/.probe-name-bad"
if [ -s "$OUT_DIR/.probe-name-bad" ]; then
  echo "  一覧に型名として不正な行がある:" >&2
  sed 's/^/    | /' "$OUT_DIR/.probe-name-bad" >&2
  rm -f "$OUT_DIR/.probe-name-bad"
  die "probe 型名の一覧が壊れている: $PROBE_NAME_LIST"
fi
rm -f "$OUT_DIR/.probe-name-bad"
ok "test-side probe type declaration: $PROBE_TYPE_COUNT names"

NM_RAW="$OUT_DIR/.nm-$EXECUTABLE.raw"
NM_DUMP="$OUT_DIR/.nm-$EXECUTABLE"
nm "$BIN_DIR/$EXECUTABLE" > "$NM_RAW"
RC=$?
[ $RC -eq 0 ] || die "nm が SSTPApp を検査できない (rc=$RC)"
sed -E '/^[^[:space:]]+\.o:$/d' "$NM_RAW" > "$NM_DUMP"
RC=$?
[ $RC -eq 0 ] || die "nm 出力の object divider 除去に失敗した (rc=$RC)"
NM_LINES=$(wc -l < "$NM_DUMP" | tr -d ' ')
[ "$NM_LINES" -ge 500 ] \
  && ok "nm observation floor: $NM_LINES symbols (minimum 500)" \
  || die "nm observation floor が不足: $NM_LINES symbols (minimum 500)"

SYMBOL_CATALOG_COUNT_FILE="$OUT_DIR/.symbol-catalog-count"
grep -cF -- "SymbolCatalogCheck" "$NM_DUMP" > "$SYMBOL_CATALOG_COUNT_FILE"
RC=$?
[ $RC -eq 0 ] || [ $RC -eq 1 ] || die "SymbolCatalogCheck の nm 検査に失敗した (rc=$RC)"
SYMBOL_CATALOG_COUNT=$(tr -d ' ' < "$SYMBOL_CATALOG_COUNT_FILE")
[ "$SYMBOL_CATALOG_COUNT" -ge 1 ] \
  && ok "nm positive control: SymbolCatalogCheck=$SYMBOL_CATALOG_COUNT" \
  || die "nm positive control が無い: SymbolCatalogCheck=$SYMBOL_CATALOG_COUNT"

while IFS= read -r PROBE_NAME || [ -n "$PROBE_NAME" ]; do
  [ -n "$PROBE_NAME" ] || continue
  PROBE_COUNT_FILE="$OUT_DIR/.probe-count"
  grep -cF -- "$PROBE_NAME" "$NM_DUMP" > "$PROBE_COUNT_FILE"
  RC=$?
  [ $RC -eq 0 ] || [ $RC -eq 1 ] || die "nm の probe 検査に失敗した: $PROBE_NAME (rc=$RC)"
  PROBE_COUNT=$(tr -d ' ' < "$PROBE_COUNT_FILE")
  if [ "$PROBES" = "1" ]; then
    [ "$PROBE_COUNT" -ge 1 ] \
      && ok "probe symbol present: $PROBE_NAME ($PROBE_COUNT)" \
      || die "probe symbol が無い（probe build）: $PROBE_NAME"
  else
    [ "$PROBE_COUNT" -eq 0 ] \
      && ok "probe symbol absent: $PROBE_NAME" \
      || die "probe symbol が残っている（shipping build）: $PROBE_NAME ($PROBE_COUNT)"
  fi
done < "$PROBE_NAMES_FILE"
rm -f "$PROBE_NAMES_FILE" "$SYMBOL_CATALOG_COUNT_FILE" \
      "$OUT_DIR/.probe-count" "$NM_DUMP" "$NM_RAW"

# ─────────────────────────────────────────────────────────────────────────
step "バンドルを組む（拡張を内側に含めてから外側を署名する）"
rm -rf "$APP"
[ $? -eq 0 ] || die "cannot remove old bundle at $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" \
         "$SYSEX/Contents/MacOS" "$SYSEX/Contents/Resources" \
         "$APP/Contents/Library/LaunchAgents" \
         "$APP/Contents/Library/LaunchDaemons" \
         "$APP/Contents/Library/LoginItems/SSTP Credential Agent.app/Contents/MacOS" \
         "$APP/Contents/Library/LoginItems/SSTP Credential Agent.app/Contents/Resources" \
         "$APP/Contents/Library/HelperTools/SSTP Credential Broker.app/Contents/MacOS" \
         "$APP/Contents/Library/HelperTools/SSTP Credential Broker.app/Contents/Resources"
[ $? -eq 0 ] || die "cannot create bundle directories"

# アプリ本体
cp "$BIN_DIR/$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE" || die "cannot copy app binary"
chmod +x "$APP/Contents/MacOS/$EXECUTABLE" || die "chmod +x failed (app)"
cp "$APP_PLIST_SRC" "$APP/Contents/Info.plist" || die "cannot copy app Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo" || die "cannot write PkgInfo"

# システム拡張。★バイナリ名を bundle ID にリネームする。
cp "$BIN_DIR/$TUNNEL_TARGET" "$SYSEX/Contents/MacOS/$TUNNEL_ID" || die "cannot copy tunnel binary"
chmod +x "$SYSEX/Contents/MacOS/$TUNNEL_ID" || die "chmod +x failed (tunnel)"
cp "$TUNNEL_PLIST_SRC" "$SYSEX/Contents/Info.plist" || die "cannot copy tunnel Info.plist"

# Per-user Credential Agent. It is an app-like nested bundle so
# SMAppService.agent(plistName:) can register it for the current login user.
AGENT_APP="$APP/Contents/Library/LoginItems/SSTP Credential Agent.app"
cp "$BIN_DIR/$AGENT_TARGET" "$AGENT_APP/Contents/MacOS/$AGENT_TARGET" \
  || die "cannot copy credential agent binary"
chmod +x "$AGENT_APP/Contents/MacOS/$AGENT_TARGET" || die "chmod +x failed (agent)"
cp "$AGENT_PLIST_SRC" "$AGENT_APP/Contents/Info.plist" \
  || die "cannot copy credential agent Info.plist"
printf 'APPL????' > "$AGENT_APP/Contents/PkgInfo" \
  || die "cannot write credential agent PkgInfo"
AGENT_LAUNCH_PLIST="$APP/Contents/Library/LaunchAgents/$AGENT_LAUNCH_PLIST_NAME"
cp "$AGENT_LAUNCH_PLIST_SRC" "$AGENT_LAUNCH_PLIST" \
  || die "cannot copy credential agent launch plist"

# Global Gate B broker. It is sandboxed and receives only the exact global Mach
# registration exception needed by its declared service.
BROKER_APP="$APP/Contents/Library/HelperTools/SSTP Credential Broker.app"
cp "$BIN_DIR/$BROKER_TARGET" "$BROKER_APP/Contents/MacOS/$BROKER_TARGET" \
  || die "cannot copy credential broker binary"
chmod +x "$BROKER_APP/Contents/MacOS/$BROKER_TARGET" \
  || die "chmod +x failed (broker)"
cp "$BROKER_PLIST_SRC" "$BROKER_APP/Contents/Info.plist" \
  || die "cannot copy credential broker Info.plist"
printf 'APPL????' > "$BROKER_APP/Contents/PkgInfo" \
  || die "cannot write credential broker PkgInfo"
BROKER_LAUNCH_PLIST="$APP/Contents/Library/LaunchDaemons/$BROKER_LAUNCH_PLIST_NAME"
cp "$BROKER_LAUNCH_PLIST_SRC" "$BROKER_LAUNCH_PLIST" \
  || die "cannot copy credential broker launch plist"

if [ "$MODE" = "devid" ]; then
  cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile" || die "cannot embed app profile"
  cp "$TUNNEL_PROFILE" "$SYSEX/Contents/embedded.provisionprofile" || die "cannot embed tunnel profile"
  cp "$AGENT_PROFILE" "$AGENT_APP/Contents/embedded.provisionprofile" || die "cannot embed credential agent profile"
  ok "profile を 3 箇所に埋め込んだ"
  [ -f "$AGENT_APP/Contents/embedded.provisionprofile" ] \
    || die "credential agent profile が nested bundle に無い"
fi
ok "layout written"

if [ "$M1_OVERRIDE_ACTIVE" = "1" ]; then
  # This file is added before codesign so it is covered by the signed bundle's
  # resource seal as well as by the durable marker beside the output.
  [ -d "$APP/Contents/Resources" ] || die "署名前の M1 検証印用 Resources が無い: $APP/Contents/Resources"
  write_m1_marker "$M1_BUNDLE_MARKER"
  [ $? -eq 0 ] || die "M1 検証印を署名前のバンドルへ書けない: $M1_BUNDLE_MARKER"
  ok "M1 verification marker embedded before signing"
fi
rm -f "$M1_GATE_RECORD_LINES"

# ─────────────────────────────────────────────────────────────────────────
step "成果物の検査（空のバンドルで成功を印字しない）"
DEST_BIN="$APP/Contents/MacOS/$EXECUTABLE"
SYSEX_BIN="$SYSEX/Contents/MacOS/$TUNNEL_ID"
BROKER_BIN="$BROKER_APP/Contents/MacOS/$BROKER_TARGET"
ARCH=$(uname -m)
for B in "$DEST_BIN" "$SYSEX_BIN" "$BROKER_BIN"; do
  N=$(basename "$B")
  [ -f "$B" ] && ok "binary exists: $N" || bad "binary missing: $N"
  [ -s "$B" ] && ok "$N is non-empty ($(wc -c < "$B" | tr -d ' ') bytes)" || bad "$N is empty"
  [ -x "$B" ] && ok "$N is executable" || bad "$N is not executable"
  FILE_OUT=$(file -b "$B")
  case "$FILE_OUT" in
    *"Mach-O 64-bit executable $ARCH"*) ok "$N is Mach-O 64-bit $ARCH" ;;
    *) bad "$N: file(1) says '$FILE_OUT'" ;;
  esac
done

for P in "$APP/Contents/Info.plist" "$SYSEX/Contents/Info.plist" "$AGENT_APP/Contents/Info.plist" \
         "$AGENT_LAUNCH_PLIST" "$BROKER_APP/Contents/Info.plist" "$BROKER_LAUNCH_PLIST"; do
  plutil -lint "$P" >/dev/null
  [ $? -eq 0 ] && ok "plutil -lint clean (bundled): ${P#$APP/}" || bad "bundled Info.plist rejected: $P"
done

[ -f "$AGENT_LAUNCH_PLIST" ] \
  && ok "credential-agent LaunchAgent at Contents/Library/LaunchAgents/$AGENT_LAUNCH_PLIST_NAME" \
  || bad "credential-agent LaunchAgent が正規名で同梱されていない"
[ ! -e "$APP/Contents/Library/LaunchAgents/LaunchAgent.plist" ] \
  && ok "legacy LaunchAgent.plist basename is not bundled" \
  || bad "legacy LaunchAgent.plist basename が同梱されている"
[ -f "$BROKER_LAUNCH_PLIST" ] \
  && ok "credential-broker LaunchDaemon at Contents/Library/LaunchDaemons/$BROKER_LAUNCH_PLIST_NAME" \
  || bad "credential-broker LaunchDaemon が正規名で同梱されていない"

# 拡張が正しい場所に在ること。ここがズレると OS は拡張を見つけられない。
[ -d "$SYSEX" ] && ok "sysex at Contents/Library/SystemExtensions/$TUNNEL_ID.systemextension" \
                || bad "sysex bundle が想定の場所に無い"
[ -d "$AGENT_APP" ] && ok "agent at Contents/Library/LoginItems/SSTP Credential Agent.app" \
                    || bad "credential agent bundle が想定の場所に無い"
[ -d "$BROKER_APP" ] && ok "broker at Contents/Library/HelperTools/SSTP Credential Broker.app" \
                      || bad "credential broker bundle が想定の場所に無い"

MACOS_ENTRIES=$(find "$APP/Contents/MacOS" -type f | wc -l | tr -d ' ')
[ "$MACOS_ENTRIES" = "1" ] && ok "Contents/MacOS holds exactly one file" \
                           || bad "Contents/MacOS holds $MACOS_ENTRIES files (expected 1)"
# 開発用 CLI と管理ツールは製品バンドルに入れない。
for TOOL in sstpctl sstpcred; do
  STRAY=$(find "$APP" -name "*$TOOL*" -print | wc -l | tr -d ' ')
  [ "$STRAY" = "0" ] && ok "no $TOOL anywhere in the bundle" || bad "$STRAY $TOOL artefact(s)"
done

if [ "$MODE" = "devid" ]; then
  [ -f "$APP/Contents/embedded.provisionprofile" ] && ok "app に embedded.provisionprofile あり" \
                                                   || bad "app の profile が無い"
  [ -f "$SYSEX/Contents/embedded.provisionprofile" ] && ok "sysex に embedded.provisionprofile あり" \
                                                     || bad "sysex の profile が無い"
fi
[ "$FAILED" -eq 0 ] || die "$FAILED artefact assertion(s) failed"
# ─────────────────────────────────────────────────────────────────────────
# ★ バージョン検査は**署名より前**に置く（実測で踏んだ、2026-08-31）。
#   ここは「情報を印字するだけ」ではなく**失敗しうるゲート**になったので、
#   署名や --verify-symbols に時間を使う前に落とす。末尾に置いていたせいで、
#   probe を足したのに版を上げず、古い拡張が動く状態のまま最後まで進んでいた。

# ★ 運用上の罠（実測で踏んだ）: システム拡張は**バージョンが同じだと OS が
#   入れ替えない**。アプリを更新しても、`/Library/SystemExtensions/` に staged された
#   古いコピーが動き続ける。変更を反映させるには CFBundleVersion を上げて
#   活性化要求を出し直す必要がある。ここで組んだ版と OS 側の版を並べて示す。
step "拡張のバージョン（組んだ版 vs OS に入っている版）"
BUILT_VER=$(plutil -extract CFBundleShortVersionString raw -o - "$SYSEX/Contents/Info.plist" 2>/dev/null)
BUILT_BUILD=$(plutil -extract CFBundleVersion raw -o - "$SYSEX/Contents/Info.plist" 2>/dev/null)
echo "  組んだ版   : $BUILT_VER/$BUILT_BUILD"
# ★ `*` が付いた行が**有効な**版。`head -1` だと uninstall 待ちの古い版を拾い、
#   「版が異なる」と誤報する（実測で踏んだ: 0.6.0 と 0.1.0 を比べていた）。
INSTALLED=$(systemextensionsctl list 2>/dev/null | grep -F "$TUNNEL_ID" | grep -E "^\*" | head -1)
if [ -z "$INSTALLED" ]; then
  # 有効な版が無い（未インストール、または全て uninstall 待ち）。
  INSTALLED=""
fi
if [ -n "$INSTALLED" ]; then
  INST_VER=$(printf '%s' "$INSTALLED" | sed -nE 's/.*\(([^)]*)\).*/\1/p')
  echo "  OS 側の版  : $INST_VER"
  if [ "$INST_VER" = "$BUILT_VER/$BUILT_BUILD" ]; then
    # ★ ここは警告ではなく**失敗**にする（実測で踏んだ、2026-08-31）。
    #   拡張のコードを変えてもバージョンが同じだと OS は古いコピーを動かし続ける。
    #   probe を足したのに版を上げずに有効化し、**probe が一度も実行されないまま
    #   「出力が無い」を観測しかけた**。無視できる警告は、測定を黙って無効化する。
    #   コードを変えていないと分かっているときだけ override する。
    if [ "${SSTP_ALLOW_SAME_SYSEX_VERSION:-0}" = "1" ]; then
      echo "  ⚠️  同一バージョン（$BUILT_VER/${BUILT_BUILD}）。"
      echo "      SSTP_ALLOW_SAME_SYSEX_VERSION=1 なので続行します。"
      echo "      拡張のコードを変えているなら、OS は古いコピーを動かし続けます。"
    else
      echo
      echo "  組んだ版と OS 側の版が同一です: $BUILT_VER/$BUILT_BUILD"
      echo
      echo "  拡張のコードを変えたなら、このまま有効化しても **OS は古いコピーを"
      echo "  動かし続けます**（--activate-extension も置き換えません）。"
      echo "  probe を足した場合、probe が一度も実行されないまま「出力が無い」を"
      echo "  観測することになります。"
      echo
      echo "  対処: Resources/SSTPTunnel/Info.plist と Resources/SSTPApp/Info.plist の"
      echo "        CFBundleVersion を上げてから作り直す:"
      echo "          plutil -replace CFBundleVersion -string \"$((BUILT_BUILD + 1))\" \\"
      echo "            Resources/SSTPTunnel/Info.plist Resources/SSTPApp/Info.plist"
      echo
      echo "  拡張のコードを変えていないと分かっているなら:"
      echo "          SSTP_ALLOW_SAME_SYSEX_VERSION=1 <同じコマンド>"
      echo
      die "拡張の版が OS 側と同一（測定・検証が古いコードで走る）"
    fi
  else
    echo "  → 版が異なる。--activate-extension で置き換えが走る。"
  fi
else
  echo "  OS 側の版  : 未インストール"
fi


# ─────────────────────────────────────────────────────────────────────────
step "codesign（内側 → 外側。順序を逆にすると外側の封が壊れる）"
# ★ `SSTP_TIMESTAMP=off` はローカル検証専用の逃げ道。
#   codesign の `--timestamp` は Apple のタイムスタンプ局への到達を要求する。
#   `timestamp.apple.com:443` が届かない環境（実測で遭遇）では署名自体が失敗する。
#   その場合でも「拡張は既にインストール済みで、アプリの entitlement だけ要る」
#   という状況ではローカル検証を続けられる。
#   **ただし secure timestamp の無いバンドルは notarize できず配布できない。**
#   だから既定にせず、選んだときは大声で言う。
# ★ `TIMESTAMP_MODE` は**出荷ゲートの手前で決めてある**（同じ規則を 2 箇所に書くと
#   ドリフトするので、ここでは再代入しない）。probe ビルドの強制 off もそこで済み。
#   Probe artifacts may be Developer ID signed for an on-device measurement,
#   but must never be notarizable or mistaken for the shipping app.
if [ "$MODE" = "devid" ]; then
  if [ "$TIMESTAMP_MODE" = "off" ]; then
    echo
    echo "  ⚠️⚠️  SSTP_TIMESTAMP=off — secure timestamp を付けずに署名します。"
    echo "        （タイムスタンプ局の到達性は **ポート 80** で確認すること:"
    echo "          nc -z -G 10 timestamp.apple.com 80 / curl http://timestamp.apple.com/ts01"
    echo "          443 は閉じているのが普通で、それを見て不達と判断すると誤診する）"
    echo "        このバンドルは **notarize できず配布できません**。"
    echo "        ローカル検証専用。配布する版は必ず timestamp 付きで作り直すこと。"
    SIGN_ARGS=(--force --sign "$IDENTITY" --timestamp=none --options runtime)
  else
    SIGN_ARGS=(--force --sign "$IDENTITY" --timestamp --options runtime)
  fi
else
  SIGN_ARGS=(--force --sign - --timestamp=none)
fi

sign_bundle() {
  local target="$1" entitlements="$2" label="$3"
  if [ "$label" = "credential broker" ]; then
    if [ "$MODE" = "devid" ]; then
      codesign "${SIGN_ARGS[@]}" --entitlements "$entitlements" "$target"
    else
      # Adhoc is the non-distributable lane; retain its existing no-entitlement
      # behavior so it cannot imply production authorization.
      codesign "${SIGN_ARGS[@]}" "$target"
    fi
  elif [ "$MODE" = "devid" ]; then
    codesign "${SIGN_ARGS[@]}" --entitlements "$entitlements" "$target"
  else
    # Restricted NetworkExtension entitlements are profile-authorized. Passing
    # them to an adhoc signature makes macOS kill the executable at launch.
    # Adhoc is the non-distributable GUI lane, so sign with no entitlement file.
    codesign "${SIGN_ARGS[@]}" "$target"
  fi
  local rc=$?
  [ $rc -eq 0 ] || die "codesign ($label) exited $rc"
  ok "$label を署名した"
}

sign_bundle "$AGENT_APP" "$AGENT_ENT" "credential agent"
sign_bundle "$SYSEX" "$TUNNEL_ENT" "sysex"
sign_bundle "$BROKER_APP" "$BROKER_ENT" "credential broker"
sign_bundle "$APP" "$APP_ENT" "app"

codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | sed 's/^/  | /'
RC=${PIPESTATUS[0]}
[ $RC -eq 0 ] || die "codesign --verify --deep --strict exited $RC"
ok "codesign --verify --deep --strict exit 0"

# ★ secure timestamp が実際に入ったか。`codesign --timestamp` は Apple の
#   タイムスタンプ局への通信に失敗しても **exit 0 のまま警告だけ**出すことがある
#   （"A timestamp was expected but was not found." を実際に見た）。
#   notarize は secure timestamp を要求するので、ここで直接確認する。
if [ "$MODE" = "devid" ] && [ "$TIMESTAMP_MODE" != "off" ]; then
  for T in "$SYSEX" "$APP" "$AGENT_APP" "$BROKER_APP"; do
    N=$(basename "$T")
    TS=$(codesign -dvvv "$T" 2>&1 | grep -c "^Timestamp=")
    [ "$TS" -ge 1 ] && ok "$N に secure timestamp あり" \
                    || bad "$N に secure timestamp が無い（notarize が通らない）"
  done
  [ "$FAILED" -eq 0 ] || die "$FAILED timestamp assertion(s) failed"
elif [ "$TIMESTAMP_MODE" = "off" ]; then
  # off を選んだなら**本当に無いこと**を確認する（意図と成果物を一致させる）。
  for T in "$SYSEX" "$APP" "$AGENT_APP" "$BROKER_APP"; do
    N=$(basename "$T")
    TS=$(codesign -dvvv "$T" 2>&1 | grep -c "^Timestamp=")
    [ "$TS" -eq 0 ] && ok "$N: timestamp なし（SSTP_TIMESTAMP=off の意図どおり／配布不可）" \
                    || bad "$N: off を指定したのに timestamp が付いている"
  done
  [ "$FAILED" -eq 0 ] || die "$FAILED timestamp assertion(s) failed"
fi

# ─────────────────────────────────────────────────────────────────────────
# ★ ここが決定的な検証。`--entitlements` を渡したからといって付いたとは限らない。
#   署名後のバイナリから読み出して、期待するキーが実際に在ることを確かめる。
step "署名後の entitlements を読み出して検証する"
verify_ent() {
  local target="$1" label="$2"; shift 2
  local dump="$OUT_DIR/.ent-$label.plist"
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null
  if [ ! -s "$dump" ]; then bad "$label: entitlements を読み出せなかった（判定不能）"; return; fi
  # ★ `grep -c` は**行数**を数える。codesign の XML は 1 行で出てくるので、
  #   grep -c だと常に 1 になり観測床が機能しない（実際にそう書いて踏んだ）。
  #   出現数を数え、期待キー数に足りているかまで見る。
  local nkeys
  nkeys=$(grep -o "<key>" "$dump" | wc -l | tr -d ' ')
  if [ "$nkeys" -lt "$MIN_KEYS" ]; then
    bad "$label: entitlements のキーが $nkeys 個（最低 $MIN_KEYS 個を期待）— 判定不能"
    grep -oE "<key>[^<]+</key>" "$dump" | sed 's/<[^>]*>//g' | sed 's/^/  | /'
    return
  fi
  ok "$label: $nkeys キーを読み出した（観測床 OK / 最低 ${MIN_KEYS}）"
  grep -oE "<key>[^<]+</key>" "$dump" | sed 's/<[^>]*>//g' | sed 's/^/  | /' 
  for KEY in "$@"; do
    grep -qF "$KEY" "$dump"
    [ $? -eq 0 ] && ok "$label: $KEY あり" || bad "$label: $KEY が**無い**"
  done
  rm -f "$dump"
}

verify_signed_entitlement_value() {
  local target="$1" label="$2" key="$3" expected="$4"
  local dump="$OUT_DIR/.ent-value-$label.plist"
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null
  if [ ! -s "$dump" ]; then
    bad "$label: signed entitlements を読み出せなかった（判定不能）"
    return
  fi
  local actual source_key="$key" extract_key="$key"
  [ "$key" = "$AGENT_PROFILE_IDENTIFIER_KEY" ] \
    && extract_key='com\.apple\.application-identifier'
  if ! actual=$(plutil -extract "$extract_key" raw -o - "$dump" 2>/dev/null); then
    # Keep the same explicit, macOS-first fallback policy for the post-signing
    # entitlement check as for the decoded provisioning profile.
    if [ "$key" = "$AGENT_PROFILE_IDENTIFIER_KEY" ] \
       && [ "$ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER" = "1" ] \
       && actual=$(plutil -extract "$AGENT_PROFILE_LEGACY_IDENTIFIER_KEY" raw -o - "$dump" 2>/dev/null); then
      source_key="$AGENT_PROFILE_LEGACY_IDENTIFIER_KEY"
    else
      actual=""
    fi
  fi
  if [ "$actual" = "$expected" ]; then
    ok "$label: $source_key = $expected"
  else
    bad "$label: $source_key が '$actual'（期待 ${expected}）"
  fi
  rm -f "$dump"
}

verify_signed_entitlement_bool() {
  local target="$1" label="$2" key="$3" expected="$4"
  local dump="$OUT_DIR/.ent-bool-$label.plist"
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null \
    || { bad "$label: signed entitlements を読み出せなかった"; return; }
  local actual
  local extract_key="${key//./\\.}"
  actual=$(plutil -extract "$extract_key" raw -expect bool -o - "$dump" 2>/dev/null || true)
  [ "$actual" = "$expected" ] \
    && ok "$label: $key = $expected" \
    || bad "$label: $key が '$actual'（期待 ${expected}）"
  rm -f "$dump"
}

verify_signed_entitlement_array_exact() {
  local target="$1" label="$2" key="$3" expected="$4"
  local dump="$OUT_DIR/.ent-array-$label.plist"
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null \
    || { bad "$label: signed entitlements を読み出せなかった"; return; }
  local actual extract_key="${key//./\\.}"
  actual=$(plutil -extract "$extract_key" json -expect array -o - "$dump" 2>/dev/null \
    | tr -d '\n')
  local expected_json
  expected_json=$(printf '["%s"]' "$expected")
  if [ "$actual" = "$expected_json" ]; then
    ok "$label: $key は許可リスト一要素に一致"
  else
    bad "$label: $key が期待値と不一致"
  fi
  rm -f "$dump"
}
EXPECT_NE="packet-tunnel-provider"
[ "$VARIANT" = "distribution" ] && EXPECT_NE="packet-tunnel-provider-systemextension"

if [ "$MODE" = "devid" ]; then
  MIN_KEYS=6
  verify_ent "$APP" "app" \
    "com.apple.security.app-sandbox" \
    "com.apple.security.application-groups" \
    "$FIRST_GROUP" \
    "com.apple.developer.networking.networkextension" \
    "$EXPECT_NE" \
    "com.apple.developer.system-extension.install"

  MIN_KEYS=5
  verify_ent "$SYSEX" "sysex" \
    "com.apple.security.app-sandbox" \
    "com.apple.security.application-groups" \
    "$FIRST_GROUP" \
    "com.apple.developer.networking.networkextension" \
    "$EXPECT_NE"
fi

MIN_KEYS=3
if [ "$MODE" = "devid" ]; then
  verify_ent "$AGENT_APP" "credential-agent" \
    "com.apple.security.app-sandbox" \
    "com.apple.security.application-groups" \
    "$FIRST_GROUP" \
    "keychain-access-groups" \
    "$FIRST_GROUP"
  # Developer ID profiles carry the team-prefixed macOS application identifier.
  verify_signed_entitlement_value "$AGENT_APP" "credential-agent" \
    "$AGENT_PROFILE_IDENTIFIER_KEY" "$AGENT_APPLICATION_IDENTIFIER"
  MIN_KEYS=2
  verify_ent "$BROKER_APP" "credential-broker" \
    "com.apple.security.app-sandbox" \
    "com.apple.security.temporary-exception.mach-register.global-name" \
    "2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc"
  verify_signed_entitlement_bool "$BROKER_APP" "credential-broker" \
    "com.apple.security.app-sandbox" "true"
  verify_signed_entitlement_array_exact "$BROKER_APP" "credential-broker" \
    "com.apple.security.temporary-exception.mach-register.global-name" \
    "2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc"
else
  verify_no_restricted_entitlements() {
    local target="$1" label="$2"
    local dump="$OUT_DIR/.adhoc-ent-$label.plist"
    codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null
    local rc=$?
    [ $rc -eq 0 ] || die "$label: adhoc entitlements を読み出せない (rc=$rc)"
    if [ -s "$dump" ] && grep -qE \
      "com.apple.developer.networking.networkextension|com.apple.developer.system-extension.install" "$dump"; then
      die "$label: adhoc 署名に restricted entitlement が残っている"
    fi
    rm -f "$dump"
    ok "$label: adhoc 署名に restricted entitlement なし"
  }
  verify_no_restricted_entitlements "$APP" "app"
  verify_no_restricted_entitlements "$SYSEX" "sysex"
  verify_no_restricted_entitlements "$AGENT_APP" "credential-agent"
  verify_no_restricted_entitlements "$BROKER_APP" "credential-broker"
  ok "credential-agent: adhoc lane skips profile application-identifier assertion"
fi

# sysex 側に install 権限が**無い**ことも確かめる（在ったら設計が崩れている）。
codesign -d --entitlements - --xml "$SYSEX" 2>/dev/null | grep -q "system-extension.install"
[ $? -ne 0 ] && ok "sysex: system-extension.install が無い（正しい）" \
             || bad "sysex: system-extension.install が在る（アプリ側だけが持つべき）"
[ "$FAILED" -eq 0 ] || die "$FAILED entitlement assertion(s) failed"

# ─────────────────────────────────────────────────────────────────────────
# ★ 組み上がったバイナリ自身に SF Symbols 名の実在を検査させる。
#   存在しない symbol 名は例外にならず**無言で空白**として描かれる。
step "SF Symbols catalog check（組み上がったバイナリを実行する）"
"$APP/Contents/MacOS/$EXECUTABLE" --verify-symbols
RC=$?
[ $RC -eq 0 ] || die "--verify-symbols exited $RC"
ok "--verify-symbols exit 0"

# ★ 出荷版が probe フラグを**名指しで拒否する**ことを、実成果物で確かめる。
#   R4-3 で probe 入口を #if の内側へ移したので、拒否が無いと probe フラグは
#   素通りして GUI が立ち、CLI から呼ぶ検証スクリプトが**無言でハングする**
#   （実測: reconnect-drop-drill.sh が出力ゼロで 70 秒経過した）。
#   拒否は exit 64（EX_USAGE）。GUI が立ってしまうと 10 秒で timeout させて die する。
if [ "$PROBES" = "0" ]; then
  "$APP/Contents/MacOS/$EXECUTABLE" --profile-list >"$OUT_DIR/.probe-reject.out" 2>&1 &
  REJECT_PID=$!
  REJECT_DONE=0
  for _ in $(seq 1 20); do
    kill -0 "$REJECT_PID" 2>/dev/null || { REJECT_DONE=1; break; }
    sleep 0.5
  done
  if [ "$REJECT_DONE" -ne 1 ]; then
    kill -9 "$REJECT_PID" 2>/dev/null
    wait "$REJECT_PID" 2>/dev/null
    rm -f "$OUT_DIR/.probe-reject.out"
    die "出荷版が probe フラグを拒否せず終了しなかった（GUI が立った = 無言ハング）"
  fi
  wait "$REJECT_PID" 2>/dev/null
  RC=$?
  rm -f "$OUT_DIR/.probe-reject.out"
  [ $RC -eq 64 ] && ok "出荷版は probe フラグを拒否した（exit 64）" \
                 || die "出荷版の probe フラグ拒否が exit ${RC}（64 を期待）"
fi

# 最後の自己検査後に、署名を独立してもう一度検証する。前段の検証が
# PASS でも、その後の処理で bundle が変われば出荷してはならない。
step "最終署名検証（app + system extension）"
for FINAL_TARGET in "$APP" "$SYSEX" "$AGENT_APP" "$BROKER_APP"; do
  codesign --verify --deep --strict --verbose=2 "$FINAL_TARGET" 2>&1 | sed 's/^/  | /'
  FINAL_STATUS=("${PIPESTATUS[@]}")
  FINAL_RC="${FINAL_STATUS[0]}"
  FINAL_TEE_RC="${FINAL_STATUS[1]}"
  [ "$FINAL_TEE_RC" -eq 0 ] || die "最終署名検証の出力処理に失敗した (rc=${FINAL_TEE_RC})"
  [ "$FINAL_RC" -eq 0 ] || die "最終署名検証が失敗した: $FINAL_TARGET (rc=${FINAL_RC})"
  ok "最終署名検証: $(basename "$FINAL_TARGET") exit 0"
done
if [ "$MODE" = "devid" ] && [ "$TIMESTAMP_MODE" != "off" ]; then
  for FINAL_TARGET in "$APP" "$SYSEX" "$AGENT_APP" "$BROKER_APP"; do
    FINAL_TS=$(codesign -dvvv "$FINAL_TARGET" 2>&1 | grep -c '^Timestamp=')
    [ "$FINAL_TS" -ge 1 ] || die "最終署名検証で secure timestamp が無い: $FINAL_TARGET"
    ok "最終署名検証: $(basename "$FINAL_TARGET") に secure timestamp あり"
  done
fi
if [ "$M1_OVERRIDE_ACTIVE" = "1" ]; then
  [ -f "$M1_BUNDLE_MARKER" ] && [ -s "$M1_BUNDLE_MARKER" ] \
    || die "署名対象内の M1 検証印が最終成果物に無い: $M1_BUNDLE_MARKER"
  M1_CODE_RESOURCES="$APP/Contents/_CodeSignature/CodeResources"
  [ -f "$M1_CODE_RESOURCES" ] || die "app の CodeResources が無い: $M1_CODE_RESOURCES"
  plutil -p "$M1_CODE_RESOURCES" 2>/dev/null | grep -qF "Resources/$M1_MARKER_NAME.txt"
  M1_CODE_RC=$?
  [ "$M1_CODE_RC" -eq 0 ] || die "M1 検証印が CodeResources に含まれていない"
  ok "M1 verification marker is present in app CodeResources"
fi

echo "OK  $APP"
echo "    署名: $MODE / entitlements: $VARIANT"
echo
if [ "$M1_OVERRIDE_ACTIVE" = "1" ]; then
  M1_ZIP="$OUT_DIR/SSTPClient-M1-verification.zip"
  echo "⚠️⚠️ これは M1 ローカル検証ビルドです。第三者配布・公開・常用インストールは禁止です。"
  echo "    出力名に (M1 verification) を含み、外側と署名対象内の両方に配布禁止の印があります。"
  echo "    M1 対処の実機検証に限り、この専用名の zip を notarize/staple できます。"
  echo "      ditto -c -k --keepParent \"$APP\" \"$M1_ZIP\""
  echo "      xcrun notarytool submit \"$M1_ZIP\" --keychain-profile \"SSTP-NOTARY\" --wait"
  echo "      xcrun stapler staple \"$APP\""
  echo "    global lock: $M1_GLOBAL_LOCK"
  echo "    M1 の実測・記録更新・検証成果物の撤去が完了するまで、global lock は削除禁止です。"
  echo "    marker内容を確認した後の明示的cleanup例:"
  echo "      rm -f \"$M1_GLOBAL_LOCK/LOCK\" && rmdir \"$M1_GLOBAL_LOCK\""
  echo "    検証が済み、出荷する場合は検証成果物を撤去して印を意図的に削除し、通常版を作り直してください。"
  echo
elif [ "$PROBES" = "1" ]; then
  echo "⚠️ これは probe 検証ビルドです。配布・notarize・常用インストールは禁止です。"
  echo
  echo "  ★ この版では **システム拡張を有効化できません**（実測 2026-08-31）:"
  echo "       REPLACING 0.15.0 -> 0.15.0"
  echo "       FAILED CODE_SIGNATURE_INVALID"
  echo "     SSTP_PROBES=1 は secure timestamp を外すので notarize できず、"
  echo "     notarize されていない拡張は有効化を拒否されます"
  echo "     （spctl: rejected source=Unnotarized Developer ID）。"
  echo "     systemextensionsctl developer は SIP 有効下では使えません。"
  echo
  echo "  ⇒ **拡張側の挙動は probe ビルドでは測れません。** アプリ側の probe"
  echo "     （--ui-*, --profile-*）は動きますが、拡張のコードを測るなら"
  echo "     出荷版（notarize 済み）に入る形で実装してください。"
  echo "  probe 版を /Applications に置いている場合は、まず撤去してください:"
  echo "       rm -rf \"/Applications/$APP_NAME.app\""
  echo "  出荷版を作り直して復帰する手順:"
  echo "       SSTP_PROBES=0 SSTP_SIGN=devid ./scripts/build-app.sh"
  echo "       ditto \"$OUT_DIR/$APP_NAME.app\" \"/Applications/$APP_NAME.app\""
  echo "  probe 拡張が動作していないことを確認してから出荷版を有効化してください:"
  echo "       systemextensionsctl list | grep -F \"$TUNNEL_ID\""
elif [ "$MODE" = "devid" ]; then
  # Keep the notarization submission archive distinct from the archive that
  # is released. The latter must be made only after the app has been stapled
  # and independently validated. build-app.sh prints this as a manual
  # operator runbook; it never submits to Apple or creates either ZIP.
  SUBMISSION_ZIP="$OUT_DIR/SSTPClient-notarization-submission.zip"
  FINAL_ZIP="$OUT_DIR/SSTPClient-final-distribution.zip"
  echo "次の段（手動 notarize / stapling / 配布。build-app.sh は自動 submit しません）:"
  echo "  1. notarize（SIP 有効なマシンでは必須。submission ZIP は配布しない）:"
  echo "       ditto -c -k --keepParent \"$APP\" \"$SUBMISSION_ZIP\""
  echo "       xcrun notarytool submit \"$SUBMISSION_ZIP\" --keychain-profile \"SSTP-NOTARY\" --wait"
  echo "       Accepted を確認してから次へ進む。"
  echo "  2. stapled ticket と Gatekeeper を検証する（失敗時は配布しない）:"
  echo "       xcrun stapler staple \"$APP\""
  echo "       xcrun stapler validate \"$APP\""
  echo "       spctl --assess --type execute --verbose=4 \"$APP\""
  echo "  3. stapled app から NEW final distribution ZIP を作る:"
  echo "       ditto -c -k --keepParent \"$APP\" \"$FINAL_ZIP\""
  echo "       配布するのは \"$FINAL_ZIP\" だけ。\"$SUBMISSION_ZIP\" は配布しない。"
  echo "  4. /Applications へ置く（拡張は /Applications 配下からしか有効化できない）:"
  echo "       ditto \"$APP\" \"/Applications/$APP_NAME.app\""
  echo "  5. 有効化して System Settings で承認する:"
  echo "       open \"/Applications/$APP_NAME.app\"   → 「システム拡張をインストール」"
else
  echo "起動（見た目の確認のみ。拡張は有効化できない）:"
  echo "  open \"$APP\""
fi
exit 0
