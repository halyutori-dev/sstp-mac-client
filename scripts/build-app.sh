#!/bin/bash
# build-app.sh — `SSTP Client.app` を組む。NetworkExtension の拡張を同梱する。
#
# 出力: build/SSTP Client.app （build/ は .gitignore 済み）
# scratch: build/swiftpm （`.build` とは別ロック。SSTP_SCRATCH_PATH で上書き可）
#
# 拡張の包み方（SSTP_PACKAGING で上書き可。計画 A §2.2）:
#   sysex  … システム拡張。`Contents/Library/SystemExtensions/*.systemextension`。
#            **root** で動く。Developer ID 直接配布向け。既定。
#   appex  … アプリ拡張。`Contents/PlugIns/*.appex`。**利用者権限**で動く。
#            Mac App Store 配布**専用**（Apple TN3134: app extension は "App Store only"）。
#   ★ 未知の値は既定へ倒さず die する。「appex を頼んだのに sysex が出来ていた」を
#     黙って起こさないため（成果物の形は後から見分けにくい）。
#
# 署名モード（SSTP_SIGN で上書き可）:
#   devid    … Developer ID Application で署名し、provisioning profile を 2 つ埋め込む。
#              **システム拡張を実際に有効化できるのはこちらだけ。**
#   adhoc    … ad-hoc 署名。GUI の見た目確認用。拡張は有効化できない。profile 不要。
#   dev      … Apple Development 証明書 + 開発 profile。ローカル実機用（配布不可）。
#   appstore … Apple Distribution 証明書 + App Store profile + `productbuild` で .pkg。
#   既定は「Developer ID の署名 ID と profile 2 本が揃っていれば devid、無ければ adhoc」。
#   SSTP_PROBES=1 は検証専用の別出力にし、secure timestamp を付けない。
#
# ★ adhoc では制限付き entitlement を**落として**署名する（F10 / 計画 A §1 の帰結）。
#   ad-hoc 署名のバイナリに NE / system-extension.install / keychain-access-groups を
#   付けると AMFI が exec 時に SIGKILL する（実測 exit 137）。adhoc は「見た目確認用」で
#   これらを認可されないので、持つ意味が無い。
#   さらに `com.apple.security.app-sandbox` も落とす（**WP4 実測 2026-09-08**）:
#   ad-hoc + sandbox では `--verify-symbols` が全項目 OK を印字した**あと exit() で
#   固まる**（25 秒で alarm。SIGKILL ではなくハング）。sandbox を外すと exit 0。
#   計画 A は 3 キーと書いているが、実測で 4 キー目が必要だった。
#
# entitlements の変種（SSTP_ENTITLEMENTS で上書き可）:
#   distribution … `packet-tunnel-provider-systemextension`（Developer ID 配布用。既定）
#   development  … `packet-tunnel-provider`（Apple Development 署名での開発用）
#   appstore     … `packet-tunnel-provider` + system-extension.install なし（appex 専用）
#   ★ この付け替え忘れが「Profile doesn't support Network Extensions」の正体なので、
#     ファイルを 3 本に分け、どちらを使ったかを必ず印字する。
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
TUNNEL_TARGET="SSTPTunnel"               # SwiftPM の product 名（PACKAGING で切替）
TUNNEL_ID="com.ratrun.sstpclient.tunnel" # bundle ID。sysex では**実行ファイル名も同一**
APP_ID="com.ratrun.sstpclient"
KEYCHAIN_SERVICE="com.ratrun.sstpclient.vpn"  # 保存済み項目の kSecAttrService（SSTPMacIdentity と同じ。変えない）
TEAM="2U5G544JTD"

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

# ── 拡張の包み方（計画 A §2.2）─────────────────────────────────────────────
PACKAGING="${SSTP_PACKAGING:-sysex}"
case "$PACKAGING" in
  sysex|appex) ;;
  *) echo "SSTP_PACKAGING must be 'sysex' or 'appex' (got '$PACKAGING')"; exit 1 ;;
esac
echo "  packaging         : $PACKAGING"

SYSEX_DIR="$APP/Contents/Library/SystemExtensions"
SYSEX="$SYSEX_DIR/$TUNNEL_ID.systemextension"
APPEX_DIR="$APP/Contents/PlugIns"
APPEX="$APPEX_DIR/$TUNNEL_ID.appex"

APP_PLIST_SRC="$REPO/Resources/SSTPApp/Info.plist"
TUNNEL_PLIST_SRC="$REPO/Resources/SSTPTunnel/Info.plist"
APPEX_PLIST_SRC="$REPO/Resources/SSTPTunnelAppex/Info.plist"

# ★ 以後は「拡張バンドル」を EXT_* で指す。**sysex 固有の検査だけ**を
#   `[ "$PACKAGING" = "sysex" ]` で囲む（`NEMachServiceName`、SYSX、
#   `systemextensionsctl` の版比較）。共通の検査を二重に書くとドリフトする。
if [ "$PACKAGING" = "appex" ]; then
  TUNNEL_TARGET="SSTPTunnelAppex"
  EXT_LABEL="appex"
  EXT_BUNDLE="$APPEX"
  EXT_EXEC_NAME="SSTPTunnelAppex"        # appex の CFBundleExecutable
  EXT_PLIST_SRC="$APPEX_PLIST_SRC"
else
  EXT_LABEL="sysex"
  EXT_BUNDLE="$SYSEX"
  EXT_EXEC_NAME="$TUNNEL_ID"             # sysex は実行ファイル名 = bundle ID
  EXT_PLIST_SRC="$TUNNEL_PLIST_SRC"
fi
EXT_BIN="$EXT_BUNDLE/Contents/MacOS/$EXT_EXEC_NAME"

PROFILE_DIR="${SSTP_PROFILE_DIR:-$REPO/tmp}"
# profile の実ファイル名は署名モードで決まる（計画 A §2.2 の表）。
# MODE が決まってから代入する（下の「署名モードの決定」節）。
APP_PROFILE="$PROFILE_DIR/SSTPClient_DevID.provisionprofile"
TUNNEL_PROFILE="$PROFILE_DIR/SSTPClient_Tunnel_DevID.provisionprofile"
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
# ★ WP21: 予測可能な `/tmp/…$$` ではなく mktemp（0600・衝突しない）。trap は直下で張る。
M1_TRACKED_DIFF_FILE=$(mktemp "${TMPDIR:-/tmp}/sstp-m1-tracked-diff.XXXXXX") \
  || { echo "tracked diff 用の一時ファイルを作れない: ${TMPDIR:-/tmp}"; exit 1; }
cleanup_m1_record() {
  rm -f "$M1_GATE_RECORD_LINES" "$M1_GATE_OUTPUT" \
    "$M1_HASH_BEFORE_FILE" "$M1_HASH_AFTER_FILE" "$M1_TRACKED_DIFF_FILE"
  # ★ adhoc 用に entitlement を落とした一時コピーは、die した経路でも残さない。
  #   残ると「正の entitlements」と見間違える（ファイル名は固定リテラルで書く —
  #   変数を使うと非 adhoc モードでは**ソースの entitlements を指す**）。
  rm -f "$OUT_DIR/.adhoc-app.entitlements" "$OUT_DIR/.adhoc-extension.entitlements"
  # ★ WP21: die した経路で残る作業ファイル（OUT_DIR 直下の隠しファイル）。どれも判定の
  #   途中経過で、次回の実行が古い内容を読むと偽の PASS/FAIL になる。固定名はリテラルで、
  #   名前が可変のもの（検査ラベルや実行ファイル名を含む）だけ glob にする。
  rm -f "$OUT_DIR/.dev-identities" "$OUT_DIR/.pp-app" "$OUT_DIR/.pp-ext" \
    "$OUT_DIR/.probe-type-names" "$OUT_DIR/.probe-name-bad" "$OUT_DIR/.probe-count" \
    "$OUT_DIR/.symbol-catalog-count" "$OUT_DIR"/.nm-* "$OUT_DIR"/.ent-*.plist "$OUT_DIR"/.ts-*.txt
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
  appstore)     APP_ENT="$REPO/Resources/SSTPApp/app-appstore.entitlements"
                TUNNEL_ENT="$REPO/Resources/SSTPTunnelAppex/appex.entitlements" ;;
  *) echo "SSTP_ENTITLEMENTS must be 'distribution', 'development' or 'appstore' (got '$VARIANT')"; exit 1 ;;
esac

# ── 組合せの規則（計画 A §2.2）────────────────────────────────────────────
# ★ **ゲートより前**で拒否する。組合せが破れた成果物は「署名は通るのに OS が拡張を
#   見つけられない」形で壊れるので、出来上がってから気づけない。
#   `scripts/test-build-app-shell.sh` の `sysex_with_appstore_entitlements` /
#   `appex_with_distribution_entitlements` が、この順序ごと固定している。
if [ "$PACKAGING" = "appex" ] && [ "$VARIANT" != "appstore" ]; then
  echo "SSTP_PACKAGING=appex は SSTP_ENTITLEMENTS=appstore のみ（got '$VARIANT'）"
  echo "  理由: appex は Mac App Store 配布専用で、system-extension.install も"
  echo "        -systemextension サフィックス付きの NE 値も認可されない（Apple TN3134）。"
  exit 1
fi
if [ "$PACKAGING" = "sysex" ] && [ "$VARIANT" = "appstore" ]; then
  echo "SSTP_PACKAGING=sysex では SSTP_ENTITLEMENTS=appstore を使えません（appex 専用）"
  echo '  理由: appstore entitlements は appex 用の値の組で、システム拡張は'
  echo '        packet-tunnel-provider-systemextension を要する（Apple TN3134）。'
  exit 1
fi

FAILED=0
step() { echo; echo "==> $*"; }
ok()   { echo "  PASS $*"; }
bad()  { echo "  FAIL $*"; FAILED=$((FAILED+1)); }
die()  { echo; echo "BUILD FAILED: $*"; exit 1; }

# BEGIN PRESENCE HELPERS
# ★ WP21: 「無い」を主張する検査は、producer の失敗を「無い」に倒してはならない。
#   `cmd | grep -q X; [ $? -ne 0 ] && ok "X が無い"` は、cmd が死んでも（SIGPIPE・権限・
#   keychain エラー）grep が rc 1 を返すので「無い（正しい）」の PASS になる（上のシェル規律が禁じる形）。
#   だから producer は先にファイルへ出し、その exit を読み、grep はファイルに対して rc で分ける。
#   presence_rc <判定の名前> <grep の引数…>: 0=在る / 1=無い を返し、それ以外
#   （grep 自体の失敗: ファイルを読めない・引数不正）は die する。
#   結果は rc で返すので、呼び出しは `presence_rc … ; RC=$?`（サブシェルにしない = die が効く）。
presence_rc() {
  local what="$1"; shift
  grep -q "$@"
  local rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) die "$what: grep が判定できなかった (rc=$rc)" ;;
  esac
}

# 署名済み成果物の secure timestamp 行（`Timestamp=`）の数を TS_COUNT に入れる。
# codesign 自身の失敗（読めない・署名が無い）は 0 件と区別して die する。
# （`codesign -dvvv … | grep -c` は codesign が死んでも 0 になり、`off` の検査を通してしまう。）
signature_timestamp_count() {
  local target="$1"
  local dump
  dump="$OUT_DIR/.ts-$(basename "$target").txt"
  codesign -dvvv "$target" > "$dump" 2>&1
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$dump"
    die "codesign -dvvv が $(basename "$target") を読めなかった (rc=$rc)"
  fi
  TS_COUNT=$(grep -c "^Timestamp=" "$dump")
  local grc=$?
  rm -f "$dump"
  [ "$grc" -le 1 ] || die "$(basename "$target") の timestamp 行を数えられなかった (grep rc=$grc)"
  TS_COUNT=$(printf '%s' "$TS_COUNT" | tr -d ' ')
}
# END PRESENCE HELPERS

# ─────────────────────────────────────────────────────────────────────────
step "署名モードの決定"
DEVID_IDENTITY="Developer ID Application: RYOSUKE KATO ($TEAM)"
HAVE_DEVID=0
security find-identity -v -p codesigning 2>/dev/null | grep -qF "$DEVID_IDENTITY"
[ $? -eq 0 ] && HAVE_DEVID=1
HAVE_DEVID_PROFILES=0
if [ -f "$APP_PROFILE" ] && [ -f "$TUNNEL_PROFILE" ]; then HAVE_DEVID_PROFILES=1; fi

# ★ 自動判定は従来どおり「Developer ID の ID と profile 2 本が揃えば devid」。
#   dev / appstore は**明示指定のときだけ**（証明書を勝手に選ばない）。
if [ -n "${SSTP_SIGN:-}" ]; then
  MODE="$SSTP_SIGN"
elif [ "$HAVE_DEVID" = "1" ] && [ "$HAVE_DEVID_PROFILES" = "1" ]; then
  MODE="devid"
else
  MODE="adhoc"
fi
case "$MODE" in
  devid|adhoc|dev|appstore) ;;
  *) echo "SSTP_SIGN must be 'devid', 'adhoc', 'dev' or 'appstore' (got '$MODE')"; exit 1 ;;
esac
# BEGIN TEST LABEL VALIDATION
# A private revision label is for local testing only, never a distribution tag.
TEST_LABEL="${SSTP_TEST_LABEL:-}"
case "$TEST_LABEL" in
  *[!a-zA-Z0-9._-]*) echo "SSTP_TEST_LABEL must use ASCII letters, digits, dot, underscore or hyphen"; exit 1 ;;
esac
if [ -n "$TEST_LABEL" ] && [ "$MODE" != "dev" ] && [ "$MODE" != "adhoc" ]; then
  echo "SSTP_TEST_LABEL is allowed only for dev or adhoc builds"
  exit 1
fi
# END TEST LABEL VALIDATION
if [ "$PACKAGING" = "sysex" ] && [ "$MODE" = "appstore" ]; then
  echo "SSTP_PACKAGING=sysex では SSTP_SIGN=appstore を使えません（App Store 配布は appex のみ）"
  exit 1
fi
# ★ WP4b P2 [監査指摘]: 自動判定で devid に落ちると（この Mac は F6 のとおり
#   Developer ID の署名 ID と profile 2 本を持つので、SSTP_SIGN を明示しない
#   appex ビルドは黙って devid を選んでしまう）ここへ到達し、下流の profile 検査で
#   **偶然**止まるだけだった。appex は Mac App Store 配布専用（Apple TN3134）で
#   Developer ID では署名できないので、この組合せを明示的に拒否する。
if [ "$PACKAGING" = "appex" ] && [ "$MODE" = "devid" ]; then
  die "SSTP_PACKAGING=appex は Developer ID では署名できません（App Store 配布のみ。SSTP_SIGN=adhoc|dev|appstore）"
fi

# 署名 ID と profile ファイル名はモードで決まる（計画 A §2.2 の表）。
# 実在の確認は preflight（ゲートより後）で行う — dev / appstore の証明書は
# この Mac には無い（F6）ので、ゲート判定の印字より先に die させない。
case "$MODE" in
  devid)
    IDENTITY="$DEVID_IDENTITY"
    APP_PROFILE="$PROFILE_DIR/SSTPClient_DevID.provisionprofile"
    TUNNEL_PROFILE="$PROFILE_DIR/SSTPClient_Tunnel_DevID.provisionprofile" ;;
  dev)
    # ★ 判断が必要だった点: 計画 A は dev の署名 ID の**文字列**を決めていない。
    #   Apple Development 証明書の CN はチーム ID ではなく個人 ID を含むので
    #   （`Apple Development: <name> (<user id>)`）、`(2U5G544JTD)` では引けない。
    #   そこで接頭辞で引き、**ちょうど 1 件**でなければ die する（曖昧なら選ばない）。
    IDENTITY="Apple Development"
    APP_PROFILE="$PROFILE_DIR/SSTPClient_Dev.provisionprofile"
    TUNNEL_PROFILE="$PROFILE_DIR/SSTPClient_Tunnel_Dev.provisionprofile" ;;
  appstore)
    IDENTITY="Apple Distribution: RYOSUKE KATO ($TEAM)"
    INSTALLER_IDENTITY="3rd Party Mac Developer Installer: RYOSUKE KATO ($TEAM)"
    APP_PROFILE="$PROFILE_DIR/SSTPClient_AppStore.provisionprofile"
    TUNNEL_PROFILE="$PROFILE_DIR/SSTPClient_Tunnel_AppStore.provisionprofile" ;;
  adhoc)
    IDENTITY="-" ;;
esac
# profile を埋め込むモード（adhoc は埋め込まない）。
EMBEDS_PROFILE=0
case "$MODE" in devid|dev|appstore) EMBEDS_PROFILE=1 ;; esac
HAVE_PROFILES=0
if [ -f "$APP_PROFILE" ] && [ -f "$TUNNEL_PROFILE" ]; then HAVE_PROFILES=1; fi

echo "  Developer ID あり : $HAVE_DEVID"
echo "  profile 2 本あり  : $HAVE_PROFILES  ($PROFILE_DIR)"
echo "  → モード          : $MODE"
echo "  entitlements      : $VARIANT"
echo "    app       : $(basename "$APP_ENT")"
echo "    extension : $(basename "$TUNNEL_ENT")"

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
# ★ WP4b P3 [監査指摘]: MODE=appstore で明示的に SSTP_TIMESTAMP=off を選ぶと
#   DISTRIBUTABLE=0 になり（devid|appstore かつ timestamp あり かつ非 probe だけが
#   対象なので）、M1 の VERDICT/RESOLUTION 出荷ゲートを素通りする。KEYCHAIN_LANE
#   検査は MODE=appstore なら DISTRIBUTABLE と無関係に必ず走るが、M1 ゲートは
#   そうではない。App Store 提出物で secure timestamp を外す正当な理由は無いので、
#   ここで構造的に拒否する（ローカル検証の逃げ道を devid 同様に開けない）。
if [ "$MODE" = "appstore" ] && [ "${SSTP_TIMESTAMP:-}" = "off" ]; then
  die "SSTP_SIGN=appstore では SSTP_TIMESTAMP=off を使えません"
fi

M1_BUNDLE_VERSION=$(plutil -extract CFBundleVersion raw -o - "$EXT_PLIST_SRC" 2>/dev/null)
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
    printf 'packaging: %s\n' "$PACKAGING"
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
#
# ★ appstore モードも配布経路である（.pkg が App Store Connect へ上がる）。
#   だから DISTRIBUTABLE の集合は {devid, appstore}。dev は配布不可なので対象外。
DISTRIBUTABLE=0
case "$MODE" in
  devid|appstore)
    if [ "$PROBES" = "0" ] && [ "$TIMESTAMP_MODE" != "off" ]; then
      DISTRIBUTABLE=1
    fi ;;
esac

# ── keychain-reference lane の実測記録（App Store 成果物の前提。計画 A WP4-8）──
#
# ★ appex の keychainReference lane が「別 OS ユーザーから読めない」ことは
#   **実機でしか決まらない**（U2）。測っていないのに App Store 成果物を作れると、
#   未測定が「出荷済みの保証」に化ける。だから MODE=appstore では
#   `docs/security-measurements.md` に実測の記録行を要求する。
#   記録の書き方は §5 手順 7（利用者ゲート）。
if [ "$MODE" = "appstore" ]; then
  step "keychain lane の実測記録（App Store 成果物の前提）"
  # Legacy cross-user records do not certify private-v2 credentials. Keep the
  # release blocked until migration, isolation, and failure-recovery are audited.
  grep -qxF 'PRIVATE_V2_RELEASE: VERIFIED' "$REPO/docs/appstore-credential-implementation.md" \
    || die "private-v2 の移行・分離・障害回復の出荷検証が未完了です"
  [ -f "$SECURITY_MEASUREMENTS" ] || die "測定記録が無い: $SECURITY_MEASUREMENTS"
  # ★ ここはパイプだが、判定に使うのは exit ではなく**行数**である。
  #   sed / grep のどちらが失敗しても件数は 1 にならないので fail-closed。
  #   行頭空白を除いた完全一致（`grep -x`）にしてある — 散文中に埋め込んだ言及や
  #   「まだ測っていない」と書いた行が記録として通ってしまわないように。
  KEYCHAIN_LANE_COUNT=$(sed -E 's/^[[:space:]]+//' "$SECURITY_MEASUREMENTS" \
    | grep -cxF 'KEYCHAIN_LANE: MEASURED-DENIED')
  KEYCHAIN_LANE_COUNT=$(printf '%s' "$KEYCHAIN_LANE_COUNT" | tr -d ' ')
  if [ "$KEYCHAIN_LANE_COUNT" = "1" ]; then
    ok "KEYCHAIN_LANE: MEASURED-DENIED をちょうど 1 行見つけた"
  else
    echo
    echo "  App Store 成果物は keychain-reference lane の cross-user 実測が"
    echo "  済むまで作れません（U2 は実機でしか決まらない）。"
    echo "  記録: $SECURITY_MEASUREMENTS"
    echo "  手順: docs/appex-device-gate.md（§5 手順 6〜7）を実施し、"
    echo "        両方成立したら行頭から次の 1 行だけを M3 節に書く:"
    echo "          KEYCHAIN_LANE: MEASURED-DENIED"
    die "KEYCHAIN_LANE: MEASURED-DENIED の記録が ${KEYCHAIN_LANE_COUNT} 行（ちょうど 1 行を要求）"
  fi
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
  echo "  release gate: 対象（${MODE} 署名 + secure timestamp + 非 probe = 配布可能）"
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
  if [ "$MODE" != "devid" ] && [ "$MODE" != "appstore" ]; then
    echo "  release gate: 対象外（署名モードが ${MODE}。配布署名 devid / appstore ではない）"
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

mkdir -p "$OUT_DIR"
[ $? -eq 0 ] || die "作業ディレクトリを作成できない: $OUT_DIR"
if [ "$EMBEDS_PROFILE" = "1" ]; then
  # ★ 署名 ID の実在をモードごとに確かめる。dev は CN にチーム ID を含まないので
  #   接頭辞で引き、**ちょうど 1 件**でなければ die する（曖昧なら選ばない）。
  if [ "$MODE" = "dev" ]; then
    security find-identity -v -p codesigning 2>/dev/null \
      | grep -oE '"Apple Development[^"]*"' | sed 's/^"//; s/"$//' | sort -u \
      > "$OUT_DIR/.dev-identities"
    if [ -n "${SSTP_DEV_IDENTITY:-}" ]; then
      grep -qxF "$SSTP_DEV_IDENTITY" "$OUT_DIR/.dev-identities" \
        || die "SSTP_DEV_IDENTITY must match an installed Apple Development identity exactly"
      printf '%s\n' "$SSTP_DEV_IDENTITY" > "$OUT_DIR/.dev-identities"
    fi
    DEV_ID_COUNT=$(grep -c . "$OUT_DIR/.dev-identities" | tr -d ' ')
    if [ "$DEV_ID_COUNT" != "1" ]; then
      echo "  見つかった Apple Development の署名 ID: $DEV_ID_COUNT 件"
      sed 's/^/    | /' "$OUT_DIR/.dev-identities"
      rm -f "$OUT_DIR/.dev-identities"
      die "SSTP_SIGN=dev には Apple Development の署名 ID がちょうど 1 件必要（F6: この Mac には無い）"
    fi
    IDENTITY=$(cat "$OUT_DIR/.dev-identities")
    rm -f "$OUT_DIR/.dev-identities"
    ok "署名 ID: $IDENTITY"
  else
    security find-identity -v -p codesigning 2>/dev/null | grep -qF "$IDENTITY"
    [ $? -eq 0 ] || die "$MODE を要求されたが署名 ID '$IDENTITY' が無い"
    ok "署名 ID: $IDENTITY"
  fi
  if [ "$MODE" = "appstore" ]; then
    security find-identity -v 2>/dev/null | grep -qF "$INSTALLER_IDENTITY"
    [ $? -eq 0 ] || die "appstore を要求されたが installer 署名 ID '$INSTALLER_IDENTITY' が無い"
    ok "installer 署名 ID: $INSTALLER_IDENTITY"
  fi
  [ "$HAVE_PROFILES" = "1" ] \
    || die "$MODE を要求されたが profile が揃っていない ($PROFILE_DIR: $(basename "$APP_PROFILE") / $(basename "$TUNNEL_PROFILE"))"
  # BEGIN PROFILE PREFLIGHT
  # ★ 変種と profile の整合を先に確認する。profile が
  #   `-systemextension` を認可していないのに distribution を使う、の逆もある。
  # ★ WP21: profile は**1 回だけ**ファイルへデコードし（exit を読む）、以降の判定は
  #   そのファイルへの grep の rc（0=在る / 1=無い / それ以外=die）で行う。
  #   以前は `security cms -D … | grep -q` を判定ごとに呼んでいたので、2 回目以降の
  #   デコードが死ぬと grep の rc 1 が「system-extension.install が無い（正しい）」の
  #   PASS に倒れた（不在の主張が fail-open）。一時ファイルは EXIT trap でも消える。
  PP_APP="$OUT_DIR/.pp-app"
  PP_EXT="$OUT_DIR/.pp-ext"
  # <profile> <デコード先>: デコード（exit を読む）→ networkextension の存在を確認する。
  decode_profile_checked() {
    security cms -D -i "$1" 2>/dev/null > "$2"
    [ $? -eq 0 ] || die "profile をデコードできない: $1"
    presence_rc "profile の networkextension" "networking.networkextension" "$2"
    [ $? -eq 0 ] || die "profile に networkextension entitlement が無い: $(basename "$1")"
    ok "profile に networkextension あり: $(basename "$1")"
  }
  decode_profile_checked "$APP_PROFILE" "$PP_APP"
  decode_profile_checked "$TUNNEL_PROFILE" "$PP_EXT"
  # system-extension.install は **sysex を導入するアプリ側の profile にのみ** 在るのが
  # 正しい形。appex では**どちらにも在ってはならない**（導入するものが無い）。
  presence_rc "app profile の system-extension.install" "system-extension.install" "$PP_APP"
  APP_PROFILE_HAS_INSTALL=$?
  if [ "$PACKAGING" = "sysex" ]; then
    [ "$APP_PROFILE_HAS_INSTALL" -eq 0 ] \
      && ok "app profile に system-extension.install あり" \
      || bad "app profile に system-extension.install が無い（App ID の capability 未設定）"
  else
    # A profile authorizes a superset; it does not grant unused entitlements.
    # The signed app's absence of system-extension.install is checked below.
    ok "appex: system-extension.install の不在は実際の署名で検証する"
  fi
  presence_rc "extension profile の system-extension.install" "system-extension.install" "$PP_EXT"
  EXT_PROFILE_HAS_INSTALL=$?
  [ "$EXT_PROFILE_HAS_INSTALL" -ne 0 ] && ok "extension profile に system-extension.install が無い（正しい）" \
                                       || bad "extension profile に system-extension.install が在る（想定外）"
  rm -f "$PP_APP" "$PP_EXT"
  # END PROFILE PREFLIGHT
  if [ "$MODE" = "dev" ]; then
    echo
    echo "  ⚠️  dev モード: ローカル実機用で **配布はできません**"
    echo "      （Apple Development 署名は App Store / Developer ID 配布の経路ではない）。"
  fi
else
  echo
  echo "  ⚠️  adhoc モード: GUI の見た目は確認できるが、**拡張は有効化できない**"
  echo "      （entitlement が認可されないため）。拡張を試すには devid / dev が必要。"
  echo "      制限付き entitlement 3 キーと app-sandbox は署名時に落とします（F10 / WP4 実測）。"
fi
[ "$FAILED" -eq 0 ] || die "$FAILED preflight assertion(s) failed"

# ─────────────────────────────────────────────────────────────────────────
step "preflight（ソース側の Info.plist）"
for P in "$APP_PLIST_SRC" "$EXT_PLIST_SRC"; do
  [ -f "$P" ] || die "Info.plist が無い: $P"
  plutil -lint "$P" >/dev/null
  [ $? -eq 0 ] && ok "plutil -lint clean: $(basename "$(dirname "$P")")/$(basename "$P")" \
               || die "plutil -lint がソースの Info.plist を拒否した: $P"
done

PLIST_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$APP_PLIST_SRC")
[ "$PLIST_EXEC" = "$EXECUTABLE" ] \
  && ok "app CFBundleExecutable = $EXECUTABLE" \
  || die "app CFBundleExecutable は '$PLIST_EXEC' だがバイナリ名は '$EXECUTABLE'"

APP_ID_PLIST=$(plutil -extract CFBundleIdentifier raw -o - "$APP_PLIST_SRC")
[ "$APP_ID_PLIST" = "$APP_ID" ] && ok "app CFBundleIdentifier = $APP_ID" \
                               || die "app CFBundleIdentifier が '$APP_ID_PLIST'（期待 ${APP_ID}）"

# 拡張の bundle ID は sysex / appex で共通。
TUN_ID=$(plutil -extract CFBundleIdentifier raw -o - "$EXT_PLIST_SRC")
[ "$TUN_ID" = "$TUNNEL_ID" ] || die "extension CFBundleIdentifier が '$TUN_ID'（期待 ${TUNNEL_ID}）"
# ★ アプリは拡張の ID を app Info.plist の `SSTPTunnelBundleIdentifier` から読む
#   （TunnelController / SystemExtensionInstaller）。ここが `TUNNEL_ID` と食い違うと、
#   アプリは存在しない ID の拡張を有効化しようとして失敗する（画面から原因が分からない）。
APP_TUNNEL_ID_PLIST=$(plutil -extract SSTPTunnelBundleIdentifier raw -o - "$APP_PLIST_SRC" 2>/dev/null)
[ "$APP_TUNNEL_ID_PLIST" = "$TUNNEL_ID" ] \
  && ok "app SSTPTunnelBundleIdentifier = $TUNNEL_ID" \
  || die "app Info.plist の SSTPTunnelBundleIdentifier が '$APP_TUNNEL_ID_PLIST'（期待 ${TUNNEL_ID}）"
TUN_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$EXT_PLIST_SRC")
if [ "$PACKAGING" = "sysex" ]; then
  # ★ 最重要: **システム拡張の**実行ファイル名は bundle ID と同一文字列でなければ
  #   ならない。ズレると有効化時に extensionNotFound になる（原因が分かりにくい）。
  [ "$TUN_EXEC" = "$TUN_ID" ] && ok "sysex CFBundleExecutable == CFBundleIdentifier ($TUN_ID)" \
                              || die "sysex の実行ファイル名 '$TUN_EXEC' が bundle ID '$TUN_ID' と違う"
else
  # appex は pluginkit が Info.plist の CFBundleExecutable を見るだけなので
  # bundle ID と同名にする必要はない。**組む実行ファイル名との一致**を見る。
  [ "$TUN_EXEC" = "$EXT_EXEC_NAME" ] && ok "appex CFBundleExecutable = $TUN_EXEC" \
    || die "appex CFBundleExecutable が '$TUN_EXEC'（組むのは '$EXT_EXEC_NAME'）"
fi

# ★ 拡張の bundle ID はアプリの bundle ID を接頭辞に持たねばならない
#   （sysex でも appex でも OS が課す）。
case "$TUNNEL_ID" in
  "$APP_ID".*) ok "extension の bundle ID は app の bundle ID を接頭辞に持つ" ;;
  *) die "extension '$TUNNEL_ID' が app '$APP_ID' の接頭辞関係を満たしていない" ;;
esac

if [ "$PACKAGING" = "sysex" ]; then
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
  [ "$TUN_PKG" = "SYSX" ] && ok "sysex CFBundlePackageType = SYSX" \
                          || die "sysex CFBundlePackageType が '$TUN_PKG'（期待 SYSX）"

  NEMACH=$(plutil -extract NetworkExtension.NEMachServiceName raw -o - "$TUNNEL_PLIST_SRC" 2>/dev/null)
  [ "$NEMACH" = "$TEAM.$TUNNEL_ID" ] && ok "NEMachServiceName = $NEMACH" \
    || die "NEMachServiceName が '$NEMACH'（期待 $TEAM.${TUNNEL_ID}）"
  NECLASS=$(plutil -extract NetworkExtension.NEProviderClasses.com\\.apple\\.networkextension\\.packet-tunnel raw -o - "$TUNNEL_PLIST_SRC" 2>/dev/null)
else
  # appex 側の対応物。`NSExtensionPrincipalClass` が sysex の `NEProviderClasses` と
  # **同じ文字列**であることは `ProviderClassNamePinTests` が固定し、その名前の
  # シンボルが実際にリンクされていることは後段の `nm` 検査が確かめる（U3）。
  TUN_PKG=$(plutil -extract CFBundlePackageType raw -o - "$APPEX_PLIST_SRC")
  [ "$TUN_PKG" = "XPC!" ] && ok "appex CFBundlePackageType = XPC!" \
                          || die "appex CFBundlePackageType が '$TUN_PKG'（期待 XPC!）"
  NEPOINT=$(plutil -extract NSExtension.NSExtensionPointIdentifier raw -o - "$APPEX_PLIST_SRC" 2>/dev/null)
  [ "$NEPOINT" = "com.apple.networkextension.packet-tunnel" ] \
    && ok "NSExtensionPointIdentifier = $NEPOINT" \
    || die "NSExtensionPointIdentifier が '$NEPOINT'（期待 com.apple.networkextension.packet-tunnel）"
  NECLASS=$(plutil -extract NSExtension.NSExtensionPrincipalClass raw -o - "$APPEX_PLIST_SRC" 2>/dev/null)
  # ★ `NEMachServiceName` は sysex 専用。appex に残っていたら設計が混ざっている。
  plutil -extract NetworkExtension raw -o - "$APPEX_PLIST_SRC" >/dev/null 2>&1
  [ $? -ne 0 ] && ok "appex に NetworkExtension 辞書が無い（sysex 専用のキー）" \
               || die "appex Info.plist に NetworkExtension 辞書が在る（sysex 専用）"
  NEMACH=""
fi
# ★ OS が実際に課す関係を pin する（実測で踏んだ）:
#   「NEMachServiceName キーは com.apple.security.application-groups エンタイトルメントに
#     あるアプリグループの内の 1 つが行頭についていなければなりません」
#     — NetworkExtensionErrorDomain Code=6
#   チーム ID 接頭辞だけでは不十分。App Group の宣言と、その接頭辞関係が必要。
#   plutil のキーパスはドットを escape しないと**空を返す**。空文字は case の
#   パターンとして何にでもマッチするので、そのままでは「OK」が空振りになる（踏んだ）。
APP_GROUPS_JSON=$(plutil -extract 'com\.apple\.security\.application-groups' json -o - "$TUNNEL_ENT" 2>/dev/null)
if [ -z "$APP_GROUPS_JSON" ]; then
  die "$TUNNEL_ENT に com.apple.security.application-groups が無い（NEMachServiceName / keychain-access-groups の前提）"
fi
FIRST_GROUP=$(printf '%s' "$APP_GROUPS_JSON" \
  | python3 -c 'import json,sys; v=json.load(sys.stdin); assert isinstance(v,list) and v and v[0], "empty"; print(v[0])' 2>/dev/null)
if [ -z "$FIRST_GROUP" ]; then
  die "app group の値が空。空文字は接頭辞判定を無条件に通してしまう"
fi
ok "app group: $FIRST_GROUP"
if [ "$PACKAGING" = "sysex" ]; then
  case "$NEMACH" in
    "$FIRST_GROUP"*) ok "NEMachServiceName は app group を接頭辞に持つ" ;;
    *) die "NEMachServiceName '$NEMACH' が app group '$FIRST_GROUP' で始まっていない" ;;
  esac
fi
# ★ 拡張は資格情報の場所を**自分の Info.plist から**読む（SDK は製品の値を持たない。キーが無ければ
#   接続しない）。swift test / local-e2e は拡張の Info.plist を読まないので、ここで値まで確かめる。
#   値は SSTPMacIdentity の定数と同じ（Swift 側の一致と golden は MacIdentityPinTests）。
#     sysex: SSTPRootCredentialDirectories（sstpcred が書く場所。順序も同じ）、keychain のキーは持たない
#     appex: SSTPKeychainAccessGroup = app group / SSTPKeychainService、root 専用ファイルの候補は持たない
# ★ `python3 -I`（PYTHON* の環境変数を無視する）と、assert ではなく明示の exit で判定する
#   （assert は PYTHONOPTIMIZE / -O で消え、検査が空振りで通る — 監査で実測）。
LANE_CHECK=$(python3 -I - "$EXT_PLIST_SRC" "$PACKAGING" "$FIRST_GROUP" "$KEYCHAIN_SERVICE" <<'PY' 2>&1
import plistlib, sys
path, packaging, group, service = sys.argv[1:5]
with open(path, "rb") as f:
    info = plistlib.load(f)
dirs_key, group_key, service_key = "SSTPRootCredentialDirectories", "SSTPKeychainAccessGroup", "SSTPKeychainService"
def fail(msg):
    print(msg)
    sys.exit(1)
if packaging == "sysex":
    want = ["/var/root/Library/Group Containers/" + group,
            "/Library/Application Support/com.ratrun.sstpclient", "/var/db/com.ratrun.sstpclient"]
    got = info.get(dirs_key)
    if got != want:
        fail(f"{dirs_key} = {got!r}（期待 {want!r}）")
    if group_key in info or service_key in info:
        fail("sysex に keychain のキーがある")
    print(f"{dirs_key} = {got!r}")
else:
    got_group, got_service = info.get(group_key), info.get(service_key)
    if got_group != group:
        fail(f"{group_key} = {got_group!r}（期待 {group!r}）")
    if got_service != service:
        fail(f"{service_key} = {got_service!r}（期待 {service!r}）")
    if dirs_key in info:
        fail("appex に root 専用ファイルの候補がある")
    print(f"{group_key} = {got_group} / {service_key} = {got_service}")
PY
) && ok "extension の資格情報の場所: $LANE_CHECK" \
  || die "extension の Info.plist の資格情報の場所が不正: $LANE_CHECK"
# macOS では app group 識別子はチーム ID で始まらなければならない。
case "$FIRST_GROUP" in
  "$TEAM".*) ok "app group はチーム ID で始まる" ;;
  *) die "app group '$FIRST_GROUP' がチーム ID '$TEAM' で始まっていない" ;;
esac
# アプリ側にも同じ group が要る（XPC の相手側）。
grep -qF "$FIRST_GROUP" "$APP_ENT"
[ $? -eq 0 ] && ok "アプリ側の entitlements にも同じ app group がある" \
             || die "アプリ側の entitlements に app group '$FIRST_GROUP' が無い"

# ★ provider クラス名は sysex / appex で**同じ ObjC 名**を指す（計画 A §2.1 / U3）。
#   plist の値と、後段でリンク済み成果物から `nm` で確認するシンボル名を
#   **同じ変数**から作る（別々に書くとドリフトする）。
[ -n "$NECLASS" ] && ok "provider クラス名（${EXT_LABEL} Info.plist）= $NECLASS" \
                  || die "${EXT_LABEL} の Info.plist に provider クラス名の写像が無い"
PROVIDER_CLASS_SYMBOL="_OBJC_CLASS_\$_$NECLASS"

LSUI=$(plutil -extract LSUIElement raw -o - "$APP_PLIST_SRC" 2>/dev/null)
if [ -z "$LSUI" ] || [ "$LSUI" = "false" ] || [ "$LSUI" = "0" ]; then
  ok "LSUIElement is absent/false (window + Dock icon)"
else
  die "LSUIElement is '$LSUI'; the app must NOT be an accessory"
fi

for E in "$APP_ENT" "$TUNNEL_ENT"; do
  [ -f "$E" ] || die "entitlements が無い: $E"
  plutil -lint "$E" >/dev/null
  [ $? -eq 0 ] && ok "plutil -lint clean: $(basename "$E")" || die "entitlements が壊れている: $E"
done
[ "$FAILED" -eq 0 ] || die "$FAILED preflight assertion(s) failed"

# ─────────────────────────────────────────────────────────────────────────
step "swift build -c release（$EXECUTABLE と ${TUNNEL_TARGET}）"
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

for PROD in "$EXECUTABLE" "$TUNNEL_TARGET"; do
  # ★ `${A[@]+"${A[@]}"}` でなければならない（実測で踏んだ、2026-08-30）。
  #   素の `"${A[@]}"` は **bash 3.2 の `set -u` が空配列を unbound variable として
  #   殺す**。`#!/bin/bash` は macOS では 3.2.57 なので、`SSTP_PROBES=0`（既定の
  #   出荷版）のビルドが swift build に到達せず死んでいた。しかも死ぬ位置は
  #   probe シンボルの不在検査より手前で、**その検査が一度も走っていなかった。**
  #   回帰は scripts/test-build-app-shell.sh が実フラグメントを実行して見張る。
  BUILD_LOG="$OUT_DIR/.build-$PROD.log"
  # ★ `--force-resolved-versions`: 出荷物はコミットされた Package.resolved の SDK だけから作る
  #   （古い lockfile を黙って解決し直さない。食い違えば swift build が失敗する）。
  # ★ 出力は端末へ出しつつ捕まえる。判定は PIPESTATUS[0]（パイプは exit を握り潰す）。
  swift build -c release --scratch-path "$SCRATCH" --force-resolved-versions ${SWIFT_PROBE_ARGS[@]+"${SWIFT_PROBE_ARGS[@]}"} --product "$PROD" 2>&1 | tee "$BUILD_LOG"
  RC=${PIPESTATUS[0]}
  if [ $RC -ne 0 ] && grep -qE "$STALE_SCRATCH_PATTERN" "$BUILD_LOG"; then
    if [ "${SSTP_PURGE_STALE_SCRATCH:-0}" = "1" ]; then
      echo
      echo "  stale scratch を検出。SSTP_PURGE_STALE_SCRATCH=1 なので捨てて再試行します。"
      rm -rf "$SCRATCH"
      [ $? -eq 0 ] || die "scratch を捨てられなかった: $SCRATCH"
      swift build -c release --scratch-path "$SCRATCH" --force-resolved-versions ${SWIFT_PROBE_ARGS[@]+"${SWIFT_PROBE_ARGS[@]}"} --product "$PROD" 2>&1 | tee "$BUILD_LOG"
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
for B in "$BIN_DIR/$EXECUTABLE" "$BIN_DIR/$TUNNEL_TARGET"; do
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
PROBE_NAME_LIST="$REPO/Tests/SSTPMacPinTests/probe-type-names.txt"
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
step "バンドルを組む（拡張を内側に含めてから外側を署名する / ${EXT_LABEL}）"
rm -rf "$APP"
[ $? -eq 0 ] || die "cannot remove old bundle at $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" \
         "$EXT_BUNDLE/Contents/MacOS" "$EXT_BUNDLE/Contents/Resources"
[ $? -eq 0 ] || die "cannot create bundle directories"

# アプリ本体
cp "$BIN_DIR/$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE" || die "cannot copy app binary"
chmod +x "$APP/Contents/MacOS/$EXECUTABLE" || die "chmod +x failed (app)"
cp "$APP_PLIST_SRC" "$APP/Contents/Info.plist" || die "cannot copy app Info.plist"
# The source plist has no private label, so an ordinary rebuild cannot inherit
# the last development label from a previously signed output bundle.
if [ -n "$TEST_LABEL" ]; then
  plutil -replace SSTPTestLabel -string "$TEST_LABEL" "$APP/Contents/Info.plist" \
    || die "cannot write test label"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo" || die "cannot write PkgInfo"

# ★ アプリが**自分の形**を知るための唯一の入力（計画 A §2.3）。
#   署名より前に書く（署名対象に含める）。無い・壊れている場合の
#   アプリ側の解釈は sysex（現行の挙動を黙って変えない）。
plutil -replace SSTPPackaging -string "$PACKAGING" "$APP/Contents/Info.plist"
[ $? -eq 0 ] || die "app Info.plist へ SSTPPackaging を書けない"
WROTE_PACKAGING=$(plutil -extract SSTPPackaging raw -o - "$APP/Contents/Info.plist" 2>/dev/null)
[ "$WROTE_PACKAGING" = "$PACKAGING" ] \
  && ok "app Info.plist: SSTPPackaging = $WROTE_PACKAGING" \
  || die "app Info.plist の SSTPPackaging が '$WROTE_PACKAGING'（期待 '$PACKAGING'）"

# 拡張。★sysex はバイナリ名を bundle ID にリネームする（appex は CFBundleExecutable どおり）。
cp "$BIN_DIR/$TUNNEL_TARGET" "$EXT_BIN" || die "cannot copy extension binary"
chmod +x "$EXT_BIN" || die "chmod +x failed (extension)"
cp "$EXT_PLIST_SRC" "$EXT_BUNDLE/Contents/Info.plist" || die "cannot copy extension Info.plist"

if [ "$EMBEDS_PROFILE" = "1" ]; then
  cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile" || die "cannot embed app profile"
  cp "$TUNNEL_PROFILE" "$EXT_BUNDLE/Contents/embedded.provisionprofile" \
    || die "cannot embed extension profile"
  ok "profile を 2 箇所に埋め込んだ"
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
ARCH=$(uname -m)
for B in "$DEST_BIN" "$EXT_BIN"; do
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

for P in "$APP/Contents/Info.plist" "$EXT_BUNDLE/Contents/Info.plist"; do
  plutil -lint "$P" >/dev/null
  [ $? -eq 0 ] && ok "plutil -lint clean (bundled): ${P#$APP/}" || bad "bundled Info.plist rejected: $P"
done

# 拡張が正しい場所に在ること。ここがズレると OS は拡張を見つけられない。
[ -d "$EXT_BUNDLE" ] && ok "$EXT_LABEL at ${EXT_BUNDLE#$APP/}" \
                     || bad "$EXT_LABEL bundle が想定の場所に無い"
# ★ **他方**の場所が空であること。片方だけ組んだつもりで両方入ると、
#   OS がどちらを使うかは成果物を見ても分からない。
if [ "$PACKAGING" = "appex" ]; then
  [ ! -e "$SYSEX_DIR" ] && ok "Contents/Library/SystemExtensions が無い（appex では正しい）" \
                        || bad "appex なのに Contents/Library/SystemExtensions が在る"
  APPEX_COUNT=$(find "$APPEX_DIR" -maxdepth 1 -name '*.appex' | wc -l | tr -d ' ')
  [ "$APPEX_COUNT" = "1" ] && ok "Contents/PlugIns holds exactly one .appex" \
                           || bad "Contents/PlugIns holds $APPEX_COUNT .appex (expected 1)"
else
  [ ! -e "$APPEX_DIR" ] && ok "Contents/PlugIns が無い（sysex では正しい）" \
                        || bad "sysex なのに Contents/PlugIns が在る"
fi

MACOS_ENTRIES=$(find "$APP/Contents/MacOS" -type f | wc -l | tr -d ' ')
[ "$MACOS_ENTRIES" = "1" ] && ok "Contents/MacOS holds exactly one file" \
                           || bad "Contents/MacOS holds $MACOS_ENTRIES files (expected 1)"
# 開発用 CLI と管理ツールは製品バンドルに入れない。
for TOOL in sstpctl sstpcred; do
  STRAY=$(find "$APP" -name "*$TOOL*" -print | wc -l | tr -d ' ')
  [ "$STRAY" = "0" ] && ok "no $TOOL anywhere in the bundle" || bad "$STRAY $TOOL artefact(s)"
done

if [ "$EMBEDS_PROFILE" = "1" ]; then
  [ -f "$APP/Contents/embedded.provisionprofile" ] && ok "app に embedded.provisionprofile あり" \
                                                   || bad "app の profile が無い"
  [ -f "$EXT_BUNDLE/Contents/embedded.provisionprofile" ] \
    && ok "$EXT_LABEL に embedded.provisionprofile あり" \
    || bad "$EXT_LABEL の profile が無い"
fi

# ─────────────────────────────────────────────────────────────────────────
# ★ U3 のビルド時オラクル: **OS が plist の文字列で探すクラスが、実際に
#   リンク済み成果物の中に居るか**を確かめる。
#
#   provider は Swift から呼ばれず ObjC ランタイム越しに引かれるだけなので、
#   リンカがクラスを落としても**コンパイルは通り、実機で「拡張が起動しない」
#   形でしか分からない**。だから成果物のシンボルを直接見る。
#   入口ターゲットの `_ = PacketTunnelProvider.self` がその錨で、これはその検査。
#
# ★ appex はさらにエントリポイントを見る。`-e _NSExtensionMain` が効かないと
#   pluginkit が起動できない。**LC_MAIN の有無だけでは空振りする**
#   （どの実行ファイルにも LC_MAIN は在る）ので、LC_MAIN が指す先が
#   `_NSExtensionMain` のスタブであることまで確かめる（WP4 実測で確認）。
step "拡張バイナリのシンボル検査（$EXT_LABEL / plist の名前が実在するか）"
NM_EXT="$OUT_DIR/.nm-extension"
nm "$EXT_BIN" > "$NM_EXT"
RC=$?
[ $RC -eq 0 ] || { rm -f "$NM_EXT"; die "nm が $EXT_LABEL バイナリを検査できない (rc=$RC)"; }
NM_EXT_LINES=$(grep -c . "$NM_EXT" | tr -d ' ')
[ "$NM_EXT_LINES" -ge 500 ] \
  && ok "nm observation floor ($EXT_LABEL): $NM_EXT_LINES symbols (minimum 500)" \
  || { rm -f "$NM_EXT"; die "nm observation floor が不足 ($EXT_LABEL): $NM_EXT_LINES symbols"; }
PROVIDER_SYMBOL_COUNT=$(grep -cF -- "$PROVIDER_CLASS_SYMBOL" "$NM_EXT")
PROVIDER_SYMBOL_COUNT=$(printf '%s' "$PROVIDER_SYMBOL_COUNT" | tr -d ' ')
rm -f "$NM_EXT"
[ "$PROVIDER_SYMBOL_COUNT" -ge 1 ] \
  && ok "provider クラスシンボルあり: $PROVIDER_CLASS_SYMBOL ($PROVIDER_SYMBOL_COUNT)" \
  || die "provider クラスシンボルが無い: ${PROVIDER_CLASS_SYMBOL}（リンクから落ちている）"

if [ "$PACKAGING" = "appex" ]; then
  NM_UNDEF="$OUT_DIR/.nm-extension-undef"
  nm -u "$EXT_BIN" > "$NM_UNDEF"
  RC=$?
  [ $RC -eq 0 ] || { rm -f "$NM_UNDEF"; die "nm -u が appex バイナリを検査できない (rc=$RC)"; }
  grep -qxF '_NSExtensionMain' "$NM_UNDEF"
  RC=$?
  rm -f "$NM_UNDEF"
  [ $RC -eq 0 ] && ok "_NSExtensionMain を未定義参照として持つ（Foundation から解決）" \
                || die "appex が _NSExtensionMain を参照していない（リンカの -e が効いていない）"

  OTOOL_L="$OUT_DIR/.otool-l-extension"
  OTOOL_I="$OUT_DIR/.otool-I-extension"
  otool -l "$EXT_BIN" > "$OTOOL_L"
  RC=$?
  [ $RC -eq 0 ] || { rm -f "$OTOOL_L"; die "otool -l が appex バイナリを検査できない (rc=$RC)"; }
  otool -Iv "$EXT_BIN" > "$OTOOL_I"
  RC=$?
  [ $RC -eq 0 ] || { rm -f "$OTOOL_L" "$OTOOL_I"; die "otool -Iv が appex バイナリを検査できない (rc=$RC)"; }
  LC_MAIN_COUNT=$(grep -c 'cmd LC_MAIN' "$OTOOL_L" | tr -d ' ')
  if [ "$LC_MAIN_COUNT" != "1" ]; then
    rm -f "$OTOOL_L" "$OTOOL_I"
    die "appex の LC_MAIN が $LC_MAIN_COUNT 個（ちょうど 1 個を期待）"
  fi
  ok "LC_MAIN あり（1 個）"
  # LC_MAIN.entryoff は __TEXT の vmaddr からのオフセット。指す先のシンボルを引く。
  TEXT_VMADDR=$(awk '/segname __TEXT/{s=1} s && /vmaddr/{print $2; exit}' "$OTOOL_L")
  ENTRY_OFF=$(awk '/cmd LC_MAIN/{f=1} f && /entryoff/{print $2; exit}' "$OTOOL_L")
  if [ -z "$TEXT_VMADDR" ] || [ -z "$ENTRY_OFF" ]; then
    rm -f "$OTOOL_L" "$OTOOL_I"
    die "LC_MAIN の entryoff / __TEXT vmaddr を読めない（判定不能）"
  fi
  ENTRY_ADDR=$(python3 -c \
    'import sys; print("0x%016x" % (int(sys.argv[1], 16) + int(sys.argv[2])))' \
    "$TEXT_VMADDR" "$ENTRY_OFF" 2>/dev/null)
  if [ -z "$ENTRY_ADDR" ]; then
    rm -f "$OTOOL_L" "$OTOOL_I"
    die "エントリポイントのアドレスを計算できない（判定不能）"
  fi
  ENTRY_SYMBOL=$(awk -v a="$ENTRY_ADDR" '$1 == a { print $3; exit }' "$OTOOL_I")
  rm -f "$OTOOL_L" "$OTOOL_I"
  [ "$ENTRY_SYMBOL" = "_NSExtensionMain" ] \
    && ok "LC_MAIN のエントリは _NSExtensionMain のスタブ ($ENTRY_ADDR)" \
    || die "LC_MAIN のエントリが '$ENTRY_SYMBOL'（期待 _NSExtensionMain / addr ${ENTRY_ADDR}）"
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
#
# ★ この比較は **sysex 専用**である。appex は `/Library/SystemExtensions/` に staged
#   されないので `systemextensionsctl` に出ず、比較しても常に「未インストール」に
#   なる（＝何も測っていないのに緑に見える）。appex の入れ替えは pluginkit が
#   .app の再配置で面倒を見る。
if [ "$PACKAGING" = "sysex" ]; then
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
      echo "  対処: Resources/SSTPApp・Resources/SSTPTunnel・Resources/SSTPTunnelAppex の"
      echo "        3 つの Info.plist の CFBundleVersion を揃えて上げてから作り直す"
      echo "        （ProviderClassNamePinTests が 3 つの一致を要求する）:"
      echo "          plutil -replace CFBundleVersion -string \"$((BUILT_BUILD + 1))\" \\"
      echo "            Resources/SSTPApp/Info.plist Resources/SSTPTunnel/Info.plist \\"
      echo "            Resources/SSTPTunnelAppex/Info.plist"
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
else
  echo
  echo "==> 拡張のバージョン比較は appex では行わない"
  echo "  理由: appex は systemextensionsctl の管理下に無い（staged コピーが存在しない）。"
  echo "        比較しても常に「未インストール」になり、何も測らずに緑になる。"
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
if [ "$MODE" = "adhoc" ]; then
  SIGN_ARGS=(--force --sign - --timestamp=none)
else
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
fi

# ─────────────────────────────────────────────────────────────────────────
# ★ adhoc では**認可されない entitlement を落として**署名する（F10 / WP4 実測）。
#
#   実測（2026-09-08、この Mac）:
#     * 制限付き 3 キー（NE / system-extension.install / keychain-access-groups）を
#       ad-hoc 署名で付けると、AMFI が exec 時に SIGKILL する ⇒ exit 137。
#       provisioning profile を埋め込める .app でしか認可されない（F4）。
#     * さらに `com.apple.security.app-sandbox` も落とす必要があった。
#       ad-hoc + sandbox では `--verify-symbols` が全 13 件 OK を印字した**あと
#       exit() で固まる**（SIGKILL ではなくハング。25 秒 alarm で確認）。
#       sandbox を外すと exit 0。**計画 A は 3 キーと書いているが 4 キー目が必要だった。**
#   adhoc は script 冒頭で「GUI の見た目確認用」と宣言してあり、これらの権限を
#   認可されないので、持つ意味が無い（持つと成果物が起動できないだけ）。
ADHOC_STRIPPED_KEYS=(
  'com\.apple\.developer\.networking\.networkextension'
  'com\.apple\.developer\.system-extension\.install'
  'keychain-access-groups'
  'com\.apple\.security\.app-sandbox'
)
# ★ WP4b P2 [監査指摘]: この一覧と「署名後の不在検査（verify_ent_absent）」の
#   キー列挙が 2 つの鏡になり、ドリフトしうる状態だった。ADHOC_STRIPPED_KEYS を
#   **唯一の正**にし、不在検査はここから導出した素の文字列（plutil -remove 用の
#   バックスラッシュ escape を落としたもの。entitlements の XML には escape が
#   無いので、そのままでは grep -F が一致しない）を回す。
#   WP20: verify_ent* は引数の接頭辞でキー/値を区別するので、ここは全て `key:`。
ADHOC_STRIPPED_KEYS_PLAIN=()
for K in "${ADHOC_STRIPPED_KEYS[@]}"; do
  ADHOC_STRIPPED_KEYS_PLAIN+=("key:${K//\\/}")
done
SIGN_APP_ENT="$APP_ENT"
SIGN_EXT_ENT="$TUNNEL_ENT"
if [ "$MODE" = "adhoc" ]; then
  step "adhoc: 認可されない entitlement を落とした一時コピーで署名する"
  SIGN_APP_ENT="$OUT_DIR/.adhoc-app.entitlements"
  SIGN_EXT_ENT="$OUT_DIR/.adhoc-extension.entitlements"
  cp "$APP_ENT" "$SIGN_APP_ENT" || die "adhoc 用 app entitlements を作れない"
  cp "$TUNNEL_ENT" "$SIGN_EXT_ENT" || die "adhoc 用 extension entitlements を作れない"
  for F in "$SIGN_APP_ENT" "$SIGN_EXT_ENT"; do
    for K in "${ADHOC_STRIPPED_KEYS[@]}"; do
      # ★ 元から無いキーの -remove は非 0 で返る。**除去後の不在**を判定に使うので
      #   ここでは exit を読まない（読むと「元から無い」で die してしまう）。
      plutil -remove "$K" "$F" >/dev/null 2>&1
      plutil -extract "$K" raw -o - "$F" >/dev/null 2>&1
      [ $? -ne 0 ] || die "adhoc 用 entitlements から $K を落とせない: $F"
    done
    plutil -lint "$F" >/dev/null
    [ $? -eq 0 ] || die "adhoc 用 entitlements が壊れた: $F"
    # 観測床: 全部消してしまっていないこと（空 entitlements は判定不能）。
    NKEYS=$(plutil -convert xml1 -o - "$F" | grep -c '<key>' | tr -d ' ')
    [ "$NKEYS" -ge 2 ] \
      || die "adhoc 用 entitlements のキーが $NKEYS 個（最低 2 個。落としすぎ）"
    ok "adhoc entitlements: $(basename "$F") — 4 キーを除去し $NKEYS キー残った"
  done
fi

codesign "${SIGN_ARGS[@]}" --entitlements "$SIGN_EXT_ENT" "$EXT_BUNDLE"
RC=$?
[ $RC -eq 0 ] || die "codesign ($EXT_LABEL) exited $RC"
ok "$EXT_LABEL を署名した"

codesign "${SIGN_ARGS[@]}" --entitlements "$SIGN_APP_ENT" "$APP"
RC=$?
[ $RC -eq 0 ] || die "codesign (app) exited $RC"
ok "app を署名した"

codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | sed 's/^/  | /'
RC=${PIPESTATUS[0]}
[ $RC -eq 0 ] || die "codesign --verify --deep --strict exited $RC"
ok "codesign --verify --deep --strict exit 0"

# ★ secure timestamp が実際に入ったか。`codesign --timestamp` は Apple の
#   タイムスタンプ局への通信に失敗しても **exit 0 のまま警告だけ**出すことがある
#   （"A timestamp was expected but was not found." を実際に見た）。
#   notarize は secure timestamp を要求するので、ここで直接確認する。
if [ "$MODE" != "adhoc" ] && [ "$TIMESTAMP_MODE" != "off" ]; then
  for T in "$EXT_BUNDLE" "$APP"; do
    N=$(basename "$T")
    signature_timestamp_count "$T"
    TS="$TS_COUNT"
    [ "$TS" -ge 1 ] && ok "$N に secure timestamp あり" \
                    || bad "$N に secure timestamp が無い（notarize が通らない）"
  done
  [ "$FAILED" -eq 0 ] || die "$FAILED timestamp assertion(s) failed"
elif [ "$TIMESTAMP_MODE" = "off" ]; then
  # off を選んだなら**本当に無いこと**を確認する（意図と成果物を一致させる）。
  for T in "$EXT_BUNDLE" "$APP"; do
    N=$(basename "$T")
    signature_timestamp_count "$T"
    TS="$TS_COUNT"
    [ "$TS" -eq 0 ] && ok "$N: timestamp なし（SSTP_TIMESTAMP=off の意図どおり／配布不可）" \
                    || bad "$N: off を指定したのに timestamp が付いている"
  done
  [ "$FAILED" -eq 0 ] || die "$FAILED timestamp assertion(s) failed"
fi

# ─────────────────────────────────────────────────────────────────────────
# ★ ここが決定的な検証。`--entitlements` を渡したからといって付いたとは限らない。
#   署名後のバイナリから読み出して、期待するキーが実際に在ることを確かめる。
step "署名後の entitlements を読み出して検証する"
# BEGIN ENTITLEMENT VERIFY
# ★ WP20: 期待・不在の引数は**接頭辞付きの完全一致**で見る。以前は `grep -qF "$KEY"` の
#   部分一致で、`packet-tunnel-provider`（development / appstore の期待値）が
#   `packet-tunnel-provider-systemextension` だけの成果物でも PASS になっていた
#   （= 変種の取り違えを見逃す）。同様に app group `…sstpclient` が
#   `…sstpclient.tunnel` に、キー名が `<name>-extra` にも一致していた。
#     key:<名前>  → `<key>名前</key>` の完全一致
#     value:<値>  → `<string>値</string>` の完全一致
#   接頭辞の無い引数はキーか値か決められないので die（曖昧なまま通さない）。
#   codesign --xml の出力は空白を挟まない 1 行なので、タグ込みの固定文字列で足りる。
#   結果は ENT_PAT（grep -F 用）と ENT_NAME（表示名）に入れる（サブシェルだと die が効かない）。
ent_arg_pattern() {
  case "$1" in
    key:?*)   ENT_PAT="<key>${1#key:}</key>";         ENT_NAME="${1#key:}" ;;
    value:?*) ENT_PAT="<string>${1#value:}</string>";  ENT_NAME="${1#value:}" ;;
    *) die "verify_ent: 曖昧な引数 '$1'（key:<名前> か value:<値> の接頭辞が要る）" ;;
  esac
}

verify_ent() {
  local target="$1" label="$2"; shift 2
  local dump="$OUT_DIR/.ent-$label.plist"
  # 曖昧な引数は codesign を呼ぶ前に弾く（読み出しの成否に関係なく決定的に die）。
  for KEY in "$@"; do ent_arg_pattern "$KEY"; done
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null
  if [ ! -s "$dump" ]; then rm -f "$dump"; bad "$label: entitlements を読み出せなかった（判定不能）"; return; fi
  # ★ `grep -c` は**行数**を数える。codesign の XML は 1 行で出てくるので、
  #   grep -c だと常に 1 になり観測床が機能しない（実際にそう書いて踏んだ）。
  #   出現数を数え、期待キー数に足りているかまで見る。
  local nkeys
  nkeys=$(grep -o "<key>" "$dump" | wc -l | tr -d ' ')
  if [ "$nkeys" -lt "$MIN_KEYS" ]; then
    bad "$label: entitlements のキーが $nkeys 個（最低 $MIN_KEYS 個を期待）— 判定不能"
    grep -oE "<key>[^<]+</key>" "$dump" | sed 's/<[^>]*>//g' | sed 's/^/  | /'
    rm -f "$dump"
    return
  fi
  ok "$label: $nkeys キーを読み出した（観測床 OK / 最低 ${MIN_KEYS}）"
  grep -oE "<key>[^<]+</key>" "$dump" | sed 's/<[^>]*>//g' | sed 's/^/  | /' 
  for KEY in "$@"; do
    ent_arg_pattern "$KEY"
    presence_rc "$label: $ENT_NAME" -F "$ENT_PAT" "$dump"
    [ $? -eq 0 ] && ok "$label: $ENT_NAME あり" || bad "$label: $ENT_NAME が**無い**"
  done
  rm -f "$dump"
}

# ★ 不在を検査する版。**adhoc では方向が逆になる**（落としたキーが本当に
#   付いていないこと）。「渡さなかったから付いていないはず」では判定にならない
#   ので、署名後のバイナリから読み出して確かめる。
verify_ent_absent() {
  local target="$1" label="$2"; shift 2
  local dump="$OUT_DIR/.ent-absent-$label.plist"
  # 引数の形式は verify_ent と同じ（key:/value: の完全一致。接頭辞なしは die）。
  for KEY in "$@"; do ent_arg_pattern "$KEY"; done
  # メッセージの文脈句。既定は adhoc（従来どおり）。変種の取り違え検査では呼び出し側が差し替える。
  local ok_note="${ENT_ABSENT_OK_NOTE-adhoc では正しい}"
  local bad_note="${ENT_ABSENT_BAD_NOTE-adhoc では認可されず exec で殺される}"
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null
  if [ ! -s "$dump" ]; then rm -f "$dump"; bad "$label: entitlements を読み出せなかった（判定不能）"; return; fi
  local nkeys
  nkeys=$(grep -o "<key>" "$dump" | wc -l | tr -d ' ')
  if [ "$nkeys" -lt "$MIN_KEYS" ]; then
    bad "$label: entitlements のキーが $nkeys 個（最低 $MIN_KEYS 個を期待）— 判定不能"
    grep -oE "<key>[^<]+</key>" "$dump" | sed 's/<[^>]*>//g' | sed 's/^/  | /'
    rm -f "$dump"
    return
  fi
  ok "$label: $nkeys キーを読み出した（観測床 OK / 最低 ${MIN_KEYS}）"
  grep -oE "<key>[^<]+</key>" "$dump" | sed 's/<[^>]*>//g' | sed 's/^/  | /'
  for KEY in "$@"; do
    ent_arg_pattern "$KEY"
    presence_rc "$label: $ENT_NAME" -F "$ENT_PAT" "$dump"
    [ $? -ne 0 ] && ok "$label: $ENT_NAME が**無い**（${ok_note}）" \
                 || bad "$label: $ENT_NAME が在る（${bad_note}）"
  done
  rm -f "$dump"
}

# <署名済みバンドル> <entitlement キー名>: そのキーが付いているか。0=在る / 1=無い。
# ★ WP21: 以前は `codesign -d --entitlements - --xml … | grep -q` で、codesign が死んでも
#   grep の rc 1 が「無い（正しい）」の PASS になった。読み出し（exit と非空）を先に確かめ、
#   grep はファイルに対して rc で分ける（codesign の失敗・空の出力・grep の失敗は die）。
bundle_has_ent_key() {
  local target="$1" key="$2"
  local dump
  dump="$OUT_DIR/.ent-has-$(basename "$target").plist"
  codesign -d --entitlements - --xml "$target" > "$dump" 2>/dev/null
  local rc=$?
  if [ "$rc" -ne 0 ] || [ ! -s "$dump" ]; then
    rm -f "$dump"
    die "$(basename "$target"): entitlements を読み出せず $key の有無を判定できない (codesign rc=$rc)"
  fi
  presence_rc "$(basename "$target"): $key" -F "<key>$key</key>" "$dump"
  rc=$?
  rm -f "$dump"
  return "$rc"
}
# END ENTITLEMENT VERIFY

EXPECT_NE="packet-tunnel-provider"
[ "$VARIANT" = "distribution" ] && EXPECT_NE="packet-tunnel-provider-systemextension"

if [ "$MODE" = "adhoc" ]; then
  # ★ adhoc: 落とした 4 キーの**不在**が PASS 条件（F10 / WP4 実測）。
  #   app group は残るので、それを「読み出せている」証拠に使う。
  MIN_KEYS=2
  verify_ent_absent "$APP" "app" "${ADHOC_STRIPPED_KEYS_PLAIN[@]}"
  verify_ent_absent "$EXT_BUNDLE" "$EXT_LABEL" "${ADHOC_STRIPPED_KEYS_PLAIN[@]}"
  # 観測床（不在検査の空振り防止）: app group は**残っている**こと。
  MIN_KEYS=2
  verify_ent "$APP" "app-groups" \
    "key:com.apple.security.application-groups" \
    "value:$FIRST_GROUP"
  verify_ent "$EXT_BUNDLE" "$EXT_LABEL-groups" \
    "key:com.apple.security.application-groups" \
    "value:$FIRST_GROUP"
else
  # ★ 配布・開発署名では従来どおり**存在**を検査する。
  #   appstore variant のアプリは system-extension.install を持たない（appex は
  #   拡張を導入しない）ので、期待するキーの集合が変わる。
  if [ "$VARIANT" = "appstore" ]; then
    MIN_KEYS=5
    verify_ent "$APP" "app" \
      "key:com.apple.security.app-sandbox" \
      "key:com.apple.security.application-groups" \
      "value:$FIRST_GROUP" \
      "key:com.apple.developer.networking.networkextension" \
      "value:$EXPECT_NE" \
      "key:keychain-access-groups"
  else
    MIN_KEYS=6
    verify_ent "$APP" "app" \
      "key:com.apple.security.app-sandbox" \
      "key:com.apple.security.application-groups" \
      "value:$FIRST_GROUP" \
      "key:com.apple.developer.networking.networkextension" \
      "value:$EXPECT_NE" \
      "key:com.apple.developer.system-extension.install"
  fi

  MIN_KEYS=5
  verify_ent "$EXT_BUNDLE" "$EXT_LABEL" \
    "key:com.apple.security.app-sandbox" \
    "key:com.apple.security.application-groups" \
    "value:$FIRST_GROUP" \
    "key:com.apple.developer.networking.networkextension" \
    "value:$EXPECT_NE"

  # ★ WP20: development / appstore の期待値 `packet-tunnel-provider` は sysex 用の値
  #   `packet-tunnel-provider-systemextension` の部分文字列なので、上の存在検査だけでは
  #   「sysex 用の値で署名された development / appstore 成果物」を区別できない
  #   （完全一致にしても「在る」しか言わない）。この変種では sysex 値の**不在**も確かめる。
  #   （ループにしてあるのは、adhoc 側の不在検査の呼び出しが ADHOC_STRIPPED_KEYS_PLAIN
  #   だけを読むことを固定する Swift の pin が、呼び出し行の字面を数えているため。
  #   ここを直書きの呼び出しにすると、その pin が数え違える。）
  if [ "$VARIANT" = "development" ] || [ "$VARIANT" = "appstore" ]; then
    for ABS_T in "$APP" "$EXT_BUNDLE"; do
      ENT_ABSENT_OK_NOTE="この変種の値として正しい" \
      ENT_ABSENT_BAD_NOTE="sysex 用の値で署名されている（Profile doesn't support Network Extensions になる）" \
        verify_ent_absent "$ABS_T" "$(basename "$ABS_T")-ne値" \
          "value:packet-tunnel-provider-systemextension"
    done
  fi

  # 拡張側に install 権限が**無い**ことも確かめる（在ったら設計が崩れている）。
  bundle_has_ent_key "$EXT_BUNDLE" "com.apple.developer.system-extension.install"
  [ $? -ne 0 ] && ok "$EXT_LABEL: system-extension.install が無い（正しい）" \
               || bad "$EXT_LABEL: system-extension.install が在る（アプリ側だけが持つべき）"
  # appex 配布ではアプリ側も持たない（導入すべき拡張が無い）。
  if [ "$VARIANT" = "appstore" ]; then
    bundle_has_ent_key "$APP" "com.apple.developer.system-extension.install"
    [ $? -ne 0 ] && ok "app: system-extension.install が無い（appex 配布では正しい）" \
                 || bad "app: system-extension.install が在る（appex は拡張を導入しない）"
  fi
fi
[ "$FAILED" -eq 0 ] || die "$FAILED entitlement assertion(s) failed"
rm -f "$OUT_DIR/.adhoc-app.entitlements" "$OUT_DIR/.adhoc-extension.entitlements"

# ─────────────────────────────────────────────────────────────────────────
# ★ 組み上がったバイナリ自身に SF Symbols 名の実在を検査させる。
#   存在しない symbol 名は例外にならず**無言で空白**として描かれる。
step "SF Symbols catalog check（組み上がったバイナリを実行する）"
"$APP/Contents/MacOS/$EXECUTABLE" --verify-symbols
RC=$?
[ $RC -eq 0 ] || die "--verify-symbols exited $RC"
ok "--verify-symbols exit 0"

# ─────────────────────────────────────────────────────────────────────────
# Signed Data Protection Keychain validation. Only the appex path uses this store.
step "keychain self-test（組み上がったバイナリを実行する）"
if [ "$PACKAGING" = "appex" ] && [ "$MODE" != "adhoc" ]; then
  "$APP/Contents/MacOS/$EXECUTABLE" --keychain-selftest
  KEYCHAIN_SELFTEST_RC=$?
  case "$MODE" in
    dev|appstore)
      case "$KEYCHAIN_SELFTEST_RC" in
        0) ok "--keychain-selftest passed (Data Protection access group verified)" ;;
        *) die "--keychain-selftest exited ${KEYCHAIN_SELFTEST_RC}: signed builds require PASS" ;;
      esac
      ;;
  esac
else
  # ★ WP21: この段は appex かつ adhoc 以外でだけ走る（Data Protection キーチェーンは appex 専用、
  #   adhoc は署名が無く entitlement が認可されないので実行できない）。appex+devid は
  #   上のモード検査で既に die するので、case に `adhoc|devid)` の腕は要らない（絶対に通らない）。
  #   走らない理由は黙らず印字する。
  if [ "$PACKAGING" != "appex" ]; then
    echo "  対象外（SSTP_PACKAGING=$PACKAGING: Data Protection キーチェーンは appex 専用。sysex は root 専用ファイルの経路）"
  else
    echo "  対象外（SSTP_SIGN=$MODE: 署名が無く Data Protection キーチェーンの entitlement が認可されないため実行しない）"
  fi
fi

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
for FINAL_TARGET in "$APP" "$EXT_BUNDLE"; do
  codesign --verify --deep --strict --verbose=2 "$FINAL_TARGET" 2>&1 | sed 's/^/  | /'
  FINAL_STATUS=("${PIPESTATUS[@]}")
  FINAL_RC="${FINAL_STATUS[0]}"
  FINAL_TEE_RC="${FINAL_STATUS[1]}"
  [ "$FINAL_TEE_RC" -eq 0 ] || die "最終署名検証の出力処理に失敗した (rc=${FINAL_TEE_RC})"
  [ "$FINAL_RC" -eq 0 ] || die "最終署名検証が失敗した: $FINAL_TARGET (rc=${FINAL_RC})"
  ok "最終署名検証: $(basename "$FINAL_TARGET") exit 0"
done
if [ "$MODE" != "adhoc" ] && [ "$TIMESTAMP_MODE" != "off" ]; then
  for FINAL_TARGET in "$APP" "$EXT_BUNDLE"; do
    signature_timestamp_count "$FINAL_TARGET"
    FINAL_TS="$TS_COUNT"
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

# ─────────────────────────────────────────────────────────────────────────
# ★ App Store へは .app ではなく **署名済み installer package** を上げる。
#   （計画 A WP4-5 / §5 手順 8。アップロードは Transporter で利用者が行う。）
if [ "$MODE" = "appstore" ]; then
  step "productbuild（App Store 用 installer package）"
  PKG_OUT="$OUT_DIR/SSTPClient.pkg"
  rm -f "$PKG_OUT"
  productbuild --component "$APP" /Applications \
    --sign "$INSTALLER_IDENTITY" "$PKG_OUT"
  RC=$?
  [ $RC -eq 0 ] || die "productbuild exited $RC"
  [ -s "$PKG_OUT" ] || die "productbuild が空の .pkg を作った: $PKG_OUT"
  pkgutil --check-signature "$PKG_OUT" > "$OUT_DIR/.pkg-signature" 2>&1
  RC=$?
  [ $RC -eq 0 ] || { sed 's/^/  | /' "$OUT_DIR/.pkg-signature"; \
                     rm -f "$OUT_DIR/.pkg-signature"; die "pkgutil --check-signature exited $RC"; }
  grep -qF "$INSTALLER_IDENTITY" "$OUT_DIR/.pkg-signature"
  RC=$?
  sed 's/^/  | /' "$OUT_DIR/.pkg-signature"
  rm -f "$OUT_DIR/.pkg-signature"
  [ $RC -eq 0 ] && ok "productbuild: ${PKG_OUT}（installer 署名を確認した）" \
                || die "productbuild の .pkg が '$INSTALLER_IDENTITY' で署名されていない"
fi

echo "OK  $APP"
echo "    署名: $MODE / entitlements: $VARIANT / packaging: $PACKAGING"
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
elif [ "$MODE" = "appstore" ]; then
  echo "次の段（App Store へのアップロード。利用者ゲート）:"
  echo "  installer package: $OUT_DIR/SSTPClient.pkg"
  echo "  App Store Connect にレコードを作り、**Transporter.app** で上げてください。"
  echo "  （xcrun altool --upload-app は非推奨。docs/appex-device-gate.md 手順 8）"
elif [ "$MODE" = "dev" ]; then
  echo "次の段（appex のローカル実機確認。配布はできません）:"
  echo "  1. /Applications へ置く:"
  echo "       ditto \"$APP\" \"/Applications/$APP_NAME.app\""
  echo "  2. 一度起動してから拡張が登録されたことを確認する:"
  echo "       pluginkit -m -i $TUNNEL_ID"
  echo "  3. 接続してログを見る（docs/appex-device-gate.md 手順 5〜7）:"
  echo "       log show --last 5m --predicate 'subsystem == \"$TUNNEL_ID\"' --style compact"
elif [ "$MODE" = "devid" ]; then
  echo "次の段（システム拡張の有効化）:"
  echo "  1. notarize（SIP 有効なマシンでは必須）:"
  echo "       ditto -c -k --keepParent \"$APP\" \"$OUT_DIR/SSTPClient.zip\""
  echo "       xcrun notarytool submit \"$OUT_DIR/SSTPClient.zip\" --keychain-profile \"SSTP-NOTARY\" --wait"
  echo "       xcrun stapler staple \"$APP\""
  echo "  2. /Applications へ置く（拡張は /Applications 配下からしか有効化できない）:"
  echo "       ditto \"$APP\" \"/Applications/$APP_NAME.app\""
  echo "  3. 有効化して System Settings で承認する:"
  echo "       open \"/Applications/$APP_NAME.app\"   → 「システム拡張をインストール」"
else
  echo "起動（見た目の確認のみ。拡張は有効化できない）:"
  echo "  open \"$APP\""
  echo "  ★ adhoc は制限付き entitlement 4 キー（NE / system-extension.install /"
  echo "     keychain-access-groups / app-sandbox）を落として署名しています。"
  echo "     資格情報・VPN 構成・キーチェーンの挙動はこの版では測れません（F4 / F10）。"
fi
exit 0
