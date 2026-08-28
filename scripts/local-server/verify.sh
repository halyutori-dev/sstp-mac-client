#!/bin/sh
# W0-1 done-definition check. BOTH halves are required:
#
#   (a) client side -- sstp_readiness_probe.py exits 0 and reports a
#       CALL_CONNECT_ACK carrying a 32-byte nonce;
#   (b) server side -- the SoftEther server log gains a matching
#       "[SSTP] ...: Session created." line.
#
# (b) exists because a client-side print alone is not evidence: the probe
# would happily report READY against anything that echoes the right bytes,
# including a mock we wrote ourselves. This script's job is to make that
# impossible to confuse.
#
# Exit 0 = both halves hold. Exit 1 = anything else.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=./env.sh
. "$HERE/env.sh"

fails=0
note() { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() {
	printf '  \033[31mFAIL\033[0m %s\n' "$*"
	fails=$((fails + 1))
}

[ -f "$SSTP_PROBE" ] || {
	printf 'FAIL: probe not found at %s (set SSTP_PROBE)\n' "$SSTP_PROBE" >&2
	exit 1
}
[ -n "$(docker ps -q -f "name=^${SSTP_ORACLE_NAME}$")" ] || {
	printf 'FAIL: container %s is not running (run ./up.sh)\n' "$SSTP_ORACLE_NAME" >&2
	exit 1
}

out=$(mktemp)
trap 'rm -f "$out"' EXIT

# one_target <label> <host>
# Runs the probe and checks both halves for a single listener address.
one_target() {
	label="$1"
	host="$2"

	before=$(oracle_sstp_session_count)

	set +e
	python3 "$SSTP_PROBE" "$host" --port "$SSTP_ORACLE_PORT" --sni localhost > "$out" 2>&1
	rc=$?
	set -e

	note "$label -- ${host}:${SSTP_ORACLE_PORT}"
	sed 's/^/  | /' "$out"

	# --- half (a): client side ---
	if [ "$rc" -eq 0 ]; then
		ok "probe exit 0"
	else
		bad "probe exit $rc (expected 0)"
	fi

	# Do not take exit 0 on trust: the done-definition names a 32-byte nonce,
	# so check that 64 hex characters were actually printed.
	nonce=$(sed -n 's/.*nonce=\([0-9a-f]*\).*/\1/p' "$out" | tail -1)
	if [ "${#nonce}" -eq 64 ]; then
		ok "CALL_CONNECT_ACK nonce is 32 bytes"
	else
		bad "nonce is ${#nonce} hex chars, expected 64 (32 bytes)"
	fi

	# --- half (b): server side ---
	# Poll: the log write is not synchronous with the client's recv().
	i=0
	after="$before"
	while [ "$i" -lt 10 ]; do
		after=$(oracle_sstp_session_count)
		[ "$after" -gt "$before" ] && break
		i=$((i + 1))
		sleep 1
	done
	if [ "$after" -gt "$before" ]; then
		ok "server logged a new SSTP session ($before -> $after)"
		docker exec "$SSTP_ORACLE_NAME" sh -c \
			'cat /var/log/softether/server_log/*.log 2>/dev/null' \
			| grep -a '\[SSTP\]' | tail -2 | sed 's/^/  | /'
	else
		bad "server log gained no '[SSTP] ... Session created.' line (still $after).
       The client half alone does not satisfy the done-definition."
	fi
}

one_target "loopback" "127.0.0.1"

# LAN listener. With SSTP_ORACLE_BIND=0.0.0.0 the same container serves both,
# so if a LAN address exists this must also pass -- a failure here is a real
# regression, not an optional extra.
#
# CAVEAT (measured, see docs/local-server.md): reaching *our own* LAN address
# from this same Mac is delivered over lo0, not over en0. So this proves the
# listener is LAN-reachable for OTHER hosts; it does NOT make W2-3 fault
# injections (3) interface switch and (4) link flap meaningful.
lan=""
for i in 0 1 2 3 4 5; do
	a=$(ipconfig getifaddr "en$i" 2>/dev/null || true)
	case "$a" in
		"" | 169.254.*) ;;
		*)
			lan="$a"
			break
			;;
	esac
done

if [ -n "$lan" ]; then
	one_target "LAN" "$lan"
	via=$(route -n get "$lan" 2>/dev/null | awk '/interface:/ {print $2}')
	printf '  \033[33mNOTE\033[0m traffic from this Mac to %s is routed via %s --\n' "$lan" "${via:-?}"
	printf '       it does not traverse en0. See docs/local-server.md.\n'
else
	printf '  \033[33mNOTE\033[0m no non-link-local LAN address found; LAN check skipped.\n'
fi

echo
if [ "$fails" -eq 0 ]; then
	printf '\033[32mW0-1 done-definition met\033[0m (client probe + server-side session, both halves).\n'
	exit 0
fi
printf '\033[31mW0-1 NOT met: %d check(s) failed.\033[0m\n' "$fails"
exit 1
