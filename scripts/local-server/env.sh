#!/bin/sh
# Shared configuration for the local MS-SSTP oracle (W0-1).
# Sourced by up.sh / down.sh / verify.sh. Every value is overridable from the
# environment so CI or a second machine can retarget without editing this file.
#
# ---------------------------------------------------------------------------
# CREDENTIAL DISCIPLINE
# ---------------------------------------------------------------------------
# The two passwords below are SYNTHETIC throwaway values for a loopback/LAN
# development container. They are NOT secrets and are deliberately checked in.
#
# The production server's password exists ONLY in the macOS login Keychain
# (service `sstp-live`). It must never appear in this repo, in argv, in a
# script, in a log, or in a test fixture. Nothing here reads it.
# ---------------------------------------------------------------------------

# Pinned by digest, not by tag: `:latest` drifts, and the whole point of this
# container is that it is the same code we read in the reference tree.
# This digest == SoftEther git commit 84069c1238bcd53822a930a292560f58266958e6
# (see docs/local-server.md and docs/reference-trees.md).
SSTP_ORACLE_IMAGE="${SSTP_ORACLE_IMAGE:-softethervpn/vpnserver@sha256:b4967bb258bb038d0bc21deed5fc115382221828ee8bec88bc9939adc936c9ae}"

SSTP_ORACLE_NAME="${SSTP_ORACLE_NAME:-sstp-oracle}"
SSTP_ORACLE_VOLUME="${SSTP_ORACLE_VOLUME:-sstp-oracle-lib}"
SSTP_ORACLE_LOGVOL="${SSTP_ORACLE_LOGVOL:-sstp-oracle-log}"

# Non-privileged host port. `sudo` is not available on this machine, so we
# cannot bind 443 on the host. SoftEther still binds 443 *inside* the
# container (it runs as root there), so the wire protocol is unchanged --
# only the host-side port number differs.
SSTP_ORACLE_PORT="${SSTP_ORACLE_PORT:-8443}"

# 0.0.0.0 so the listener is reachable from other hosts on the LAN as well as
# from loopback. See docs/local-server.md for why this does NOT by itself give
# W2-3 fault injections (3) and (4) what they need.
SSTP_ORACLE_BIND="${SSTP_ORACLE_BIND:-0.0.0.0}"

SSTP_ORACLE_HUB="${SSTP_ORACLE_HUB:-DEFAULT}"
SSTP_ORACLE_USER="${SSTP_ORACLE_USER:-test}"

# SYNTHETIC. See the header above.
SSTP_ORACLE_ADMIN_PW="${SSTP_ORACLE_ADMIN_PW:-VPNTEST-synthetic-admin}"
SSTP_ORACLE_USER_PW="${SSTP_ORACLE_USER_PW:-VPNTEST-synthetic-user}"

# The acceptance probe. Lives in the plan repo, not this one.
SSTP_PROBE="${SSTP_PROBE:-$(cd "$(dirname "$0")/../.." && pwd)/../sstp-mac-plan/sstp_readiness_probe.py}"

# --- helpers ---------------------------------------------------------------

# Hard timeout for every vpncmd invocation, in seconds.
#
# MEASURED, not defensive: on an authentication failure vpncmd prints
#   "Access has been denied... To cancel, press Ctrl+D."  "Password: "
# and then blocks forever. Redirecting stdin from /dev/null is NOT enough --
# it re-prompts instead of honouring EOF, so a wrong password wedges the
# script. macOS has no coreutils `timeout`, but the container's BusyBox does
# (/usr/bin/timeout), so we bound the call on the inside.
SSTP_ORACLE_VPNCMD_TIMEOUT="${SSTP_ORACLE_VPNCMD_TIMEOUT:-15}"

# vpncmd wrapper. Returns non-zero (BusyBox timeout uses 143) rather than
# hanging when the password is wrong.
oracle_vpncmd() {
	_pw="$1"
	shift
	docker exec -i "$SSTP_ORACLE_NAME" \
		timeout "$SSTP_ORACLE_VPNCMD_TIMEOUT" /usr/local/bin/vpncmd \
		/SERVER localhost /PASSWORD:"$_pw" /CMD "$@" < /dev/null 2>&1
}

oracle_vpncmd_hub() {
	_pw="$1"
	shift
	docker exec -i "$SSTP_ORACLE_NAME" \
		timeout "$SSTP_ORACLE_VPNCMD_TIMEOUT" /usr/local/bin/vpncmd \
		/SERVER localhost /PASSWORD:"$_pw" /ADMINHUB:"$SSTP_ORACLE_HUB" /CMD "$@" < /dev/null 2>&1
}

# Sets ORACLE_PW to the server-admin password that actually works right now,
# so up.sh is idempotent across both a fresh volume (empty password) and an
# already-configured one (synthetic password). Returns 1 if neither works.
#
# Sets a variable rather than echoing, because "" is a legitimate answer (a
# fresh SoftEther volume has no admin password) and would be indistinguishable
# from failure via command substitution.
#
# ORACLE_PW is read by up.sh, which shellcheck cannot see across the source
# boundary.
# shellcheck disable=SC2034
oracle_resolve_admin_pw() {
	ORACLE_PW=""
	if oracle_vpncmd "$SSTP_ORACLE_ADMIN_PW" ServerStatusGet \
		| grep -q 'command completed successfully'; then
		ORACLE_PW="$SSTP_ORACLE_ADMIN_PW"
		return 0
	fi
	if oracle_vpncmd "" ServerStatusGet | grep -q 'command completed successfully'; then
		ORACLE_PW=""
		return 0
	fi
	return 1
}

# Count of server-side SSTP session-creation log lines. This is the
# server-half of the W0-1 done-definition: a client-side print alone is not
# evidence that the server accepted anything.
oracle_sstp_session_count() {
	docker exec "$SSTP_ORACLE_NAME" sh -c \
		'cat /var/log/softether/server_log/*.log 2>/dev/null' 2>/dev/null \
		| grep -ac '\[SSTP\].*Session created\.' || true
}
