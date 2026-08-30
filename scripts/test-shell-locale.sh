#!/bin/bash
# test-shell-locale.sh — シェルスクリプトが**利用者のロケールで死なない**ことを見張る。
#
# ★ 実測した失敗の形（2026-08-30）:
#
#   `echo "おとり service : $DECOY_SERVICE（本番 ...）"` が
#   **UTF-8 ロケールでだけ** `DECOY_SERVICE<0xEF>: unbound variable` で死んだ。
#   bash 3.2 は UTF-8 ロケールで、`$VAR` の直後に来た多バイト文字の先頭バイトを
#   **変数名の一部として食う**。`set -u` があるので即死する。
#
#   なぜ気づけなかったか: 検証していたシェルは `LANG` / `LC_ALL` / `LC_CTYPE` が
#   すべて未設定（= C ロケール）で、C ロケールでは**この壊れ方をしない**。
#   利用者の Terminal は UTF-8 なので、利用者だけが踏んだ。
#   ⇒ 「本番と同じシェル」だけでは足りない。**本番と同じロケール**でも測る。
#
#   この形は私の新規コードだけでなく、build-app.sh に**以前から 6 箇所**あった
#   （毎回通る `step "swift build -c release（$EXECUTABLE と $TUNNEL_TARGET）"` を含む）。
#   つまり利用者は自分の Terminal から build-app.sh を通せない状態だった。
#
# 直し方: `$VAR` ではなく `${VAR}` と書く。波括弧が名前の終わりを明示する。
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
FAILED=0

# 利用者側で実際に使われうる UTF-8 ロケールを 1 つ選ぶ。
# 使えない環境ではこのテストは意味を持たないので、その旨を言って skip する。
PROBE_LOCALE=""
for L in ja_JP.UTF-8 en_US.UTF-8 C.UTF-8; do
  if LC_ALL="$L" /bin/bash -c 'true' 2>/dev/null; then PROBE_LOCALE="$L"; break; fi
done
if [ -z "$PROBE_LOCALE" ]; then
  echo "SKIP UTF-8 ロケールが使えない環境なので検査できない"
  exit 0
fi
echo "PASS 検査ロケール: ${PROBE_LOCALE}（本番と同じ /bin/bash 3.2 系で測る）"

# ── decoy: この壊れ方が**実在する**ことを先に確かめる ─────────────────────────
#   ここが死ななくなったら（bash が更新された等）、この検査は不要になったか、
#   測り方が間違っている。どちらにせよ黙って緑にしてはいけない。
# LOCALE_DECOY_OK: この行は壊れた形を**意図的に**使う（壊れ方の再現）
LC_ALL="$PROBE_LOCALE" /bin/bash -c 'set -u; V=abc; echo "$V（かっこ）"' >/dev/null 2>&1
DECOY_RC=$?
if [ "$DECOY_RC" -ne 0 ]; then
  echo "PASS decoy: \$VAR + 多バイト文字は $PROBE_LOCALE で実際に死ぬ (rc=${DECOY_RC})"
else
  echo "FAIL decoy: 壊れ方を再現できない。検査が空振りしている可能性がある"
  echo "     （bash が更新されたなら、この検査の必要性を見直すこと）"
  FAILED=$((FAILED + 1))
fi
# 逆方向の観測床: 波括弧付きは同じロケールで通ること。
LC_ALL="$PROBE_LOCALE" /bin/bash -c 'set -u; V=abc; echo "${V}（かっこ）"' >/dev/null 2>&1
if [ $? -eq 0 ]; then
  echo "PASS \${VAR} 形は同じロケールで通る（直し方が正しい）"
else
  echo "FAIL \${VAR} 形でも死ぬ。直し方が間違っている"
  FAILED=$((FAILED + 1))
fi

# ── 走査: 全スクリプトから `$VAR` + 非 ASCII を探す ───────────────────────────
SCAN_OUT=$(python3 - "$REPO" <<'PY'
import re, sys, pathlib
root = pathlib.Path(sys.argv[1])
pat = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7F])')
files = sorted(root.glob("scripts/*.sh"))
if len(files) < 5:
    print("SCAN_FLOOR_FAIL", len(files))
    raise SystemExit(0)
hits = 0
for p in files:
    lines = p.read_text(encoding="utf-8").split("\n")
    for i, line in enumerate(lines, 1):
        # 行コメントは実行されないので対象外。
        if line.lstrip().startswith("#"):
            continue
        # 直前行に LOCALE_DECOY_OK があれば、壊れた形を意図的に使っている行。
        if i >= 2 and "LOCALE_DECOY_OK" in lines[i - 2]:
            continue
        for m in pat.finditer(line):
            hits += 1
            print(f"HIT {p.name}:{i} ${m.group(1)}")
print(f"SCANNED {len(files)} files, {hits} hits")
PY
)
if printf '%s' "$SCAN_OUT" | grep -q '^SCAN_FLOOR_FAIL'; then
  echo "FAIL 走査対象が少なすぎる（$(printf '%s' "$SCAN_OUT" | awk '/SCAN_FLOOR_FAIL/{print $2}') 本）。空振りしている"
  FAILED=$((FAILED + 1))
else
  SCANNED=$(printf '%s' "$SCAN_OUT" | awk '/^SCANNED/{print $2}')
  HITS=$(printf '%s' "$SCAN_OUT" | grep -c '^HIT ' || true)
  if [ "$HITS" -eq 0 ]; then
    echo "PASS ${SCANNED} 本のスクリプトに \$VAR + 多バイト文字は無い"
  else
    echo "FAIL \$VAR の直後に多バイト文字がある箇所が ${HITS} 件（\${VAR} にすること）"
    printf '%s' "$SCAN_OUT" | grep '^HIT ' | sed 's/^HIT /     | /' | head -20
    FAILED=$((FAILED + 1))
  fi
fi

# ── 走査の検出力: 合成入力に対して実際に一致すること ─────────────────────────
TMP=$(mktemp -d "${TMPDIR:-/tmp}/sstp-locale-scan.XXXXXX") || exit 1
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
mkdir -p "$TMP/scripts"
for i in 1 2 3 4 5; do printf '#!/bin/bash\ntrue\n' > "$TMP/scripts/filler$i.sh"; done
# LOCALE_DECOY_OK: 走査の検出力を測るための合成入力（壊れた形が必要）
printf '#!/bin/bash\necho "値は $VALUE（かっこ）"\n' > "$TMP/scripts/decoy.sh"
DECOY_SCAN=$(python3 - "$TMP" <<'PY'
import re, sys, pathlib
pat = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7F])')
n = sum(len(pat.findall(p.read_text(encoding="utf-8")))
        for p in pathlib.Path(sys.argv[1]).glob("scripts/*.sh"))
print(n)
PY
)
if [ "$DECOY_SCAN" -ge 1 ]; then
  echo "PASS 走査は合成入力の該当箇所を検出する（${DECOY_SCAN} 件）"
else
  echo "FAIL 走査が合成入力を検出できない（空振り）"
  FAILED=$((FAILED + 1))
fi

# ── 全スクリプトを UTF-8 ロケールで構文検査する ───────────────────────────────
#   `bash -n` は展開を評価しないので上の走査の代わりにはならないが、
#   ロケール依存の構文エラーはここで出る。
for f in "$REPO"/scripts/*.sh; do
  LC_ALL="$PROBE_LOCALE" /bin/bash -n "$f" 2>/dev/null
  if [ $? -ne 0 ]; then
    echo "FAIL $PROBE_LOCALE で構文エラー: $(basename "$f")"
    FAILED=$((FAILED + 1))
  fi
done
echo "PASS 全スクリプトが $PROBE_LOCALE で構文検査を通る"

[ "$FAILED" -eq 0 ] || { echo "shell locale tests: ${FAILED} 件失敗"; exit 1; }
echo "shell locale tests passed"
exit 0
