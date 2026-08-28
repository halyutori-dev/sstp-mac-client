#!/bin/sh
# Tear down the local MS-SSTP oracle (W0-1).
#
#   ./down.sh           stop + remove the container, KEEP the data volumes
#                       (hub/user/SecureNAT config and logs survive)
#   ./down.sh --purge    also delete the data and log volumes
#
# Deliberately not the default: --purge discards the configured hub, the
# `test` user and the accumulated server log, i.e. the server-side evidence
# half of the W0-1 done-definition.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=./env.sh
. "$HERE/env.sh"

purge=0
for a in "$@"; do
	case "$a" in
		--purge) purge=1 ;;
		-h | --help)
			sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		*)
			printf 'unknown option: %s (try --help)\n' "$a" >&2
			exit 2
			;;
	esac
done

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }

if [ -n "$(docker ps -aq -f "name=^${SSTP_ORACLE_NAME}$")" ]; then
	say "removing container $SSTP_ORACLE_NAME"
	docker rm -f "$SSTP_ORACLE_NAME" > /dev/null
else
	say "container $SSTP_ORACLE_NAME not present"
fi

if [ "$purge" -eq 1 ]; then
	for v in "$SSTP_ORACLE_VOLUME" "$SSTP_ORACLE_LOGVOL"; do
		if docker volume inspect "$v" > /dev/null 2>&1; then
			say "removing volume $v"
			docker volume rm "$v" > /dev/null
		fi
	done
	say "purged. next up.sh starts from a fresh server config."
else
	say "volumes kept ($SSTP_ORACLE_VOLUME, $SSTP_ORACLE_LOGVOL). --purge to delete."
fi
