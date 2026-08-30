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
# ★ probe 入口は **SSTP_PROBES ビルドにしか無い**（R4-3）。出荷版は別バンドル名で、
#   probe 版は `SSTP Client (probes).app` として出力される。既定をそちらにする。
#   出荷版を指すと probe フラグは素通りして GUI が立ち、**無言でハングする**（実測）。
APP="${SSTP_DRILL_APP:-/Applications/SSTP Client (probes).app/Contents/MacOS/SSTPApp}"
[ -x "$APP" ] || {
  echo "FAIL: $APP が無い"
  echo "      probe 版を作って設置する:"
  echo "        SSTP_PROBES=1 ./scripts/build-app.sh"
  echo "        ditto \"build/SSTP Client (probes).app\" \"/Applications/SSTP Client (probes).app\""
  echo "      別の場所を使うなら SSTP_DRILL_APP で指定する。"
  exit 1
}

say() { printf '%s\n' "$*"; }

# ★ preflight: probe 入口が**本当に応答するか**を、ハングしない入口で先に確かめる。
#   出荷版を指していると probe フラグは GUI を立てて終了しないので、
#   ここを置かないと最初のコマンドで無言のまま止まる（実測: 出力ゼロで 70 秒経過）。
say "==> probe 入口の存在を確認する（応答しなければ出荷版を指している）"
PREFLIGHT_OUT=$(mktemp /tmp/reconnect-drill-preflight.XXXXXX)
"$APP" --profile-list > "$PREFLIGHT_OUT" 2>&1 &
PREFLIGHT_PID=$!
PREFLIGHT_OK=0
for _ in $(seq 1 20); do          # 最大 10 秒
  kill -0 "$PREFLIGHT_PID" 2>/dev/null || { PREFLIGHT_OK=1; break; }
  sleep 0.5
done
if [ "$PREFLIGHT_OK" -ne 1 ]; then
  kill -9 "$PREFLIGHT_PID" 2>/dev/null
  wait "$PREFLIGHT_PID" 2>/dev/null
  say "FAIL: probe 入口が応答しない（10 秒経っても終了しなかった）"
  say "      $APP は出荷版（SSTP_PROBES=0）と思われる。probe フラグは素通りして"
  say "      GUI が立ち上がるだけなので、この drill は測定できない。"
  say "      SSTP_PROBES=1 で作った版を指すこと。"
  rm -f "$PREFLIGHT_OUT"
  exit 1
fi
wait "$PREFLIGHT_PID" 2>/dev/null
PREFLIGHT_RC=$?
if [ "$PREFLIGHT_RC" -ne 0 ]; then
  say "FAIL: probe 入口 --profile-list が rc=$PREFLIGHT_RC で終了した"
  sed 's/^/      | /' "$PREFLIGHT_OUT"
  say "      probe 入口を含む版か確認すること（SSTP_PROBES=1）。"
  rm -f "$PREFLIGHT_OUT"
  exit 1
fi
rm -f "$PREFLIGHT_OUT"
say "  PASS probe 入口は応答した"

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
