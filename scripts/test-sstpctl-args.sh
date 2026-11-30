#!/bin/bash
# scripts/test-sstpctl-args.sh — sstpctl の引数解析の回帰テスト。
#
# ★ e794b0b（PAP の削除）で `--insecure-local-anchor` の case の後ろに `--timeout` の
#   断片が残り、anchor の次の引数を 1 つ余分に食っていた。結果、`local-e2e.sh` の
#   「正しい anchor で ACK まで届く」と全セッションが「needs a value」で失敗していた。
#   ネットワークに触れない形（存在しない anchor ファイル）で、引数がどこまで正しく
#   読まれたかだけを確かめる。
set -uo pipefail
cd "$(dirname "$0")/.."
swift build --product sstpctl > /dev/null 2>&1 || { echo "FAIL: sstpctl をビルドできない"; exit 1; }
BIN=.build/debug/sstpctl
[ -x "$BIN" ] || { echo "FAIL: $BIN が無い"; exit 1; }
fail=0
check() { # $1=説明 $2=出力に含まれてはならない文字列 $3...=引数
    local name="$1" forbidden="$2"; shift 2
    local out; out=$("$BIN" "$@" 2>&1)
    if [ -z "$out" ]; then echo "FAIL: ${name}（出力が空 — 空振り）"; fail=1; return; fi
    if printf '%s' "$out" | grep -qF -- "$forbidden"; then
        echo "FAIL: ${name} — 出力に「${forbidden}」"; printf '%s\n' "$out" | head -3 | sed 's/^/  | /'; fail=1
    else
        echo "PASS: $name"
    fi
}
# anchor の後ろに他のフラグが続いても、それを値として食わない。
check "anchor の後ろのフラグを食わない" "needs a value" \
    --host 127.0.0.1 --port 1 --sni localhost --insecure-local-anchor /nonexistent/anchor.pem --ack-only
check "anchor が最後の引数でも読める" "needs a value" \
    --host 127.0.0.1 --port 1 --sni localhost --ack-only --insecure-local-anchor /nonexistent/anchor.pem
# 陽性の検査: 引数が全部読めて、anchor ファイルの読み込みまで進んだこと（別の早期エラーで緑にしない）。
out=$("$BIN" --host 127.0.0.1 --port 1 --sni localhost --insecure-local-anchor /nonexistent/anchor.pem --ack-only 2>&1)
if printf '%s' "$out" | grep -qF 'anchor_unreadable(/nonexistent/anchor.pem)'; then
    echo "PASS: anchor ファイルの読み込みまで進む"
else
    echo "FAIL: anchor ファイルの読み込みまで進まない"; printf '%s\n' "$out" | head -3 | sed 's/^/  | /'; fail=1
fi
# anchor の値を --timeout の値として解釈しない。
check "anchor の値を timeout として読まない" "bad --timeout" \
    --host 127.0.0.1 --port 1 --sni localhost --insecure-local-anchor /nonexistent/anchor.pem --ack-only
exit $fail
