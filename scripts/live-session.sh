#!/bin/bash
# live-session.sh — 実エンドポイントに対するフルセッション（M1 + M2 相当）。
#
# W5-1(M1) は `live-m1.sh` が --ack-only で担う。こちらは認証と IPCP まで通し、
# **実 HUB からアドレスが払い出されること**を確認する。
#
# 資格情報の扱い（PLAN §0 / W0-5 の規律）:
#   * Apple 署名済みの `security` が Keychain から読み、**stdin 経由**で sstpctl に渡す。
#     argv にもファイルにも出さない（`ps` と shell history と transcript を避けるため）。
#   * `sstpctl --keychain-item` の直読みは、ad-hoc 署名のバイナリだと macOS の
#     一回限りの承認ダイアログで `SecItemCopyMatching` がブロックする（実測）。
#     人の同席が必要になるので、無人実行にはこの stdin 経路を使う。
#
# ★ 訂正（2026-08-29）: このサーバは **MS-CHAPv2 に対応している**。
#   以前「PAP しか提供しない」と書いていたのは誤りで、実装が提案された PAP を
#   無条件に Ack していただけだった。PPP では認証方式はサーバが提案し、
#   クライアントは Configure-Nak で対案を出せる（RFC 1661 §5.3）。
#   ⇒ **既定を mschapv2 にした。** 以下は PAP を明示的に選んだ場合の注意:
#   PAP は平文パスワードを
#   PPP に載せ、TLS はリレーが終端しているので**リレー運営者に平文が渡る**。
#   だから D3 の同意フレーズを明示的に渡す必要がある。資格情報はローテーション前提。
set -uo pipefail

HOST="${SSTP_LIVE_HOST:-vpn624027891.vpnazure.net}"
USER_NAME="${SSTP_LIVE_USER:-test}"
KC_SERVICE="${SSTP_LIVE_KEYCHAIN:-sstp-live}"
AUTH="${SSTP_LIVE_AUTH:-mschapv2}"
HOLD="${SSTP_LIVE_HOLD:-15}"
CONSENT="send my password in cleartext to this server"

cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok()   { echo "  PASS $*"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL $*"; FAIL=$((FAIL+1)); }

echo "==> building sstpctl"
swift build --product sstpctl >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
BIN=.build/debug/sstpctl
[ -x "$BIN" ] || { echo "FAIL: $BIN missing"; exit 1; }

echo "==> credential presence (by name only; the value is never printed)"
if security find-generic-password -s "$KC_SERVICE" >/dev/null 2>&1; then
  ok "Keychain item service=$KC_SERVICE exists"
else
  echo "  SKIP no Keychain item '$KC_SERVICE'. Create it with:"
  echo "        security add-generic-password -a $USER_NAME -s $KC_SERVICE -w"
  exit 2
fi

echo "==> independent witness: the readiness probe"
PROBE_OUT="$(python3 ../sstp-mac-plan/sstp_readiness_probe.py "$HOST" 2>&1)"; PROBE_RC=$?
echo "$PROBE_OUT" | grep -E "^READY|^NOT_READY|^UNREACHABLE" | sed 's/^/  | /'
if [ "$PROBE_RC" -eq 0 ]; then ok "probe exit 0 (READY)"; else bad "probe exit $PROBE_RC — the server side is not accepting SSTP sessions"; fi

echo "==> full session: $HOST auth=$AUTH"
OUT="$(security find-generic-password -s "$KC_SERVICE" -w 2>/dev/null | \
  "$BIN" --host "$HOST" --port 443 --sni "$HOST" \
         --password-stdin --user "$USER_NAME" --auth "$AUTH" \
         $([ "$AUTH" = "pap" ] && echo "--pap-consent-phrase" ) $([ "$AUTH" = "pap" ] && echo "$CONSENT") \
         --hold "$HOLD" --timeout 30 2>&1)"
echo "$OUT" | grep -E "^(ACK|LCP|AUTH|IPCP|CALL_CONNECTED|ECHO|FAILED)" | sed 's/^/  | /'

# 順序どおりに 5 段が出ていること（観測ゼロを緑にしない）
LADDER=$(echo "$OUT" | grep -cE "^(ACK nonce=[0-9a-f]{64}$|LCP opened |AUTH ok |IPCP opened addr=|CALL_CONNECTED sent$)")
if [ "$LADDER" -eq 5 ]; then ok "the five ladder lines appeared (count=$LADDER)"; else bad "ladder incomplete (count=$LADDER, expected 5)"; fi
echo "$OUT" | grep -q "^FAILED" && bad "a FAILED line was printed" || ok "no FAILED line"

# ★ 実 HUB からのアドレス払い出し = M2 の実質的な証拠。
ADDR=$(echo "$OUT" | sed -nE 's/^IPCP opened addr=([0-9.]+).*/\1/p' | head -1)
if [ -n "$ADDR" ] && [ "$ADDR" != "0.0.0.0" ]; then
  ok "the real HUB assigned an address: $ADDR"
else
  bad "no address was assigned (got '${ADDR:-none}')"
fi
DNSL=$(echo "$OUT" | sed -nE 's/^IPCP opened .*dns=\[(.*)\].*/\1/p' | head -1)
[ -n "$DNSL" ] && ok "DNS servers came from the HUB: $DNSL" || echo "  INFO no DNS servers offered"

# セッションが実際に保持されたこと（張って即落ちるのを緑にしない）
ECHOES=$(echo "$OUT" | grep -cE "^ECHO ok n=")
if [ "$ECHOES" -ge 1 ]; then ok "held the session with $ECHOES LCP Echo round trip(s)"; else bad "the session did not survive to a single echo"; fi
echo "$OUT" | grep -E "liveness=" | sed 's/^/  | /'

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || { echo "live session NOT established"; exit 1; }
[ "$LADDER" -eq 5 ] || { echo "no observation — refusing to report success"; exit 1; }
echo "M1 + M2(protocol) MET against the live endpoint: authenticated and addressed."
echo "NOTE M3 (packets through utun) needs root + a NetworkExtension provider — out of reach here."
exit 0
