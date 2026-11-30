#!/bin/bash
# test-app-e2e.sh — scripts/app-e2e.sh（環境変数で走る macOS アプリの自動試験）の判定と後始末。
#
# ★ 実際の VPN には触れない。scutil / route / dig / log / security / sudo / pgrep / sleep と
#   sstpcred を PATH の先頭の偽物に差し替え、状態をファイルで持たせて走らせる。
#   見ること:
#     * 必須の環境変数が欠けたら名指しで rc=2（何も触らない）
#     * 正しい資格情報なら全項目 PASS、rc=0
#     * パスワードが argv に一度も載らない（sudo / sstpcred の argv を記録して照合）
#     * T-07 で誤ったパスワードを入れた後、**失敗しても**正しいパスワードへ戻す（trap）
#     * 691 がログに出なければ T-07 は FAIL（「つながらなかった」だけで合格にしない）
#     * 別の接続先を指す構成・アプリ起動中は、試験を始めずに rc=2
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
RUNNER="$REPO/scripts/app-e2e.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/app-e2e-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
FAILED=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; FAILED=$((FAILED + 1)); }

[ -f "$RUNNER" ] || { echo "FAIL scripts/app-e2e.sh が無い"; exit 1; }
# README の手順どおり `scripts/app-e2e.sh` で直接起動できること（実行権限）。
[ -x "$RUNNER" ] && pass "scripts/app-e2e.sh に実行権限がある" || fail "scripts/app-e2e.sh に実行権限が無い（chmod +x）"

STUB_PASSWORD="synthetic-pw-not-real-$$"

# ── 偽物の道具 ──────────────────────────────────────────────────────────────
make_stubs() {
  local BIN="$1" STATE="$2"
  mkdir -p "$BIN" "$STATE"
  : >"$STATE/argv.log"; : >"$STATE/tunnel.log"
  echo Disconnected >"$STATE/status"
  # 偽物は記録した argv の中にパスワードが出るかどうかを後で照合する。
  cat >"$BIN/security" <<EOF
#!/bin/bash
echo "security \$*" >>"$STATE/argv.log"
case " \$* " in *" -w "*) printf '%s\n' "$STUB_PASSWORD" ;; esac
exit 0
EOF
  cat >"$BIN/sudo" <<EOF
#!/bin/bash
echo "sudo \$*" >>"$STATE/argv.log"
[ "\${1:-}" = "-v" ] && exit 0
if [ "\${1:-}" = "-n" ]; then
  echo "\$PPID" >"$STATE/keepalive.pid"   # 延長ループ（サブシェル）の PID
  [ "\${STUB_SUDO_NV_OK:-0}" = 1 ] && exit 0; exit 1
fi
exec "\$@"
EOF
  cat >"$BIN/sstpcred" <<EOF
#!/bin/bash
echo "sstpcred \$*" >>"$STATE/argv.log"
read -r PW
if [ "\$PW" != "$STUB_PASSWORD" ]; then : >"$STATE/wrong_seen"
elif [ "\${STUB_FAIL_AFTER_WRONG:-0}" = 1 ] && [ -e "$STATE/wrong_seen" ]; then exit 1; fi
printf '%s' "\$PW" >"$STATE/cred"
echo "installed"
EOF
  cat >"$BIN/scutil" <<EOF
#!/bin/bash
[ "\${1:-}" = "--nc" ] || exit 1
case "\${2:-}" in
  list) printf '%s\n' "* (\$(cat "$STATE/status")) ABCD VPN (com.ratrun.sstpclient) \"\${STUB_VPN_NAME:-SSTP Client}\" [VPN:com.ratrun.sstpclient]"
        [ "\${STUB_DUPLICATE:-0}" = 1 ] && printf '%s\n' "* (Disconnected) EF01 VPN (com.ratrun.sstpclient) \"SSTP Client\" [VPN:com.ratrun.sstpclient]"
        true ;;
  show) printf '%s\n' "VPN <dictionary> {" "  NEProviderBundleIdentifier : com.ratrun.sstpclient.tunnel" "  RemoteAddress : \${STUB_REMOTE:-vpn.invalid}" "}" ;;
  status) cat "$STATE/status" ;;
  start)
    if [ "\$(cat "$STATE/cred" 2>/dev/null)" = "$STUB_PASSWORD" ] && [ "\${STUB_NEVER_CONNECT:-0}" != 1 ]; then
      echo Connected >"$STATE/status"
    else
      echo Disconnected >"$STATE/status"
      [ "\${STUB_INTERRUPT_ON_WRONG:-0}" = 1 ] && kill -INT \$PPID
      if [ "\${STUB_TS_691:-0}" = 1 ]; then
        # タイムスタンプのミリ秒が 691 で、認証拒否ではない失敗（以前の素朴な grep "691" は合格にした）。
        echo "2026-11-30 17:05:12.691 Df SSTP Tunnel[4242:9] session 失敗: tls: handshake failed" >>"$STATE/tunnel.log"
      elif [ "\${STUB_NO_691:-0}" != 1 ]; then
        # 拡張が実際に出す字面（AuthFailure.badCredentials の payload は Optional。ProviderFailureClassificationTests が固定）。
        echo "2026-11-30 17:05:12.100 Df SSTP Tunnel[4242:9] session 失敗: FAILED at=auth reason=badCredentials(msChapError: Optional(691))" >>"$STATE/tunnel.log"
      fi
    fi ;;
  stop) echo Disconnected >"$STATE/status" ;;
esac
EOF
  cat >"$BIN/route" <<EOF
#!/bin/bash
IP="\${3:-}"
if [ "\$(cat "$STATE/status")" = Connected ] && [ "\$IP" = "10.255.170.254" ]; then echo "  interface: utun7"
else echo "  interface: en0"; fi
EOF
  cat >"$BIN/dig" <<EOF
#!/bin/bash
if [ "\$(cat "$STATE/status")" = Connected ] && [ "\${STUB_DNS_FAIL:-0}" != 1 ]; then
  echo ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1"; exit 0
fi
echo ";; connection timed out; no servers could be reached"; exit 9
EOF
  cat >"$BIN/log" <<EOF
#!/bin/bash
cat "$STATE/tunnel.log"
EOF
  cat >"$BIN/pgrep" <<EOF
#!/bin/bash
[ "\${STUB_APP_RUNNING:-0}" = 1 ] && { echo 4242; exit 0; }
exit 1
EOF
  cat >"$BIN/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
  cat >"$BIN/openssl" <<'EOF'
#!/bin/bash
echo "0123456789abcdef0123456789abcdef"
EOF
  chmod +x "$BIN"/*
}

# 1 ケースを走らせる。$1=名前、残りは env の追加分。出力は $TMP/<名前>.out
run_case() {
  local NAME="$1"; shift
  local BIN="$TMP/$NAME/bin" STATE="$TMP/$NAME/state"
  make_stubs "$BIN" "$STATE"
  printf '%s' "${INITIAL_CRED:-old-real-pw-is-not-used}" >"$STATE/cred"
  env -i HOME="$HOME" PATH="$BIN:/usr/bin:/bin" LANG=ja_JP.UTF-8 LC_ALL=ja_JP.UTF-8 \
    SSTP_TEST_SSTPCRED="$BIN/sstpcred" \
    SSTP_TEST_PACKAGING=sysex SSTP_TEST_HOST=vpn.invalid SSTP_TEST_USER=synthetic-user \
    SSTP_TEST_KEYCHAIN_SERVICE=sstp-test SSTP_TEST_DNS_SERVER=10.255.170.254 \
    "$@" bash "$RUNNER" >"$TMP/$NAME.out" 2>&1
  echo $? >"$TMP/$NAME.rc"
}
rc_of() { cat "$TMP/$1.rc"; }
has() { grep -qF -- "$2" "$TMP/$1.out"; }

# ── 1. 必須の環境変数の欠如 ────────────────────────────────────────────────
run_case missing_env SSTP_TEST_HOST=
if [ "$(rc_of missing_env)" = 2 ] && has missing_env "SSTP_TEST_HOST"; then
  pass "必須の環境変数が欠けると名指しで rc=2"
else
  fail "必須の環境変数の欠如: rc=$(rc_of missing_env)"; sed 's/^/   | /' "$TMP/missing_env.out" | head -5
fi
if [ ! -s "$TMP/missing_env/state/argv.log" ]; then pass "欠如時は何も呼ばない"
else fail "欠如時に道具を呼んだ: $(head -2 "$TMP/missing_env/state/argv.log")"; fi

run_case bad_packaging SSTP_TEST_PACKAGING=both
[ "$(rc_of bad_packaging)" = 2 ] && has bad_packaging "SSTP_TEST_PACKAGING" \
  && pass "SSTP_TEST_PACKAGING の不正値は rc=2" || fail "SSTP_TEST_PACKAGING の不正値: rc=$(rc_of bad_packaging)"

# ── 2. 正常系（sysex）─────────────────────────────────────────────────────
run_case happy_sysex
if [ "$(rc_of happy_sysex)" = 0 ]; then pass "正しい資格情報なら rc=0"
else fail "正常系 rc=$(rc_of happy_sysex)"; sed 's/^/   | /' "$TMP/happy_sysex.out" | tail -15; fi
for ID in T-01 T-02 T-03 T-04a T-04b T-16 T-20 T-07; do
  has happy_sysex "SSTP-E2E $ID PASS" && pass "正常系 $ID PASS" || fail "正常系 $ID が PASS でない"
done
for ID in T-04c T-05 T-06; do
  has happy_sysex "SSTP-E2E $ID SKIP" && pass "$ID は macOS アプリでは SKIP（理由つき）" || fail "$ID が SKIP でない"
done
has happy_sysex "SSTP-E2E DONE pass=" && pass "集計行がある" || fail "集計行が無い"
if grep -qF -- "$STUB_PASSWORD" "$TMP/happy_sysex/state/argv.log" "$TMP/happy_sysex.out"; then
  fail "パスワードが argv か出力に出た"
else
  pass "パスワードは argv にも出力にも出ない"
fi
if [ "$(cat "$TMP/happy_sysex/state/cred")" = "$STUB_PASSWORD" ]; then pass "終了時の資格情報は正しいパスワード"
else fail "終了時の資格情報が正しいパスワードに戻っていない"; fi
grep -q "^sstpcred --install-file --user synthetic-user$" "$TMP/happy_sysex/state/argv.log" \
  && pass "sstpcred は --install-file --user だけで呼ばれる" || fail "sstpcred の呼び方が違う"
[ "$(cat "$TMP/happy_sysex/state/status")" = Disconnected ] && pass "終了時は切断している" || fail "終了時に接続が残っている"

# ── 3. T-07: 691 がログに出なければ FAIL、それでも正しいパスワードへ戻す ───────
run_case no_691 STUB_NO_691=1
if [ "$(rc_of no_691)" = 1 ] && has no_691 "SSTP-E2E T-07 FAIL"; then pass "691 が無ければ T-07 FAIL、rc=1"
else fail "691 無しの判定: rc=$(rc_of no_691)"; fi
[ "$(cat "$TMP/no_691/state/cred")" = "$STUB_PASSWORD" ] && pass "T-07 が失敗しても正しいパスワードへ戻す" \
  || fail "T-07 失敗時に誤ったパスワードが残った"

# ── 4. 接続できない ─────────────────────────────────────────────────────────
run_case never_connect STUB_NEVER_CONNECT=1
[ "$(rc_of never_connect)" = 1 ] && has never_connect "SSTP-E2E T-03 FAIL" \
  && pass "接続できなければ T-03 FAIL、rc=1" || fail "接続できない場合: rc=$(rc_of never_connect)"

run_case dns_fail STUB_DNS_FAIL=1
[ "$(rc_of dns_fail)" = 1 ] && has dns_fail "SSTP-E2E T-04a FAIL" \
  && pass "DNS が返らなければ T-04a FAIL" || fail "DNS 失敗の判定: rc=$(rc_of dns_fail)"

# ── 5. 前提の不一致では始めない ─────────────────────────────────────────────
run_case wrong_remote STUB_REMOTE=other.invalid
[ "$(rc_of wrong_remote)" = 2 ] && has wrong_remote "other.invalid" \
  && pass "構成が別の接続先を指していれば rc=2" || fail "接続先の不一致: rc=$(rc_of wrong_remote)"
if grep -q "^sstpcred" "$TMP/wrong_remote/state/argv.log"; then fail "前提の不一致なのに資格情報を書き換えた"
else pass "前提の不一致では資格情報に触れない"; fi

run_case app_running STUB_APP_RUNNING=1
[ "$(rc_of app_running)" = 2 ] && has app_running "SSTP Client" \
  && pass "アプリ起動中は rc=2（自動再接続と干渉する）" || fail "アプリ起動中: rc=$(rc_of app_running)"

run_case no_config STUB_VPN_NAME=Other
[ "$(rc_of no_config)" = 2 ] && pass "VPN 構成が無ければ rc=2" || fail "VPN 構成なし: rc=$(rc_of no_config)"

# ── 5b. T-07 の判定と後始末の強さ ─────────────────────────────────────────
run_case ts_691 STUB_TS_691=1
[ "$(rc_of ts_691)" = 1 ] && has ts_691 "SSTP-E2E T-07 FAIL" \
  && pass "タイムスタンプの 691 では T-07 を合格にしない" || fail "タイムスタンプの 691 で T-07: rc=$(rc_of ts_691)"

run_case restore_fails STUB_FAIL_AFTER_WRONG=1
if [ "$(rc_of restore_fails)" = 1 ] && has restore_fails "SSTP-E2E RESTORE-FAILED" \
   && has restore_fails "SSTP-E2E RESTORE FAIL"; then
  pass "正しいパスワードへ戻せなければ RESTORE を FAIL にし、終了時にも RESTORE-FAILED で rc=1"
else fail "戻せない場合: rc=$(rc_of restore_fails)"; tail -4 "$TMP/restore_fails.out" | sed 's/^/   | /'; fi

run_case interrupted STUB_INTERRUPT_ON_WRONG=1
if [ "$(rc_of interrupted)" != 0 ] && [ "$(cat "$TMP/interrupted/state/cred")" = "$STUB_PASSWORD" ]; then
  pass "誤ったパスワードを入れた後に中断されても、終了時に正しいパスワードへ戻す（trap）"
else fail "中断時の後始末: rc=$(rc_of interrupted) cred=$( [ "$(cat "$TMP/interrupted/state/cred")" = "$STUB_PASSWORD" ] && echo ok || echo wrong)"; fi

if [ "$(grep -c "SSTP-E2E T-07 " "$TMP/restore_fails.out")" = 1 ]; then pass "T-07 は 1 行だけ（後始末の失敗は別の ID）"
else fail "T-07 が 2 回数えられた"; fi

# sudo の延長が終了後に残らない（以前は PID を上書きして殺せず、PPID 1 で回り続けた）。
run_case keepalive STUB_SUDO_NV_OK=1
# 行数を数えると、殺される直前に起動済みだった偽 sudo の 1 行で揺れる。延長ループの PID そのものを見る。
# （止める仕組みは 2 つ: EXIT trap の kill と、ループ自身の親の確認。どちらか一方でも止まるので、
#   この検査が見るのは「両方とも壊れていない」ことではなく「終了後に残らない」こと）
KPID=$(cat "$TMP/keepalive/state/keepalive.pid" 2>/dev/null); /bin/sleep 0.5
if [ -z "$KPID" ]; then fail "延長ループが動いていない（観測できない）"
elif kill -0 "$KPID" 2>/dev/null; then kill "$KPID" 2>/dev/null; fail "終了後も sudo の延長ループが生きている（pid ${KPID}）"
else pass "sudo の延長ループは終了とともに止まる"; fi

run_case bad_wait SSTP_TEST_NO_RETRY_WAIT=15s
[ "$(rc_of bad_wait)" = 2 ] && has bad_wait SSTP_TEST_NO_RETRY_WAIT && pass "待ち時間の不正値は rc=2" \
  || fail "SSTP_TEST_NO_RETRY_WAIT=15s: rc=$(rc_of bad_wait)"
run_case duplicate STUB_DUPLICATE=1
[ "$(rc_of duplicate)" = 2 ] && pass "同じ名前の VPN 構成が 2 つあれば rc=2（どちらを試すか決まらない）" \
  || fail "同名の構成が 2 つ: rc=$(rc_of duplicate)"
has happy_sysex "T-20 PASS" && grep -q "SSTP-E2E T-20 PASS .*拡張と OS" "$TMP/happy_sysex.out" \
  && pass "T-20 は拡張と OS だけの確認だと書く" || fail "T-20 の範囲が書かれていない"

# ── 6. appex: 資格情報はアプリのキーチェーン（スクリプトから書けない）─────────
# GUI で保存済みの想定（appex は資格情報を書き換えない）。
INITIAL_CRED="$STUB_PASSWORD" run_case happy_appex SSTP_TEST_PACKAGING=appex
STATE="$TMP/happy_appex/state"
[ "$(rc_of happy_appex)" = 0 ] && pass "appex の正常系 rc=0" || { fail "appex の正常系 rc=$(rc_of happy_appex)"; tail -8 "$TMP/happy_appex.out" | sed 's/^/   | /'; }
has happy_appex "SSTP-E2E T-07 SKIP" && pass "appex の T-07 は SKIP（理由つき）" || fail "appex の T-07 が SKIP でない"
if grep -q "^sstpcred\|^sudo" "$STATE/argv.log"; then fail "appex で sudo / sstpcred を呼んだ"
else pass "appex では sudo も sstpcred も呼ばない"; fi

echo
[ "$FAILED" -eq 0 ] && { echo "OK app-e2e"; exit 0; }
echo "FAILED=$FAILED"; exit 1
