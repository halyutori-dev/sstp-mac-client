#!/bin/bash
# scripts/test-ios-build.sh — SDK のライブラリが iOS 向けにビルドできることの門。
#
# 対象は SDK として配る library product だけ（macOS 専用の実行ファイル・アプリは含まない）。
# `xcodebuild -destination generic/platform=iOS` でコンパイルとリンク（静的ライブラリ）まで。
# 実機での実行は別ゲート（Samples/iOS と実機試験）。
#
# 各 scheme の exit code を個別に確認し、BUILD SUCCEEDED の行も要求する
# （パイプで exit を握り潰さない・成果物の実在を見る）。
set -uo pipefail
cd "$(dirname "$0")/.."

SCHEMES=(${SSTP_IOS_SCHEMES:-SSTPCore SSTPKeychain SSTPTunnelKit SSTPKit})
[ ${#SCHEMES[@]} -gt 0 ] || { echo "FAIL: scheme が 0 件"; exit 1; }
DERIVED="${SSTP_IOS_DERIVED:-.build/ios-derived}"
fail=0
for scheme in "${SCHEMES[@]}"; do
    log="$DERIVED/$scheme.log"
    mkdir -p "$DERIVED"
    # appex にリンクされるライブラリは拡張で使える API だけに限る（APPLICATION_EXTENSION_API_ONLY）。
    # SSTPKit はアプリ側だが、同じ制約で困らないので全 scheme に掛ける。
    xcodebuild build -scheme "$scheme" -destination 'generic/platform=iOS' \
        -derivedDataPath "$DERIVED" -skipPackagePluginValidation \
        APPLICATION_EXTENSION_API_ONLY=YES > "$log" 2>&1
    rc=$?
    if [ $rc -ne 0 ] || ! grep -q 'BUILD SUCCEEDED' "$log"; then
        echo "FAIL: iOS build $scheme (rc=$rc)"
        grep -E 'error:' "$log" | sort -u | head -10
        fail=1
    else
        echo "PASS: iOS build $scheme"
    fi
done
exit $fail
