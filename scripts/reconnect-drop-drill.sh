#!/bin/bash
# reconnect-drop-drill.sh — 予期しない切断を**本当に**起こして、自動再接続を実測する。
#
# ★ なぜスクリプトにするか（実測でわかった落とし穴）
#
#   1. 拡張は root で動くので、非 root からは殺せない（EPERM。しかもシェルは
#      rc=0 を返しうるので、殺せていないことに気づかない）。
#   2. **root からの SIGTERM も効かない** — `sudo pkill -f com.ratrun.sstpclient.tunnel`
#      ではプロセスが死なない（実測: pgrep はプロセスを選べるので照合は正常、
#      対照実験で pkill -f 自体も正常。つまり NE のランタイムが SIGTERM を
#      捕まえている）。**SIGKILL (-9) を使う。**
#   3. 「切断が起きなかった」と「切断は起きたが再接続しなかった」を区別しないと、
#      殺せていないだけなのに「再接続が動かない」と誤診する（実際に誤診した）。
#      だから観測側（probe）が 3 値（PASS / FAIL / INCONCLUSIVE）を返す。
#
# 使い方:
#   ./scripts/reconnect-drop-drill.sh [プロファイル名]
#
#   sudo は kill の 1 行だけに使う。probe を root で動かしてはならない
#   （root の group container を読んでしまい、保存済みの接続先が見えない）。
set -uo pipefail
cd "$(dirname "$0")/.."

PROFILE="${1:-拠点A}"
APP="/Applications/SSTP Client.app/Contents/MacOS/SSTPApp"
[ -x "$APP" ] || { echo "FAIL: $APP が無い（先に build-app.sh + /Applications へ設置）"; exit 1; }

say() { printf '%s\n' "$*"; }

say "==> 対象プロファイル: $PROFILE に自動再接続を ON にする"
"$APP" --profile-set-auto "$PROFILE=on" | sed 's/^/  /'
"$APP" --profile-select "$PROFILE" | sed 's/^/  /'

say "==> 観測を開始（接続 → READY まで待つ）"
OUT=$(mktemp /tmp/reconnect-drill.XXXXXX)
"$APP" --reconnect-drill external > "$OUT" 2>&1 &
PROBE=$!
# READY が出るまで最大 90 秒待つ。
for _ in $(seq 1 180); do
  grep -q "^READY" "$OUT" && break
  kill -0 "$PROBE" 2>/dev/null || break
  sleep 0.5
done
if ! grep -q "^READY" "$OUT"; then
  say "FAIL: 接続できなかった。probe の出力:"
  sed 's/^/  /' "$OUT"; kill "$PROBE" 2>/dev/null; exit 1
fi
sed 's/^/  /' "$OUT"

PID=$(pgrep -f "com.ratrun.sstpclient.tunnel" | head -1)
if [ -z "$PID" ]; then
  say "FAIL: 拡張プロセスが見つからない（トンネルが上がっていない）"
  kill "$PROBE" 2>/dev/null; exit 1
fi
BEFORE=$(ps -o lstart= -p "$PID" 2>/dev/null | tr -s ' ')
say "==> 拡張プロセス pid=$PID (起動: $BEFORE)"

say "==> SIGKILL を送る（sudo のパスワードを聞かれます。この 1 行だけ root）"
sudo kill -9 "$PID"
RC=$?
say "  kill の終了コード: $RC"

sleep 3
if kill -0 "$PID" 2>/dev/null; then
  NOW=$(ps -o lstart= -p "$PID" 2>/dev/null | tr -s ' ')
  if [ "$NOW" = "$BEFORE" ]; then
    say "NOTE: pid=$PID が同じ起動時刻で生きている = **殺せていない**"
    say "      SIGKILL も通らない場合、このマシンでは拡張をプロセス kill で"
    say "      落とせない。代替手段（どちらも要 root）:"
    say "        sudo ifconfig <utun> down"
    say "        sudo networksetup -setairportpower en0 off  # 数秒後に on"
  fi
else
  say "  プロセスは消えた"
fi

say "==> 観測の決着を待つ（最大 3 分）"
wait "$PROBE"; VERDICT=$?
sed 's/^/  /' "$OUT"
rm -f "$OUT"

case "$VERDICT" in
  0) say "PASS 切断のあと自動再接続で回復した";;
  2) say "INCONCLUSIVE 切断が観測されなかった（= 上の kill でトンネルは落ちていない）";;
  *) say "FAIL 切断は起きたが回復しなかった";;
esac
exit "$VERDICT"
