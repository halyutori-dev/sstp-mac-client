#!/bin/sh
# W0-1 -- bring up the local MS-SSTP oracle and prove it answers.
#
# One command, idempotent: safe to re-run against an already-running container
# and against an existing (already-configured) data volume.
#
# Exit 0 only if verify.sh passes, i.e. only if BOTH halves of the W0-1
# done-definition hold: the probe returned 0 with a 32-byte nonce, AND the
# server logged a matching SSTP session.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=./env.sh
. "$HERE/env.sh"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

command -v docker > /dev/null 2>&1 || die "docker not on PATH"
docker info > /dev/null 2>&1 || die "docker daemon not reachable (start Docker Desktop)"

say "image: $SSTP_ORACLE_IMAGE"
if ! docker image inspect "$SSTP_ORACLE_IMAGE" > /dev/null 2>&1; then
	say "pulling (first run only)"
	docker pull "$SSTP_ORACLE_IMAGE"
fi

# Refuse to run a foreign architecture under emulation: qemu-translated
# SoftEther would be a different-enough oracle that timing-sensitive work
# (echo intervals, the 20s data timeout) could not be trusted.
img_arch=$(docker image inspect "$SSTP_ORACLE_IMAGE" --format '{{.Architecture}}')
host_arch=$(docker info --format '{{.Architecture}}')
case "$host_arch" in
	aarch64 | arm64) want=arm64 ;;
	x86_64) want=amd64 ;;
	*) want="$img_arch" ;;
esac
[ "$img_arch" = "$want" ] \
	|| die "image arch $img_arch != host arch $want (would run under emulation)"
say "arch: $img_arch (native)"

if [ -n "$(docker ps -aq -f "name=^${SSTP_ORACLE_NAME}$")" ]; then
	if [ -n "$(docker ps -q -f "name=^${SSTP_ORACLE_NAME}$")" ]; then
		say "container '$SSTP_ORACLE_NAME' already running"
	else
		say "starting existing container '$SSTP_ORACLE_NAME'"
		docker start "$SSTP_ORACLE_NAME" > /dev/null
	fi
else
	say "creating container '$SSTP_ORACLE_NAME' on ${SSTP_ORACLE_BIND}:${SSTP_ORACLE_PORT} -> 443"
	docker volume create "$SSTP_ORACLE_VOLUME" > /dev/null
	docker volume create "$SSTP_ORACLE_LOGVOL" > /dev/null
	# NET_ADMIN is required by SecureNAT (virtual NAT + virtual DHCP).
	docker run -d --name "$SSTP_ORACLE_NAME" \
		--cap-add NET_ADMIN \
		-p "${SSTP_ORACLE_BIND}:${SSTP_ORACLE_PORT}:443" \
		-v "$SSTP_ORACLE_VOLUME:/var/lib/softether" \
		-v "$SSTP_ORACLE_LOGVOL:/var/log/softether" \
		"$SSTP_ORACLE_IMAGE" > /dev/null
fi

say "waiting for the management port"
i=0
until oracle_resolve_admin_pw; do
	i=$((i + 1))
	[ "$i" -lt 20 ] || die "neither the synthetic nor the empty admin password works
  after $i attempts. Either the server never came up (check:
  docker logs $SSTP_ORACLE_NAME), or the data volume '$SSTP_ORACLE_VOLUME' was
  configured with a different password -- export SSTP_ORACLE_ADMIN_PW=<it>,
  or discard the volume with: ./down.sh --purge"
	sleep 1
done
PW="$ORACLE_PW"
say "authenticated to vpncmd"

report() { printf '    %-46s %s\n' "$1" "$2"; }

# --- configuration (idempotent) -------------------------------------------
say "configuring"

# "Enable MS-SSTP VPN Clone Server Function". In SoftEther 5.x the 4.x
# `SstpEnable` command is gone; it is now a generic protocol option. It
# happens to default to True in 5.02, but we set it explicitly so the oracle
# does not silently depend on a default that could change.
oracle_vpncmd "$PW" ProtoOptionsSet SSTP /NAME:Enabled /VALUE:true > /dev/null
sstp_on=$(oracle_vpncmd "$PW" ProtoOptionsGet SSTP | awk -F'|' '/^Enabled/ {gsub(/ /,"",$3); print $3}')
[ "$sstp_on" = "True" ] || die "SSTP is not enabled (ProtoOptionsGet says '$sstp_on')"
report "MS-SSTP clone server" "$sstp_on"

# User `test` -- same user id as production, SYNTHETIC password.
if ! oracle_vpncmd_hub "$PW" UserList | grep -q "^User Name *|${SSTP_ORACLE_USER}$"; then
	oracle_vpncmd_hub "$PW" UserCreate "$SSTP_ORACLE_USER" \
		/GROUP:none /REALNAME:none /NOTE:none > /dev/null
fi
oracle_vpncmd_hub "$PW" UserPasswordSet "$SSTP_ORACLE_USER" \
	/PASSWORD:"$SSTP_ORACLE_USER_PW" > /dev/null
oracle_vpncmd_hub "$PW" UserList | grep -q "^User Name *|${SSTP_ORACLE_USER}$" \
	|| die "user '$SSTP_ORACLE_USER' missing after UserCreate"
report "hub / user" "$SSTP_ORACLE_HUB / $SSTP_ORACLE_USER (synthetic pw)"

# SecureNAT = virtual NAT + virtual DHCP. The port README says the server
# needs DHCP enabled; IPCP has nothing to hand out without it.
oracle_vpncmd_hub "$PW" SecureNatEnable > /dev/null 2>&1 || true
oracle_vpncmd_hub "$PW" SecureNatStatusGet | grep -q 'command completed successfully' \
	|| die "SecureNAT is not running"
report "SecureNAT (virtual NAT + DHCP)" "enabled"

# Set the synthetic admin password if the volume was fresh (empty password).
# The port is published on $SSTP_ORACLE_BIND, so leaving it blank would expose
# unauthenticated server-admin RPC to the LAN.
if [ -z "$PW" ]; then
	oracle_vpncmd "" ServerPasswordSet "$SSTP_ORACLE_ADMIN_PW" > /dev/null
	oracle_vpncmd "" ServerStatusGet | grep -q 'command completed successfully' \
		&& die "admin password did not take effect (empty password still works)"
	PW="$SSTP_ORACLE_ADMIN_PW"
fi
report "server admin password" "set (synthetic)"

ver=$(oracle_vpncmd "$PW" About | grep -m1 '^Version ' || true)
report "server" "${ver:-unknown}"

say "verifying"
exec "$HERE/verify.sh"
