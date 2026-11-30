#!/bin/bash
# scripts/test-ios-sim.sh — SDK の単体テスト（SSTPCore / SSTPKit / SSTPTunnel）を iOS Simulator で走らせる。
#
# パッケージの scheme は macOS アプリ（AppKit）も含むため iOS では作れない。代わりに
# Samples/iOS の XcodeGen プロジェクトの `SSTPSDKTests`（Tests/ のソースを iOS 向けに束ねたもの）を使う。
# 実行件数の下限を見る（0 件実行の緑を許さない）。Simulator は SSTP_IOS_SIM_DEVICE で選べる。
set -uo pipefail
cd "$(dirname "$0")/../Samples/iOS"
FLOOR="${SSTP_IOS_SIM_FLOOR:-500}"
DEVICE="${SSTP_IOS_SIM_DEVICE:-}"
command -v xcodegen > /dev/null || { echo "FAIL: xcodegen が無い（brew install xcodegen）"; exit 1; }
if [ -z "$DEVICE" ]; then
    DEVICE=$(xcrun simctl list devices available -j | python3 -I -c '
import json,sys
d=json.load(sys.stdin)["devices"]
ids=[x["udid"] for k,v in d.items() if "iOS" in k for x in v if x["name"].startswith("iPhone")]
print(ids[0] if ids else "")')
fi
[ -n "$DEVICE" ] || { echo "FAIL: 使える iPhone Simulator が無い"; exit 1; }
xcodegen generate > /dev/null || { echo "FAIL: xcodegen generate"; exit 1; }
LOG="build/test-ios-sim.log"
mkdir -p build
xcodebuild test -project SSTPSample.xcodeproj -scheme SSTPSDKTests \
    -destination "platform=iOS Simulator,id=$DEVICE" -derivedDataPath build/simtest > "$LOG" 2>&1
RC=$?
LINE=$(grep -E 'Executed [0-9]+ tests' "$LOG" | tail -1)
N=$(printf '%s' "$LINE" | sed -E 's/.*Executed ([0-9]+) tests.*/\1/')
F=$(printf '%s' "$LINE" | sed -E 's/.*[^0-9]([0-9]+) failures?.*/\1/')
echo "iOS Simulator: $LINE"
[ $RC -eq 0 ] || { echo "FAIL: xcodebuild test が非 0 終了 (rc=$RC)"; grep -E "error: -\[" "$LOG" | head -10; exit 1; }
[ -n "$N" ] && [ "$N" -ge "$FLOOR" ] || { echo "FAIL: 実行件数 ${N:-0} が下限 $FLOOR 未満"; exit 1; }
[ "${F:-1}" -eq 0 ] || { echo "FAIL: 失敗 $F 件"; exit 1; }
echo "OK"
