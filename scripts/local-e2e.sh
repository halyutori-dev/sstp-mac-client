#!/bin/sh
# W2-1 done-definition. A complete SSTP + PPP session established by our own
# Swift code against the real SoftEther server in scripts/local-server.
#
# Exit 0 only if ALL of these held, for BOTH auth methods:
#
#   (a) the local oracle passed its own W0-1 check first;
#   (b) sstpctl printed the five ladder lines, in order, in the pinned SHAPES
#       (64-hex nonce, dotted-quad address) -- not merely "some lines appeared";
#   (c) the session was HELD and produced at least two `ECHO ok` lines, i.e. the
#       LCP Echo round trip (D10's primary oracle) actually completed;
#   (d) the SERVER logged the session: a PPP session started, an authenticated
#       hub session for our user, and the SAME IPv4 address the client printed.
#       A client-side print alone is not evidence -- a mock we wrote would satisfy
#       (b) and (c) and fail (d), which is the false-green PLAN §6.1 forbids;
#   (e) the two dev-harness gates refuse a non-loopback target.
#
# OPT-IN, off by default: `SSTP_E2E_KEYCHAIN=1` adds a run whose credential comes
# from the Keychain via SecItemCopyMatching, using a synthetic item this script
# creates and deletes.
#
# MEASURED reason it is not on by default. Reading a file-based Keychain item from
# the ad-hoc-signed `sstpctl` blocks inside `SecItemCopyMatching` until macOS's
# authorization is answered — a stack sample of the wedged process showed
# `ClientSession::decrypt` in a mach_msg to securityd. `security
# add-generic-password -A` ("allow all applications") does NOT avoid it, and the
# "Always Allow" decision is stored in the ITEM's ACL, so a freshly created
# synthetic item prompts again even though the binary has not changed. Reproduced
# twice in a row with a 10 s cap: no output, killed both times.
#
# Hypothesis tested and REJECTED (so nobody retries it): reading the item first
# with the Apple-signed `security` tool does not prime anything -- sstpctl still
# blocked, twice out of two.
#
# Consequence: this sub-check needs an ATTENDED run. An unattended one must not
# depend on a click — and must not hang either, hence `run_bounded`.
#
# ZERO OBSERVATIONS IS NOT SUCCESS. Every assertion counts what it saw, and the
# ladder check fails on an empty run. `./scripts/local-e2e.sh --self-test` proves
# that by feeding the checkers deliberately broken transcripts and requiring each
# to go red.

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
WORK=$(mktemp -d)
HOLD="${SSTP_E2E_HOLD:-20}"
MIN_ECHOES="${SSTP_E2E_MIN_ECHOES:-2}"
KEYCHAIN_SERVICE="${SSTP_E2E_KEYCHAIN_SERVICE:-sstp-local-e2e-synthetic}"
KEYCHAIN_ACCOUNT="test"
keychain_item_created=0

cleanup() {
	if [ "$keychain_item_created" -eq 1 ]; then
		security delete-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" \
			>/dev/null 2>&1 || true
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT

fails=0
checks=0
note() { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok() {
	checks=$((checks + 1))
	printf '  \033[32mPASS\033[0m %s\n' "$*"
}
bad() {
	checks=$((checks + 1))
	fails=$((fails + 1))
	printf '  \033[31mFAIL\033[0m %s\n' "$*"
}

# ---------------------------------------------------------------------------
# The checkers. Pure functions over a captured stdout file so --self-test can
# feed them known-bad transcripts.
# ---------------------------------------------------------------------------

# run_bounded <seconds> <cmd...>
# macOS has no coreutils `timeout`. Without this, a first-ever Keychain
# authorization prompt wedges the whole run forever instead of failing (measured:
# one wedged for 7 minutes before being killed by hand).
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

# ladder_tokens <stdout-file>
# Prints one digit per ladder line, in the order the lines appeared, and ONLY for
# lines that match the pinned shape. So "12345" means all five, in order, well
# formed; anything else is a failure. An empty file prints nothing.
ladder_tokens() {
	sed -nE \
		-e 's/^ACK nonce=[0-9a-f]{64}$/1/p' \
		-e 's/^LCP opened mru=[0-9]+ auth=(mschapv2|pap)$/2/p' \
		-e 's/^AUTH ok method=(mschapv2|pap)$/3/p' \
		-e 's/^IPCP opened addr=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ dns=\[[0-9.,]*\]$/4/p' \
		-e 's/^CALL_CONNECTED sent$/5/p' \
		"$1" | tr -d '\n'
}

# echo_count <stdout-file> -- number of well-formed `ECHO ok n=<count>` lines.
echo_count() {
	grep -cE '^ECHO ok n=[0-9]+$' "$1" 2>/dev/null || true
}

# ladder_address <stdout-file> -- the IPv4 address IPCP reported, for the
# cross-check against the server log.
ladder_address() {
	sed -nE 's/^IPCP opened addr=([0-9.]+) dns=.*$/\1/p' "$1" | tail -1
}

# ---------------------------------------------------------------------------
# --self-test: prove the checkers have teeth before trusting a green run.
# ---------------------------------------------------------------------------

self_test() {
	note 'self-test: the checkers must reject every broken transcript'
	good="$WORK/good.txt"
	cat > "$good" <<-'EOF'
		ACK nonce=78960eb83e9b1f2e1b2705ed4618846638f7d0595c227b6c33118076602925a7
		LCP opened mru=1400 auth=mschapv2
		AUTH ok method=mschapv2
		IPCP opened addr=192.168.30.10 dns=[192.168.30.1]
		CALL_CONNECTED sent
		ECHO ok n=1
		ECHO ok n=2
	EOF
	[ "$(ladder_tokens "$good")" = "12345" ] \
		&& ok 'a real transcript scores 12345' \
		|| bad "a real transcript did not score 12345 (got $(ladder_tokens "$good"))"
	[ "$(echo_count "$good")" -eq 2 ] \
		&& ok 'echo lines are counted' \
		|| bad "echo count wrong: $(echo_count "$good")"
	[ "$(ladder_address "$good")" = "192.168.30.10" ] \
		&& ok 'the address is extracted for the server cross-check' \
		|| bad "address extraction wrong: $(ladder_address "$good")"

	# decoy 1: nothing at all. The whole point of the observation floor.
	: > "$WORK/empty.txt"
	[ -z "$(ladder_tokens "$WORK/empty.txt")" ] \
		&& ok 'decoy: an empty run scores nothing (cannot read as success)' \
		|| bad 'decoy: an empty run produced tokens'

	# decoy 2: right lines, wrong order. Built by concatenating single-line
	# extractions -- `sed -n '1p;3p;2p'` cannot reorder (sed walks the file once,
	# so it would emit the original order and the decoy would pass vacuously).
	{
		sed -n '1p' "$good"
		sed -n '3p' "$good"
		sed -n '2p' "$good"
		sed -n '4p' "$good"
		sed -n '5p' "$good"
	} > "$WORK/order.txt"
	[ "$(ladder_tokens "$WORK/order.txt")" != "12345" ] \
		&& ok 'decoy: AUTH before LCP is rejected' \
		|| bad 'decoy: out-of-order ladder accepted'

	# decoy 3: a 63-hex nonce (a looser grep would accept it).
	sed 's/^ACK nonce=\(.*\).$/ACK nonce=\1/' "$good" > "$WORK/nonce.txt"
	[ "$(ladder_tokens "$WORK/nonce.txt")" != "12345" ] \
		&& ok 'decoy: a short nonce is rejected' \
		|| bad 'decoy: short nonce accepted'

	# decoy 4: the last rung missing.
	grep -v '^CALL_CONNECTED sent$' "$good" > "$WORK/trunc.txt"
	[ "$(ladder_tokens "$WORK/trunc.txt")" != "12345" ] \
		&& ok 'decoy: a missing CALL_CONNECTED is rejected' \
		|| bad 'decoy: truncated ladder accepted'

	# decoy 5: a non-numeric address.
	sed 's/addr=192.168.30.10/addr=nope/' "$good" > "$WORK/addr.txt"
	[ "$(ladder_tokens "$WORK/addr.txt")" != "12345" ] \
		&& ok 'decoy: a malformed IPCP address is rejected' \
		|| bad 'decoy: malformed address accepted'

	# decoy 6: a forged ladder inside a FAILED reason must not count. (The
	# renderer cannot emit a newline in a reason -- LadderFormattingTests pins
	# that -- so the transcript below is what an attacker WOULD need.)
	printf 'FAILED at=auth reason=nope\n' > "$WORK/failed.txt"
	[ -z "$(ladder_tokens "$WORK/failed.txt")" ] \
		&& ok 'decoy: a FAILED line scores nothing' \
		|| bad 'decoy: a FAILED line produced tokens'

	# decoy 7: held session with no echo at all.
	grep -v '^ECHO ok' "$good" > "$WORK/noecho.txt"
	[ "$(echo_count "$WORK/noecho.txt")" -lt "$MIN_ECHOES" ] \
		&& ok 'decoy: a session with no ECHO lines fails the liveness assertion' \
		|| bad 'decoy: missing ECHO lines accepted'

	echo
	if [ "$fails" -eq 0 ]; then
		printf '\033[32mself-test: %d checks, all red-capable\033[0m\n' "$checks"
		exit 0
	fi
	printf '\033[31mself-test FAILED: %d of %d\033[0m\n' "$fails" "$checks"
	exit 1
}

[ "${1:-}" = "--self-test" ] && self_test

# ---------------------------------------------------------------------------
# 0. Build
# ---------------------------------------------------------------------------

note 'building sstpctl'
( cd "$REPO" && swift build 2>&1 | tail -3 )
SSTPCTL="$REPO/.build/debug/sstpctl"
[ -x "$SSTPCTL" ] || {
	printf 'FAIL: %s is not executable after swift build\n' "$SSTPCTL" >&2
	exit 1
}

# ---------------------------------------------------------------------------
# 1. The oracle must pass its own check first (half (a))
# ---------------------------------------------------------------------------

# env.sh derives SSTP_PROBE from "$0", which is wrong when sourced from here, so
# pin it explicitly rather than letting it compute a path relative to this script.
SSTP_PROBE="${SSTP_PROBE:-$REPO/../sstp-mac-plan/sstp_readiness_probe.py}"
export SSTP_PROBE
# shellcheck source=./local-server/env.sh
. "$HERE/local-server/env.sh"

note "local oracle check (scripts/local-server/verify.sh)"
if "$HERE/local-server/verify.sh" > "$WORK/verify.txt" 2>&1; then
	ok 'W0-1 done-definition holds (client probe + server-side session)'
else
	bad 'local-server/verify.sh failed; nothing below can be trusted'
	sed 's/^/  | /' "$WORK/verify.txt"
	printf '\n\033[31mlocal-e2e ABORTED\033[0m\n'
	exit 1
fi

# ---------------------------------------------------------------------------
# 2. The anchor for the dev-only trust override
#
# The container's certificate is self-signed (measured: CN=<container hostname>,
# no SAN), so we pin TLS to the certificate it actually presents. sstpctl then
# runs a real SecTrustEvaluateWithError against exactly this file; a different
# certificate fails.
# ---------------------------------------------------------------------------

ANCHOR="$WORK/local-anchor.pem"
openssl s_client -connect "127.0.0.1:${SSTP_ORACLE_PORT}" -servername localhost -showcerts \
	</dev/null 2>/dev/null \
	| awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' > "$ANCHOR"
if grep -q 'BEGIN CERTIFICATE' "$ANCHOR"; then
	ok "exported the oracle's leaf certificate as a pinned anchor"
else
	bad 'could not export the server certificate; cannot pin TLS'
	exit 1
fi

# ---------------------------------------------------------------------------
# The pin must actually PIN. Three runs, one command each, no session held:
#
#   * a DIFFERENT (locally generated, never-trusted) certificate as the anchor
#     must fail the handshake. This is the only check that distinguishes a real
#     `SecTrustEvaluateWithError` from `complete(true)`, and a code-level source
#     pin cannot: it would stay green for a block that evaluates and then ignores
#     the answer.
#   * a file with no certificate in it must be refused before connecting.
#   * NO override at all must fail, proving OS-default trust is what the shipping
#     path gets (the container's certificate is self-signed).
#
# Learned the hard way: the first time this was checked by hand the binary on
# disk was a leftover decoy build, so a wrong anchor "passed". Anything that
# tests the harness must rebuild first — `swift build` above does.
# ---------------------------------------------------------------------------

note 'the dev trust override really evaluates (wrong anchor / no anchor)'
WRONG_ANCHOR="$WORK/wrong-anchor.pem"
openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$WRONG_ANCHOR" \
	-subj "/CN=not-the-oracle" -days 1 >/dev/null 2>&1
if grep -q 'BEGIN CERTIFICATE' "$WRONG_ANCHOR"; then
	ok 'generated an unrelated self-signed certificate to pin against'
else
	bad 'could not generate the wrong-anchor certificate; the pin cannot be tested'
fi

trust_case() {
	label="$1"
	shift
	set +e
	run_bounded 25 "$SSTPCTL" --host 127.0.0.1 --port "$SSTP_ORACLE_PORT" --sni localhost \
		--ack-only "$@" > "$WORK/trust.out" 2>&1
	rc=$?
	set -e
	if [ "$rc" -ne 0 ] && ! grep -q '^ACK nonce=' "$WORK/trust.out"; then
		ok "$label: refused (exit $rc)"
	else
		bad "$label: the handshake SUCCEEDED — the pin is not being enforced"
	fi
}
trust_case 'an unrelated certificate as the anchor' \
	--insecure-local-anchor "$WRONG_ANCHOR"
printf '%s\n' 'not a certificate' > "$WORK/garbage.pem"
trust_case 'a file containing no certificate' \
	--insecure-local-anchor "$WORK/garbage.pem"
trust_case 'no override at all (OS-default trust vs a self-signed server)'

# And the positive control, so the three refusals above cannot be explained by
# "nothing can connect at all".
set +e
run_bounded 25 "$SSTPCTL" --host 127.0.0.1 --port "$SSTP_ORACLE_PORT" --sni localhost \
	--ack-only --insecure-local-anchor "$ANCHOR" > "$WORK/trust-ok.out" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -qE '^ACK nonce=[0-9a-f]{64}$' "$WORK/trust-ok.out"; then
	ok 'the correct anchor still reaches CALL_CONNECT_ACK'
else
	bad "the correct anchor no longer works (exit $rc)"
fi

# ---------------------------------------------------------------------------
# Server-side counters (half (d))
# ---------------------------------------------------------------------------

server_log() {
	docker exec "$SSTP_ORACLE_NAME" sh -c \
		'cat /var/log/softether/server_log/*.log 2>/dev/null' 2>/dev/null
}
count_ppp_started() {
	server_log | grep -ac 'A new PPP session (Upper protocol: SSTP) is started' || true
}
count_hub_session() {
	server_log | grep -a 'The new session "SID-' | grep -ac '\[SSTP\]' || true
}

# ---------------------------------------------------------------------------
# One full session, one auth method
# ---------------------------------------------------------------------------

run_session() {
	label="$1"
	shift
	out="$WORK/${label}.out"
	err="$WORK/${label}.err"

	ppp_before=$(count_ppp_started)
	hub_before=$(count_hub_session)

	note "session: $label"
	set +e
	run_bounded "$((HOLD + 30))" "$SSTPCTL" "$@" > "$out" 2> "$err"
	rc=$?
	set -e
	sed 's/^/  | /' "$out"

	# (b) the ladder, in order, in the pinned shapes
	tokens=$(ladder_tokens "$out")
	if [ -z "$tokens" ]; then
		bad "$label: ZERO ladder lines observed — an empty run is never a success"
	elif [ "$tokens" = "12345" ]; then
		ok "$label: the five ladder lines appeared in order and in shape"
	else
		bad "$label: ladder sequence was '$tokens', expected '12345'"
	fi

	[ "$rc" -eq 0 ] && ok "$label: sstpctl exit 0" || bad "$label: sstpctl exit $rc"
	if grep -q '^FAILED at=' "$out"; then
		bad "$label: $(grep '^FAILED at=' "$out" | head -1)"
	else
		ok "$label: no FAILED line"
	fi

	# (c) the session was held and the PRIMARY liveness oracle completed
	echoes=$(echo_count "$out")
	if [ "$echoes" -ge "$MIN_ECHOES" ]; then
		ok "$label: $echoes LCP Echo round trips while holding the session (>= $MIN_ECHOES)"
	else
		bad "$label: only $echoes ECHO ok lines (need >= $MIN_ECHOES)"
	fi

	# (d) server-side evidence. Poll: the log write is not synchronous with us.
	i=0
	ppp_after="$ppp_before"
	hub_after="$hub_before"
	while [ "$i" -lt 10 ]; do
		ppp_after=$(count_ppp_started)
		hub_after=$(count_hub_session)
		[ "$ppp_after" -gt "$ppp_before" ] && [ "$hub_after" -gt "$hub_before" ] && break
		i=$((i + 1))
		sleep 1
	done
	if [ "$ppp_after" -gt "$ppp_before" ]; then
		ok "$label: server logged a new PPP session ($ppp_before -> $ppp_after)"
	else
		bad "$label: server logged NO new PPP session (still $ppp_after). A client-side
       print alone is not evidence."
	fi
	if [ "$hub_after" -gt "$hub_before" ]; then
		ok "$label: server logged an AUTHENTICATED hub session ($hub_before -> $hub_after)"
	else
		bad "$label: server logged no authenticated hub session (still $hub_after)"
	fi

	# The cross-check that a self-authored mock cannot fake: the address the
	# client printed must be the address the server says it assigned.
	addr=$(ladder_address "$out")
	if [ -n "$addr" ] && server_log | grep -aq "IP Address of Client: ${addr},"; then
		ok "$label: server-side IP assignment matches the client's IPCP line ($addr)"
	else
		bad "$label: no server log line assigning ${addr:-<none>} to a client"
	fi

	printf '  \033[2mserver-side evidence:\033[0m\n'
	server_log | grep -aE 'A new PPP session \(Upper protocol: SSTP\)|The new session "SID-|An IP address is assigned' \
		| tail -3 | sed 's/^/  | /'
	printf '  \033[2mclient-side summary:\033[0m\n'
	grep -E 'summary|TLS up' "$err" | sed 's/^/  | /' || true
}

# ---------------------------------------------------------------------------
# 3. One session per auth method (synthetic credentials, loopback only)
# ---------------------------------------------------------------------------

run_session mschapv2 \
	--host 127.0.0.1 --port "$SSTP_ORACLE_PORT" --sni localhost \
	--auth mschapv2 \
	--synthetic-user "$SSTP_ORACLE_USER" --synthetic-password "$SSTP_ORACLE_USER_PW" \
	--insecure-local-anchor "$ANCHOR" --hold "$HOLD"

run_session pap \
	--host 127.0.0.1 --port "$SSTP_ORACLE_PORT" --sni localhost \
	--auth pap \
	--synthetic-user "$SSTP_ORACLE_USER" --synthetic-password "$SSTP_ORACLE_USER_PW" \
	--insecure-local-anchor "$ANCHOR" --hold "$HOLD"

# ---------------------------------------------------------------------------
# 4. (e) The Keychain path — SecItemCopyMatching, with a synthetic item
#
# This is the only end-to-end exercise of the credential provider the live
# endpoint will use. `Sources/sstpctl` is an executable target, so the test
# bundle cannot import it; this is the substitute, and it is a stronger oracle
# than a unit test would be (it drives the whole path).
#
# The password on the next line is the synthetic container password from
# scripts/local-server/env.sh, which is deliberately checked in. The production
# password is never handled by this script.
# ---------------------------------------------------------------------------

if [ "${SSTP_E2E_KEYCHAIN:-0}" != "1" ]; then
	note 'Keychain credential path: NOT RUN (set SSTP_E2E_KEYCHAIN=1)'
	printf '    Nothing is claimed about it by this run. It is opt-in because the first\n'
	printf '    read of a file-based Keychain item by an ad-hoc-signed binary needs an\n'
	printf '    interactive macOS authorization and blocks until a human answers.\n'
else
	note "Keychain credential path (synthetic item '$KEYCHAIN_SERVICE')"
	printf '    NOTE macOS may show a one-time Keychain authorization dialog. Approve it.\n'
	if security add-generic-password -a "$KEYCHAIN_ACCOUNT" -s "$KEYCHAIN_SERVICE" \
		-w "$SSTP_ORACLE_USER_PW" -A -U 2>"$WORK/keychain.err"; then
		keychain_item_created=1
		ok 'created a synthetic Keychain item'
		run_session keychain \
			--host 127.0.0.1 --port "$SSTP_ORACLE_PORT" --sni localhost \
			--auth mschapv2 \
			--keychain-item "$KEYCHAIN_SERVICE" --keychain-account "$KEYCHAIN_ACCOUNT" \
			--insecure-local-anchor "$ANCHOR" --hold "$HOLD"

		# The negative half: the same run against a service that does not exist
		# must fail at the credential step, so the pass above cannot be explained
		# by the provider ignoring its arguments.
		set +e
		run_bounded 30 "$SSTPCTL" --host 127.0.0.1 --port "$SSTP_ORACLE_PORT" --sni localhost \
			--keychain-item "${KEYCHAIN_SERVICE}-absent" --keychain-account "$KEYCHAIN_ACCOUNT" \
			--insecure-local-anchor "$ANCHOR" --hold 1 > "$WORK/keychain-absent.out" 2>&1
		rc=$?
		set -e
		if [ "$rc" -ne 0 ] && grep -q 'keychain_item_not_found' "$WORK/keychain-absent.out"; then
			ok 'a missing Keychain item is a named failure, not a silent fallback'
		else
			bad "a missing Keychain item did not fail cleanly (exit $rc): $(head -1 "$WORK/keychain-absent.out")"
		fi
	else
		bad "could not create the synthetic Keychain item: $(head -1 "$WORK/keychain.err")"
	fi
fi

# ---------------------------------------------------------------------------
# 5. (f) The dev-harness gates refuse a non-loopback target
# ---------------------------------------------------------------------------

note 'dev-harness gates'
set +e
run_bounded 20 "$SSTPCTL" --host oracle.invalid --sni oracle.invalid \
	--insecure-local-anchor "$ANCHOR" --hold 1 > "$WORK/gate-anchor.out" 2>&1
rc_anchor=$?
run_bounded 20 "$SSTPCTL" --host oracle.invalid --sni oracle.invalid \
	--synthetic-user u --synthetic-password p --hold 1 > "$WORK/gate-synth.out" 2>&1
rc_synth=$?
set -e
if [ "$rc_anchor" -eq 2 ] && grep -q 'insecure-local-anchor is refused' "$WORK/gate-anchor.out"; then
	ok '--insecure-local-anchor is refused for a non-loopback host'
else
	bad "--insecure-local-anchor was not refused off loopback (exit $rc_anchor)"
fi
if [ "$rc_synth" -eq 2 ] && grep -q 'synthetic-user' "$WORK/gate-synth.out"; then
	ok '--synthetic-user/--synthetic-password are refused for a non-loopback host'
else
	bad "synthetic credentials were not refused off loopback (exit $rc_synth)"
fi

# ---------------------------------------------------------------------------
# Verdict
# ---------------------------------------------------------------------------

echo
# Observation floor for the script itself: if it somehow ran almost no checks,
# that is a broken harness, not a pass.
if [ "$checks" -lt 22 ]; then
	printf '\033[31mlocal-e2e BROKEN: only %d checks ran (expected >= 22)\033[0m\n' "$checks"
	exit 1
fi
if [ "$fails" -eq 0 ]; then
	printf '\033[32mW2-1 done-definition met\033[0m — %d checks, 2 auth methods, ' "$checks"
	printf 'client ladder + server-side session for each.\n'
	exit 0
fi
printf '\033[31mW2-1 NOT met: %d of %d checks failed.\033[0m\n' "$fails" "$checks"
exit 1
