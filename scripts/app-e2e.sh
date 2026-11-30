#!/bin/bash
# app-e2e.sh — インストール済みの macOS アプリ（SSTP Client）を、環境変数だけで自動試験する。
#
# ★ 何を動かすか: アプリが保存した VPN 構成（NETunnelProviderManager）を OS の道具
#   （`scutil --nc start/stop/status`）で起動・停止し、トンネル内の DNS・経路・ログを見る。
#   **出荷版の拡張そのもの**を試す（probe ビルドの拡張は有効化できない — build-app.sh 参照）。
#   アプリ側の再接続（SessionCoordinator）と干渉しないよう、アプリは終了させてから走らせる。
#
# 使い方（値は例）:
#   export SSTP_TEST_PACKAGING=sysex            # sysex（Developer ID 版） / appex（App Store 版）
#   export SSTP_TEST_HOST=vpnXXXX.vpnazure.net   # アプリに保存した接続先と同じホスト
#   export SSTP_TEST_USER=test                   # ユーザー名
#   export SSTP_TEST_KEYCHAIN_SERVICE=sstp-test  # パスワードを入れた login キーチェーン項目の service
#                                                #   作り方: security add-generic-password -s sstp-test -a test -w
#   export SSTP_TEST_DNS_SERVER=10.255.170.254   # トンネルの向こうの DNS サーバ（IPv4）
#   scripts/app-e2e.sh
#   任意: SSTP_TEST_DNS_NAME（既定 www.apple.com）、SSTP_TEST_EXTERNAL_IP（既定 1.1.1.1。トンネル外の宛先）、
#         SSTP_TEST_CYCLES（T-20 の回数、既定 5）、SSTP_TEST_VPN_NAME（既定 "SSTP Client"）、
#         SSTP_TEST_CONNECT_TIMEOUT（秒、既定 40）、SSTP_TEST_NO_RETRY_WAIT（秒、既定 15）
#
# 前提（初回だけ人が行う）: アプリを /Applications に置いて起動し、接続先を保存して 1 回接続する
#   （拡張の承認・VPN 構成の追加はこのとき OS が求める）。appex 版はパスワードもアプリで保存する
#   （アプリのキーチェーンにはスクリプトから書けない）。終わったらアプリを終了する。
#
# ★ パスワードの扱い: `security ... -w` の出力を**パイプで** `sudo sstpcred --install-file` へ渡すだけ。
#   argv・環境変数・ファイル・出力には一度も出さない（test-app-e2e.sh が argv を記録して確かめる）。
#   sysex 版の T-07 は誤ったパスワードを一時的に入れ、**失敗しても**終了時に正しい値へ戻す（trap）。
#
# 出力: 1 項目 1 行 `SSTP-E2E <ID> PASS|FAIL|SKIP <理由>`、最後に `SSTP-E2E DONE pass=N fail=N skip=N`。
# 終了コード: 0 = FAIL なし / 1 = FAIL あり / 2 = 前提が満たされず試験を始めなかった。
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 2
# 拡張の bundle ID と unified log の subsystem（SSTPMacIdentity の TunnelBundle.identifier と同じ）。
TUNNEL_ID="com.ratrun.sstpclient.tunnel"

PASSES=0 FAILS=0 SKIPS=0
report() {   # report <ID> <PASS|FAIL|SKIP> <理由>
  echo "SSTP-E2E $1 $2 $3"
  case "$2" in PASS) PASSES=$((PASSES + 1)) ;; FAIL) FAILS=$((FAILS + 1)) ;; SKIP) SKIPS=$((SKIPS + 1)) ;; esac
}
refuse() { echo "SSTP-E2E NOT-STARTED $*" >&2; exit 2; }
SUDO_KEEPALIVE=""

# ── 1. 環境変数（欠けていれば何も触らずに止める）─────────────────────────────
MISSING=""
for V in SSTP_TEST_PACKAGING SSTP_TEST_HOST SSTP_TEST_USER SSTP_TEST_KEYCHAIN_SERVICE SSTP_TEST_DNS_SERVER; do
  [ -n "${!V:-}" ] || MISSING="$MISSING $V"
done
[ -z "$MISSING" ] || refuse "必須の環境変数がありません:${MISSING}（使い方は scripts/app-e2e.sh の先頭）"
PACKAGING="$SSTP_TEST_PACKAGING"
case "$PACKAGING" in sysex|appex) ;; *) refuse "SSTP_TEST_PACKAGING は sysex か appex（got '$PACKAGING'）" ;; esac
DNS_SERVER="$SSTP_TEST_DNS_SERVER"
echo "$DNS_SERVER" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || refuse "SSTP_TEST_DNS_SERVER は IPv4 アドレス（got '$DNS_SERVER'）"
DNS_NAME="${SSTP_TEST_DNS_NAME:-www.apple.com}"
EXTERNAL_IP="${SSTP_TEST_EXTERNAL_IP:-1.1.1.1}"
CYCLES="${SSTP_TEST_CYCLES:-5}"
echo "$CYCLES" | grep -Eq '^[1-9][0-9]?$' || refuse "SSTP_TEST_CYCLES は 1〜99（got '$CYCLES'）"
VPN_NAME="${SSTP_TEST_VPN_NAME:-SSTP Client}"
CONNECT_TIMEOUT="${SSTP_TEST_CONNECT_TIMEOUT:-40}"
echo "$CONNECT_TIMEOUT" | grep -Eq '^[1-9][0-9]{0,2}$' || refuse "SSTP_TEST_CONNECT_TIMEOUT は 1〜999 秒（got '$CONNECT_TIMEOUT'）"
NO_RETRY_WAIT="${SSTP_TEST_NO_RETRY_WAIT:-15}"
echo "$NO_RETRY_WAIT" | grep -Eq '^[1-9][0-9]{0,2}$' || refuse "SSTP_TEST_NO_RETRY_WAIT は 1〜999 秒（got '$NO_RETRY_WAIT'）"
TEST_USER="$SSTP_TEST_USER"
KC_SERVICE="$SSTP_TEST_KEYCHAIN_SERVICE"

# ── 2. 前提（満たされなければ試験を始めない。資格情報にも触れない）────────────
if pgrep -x SSTPApp >/dev/null 2>&1; then
  refuse "SSTP Client が起動しています。終了してから実行してください（アプリ側の自動再接続が試験と干渉する）"
fi
CONFIGS=$(scutil --nc list 2>/dev/null | grep -cF "\"$VPN_NAME\"")
[ "$CONFIGS" -ge 1 ] || refuse "VPN 構成 \"$VPN_NAME\" がありません。アプリで接続先を保存し、1 回接続してから実行してください"
# 両方の版（sysex と appex）を入れると同じ名前の構成が 2 つでき、scutil はどちらか一方を選ぶ。
[ "$CONFIGS" -eq 1 ] || refuse "VPN 構成 \"$VPN_NAME\" が ${CONFIGS} 個あります。試さない版の構成をシステム設定 → VPN で削除してください"
SHOW=$(scutil --nc show "$VPN_NAME" 2>/dev/null)
PROVIDER=$(printf '%s\n' "$SHOW" | sed -n 's/^ *NEProviderBundleIdentifier : //p' | head -1)
REMOTE=$(printf '%s\n' "$SHOW" | sed -n 's/^ *RemoteAddress : //p' | head -1)
[ "$PROVIDER" = "$TUNNEL_ID" ] || refuse "\"$VPN_NAME\" は SSTP Client の構成ではない（provider='$PROVIDER'）"
[ "$REMOTE" = "$SSTP_TEST_HOST" ] \
  || refuse "\"$VPN_NAME\" の接続先は '$REMOTE'（SSTP_TEST_HOST='$SSTP_TEST_HOST'）。アプリで選び直して 1 回接続してください"
security find-generic-password -s "$KC_SERVICE" -a "$TEST_USER" >/dev/null 2>&1 \
  || refuse "login キーチェーンに service=$KC_SERVICE account=$TEST_USER がありません（security add-generic-password -s $KC_SERVICE -a $TEST_USER -w）"

SSTPCRED="${SSTP_TEST_SSTPCRED:-}"
if [ "$PACKAGING" = sysex ] && [ -z "$SSTPCRED" ]; then
  echo "==> sstpcred をビルドする"
  ( cd "$REPO" && swift build --product sstpcred >/dev/null 2>&1 ) || refuse "sstpcred をビルドできない"
  SSTPCRED="$( cd "$REPO" && swift build --product sstpcred --show-bin-path 2>/dev/null )/sstpcred"
  [ -x "$SSTPCRED" ] || refuse "sstpcred の成果物が無い: $SSTPCRED"
fi
if [ "$PACKAGING" = sysex ]; then
  echo "==> sudo（root 専用ファイルへの書き込みに使う）"
  sudo -v || refuse "sudo を得られない"
  # 試験中に sudo の有効期限（既定 5 分）が切れて途中で入力待ちにならないよう、裏で延長し続ける。
  # ★ 起動の直後から EXIT で必ず止める（下の finish に置き換わるまでの間もこの trap が殺す）。
  #   親が SIGKILL などで trap を走らせずに消えても、ループは親の不在（kill -0 $$）で止まる。
  trap '[ -n "$SUDO_KEEPALIVE" ] && kill "$SUDO_KEEPALIVE" 2>/dev/null' EXIT
  ( while sleep 60; do kill -0 $$ 2>/dev/null || exit 0; sudo -n -v 2>/dev/null || exit 0; done ) &
  SUDO_KEEPALIVE=$!
fi

# ── 道具 ────────────────────────────────────────────────────────────────────
status() { scutil --nc status "$VPN_NAME" 2>/dev/null | head -1; }
wait_for() {   # wait_for <状態> <秒> — 到達で 0
  local WANT="$1" LIMIT="$2" I=0
  while [ "$I" -lt "$LIMIT" ]; do
    [ "$(status)" = "$WANT" ] && return 0
    sleep 1; I=$((I + 1))
  done
  [ "$(status)" = "$WANT" ]
}
connect() { scutil --nc start "$VPN_NAME" >/dev/null 2>&1; wait_for Connected "$CONNECT_TIMEOUT"; }
disconnect() { scutil --nc stop "$VPN_NAME" >/dev/null 2>&1; wait_for Disconnected 20; }
stays_disconnected() {   # <秒> — その間ずっと Disconnected なら 0
  local I=0
  while [ "$I" -lt "$1" ]; do
    [ "$(status)" = Disconnected ] || return 1
    sleep 1; I=$((I + 1))
  done
  return 0
}
iface_for() { route -n get "$1" 2>/dev/null | sed -n 's/^ *interface: //p' | head -1; }
# パスワードはパイプでだけ渡す（argv・環境変数に載せない）。
install_real_password() {
  security find-generic-password -s "$KC_SERVICE" -a "$TEST_USER" -w 2>/dev/null \
    | sudo "$SSTPCRED" --install-file --user "$TEST_USER" >/dev/null 2>&1
}
install_wrong_password() {
  openssl rand -hex 16 | sudo "$SSTPCRED" --install-file --user "$TEST_USER" >/dev/null 2>&1
}
# ★ 誤ったパスワードを入れ**始める前に**立てる（sstpcred は候補を順に書くので、途中で止まっても
#   一部は誤った値になりうる。戻す操作は何度やっても同じ結果なので、立てすぎて困ることはない）。
WRONG_INSTALLED=0
finish() {
  local RC=$?
  # 後始末の最中の 2 度目の Ctrl-C で、パスワードを戻す処理（子プロセス）まで止めない。
  trap '' INT TERM HUP
  [ "$(status)" = Disconnected ] || disconnect
  if [ "$WRONG_INSTALLED" = 1 ]; then
    if install_real_password; then
      WRONG_INSTALLED=0
      echo "==> 正しいパスワードへ戻した"
    else
      echo "SSTP-E2E RESTORE-FAILED 正しいパスワードへ戻せません。sudo sstpcred --install-file --user $TEST_USER で入れ直してください" >&2
      RC=1
    fi
  fi
  [ -n "$SUDO_KEEPALIVE" ] && kill "$SUDO_KEEPALIVE" 2>/dev/null
  exit "$RC"
}
trap finish EXIT
trap 'exit 130' INT TERM

echo "==> 試験: \"$VPN_NAME\" packaging=$PACKAGING host=$SSTP_TEST_HOST dns=$DNS_SERVER"
[ "$(status)" = Disconnected ] || disconnect

# ── T-01: 資格情報の保存 ─────────────────────────────────────────────────────
if [ "$PACKAGING" = sysex ]; then
  if install_real_password; then report T-01 PASS "root 専用ファイルへ保存した（sstpcred）"
  else report T-01 FAIL "sstpcred --install-file が失敗した"; echo "SSTP-E2E DONE pass=$PASSES fail=$FAILS skip=$SKIPS"; exit 1; fi
else
  report T-01 SKIP "appex のパスワードはアプリで保存する（アプリのキーチェーンにはスクリプトから書けない）"
fi

# ── T-02 / T-03: 接続 ───────────────────────────────────────────────────────
dataplane_checks() {   # <接頭辞>
  local IF EXT
  IF=$(iface_for "$DNS_SERVER")
  case "$IF" in
    utun*)
      if dig +time=3 +tries=2 "@$DNS_SERVER" "$DNS_NAME" 2>/dev/null | grep -q "status: NOERROR"; then
        report "$1T-04a" PASS "$DNS_SERVER は $IF 経由で DNS 応答あり（${DNS_NAME}）"
      else
        report "$1T-04a" FAIL "$DNS_SERVER への DNS 問い合わせに応答が無い（経路は ${IF}）"
      fi ;;
    *) report "$1T-04a" FAIL "$DNS_SERVER の経路がトンネルではない（interface='$IF'）" ;;
  esac
  EXT=$(iface_for "$EXTERNAL_IP")
  case "$EXT" in
    utun*|"") report "$1T-04b" FAIL "トンネル外の宛先 $EXTERNAL_IP が '$EXT' 経由（経路が「すべて」の接続先なら想定どおり）" ;;
    *) report "$1T-04b" PASS "$EXTERNAL_IP はトンネルを通らない（${EXT}）" ;;
  esac
}
if connect; then
  report T-02 PASS "拡張が資格情報を解決して認証を通った"
  report T-03 PASS "Connected"
  dataplane_checks ""
else
  report T-02 FAIL "Connected にならない（状態 $(status)）"
  report T-03 FAIL "${CONNECT_TIMEOUT} 秒以内に Connected にならない"
  echo "SSTP-E2E DONE pass=$PASSES fail=$FAILS skip=$SKIPS"
  exit 1
fi

# ── T-16: 利用者による切断（再接続しない）────────────────────────────────────
# ★ アプリは終了させてあるので、ここで見られるのは拡張と OS（on-demand・provider 側の再接続）だけ。
#   アプリ側の自動再接続（SessionCoordinator）は対象外（アプリの画面から手で確認する）。
if disconnect && stays_disconnected "$NO_RETRY_WAIT"; then
  report T-16 PASS "Disconnected のまま ${NO_RETRY_WAIT} 秒（拡張と OS は再接続しない。アプリ側は対象外）"
else
  report T-16 FAIL "切断後に Disconnected で留まらない（状態 $(status)）"
fi

# ── T-20: 接続と切断の繰り返し ──────────────────────────────────────────────
OK_CYCLES=0
for I in $(seq 1 "$CYCLES"); do
  if connect; then disconnect && OK_CYCLES=$((OK_CYCLES + 1)); else disconnect; fi
done
if [ "$OK_CYCLES" -eq "$CYCLES" ]; then report T-20 PASS "接続・切断 ${CYCLES} 回すべて到達（拡張と OS。アプリの状態観測は対象外）"
else report T-20 FAIL "接続・切断 ${CYCLES} 回のうち ${OK_CYCLES} 回だけ到達（拡張と OS）"; fi
[ "$(status)" = Disconnected ] || disconnect

# ── T-07: 認証拒否（691、自動では再試行しない）──────────────────────────────
if [ "$PACKAGING" = sysex ]; then
  STARTED=$(date '+%Y-%m-%d %H:%M:%S')
  WRONG_INSTALLED=1
  if install_wrong_password; then
    scutil --nc start "$VPN_NAME" >/dev/null 2>&1
    if wait_for Connected 30; then
      report T-07 FAIL "誤ったパスワードで Connected になった"
    else
      sleep 2
      LOG=$(log show --start "$STARTED" --style compact --predicate "subsystem == \"$TUNNEL_ID\"" 2>/dev/null)
      # ★ 認証拒否の字面そのもので見る。素朴に "691" を探すと、ミリ秒が .691 のタイムスタンプや
      #   長さ・PID などの数字でも合格してしまう（監査で実測）。
      #   拡張の字面は `badCredentials(msChapError: Optional(691))`（payload が Optional。
      #   SDK の ProviderFailureClassificationTests が固定）。Optional を外した形も受ける。
      if ! printf '%s\n' "$LOG" | grep -qE 'msChapError: (Optional\()?691\)'; then
        report T-07 FAIL "拡張のログに 691（認証拒否）が無い（別の理由で失敗した可能性）"
      elif ! stays_disconnected "$NO_RETRY_WAIT"; then
        report T-07 FAIL "認証拒否の後に再試行した（状態 $(status)）"
      else
        report T-07 PASS "msChapError 691 で失敗し、${NO_RETRY_WAIT} 秒再試行しない（拡張と OS）"
      fi
    fi
    if install_real_password; then
      WRONG_INSTALLED=0
      if connect && disconnect; then report RESTORE PASS "正しいパスワードへ戻し、接続できた"
      else report RESTORE FAIL "正しいパスワードへ戻した後に接続できない"; fi
    else
      report RESTORE FAIL "正しいパスワードへ戻せません（終了時にもう一度試す）"
    fi
  else
    report T-07 FAIL "誤ったパスワードを入れられない（sstpcred）"
  fi
else
  report T-07 SKIP "appex のパスワードはアプリのキーチェーンにありスクリプトから変えられない（手動で確認）"
fi

# ── macOS アプリに無い機能 ──────────────────────────────────────────────────
for ID in T-04c T-05 T-06; do
  report "$ID" SKIP "macOS アプリに宛先 CIDR / Split DNS の設定は無い（経路は すべて / VPN 内部 / なし）"
done

echo "SSTP-E2E DONE pass=$PASSES fail=$FAILS skip=$SKIPS"
[ "$FAILS" -eq 0 ]
