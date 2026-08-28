# `scripts/local-server` — the local MS-SSTP oracle (W0-1)

A SoftEther VPN Server in Docker that really speaks MS-SSTP, so protocol work is
checked against a real implementation rather than against something we wrote.

Full record — version pinning, evidence, limits, the I7 assumption — is in
[`docs/local-server.md`](../../docs/local-server.md). This file is the operator's
quick reference.

## Quick start

```sh
scripts/local-server/up.sh
```

Creates the container, configures it, and verifies it. **Exits 0 only if the
W0-1 done-definition is met.** Idempotent — re-run it any time.

```sh
scripts/local-server/verify.sh          # re-check only
scripts/local-server/down.sh            # stop; keep config + logs
scripts/local-server/down.sh --purge    # also delete the volumes
```

Requires Docker running. Does **not** require `sudo`.

## Files

| File | Role |
|---|---|
| `env.sh` | All configuration + `vpncmd` helpers. Sourced by the others; not run directly. |
| `up.sh` | Create → configure → verify. |
| `verify.sh` | The done-definition check. Both halves. |
| `down.sh` | Tear down. |

## What "verified" means here

Two things must both hold, and `verify.sh` fails if either does not:

- **(a) client side** — `sstp_readiness_probe.py` exits 0 *and* prints a
  `CALL_CONNECT_ACK` with a 32-byte nonce (the script checks the nonce is 64 hex
  characters; it does not take exit 0 on trust).
- **(b) server side** — the SoftEther log gains a matching
  `[SSTP] … Session created.` line.

Half (b) is the one that matters. A self-authored mock returning a byte-perfect
synthetic ACK **passes (a) and fails (b)** — that was tested, and it is the
false-green the plan forbids. Do not downgrade (b) to a warning.

## Configuration

Everything in `env.sh` is overridable from the environment:

```sh
SSTP_ORACLE_PORT=9443 scripts/local-server/up.sh     # different host port
SSTP_ORACLE_BIND=127.0.0.1 scripts/local-server/up.sh # loopback only
SSTP_ORACLE_NAME=sstp-oracle-b scripts/local-server/up.sh  # second instance
```

| Variable | Default |
|---|---|
| `SSTP_ORACLE_IMAGE` | `softethervpn/vpnserver@sha256:b4967bb2…` (digest-pinned) |
| `SSTP_ORACLE_PORT` | `8443` |
| `SSTP_ORACLE_BIND` | `0.0.0.0` |
| `SSTP_ORACLE_HUB` / `_USER` | `DEFAULT` / `test` |
| `SSTP_ORACLE_ADMIN_PW` / `_USER_PW` | synthetic values (see below) |
| `SSTP_ORACLE_VPNCMD_TIMEOUT` | `15` seconds |
| `SSTP_PROBE` | `../sstp-mac-plan/sstp_readiness_probe.py` |

### Credentials

The two passwords in `env.sh` are **synthetic throwaway values** for a local
development container, deliberately checked in. They are not secrets.

The production password exists **only** in the macOS login Keychain (service
`sstp-live`). Nothing in this directory reads it, references it, or needs it —
and nothing here should ever be changed to.

## Connecting a real client

Host port **8443**, not 443 (`sudo` is unavailable, so the host cannot bind 443;
SoftEther still binds 443 *inside* the container, so the wire protocol is
unchanged). Username `test` with no `@hub` suffix — `DEFAULT` is the default
virtual HUB. SNI must be set; `localhost` works.

## Gotchas

- **`vpncmd` hangs on a wrong password.** It prints `Password:` and blocks *even
  with stdin from `/dev/null`* — it re-prompts instead of honouring EOF. Every
  call in `env.sh` is bounded by the container's BusyBox `timeout` (macOS has no
  coreutils `timeout`). Keep that wrapper.
- **SoftEther 5.x has no `SstpEnable`.** It is
  `ProtoOptionsSet SSTP /NAME:Enabled /VALUE:true`. 4.x runbooks will fail here.
- **Every client appears as `192.168.65.1`** — Docker Desktop's forwarder rewrites
  the source address. Per-client-IP behaviour cannot be tested here.
- **LAN reachability is partial.** The listener is LAN-reachable for *other*
  hosts, but traffic from this Mac to its own LAN address goes over `lo0`
  (measured), so W2-3's interface-switch and link-flap injections still need a
  second machine. See `docs/local-server.md`.
- **`--purge` deletes the server log**, i.e. the server-side evidence. That is
  why it is not the default.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `docker daemon not reachable` | Docker Desktop is not running. |
| `image arch … != host arch …` | Wrong-platform image; would run under emulation. Re-pull for this platform. |
| `neither the synthetic nor the empty admin password works` | The volume was configured with a different password. `export SSTP_ORACLE_ADMIN_PW=…` or `./down.sh --purge`. |
| probe `UNREACHABLE` | Container not running, or the port is taken — `docker ps`, `lsof -nP -iTCP:8443`. |
| (a) passes, (b) fails | You are talking to something that is not this server. That is the check working. |
