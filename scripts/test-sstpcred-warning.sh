#!/bin/bash
# test-sstpcred-warning.sh — `sstpcred --install` が保存の前に露出の性質を告げるか。
#
# ★ なぜ必要か（監査で見つけた形、2026-08-30）:
#
#   docs は「install 時は READABLE でも**警告して続行する**」と書いていたが、
#   `sstpcred` には警告も M1 プリフライトも存在しなかった（grep で 0 件）。
#   つまり doc だけが実装済みのように書いていた。
#
#   いま入れた警告は **M1 の測定結果ではなく、設計上つねに真な事実**
#   （項目のキーが uid を含まないので全 OS ユーザーで共有される）を述べる。
#   測定に基づく分岐（判定不能なら die / `--allow-unverified-acl`）は WP12 の
#   仕事で未実装 — それも doc に明記してある。
#
#   警告は root 権限の確認より前に出るので、**非 root でも実測できる**。
#   実際に走らせて確かめる（ソース grep だと文言を消しても通りうる）。
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
FAILED=0

# swift test と同じ scratch を使い回す（初回以外は数秒で終わる）。
SCRATCH="${TEST_SCRATCH_PATH:-$REPO/.build}"
BUILD_LOG=$(mktemp "${TMPDIR:-/tmp}/sstpcred-build.XXXXXX") || exit 1
OUT=$(mktemp "${TMPDIR:-/tmp}/sstpcred-out.XXXXXX") || exit 1
cleanup() { rm -f "$BUILD_LOG" "$OUT"; }
trap cleanup EXIT

( cd "$REPO" && swift build --product sstpcred --scratch-path "$SCRATCH" ) >"$BUILD_LOG" 2>&1
RC=$?
if [ $RC -ne 0 ]; then
  echo "FAIL sstpcred をビルドできない (rc=$RC)"
  tail -5 "$BUILD_LOG" | sed 's/^/     | /'
  exit 1
fi
BIN=$( cd "$REPO" && swift build --product sstpcred --scratch-path "$SCRATCH" --show-bin-path 2>/dev/null )/sstpcred
[ -x "$BIN" ] || { echo "FAIL sstpcred の成果物が無い: $BIN"; exit 1; }
echo "PASS sstpcred をビルドした"

# ★ 非 root で実行する。警告は権限確認より前なので出るはずで、その後 77 で死ぬ。
#   root では絶対に走らせない（実キーチェーンに触るため）。
if [ "$(id -u)" = "0" ]; then
  echo "FAIL このテストは root で走らせてはならない（実キーチェーンに触る）"; exit 1
fi
"$BIN" --install --user test >"$OUT" 2>&1
RC=$?

if [ "$RC" -eq 77 ]; then
  echo "PASS 非 root の --install は 77 で終わる（保存はしていない）"
else
  echo "FAIL 非 root の --install が rc=${RC}（77 を期待）"
  sed 's/^/     | /' "$OUT" | head -5
  FAILED=$((FAILED + 1))
fi

# 述べるべき事実が実際に出ていること。
for PHRASE in '全 OS ユーザーで共有される' \
              '/Library/Keychains/System.keychain' \
              'uid' \
              'docs/security-measurements.md' \
              '保存は続行する'; do
  if grep -qF "$PHRASE" "$OUT"; then
    echo "PASS 警告に「${PHRASE}」が含まれる"
  else
    echo "FAIL 警告に「${PHRASE}」が無い"
    FAILED=$((FAILED + 1))
  fi
done

# ★ 警告に出るキー構成が実装と一致していること。
#   一度間違えた: 計画と doc の「account は (host, username) から作られる」を
#   そのまま写したが、実装のキーは (固定 service, --user の値) で host は入らない。
#   host を主張すると「接続先ごとに分かれている」と読ませる過大主張になる。
if grep -qF 'com.ratrun.sstpclient.vpn' "$OUT"; then
  echo "PASS 警告が実際の service 定数を出している"
else
  echo "FAIL 警告に実際の service 定数が無い（キー構成が実装と一致していない）"
  FAILED=$((FAILED + 1))
fi
# 実装が host を**実際に読んでいない**ことを固定する（将来足したらここで気づく）。
# ★ 素の `--host` を grep してはいけない: 直前に書いた説明コメント
#   （「このツールに --host は無く」）に自分で一致して常に FAIL になる。
#   同じ誤りを 3 度踏んだので、**引数を実際に読む形**だけを探す。
if grep -qF 'arg("--host")' "$REPO/Sources/sstpcred/main.swift"; then
  echo "FAIL sstpcred が --host を読むようになった。キー構成の説明を見直すこと"
  FAILED=$((FAILED + 1))
else
  echo "PASS sstpcred は --host を読まない（キーに host は入らない）"
fi
# 検出力の自己確認: 検出語が合成入力に実際に一致すること。
if printf 'let h = arg("--host") ?? ""\n' | grep -qF 'arg("--host")'; then
  echo "PASS --host 検出語は合成入力に一致する"
else
  echo "FAIL --host 検出語が空振りしている"
  FAILED=$((FAILED + 1))
fi

# ★ 実測していないことを実測したように書いていないこと。
#   「実測した」と書くと、M1 未実施のまま測定済みだと読ませることになる。
#   `(host,` は過大主張の再発防止（キーに host は入らない）。
for FORBIDDEN in '実測した' '読めることを確認' 'READABLE と判定' '(host,'; do
  if grep -qF "$FORBIDDEN" "$OUT"; then
    echo "FAIL 警告が未実施の測定を主張している: 「${FORBIDDEN}」"
    FAILED=$((FAILED + 1))
  else
    echo "PASS 警告は未実施の測定を主張していない（「${FORBIDDEN}」なし）"
  fi
done

# 警告が**保存より前**に出ることの構造的な確認: 権限確認より前に出ている
# （非 root でも出た）ことが、そのまま保存より前であることの証明になる。
if grep -qF '全 OS ユーザーで共有される' "$OUT"; then
  echo "PASS 警告は root 権限の確認より前に出ている（= 保存より前）"
else
  echo "FAIL 警告が権限確認より後にある（保存直前に出ない可能性）"
  FAILED=$((FAILED + 1))
fi

# 検出力の自己確認: 上の grep 群が空振りしていないこと（出力が空でない）。
if [ -s "$OUT" ]; then
  echo "PASS 観測床: 出力が空でない（$(grep -c . "$OUT" | tr -d ' ') 行）"
else
  echo "FAIL 出力が空（検査が空振りしている）"
  FAILED=$((FAILED + 1))
fi

[ "$FAILED" -eq 0 ] || { echo "sstpcred warning tests: $FAILED 件失敗"; exit 1; }
echo "sstpcred warning tests passed"
exit 0
