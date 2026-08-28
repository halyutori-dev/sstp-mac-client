#!/bin/bash
# build-app.sh — `SSTPApp` を実際に起動できる `.app` バンドルに組む。
#
# 出力: build/SSTP Client.app （build/ は .gitignore 済み）
# scratch: build/swiftpm （既定。`.build` とは別のロックなので、他レーンの
#          swift build / swift test と取り合いにならない。SSTP_SCRATCH_PATH で上書き可）
#
# ── シェル規律（このリポジトリで一度破られたので明文化してある）────────────────
#   * `set -uo pipefail`。`set -e` は使わず、**各ステップの exit を自分で読む**。
#   * パイプ・`&& echo`・コマンド置換は exit を握り潰すので、判定に使わない。
#   * 「成果物が実在すること」を直接確認する: バイナリが在る・空でない・
#     `file` が此のアーキの Mach-O と言う・Info.plist が `plutil -lint` を通る。
#   * 空のバンドルで成功を印字しない。1 つでも欠けたら非 0 で落ちる。
set -uo pipefail

cd "$(dirname "$0")/.." || { echo "FAIL: cannot cd to repo root"; exit 1; }
REPO="$PWD"

APP_NAME="SSTP Client"
EXECUTABLE="SSTPApp"                 # Info.plist の CFBundleExecutable と一致させる
OUT_DIR="$REPO/build"
APP="$OUT_DIR/$APP_NAME.app"
SCRATCH="${SSTP_SCRATCH_PATH:-$OUT_DIR/swiftpm}"
PLIST_SRC="$REPO/Resources/SSTPApp/Info.plist"

FAILED=0
step() { echo; echo "==> $*"; }
ok()   { echo "  PASS $*"; }
bad()  { echo "  FAIL $*"; FAILED=$((FAILED+1)); }
die()  { echo; echo "BUILD FAILED: $*"; exit 1; }

step "preflight"
[ -f "$PLIST_SRC" ] || die "missing $PLIST_SRC"
ok "Info.plist source present"
plutil -lint "$PLIST_SRC" >/dev/null
[ $? -eq 0 ] || die "plutil -lint rejected $PLIST_SRC"
ok "plutil -lint clean (source)"

# CFBundleExecutable が実際に置くバイナリ名と一致していること。ここがズレると
# バンドルは組めるのに起動だけが黙って失敗する。
PLIST_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$PLIST_SRC")
[ $? -eq 0 ] || die "cannot read CFBundleExecutable from $PLIST_SRC"
[ "$PLIST_EXEC" = "$EXECUTABLE" ] \
  || die "CFBundleExecutable ($PLIST_EXEC) != binary name ($EXECUTABLE)"
ok "CFBundleExecutable = $PLIST_EXEC"

# ★ LSUIElement は false/absent でなければならない（ウインドウ + メニューバーの
#   両方が要件なので、アクセサリアプリにしてはいけない）。
LSUI=$(plutil -extract LSUIElement raw -o - "$PLIST_SRC" 2>/dev/null)
if [ $? -ne 0 ]; then
  ok "LSUIElement absent"
elif [ "$LSUI" = "false" ] || [ "$LSUI" = "0" ] || [ "$LSUI" = "NO" ]; then
  ok "LSUIElement = $LSUI"
else
  die "LSUIElement is '$LSUI'; the app must NOT be an accessory (needs a window and a Dock icon)"
fi

step "swift build -c release --product $EXECUTABLE (scratch: $SCRATCH)"
swift build -c release --scratch-path "$SCRATCH" --product "$EXECUTABLE"
RC=$?
[ $RC -eq 0 ] || die "swift build exited $RC"
ok "swift build exit 0"

BIN_DIR=$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)
RC=$?
[ $RC -eq 0 ] || die "--show-bin-path exited $RC"
SRC_BIN="$BIN_DIR/$EXECUTABLE"
[ -f "$SRC_BIN" ] || die "built binary not found at $SRC_BIN"
[ -s "$SRC_BIN" ] || die "built binary is empty: $SRC_BIN"
ok "built binary: $SRC_BIN"

step "assembling $APP"
rm -rf "$APP"
RC=$?
[ $RC -eq 0 ] || die "cannot remove old bundle at $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
RC=$?
[ $RC -eq 0 ] || die "cannot create bundle directories"

cp "$SRC_BIN" "$APP/Contents/MacOS/$EXECUTABLE"
RC=$?
[ $RC -eq 0 ] || die "cannot copy the binary into the bundle"
chmod +x "$APP/Contents/MacOS/$EXECUTABLE"
RC=$?
[ $RC -eq 0 ] || die "chmod +x failed"

cp "$PLIST_SRC" "$APP/Contents/Info.plist"
RC=$?
[ $RC -eq 0 ] || die "cannot copy Info.plist into the bundle"

printf 'APPL????' > "$APP/Contents/PkgInfo"
RC=$?
[ $RC -eq 0 ] || die "cannot write PkgInfo"
ok "layout written"

step "artefact assertions (an empty bundle must not print success)"
DEST_BIN="$APP/Contents/MacOS/$EXECUTABLE"
[ -f "$DEST_BIN" ] && ok "binary exists at Contents/MacOS/$EXECUTABLE" \
                  || bad "binary missing at Contents/MacOS/$EXECUTABLE"
[ -s "$DEST_BIN" ] && ok "binary is non-empty ($(wc -c < "$DEST_BIN" | tr -d ' ') bytes)" \
                  || bad "binary is empty"
[ -x "$DEST_BIN" ] && ok "binary is executable" || bad "binary is not executable"

ARCH=$(uname -m)
FILE_OUT=$(file -b "$DEST_BIN")
echo "  | file: $FILE_OUT"
case "$FILE_OUT" in
  *"Mach-O 64-bit executable $ARCH"*) ok "Mach-O 64-bit executable $ARCH" ;;
  *) bad "file(1) does not report a Mach-O 64-bit executable for $ARCH" ;;
esac

plutil -lint "$APP/Contents/Info.plist" >/dev/null
[ $? -eq 0 ] && ok "plutil -lint clean (bundled)" || bad "plutil -lint rejected the bundled Info.plist"

for KEY in CFBundleExecutable CFBundleIdentifier CFBundleName CFBundlePackageType \
           CFBundleShortVersionString LSMinimumSystemVersion NSPrincipalClass \
           NSHighResolutionCapable; do
  VALUE=$(plutil -extract "$KEY" raw -o - "$APP/Contents/Info.plist" 2>/dev/null)
  if [ $? -eq 0 ] && [ -n "$VALUE" ]; then ok "$KEY = $VALUE"; else bad "$KEY missing"; fi
done

# ★ 開発用 CLI ハーネスがバンドルに混ざっていないこと。Contents/MacOS に実行可能な
#   ものがちょうど 1 つ、という形で数える（名前 grep より強い）。
MACOS_ENTRIES=$(find "$APP/Contents/MacOS" -type f | wc -l | tr -d ' ')
if [ "$MACOS_ENTRIES" = "1" ]; then
  ok "Contents/MacOS holds exactly one file"
else
  bad "Contents/MacOS holds $MACOS_ENTRIES files (expected exactly 1)"
  find "$APP/Contents/MacOS" -type f | sed 's/^/  | /'
fi
STRAY=$(find "$APP" -name '*sstpctl*' -print | wc -l | tr -d ' ')
[ "$STRAY" = "0" ] && ok "no sstpctl anywhere in the bundle" \
                   || bad "$STRAY sstpctl artefact(s) inside the bundle"

[ "$FAILED" -eq 0 ] || die "$FAILED artefact assertion(s) failed"

step "ad-hoc codesign"
codesign --force --sign - --timestamp=none "$APP"
RC=$?
[ $RC -eq 0 ] || die "codesign --sign exited $RC"
ok "codesign --force --sign - exit 0"

codesign --verify --verbose "$APP"
RC=$?
[ $RC -eq 0 ] || die "codesign --verify exited $RC"
ok "codesign --verify exit 0"

# ★ 組み上がったバイナリ自身に SF Symbols 名の実在を検査させる。
#   存在しない symbol 名は例外にならず**無言で空白**として描かれるので、
#   メニューバーでは「アイコンが出ない」に化ける。SSTPUI は AppKit を import
#   しないためあちらのテストでは測れない（名前の相異までしか固定できない）。
step "SF Symbols catalog check (executes the bundled binary)"
"$APP/Contents/MacOS/$EXECUTABLE" --verify-symbols
RC=$?
[ $RC -eq 0 ] || die "--verify-symbols exited $RC"
ok "--verify-symbols exit 0"

echo
echo "OK  $APP"
echo
echo "起動:"
echo "  open \"$APP\""
exit 0
