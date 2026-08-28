# W0-1 — the local MS-SSTP oracle

Recorded 2026-08-29. Verification host: macOS 26.5.1 (Darwin 25.5.0), arm64 (M2).

The project's headline goal is "connect to the live endpoint", and that endpoint
is currently `NOT_READY` for reasons we cannot diagnose from outside. This
container is the substitute: **an MS-SSTP server we control**, so protocol work
is checked against a real implementation instead of against something we wrote.

## Use it

```sh
scripts/local-server/up.sh        # create + configure + verify (idempotent)
scripts/local-server/verify.sh    # re-check the done-definition only
scripts/local-server/down.sh      # stop, keep config + logs
scripts/local-server/down.sh --purge   # also discard the volumes
```

`up.sh` exits 0 only when both halves of the done-definition hold.

## Which tier we are on

The plan gave three tiers in order. **Tier 1 (Docker) succeeded on the first
attempt**, so tiers 2 (build 5.x from source) and 3 (Linux VM) were never
needed and are *not* verified here.

Two of the plan's stated worries about tier 1 turned out not to apply:

| Plan's expectation | Measured |
|---|---|
| "the image's own docs do not list SSTP among what works" | SSTP works, and is **enabled by default** (`ProtoOptionsGet SSTP` → `Enabled = True`) |
| "arm64 support is unstated" | The image is **natively arm64** (`docker image inspect … .Architecture` → `arm64`). No emulation. `up.sh` refuses to run under emulation. |

`cmake` 4.4.3 and `libsodium` 1.0.22 were installed for tier 2 and remain
available if a future task needs a source build (for instance to match a
production version that the Docker image does not offer).

## Exactly what is running

| | |
|---|---|
| Image | `softethervpn/vpnserver`, digest `sha256:b4967bb258bb038d0bc21deed5fc115382221828ee8bec88bc9939adc936c9ae` |
| Self-reported version | `SoftEther VPN Server Developer Edition — Version 5.02 Build 5187 (English)`, compiled 2026/08/22 |
| **Git commit** | **`84069c1238bcd53822a930a292560f58266958e6`** (OCI label `org.opencontainers.image.revision`) |
| Licence | Apache-2.0 (5.x). Not GPL — see `docs/reference-trees.md` for why that matters to D11. |
| Architecture | linux/arm64 |

`env.sh` pins the image **by digest, not by tag**, because `:latest` drifts and
the value of this oracle depends on it being the code we read.

### The source we read is the code that runs

The reference checkout at
`/PATH/TO/sstp-reference-trees/softether-5x`
has `HEAD == 84069c1238bcd53822a930a292560f58266958e6` — **byte-identical to the
image's revision label**. Every `Proto_*.c` line number cited in this repo
therefore refers to the code inside the running container, not to some nearby
version of it. Keep this true: if the image is re-pinned, re-pin the checkout.

### Caveat: the version *string* does not identify the build

`git describe` puts HEAD at `5.2.5188-139-g84069c12` — 139 commits **after** tag
`5.2.5188` — yet the binary self-reports `5.02 Build 5187`. In the source,
`CEDAR_VERSION_MAJOR/MINOR/BUILD` (`src/Cedar/Cedar.h:33-42`) are all `0`; the
real values are injected by the build system.

Consequence for **I7**: asking the production server's operator "what version?"
and hearing "5.02 Build 5187" does **not** pin the code. Only a commit SHA or an
image digest does. Treat a reported version string as a hint, not an identifier.

## Configuration `up.sh` applies

All idempotent; safe to re-run.

| Setting | Value | Why |
|---|---|---|
| MS-SSTP clone server | enabled explicitly | Default is already `True` in 5.02, but we set it so the oracle does not depend on an unstated default |
| Virtual HUB | `DEFAULT` | Already the "Name of Default Virtual Hub", so an SSTP client can authenticate as plain `test` with no `@hub` suffix — matching production's user id |
| User | `test`, password authentication | Same user id as production |
| SecureNAT | enabled | Virtual NAT + virtual DHCP. IPCP has no address to hand out without it (the port's README requires server-side DHCP) |
| Server admin password | synthetic | The management port is published on `0.0.0.0`; a blank admin password would expose unauthenticated admin RPC to the LAN |

### SoftEther 5.x moved the SSTP switch

There is **no `SstpEnable` command** in 5.02 — the 4.x command is gone. It is now
a generic protocol option:

```
ProtoOptionsSet SSTP /NAME:Enabled /VALUE:true
ProtoOptionsGet SSTP
```

Any 4.x-era runbook that says `SstpEnable` will fail against this server.

### Credentials

Both passwords in `scripts/local-server/env.sh` are **synthetic throwaway
values**, deliberately checked in, for a development container. The production
password exists only in the macOS login Keychain (service `sstp-live`); nothing
in `scripts/local-server/` reads, references, or needs it.

## Done-definition — evidence

Both halves are required. A client-side print alone is not evidence.

Cold run (`down.sh --purge` then `up.sh`), verbatim:

```
==> image: softethervpn/vpnserver@sha256:b4967bb258bb038d0bc21deed5fc115382221828ee8bec88bc9939adc936c9ae
==> arch: arm64 (native)
==> creating container 'sstp-oracle' on 0.0.0.0:8443 -> 443
==> authenticated to vpncmd
==> configuring
    MS-SSTP clone server                           True
    hub / user                                     DEFAULT / test (synthetic pw)
    SecureNAT (virtual NAT + DHCP)                  enabled
    server admin password                          set (synthetic)
    server                                         Version 5.02 Build 5187 (English)
==> verifying
==> loopback -- 127.0.0.1:8443
  | http   : HTTP/1.1 200 OK
  | sstp   : 48 bytes  10010030000200010004002800000002…
  |          msg_type=2 (CALL_CONNECT_ACK) num_attr=1 attrs=[('0x4', 40)]
  |          hash_protocol_bitmask=0x02
  |          nonce=cf6fc2331ce63310eb237e882d62e5723794253d193dae850bce2b99bc4835ac
  | READY: サーバ側は SSTP セッションを受け入れた（Crypto Binding Request 受信）
  PASS probe exit 0
  PASS CALL_CONNECT_ACK nonce is 32 bytes
  PASS server logged a new SSTP session (0 -> 1)
  | 2026-08-28 16:46:21.945 [SSTP] 192.168.65.1:23485 -> 172.17.0.2:443 (TCP): Session created.
  | 2026-08-28 16:46:21.945 [SSTP] 192.168.65.1:23485 -> 172.17.0.2:443 (TCP): Session deleted.
W0-1 done-definition met (client probe + server-side session, both halves).
```

`Session deleted` immediately follows `Session created` because the probe closes
the socket once it has the ACK; it never proceeds to PPP.

`hash_protocol_bitmask=0x02` corroborates **N5**: this server offers SHA-256
only. It does not prove the bitmask is a constant in all SoftEther builds, so
W1-2's "parse the bitmask as variable" requirement still stands.

### The check can go red

`verify.sh` was exercised in four states:

| State | Exit | Note |
|---|---|---|
| Real container | **0** | both halves pass |
| **Self-authored mock returning a byte-perfect synthetic ACK** | **1** | half (a) *passes* (probe exit 0, valid 32-byte nonce `a5a5…`); half (b) fails — no server-side session |
| Container stopped | 1 | refuses to report on a server that is not there |
| Container restarted | 0 | recovers |

The mock row is the one that matters. It is the precise false-green the plan
forbids in §6.1 — a mock we wrote satisfying the client-side probe — and the
server-side half is what catches it. **Do not weaken half (b) into a warning.**

## LAN reachability — partly achieved, and the gap is real

**What works.** The listener is bound to `0.0.0.0` (`lsof` → `TCP *:8443
(LISTEN)`), and the probe returns 0 against the Mac's LAN addresses
(`192.168.8.96`, `192.168.8.137`) with a matching server-side session. Any
*other* host on the LAN can use this oracle as-is.

**What does not work, and why.** W2-3 needs interface-level fault injection —
③ Wi-Fi→Ethernet switch and ④ physical link flap. Reaching *our own* LAN address
from this same Mac does not give that. Measured:

```
$ route -n get 192.168.8.96
   route to: 192.168.8.96
destination: 192.168.8.96
  interface: lo0
      flags: <UP,HOST,DONE,LLINFO,WASCLONED,LOCAL,IFSCOPE,IFREF>
       mtu 16384
```

`interface: lo0`, `LOCAL`, MTU 16384. Traffic to an address assigned to a local
interface is delivered over the loopback path and **never traverses `en0`** — so
③ and ④ would be no-ops, the same空振り the plan warned about for `127.0.0.1`.
Using the second interface's address (`192.168.8.137`) does not help: it is also
local, also `lo0`.

Docker Desktop's own network is not an escape hatch either. The container's
address `172.17.0.2` is not routable from the host — `route -n get 172.17.0.2`
falls through to the default gateway and `nc -z -w 3 172.17.0.2 443` fails.

**Status: ③ and ④ are DEFERRED.** They need the server on a *different host*.
Nothing on this machine can substitute. When a second machine or VM is
available, one command reproduces the oracle there:

```sh
docker run -d --name sstp-oracle --cap-add NET_ADMIN -p 443:443 \
  softethervpn/vpnserver@sha256:b4967bb258bb038d0bc21deed5fc115382221828ee8bec88bc9939adc936c9ae
```

then point this repo's scripts at it with `SSTP_ORACLE_PORT=443` and run the
probe against that host's address. Fault injections ①②⑤ (relay TCP RST, TLS
blackhole, server-side session restart) do **not** need this and can proceed
against the local container now.

## Other limits worth knowing

- **Port 8443, not 443.** `sudo` is unavailable on this machine, so the host
  cannot bind 443. SoftEther still binds 443 *inside* the container, so the wire
  protocol is unchanged — only the host-side port differs. Anything that
  hard-codes 443 needs a parameter.
- **Every client looks like `192.168.65.1`.** Docker Desktop's port forwarder
  replaces the source address, so the server cannot distinguish loopback from
  LAN clients, and per-client-IP server behaviour cannot be tested here.
- **`vpncmd` hangs on a wrong password.** It prints `Password:` and blocks
  *even with stdin redirected from `/dev/null`* — it re-prompts rather than
  honouring EOF. `env.sh` bounds every call with the container's BusyBox
  `timeout` (macOS has no coreutils `timeout`). Do not remove that wrapper.
- **`--purge` discards the server log**, which is the server-side evidence half.
  That is why it is not the default.

## Assumption on the record: I7

**I7 (the production server's version and edition) is unanswered.** This oracle
is SoftEther **5.02 Developer Edition**, chosen because it is what the official
image ships and it is Apache-2.0. The production server may be:

- **4.x Stable** — different codebase, GPLv2, and the branch where SSTP is
  configured by the now-removed `SstpEnable` command;
- **5.x at a different commit**;
- a **different edition** with different protocol defaults.

Both this oracle and production are SoftEther, so per **N10 they are one witness,
not two**: behaviour SoftEther ignores (Crypto Binding, per C4) could still be
rejected by Windows RRAS. Green here plus green in production does not
demonstrate MS-SSTP conformance. RRAS interop stays out of MVP scope.

If I7 comes back as 4.x, re-evaluate this container. `cmake` and `libsodium` are
installed, so tier 2 (source build) is open; note that 4.x is GPLv2, which pulls
its source tree under the D11 "GPL stays outside the repo" rule.
