#!/bin/sh
# W5-1 / M1 — the same walk as local-e2e.sh, pointed at the REAL endpoint.
#
# Differences from local-e2e.sh, all deliberate:
#
#   * STRICT TLS. No `--insecure-local-anchor`, no trust override of any kind:
#     OS-default trust evaluation decides. sstpctl refuses that flag off loopback
#     anyway, so this cannot be softened by editing the command line.
#   * The credential comes from the macOS Keychain (service `sstp-live`, account
#     `test`) via SecItemCopyMatching. Never from argv, never from a file, never
#     via `security find-generic-password`.
#   * SNI is set explicitly to the host name. Measured (CONTEXT §4.1): the VPN
#     Azure relay routes BY SNI and a wrong one gets a TCP reset before any HTTP.
#   * TWO INDEPENDENT WITNESSES, per W5-1: our Swift client AND
#     sstp_readiness_probe.py must both succeed, in the same run.
#
# STATE AS MEASURED 2026-08-29 (this changed under us -- do not trust older notes):
# the endpoint is READY. `sstp_readiness_probe.py` exits 0 against
# vpn624027891.vpnazure.net:443 and reports a CALL_CONNECT_ACK with a 32-byte
# nonce. The plan and the W2-1 brief both said NOT_READY; that is no longer true.
#
# What still blocks OUR client is not the server: reading the `sstp-live` Keychain
# item needs a one-time macOS authorization for this ad-hoc-signed binary, and
# `SecItemCopyMatching` blocks until a human answers it. See the DIAGNOSIS block
# below. Nothing here bypasses that prompt.
#
# It must never be pointed at the local container to make it pass: a loopback host
# is refused below.

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

HOST="${SSTP_LIVE_HOST:-vpn624027891.vpnazure.net}"
PORT="${SSTP_LIVE_PORT:-443}"
SNI="${SSTP_LIVE_SNI:-$HOST}"
AUTH="${SSTP_LIVE_AUTH:-mschapv2}"
KEYCHAIN_SERVICE="${SSTP_LIVE_KEYCHAIN_SERVICE:-sstp-live}"
KEYCHAIN_ACCOUNT="${SSTP_LIVE_KEYCHAIN_ACCOUNT:-test}"
HOLD="${SSTP_LIVE_HOLD:-15}"
WATCHDOG="${SSTP_LIVE_WATCHDOG:-60}"
PROBE="${SSTP_PROBE:-$REPO/../sstp-mac-plan/sstp_readiness_probe.py}"

note() { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

# Refuse to be turned into a second local-e2e. A green run here must mean the
# real server answered.
case "$HOST" in
	127.* | ::1 | \[::1\] | localhost | localhost.*)
		printf 'FAIL: live-m1.sh refuses host %s. This script exists to test the REAL\n' "$HOST" >&2
		printf '      endpoint; pointing it at the local oracle would make it pass by\n' >&2
		printf '      construction. Use scripts/local-e2e.sh for the container.\n' >&2
		exit 2
		;;
esac

# macOS has no coreutils `timeout`, and a Keychain ACL prompt or a black-holed
# TLS connection would otherwise hang this script forever.
run_bounded() {
	seconds="$1"
	shift
	(
		# The shell prints "Terminated: 15" to ITS stderr when it reaps a killed
		# background job, which lands in the middle of the transcript and reads
		# like a crash. So: save the caller's stderr on fd 3, silence this
		# subshell's own diagnostics, and give the child fd 3 — the child's own
		# stderr still reaches the caller's file, the shell's chatter does not.
		exec 3>&2
		exec 2>/dev/null
		"$@" 2>&3 &
		pid=$!
		# Polled in the FOREGROUND on purpose, and with NO `set -e`/`set +e` in
		# here: those are global, so toggling them inside a helper silently
		# re-enables errexit in the caller — which killed an earlier version of
		# this script right before it printed its verdict.
		i=0
		while [ "$i" -lt "$seconds" ]; do
			kill -0 "$pid" 2>/dev/null || break
			sleep 1
			i=$((i + 1))
		done
		if kill -0 "$pid" 2>/dev/null; then
			kill -TERM "$pid" 2>/dev/null || true
			sleep 2
			kill -KILL "$pid" 2>/dev/null || true
		fi
		rc=0
		wait "$pid" || rc=$?
		exit "$rc"
	)
}

note 'building sstpctl'
( cd "$REPO" && swift build 2>&1 | tail -3 )
SSTPCTL="$REPO/.build/debug/sstpctl"
[ -x "$SSTPCTL" ] || { printf 'FAIL: %s missing\n' "$SSTPCTL" >&2; exit 1; }

printf '\n'
note "rung 1 — M1: our Swift client to CALL_CONNECT_ACK, strict TLS, no credential"
printf '    host=%s port=%s sni=%s (--ack-only: authentication is two rungs later)\n' \
	"$HOST" "$PORT" "$SNI"

set +e
run_bounded "$WATCHDOG" "$SSTPCTL" \
	--host "$HOST" --port "$PORT" --sni "$SNI" --ack-only \
	> "$WORK/ack.out" 2> "$WORK/ack.err"
ack_rc=$?
set -e
sed 's/^/  | /' "$WORK/ack.out"
sed 's/^/  # /' "$WORK/ack.err"

# Checked for SHAPE (64 lowercase hex), not for the word "ACK".
if sed -nE 's/^ACK nonce=[0-9a-f]{64}$/x/p' "$WORK/ack.out" | grep -q x; then
	ok 'our Swift client received a CALL_CONNECT_ACK with a 32-byte nonce'
	client_ack=0
else
	bad 'no well-formed ACK line from our client'
	client_ack=1
fi
[ "$ack_rc" -eq 0 ] && ok 'ack-only run exit 0' || bad "ack-only run exit $ack_rc"

printf '\n'
note "rung 2 — the full session (Keychain credential, auth=$AUTH)"
printf '    keychain=%s/%s hold=%ss\n' "$KEYCHAIN_SERVICE" "$KEYCHAIN_ACCOUNT" "$HOLD"

set +e
run_bounded "$WATCHDOG" "$SSTPCTL" \
	--host "$HOST" --port "$PORT" --sni "$SNI" --auth "$AUTH" \
	--keychain-item "$KEYCHAIN_SERVICE" --keychain-account "$KEYCHAIN_ACCOUNT" \
	--hold "$HOLD" > "$WORK/client.out" 2> "$WORK/client.err"
client_rc=$?
set -e
sed 's/^/  | /' "$WORK/client.out"
sed 's/^/  # /' "$WORK/client.err"

full_tokens=$(sed -nE \
	-e 's/^ACK nonce=[0-9a-f]{64}$/1/p' \
	-e 's/^LCP opened mru=[0-9]+ auth=(mschapv2|pap)$/2/p' \
	-e 's/^AUTH ok method=(mschapv2|pap)$/3/p' \
	-e 's/^IPCP opened addr=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ dns=\[[0-9.,]*\]$/4/p' \
	-e 's/^CALL_CONNECTED sent$/5/p' \
	"$WORK/client.out" | tr -d '\n')
if [ "$full_tokens" = "12345" ] && [ "$client_rc" -eq 0 ]; then
	ok 'the full ladder completed against the real server'
else
	bad "the full session did not complete (ladder='$full_tokens', exit $client_rc)"
fi

# Distinguish "the watchdog killed it while macOS was waiting for a Keychain
# authorization" from a protocol failure. They look identical (exit 143, no
# ladder) and the remedy is completely different, so say which one it was.
if [ "$client_rc" -eq 143 ] && [ -z "$full_tokens" ] \
	&& grep -q 'reading Keychain item' "$WORK/client.err" \
	&& ! grep -q 'TLS up' "$WORK/client.err"; then
	printf '\n  \033[33mDIAGNOSIS\033[0m rung 2 never reached TLS: it was still inside\n'
	printf '  SecItemCopyMatching when the %ss watchdog fired. macOS requires a ONE-TIME\n' "$WATCHDOG"
	printf "  authorization for this binary to read the '%s' item, and the\n" "$KEYCHAIN_SERVICE"
	printf '  decision is stored in that item ACL. Measured: `security add-generic-password\n'
	printf '  -A` does not avoid it, and priming the item with the Apple-signed `security`\n'
	printf '  tool first does not either (tested twice each). Note rung 1 above is\n'
	printf '  unaffected — it reads no credential at all.\n'
	printf '  \033[1mTO CLEAR IT:\033[0m run this script again in an attended session and click\n'
	printf '  "Always Allow" on the Keychain dialog. Nothing in the code can or should\n'
	printf '  bypass that prompt.\n'
fi

printf '\n'
note 'rung 3 — sstp_readiness_probe.py (the independent second witness for M1)'
if [ -f "$PROBE" ]; then
	set +e
	python3 "$PROBE" "$HOST" --port "$PORT" --sni "$SNI" > "$WORK/probe.out" 2>&1
	probe_rc=$?
	set -e
	sed 's/^/  | /' "$WORK/probe.out"
	[ "$probe_rc" -eq 0 ] && ok 'probe exit 0 (READY)' || bad "probe exit $probe_rc"
else
	bad "probe not found at $PROBE (set SSTP_PROBE)"
	probe_rc=127
fi

printf '\n'
# M1's done-definition (PLAN W5-1) is exactly this: OUR Swift prints the nonce,
# and the independent probe also exits 0 inside the same run. It is deliberately
# NOT "the whole session worked" — everything past the ACK is M2/M3, and a
# credential rejection at the auth rung would still leave M1 met. Reported
# separately so the two claims cannot be confused.
if [ "$client_ack" -eq 0 ] && [ "$probe_rc" -eq 0 ]; then
	printf '\033[32mM1 MET\033[0m — two independent witnesses: our Swift client printed a\n'
	printf '32-byte nonce from the real server, and sstp_readiness_probe.py exited 0.\n'
	if [ "$full_tokens" = "12345" ] && [ "$client_rc" -eq 0 ]; then
		printf '\033[32mAND the full session completed\033[0m (LCP -> auth -> IPCP -> '
		printf 'CALL_CONNECTED, held and disconnected cleanly).\n'
	else
		printf '\033[33mThe session did NOT complete past the ACK\033[0m (sstpctl exit %s). '  "$client_rc"
		printf 'See the FAILED line above for the rung and reason; that is M2 territory, not M1.\n'
	fi
	exit 0
fi

printf '\033[31mM1 NOT met.\033[0m client_ack=%s client_exit=%s probe_exit=%s\n' \
	"$client_ack" "$client_rc" "$probe_rc"
printf 'If the probe also failed, the endpoint is not accepting SSTP sessions right now\n'
printf '(PLAN §0 / I1: a server-side condition that cannot be diagnosed from this Mac).\n'
printf 'Do not work around it and do not point this script at the local container —\n'
printf 'scripts/local-e2e.sh is the oracle we control.\n'
exit 1
