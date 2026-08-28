# A6 answered — SoftEther's PPP module and LCP Echo

Read 2026-08-29 from
`/PATH/TO/sstp-reference-trees/softether-5x`
at commit **`84069c1238bcd53822a930a292560f58266958e6`**, which is the same
commit as the running local oracle (`docs/local-server.md`). All line numbers
below are `src/Cedar/Proto_PPP.c` and `src/Cedar/Proto_PPP.h` at that commit.

Three reviewers flagged **A6** as the plan's most load-bearing unverified
assumption, because **D10** promoted LCP Echo to the *primary* liveness oracle
on the strength of it. This is the source reading that settles it.

---

## The question

> Does SoftEther's PPP module answer an LCP Echo-Request with an Echo-Reply?

## The answer: yes — and the picture is *better* than the plan assumed

Two independent findings, both verified in source:

1. **The server answers client Echo-Requests.** `PPPThread`, `Proto_PPP.c:90-108`.
2. **The server also emits its own Echo-Requests on a genuine independent
   timer** — every 4792 ms, from its own thread, whether or not the client sends
   anything. `PPPSendEchoRequest` (`Proto_PPP.c:758-795`), driven from
   `PPPThread`'s timed wait (`Proto_PPP.c:474-488`).

Finding 2 is the surprise. **N11** established — correctly, for the SSTP layer —
that SoftEther has no timer slot and its loop only turns when the client sends,
making the SSTP-layer echo *solicited* and therefore no independent witness of
peer health. **That reasoning does not carry to the PPP layer.** The PPP module
is a separate OS thread with its own bounded wait, so its echo is genuinely
unsolicited.

So D10's premise holds twice over: the client gets both a real request/response
oracle *and* unsolicited peer-originated traffic to measure freshness against.

---

## Evidence

### 1. The reply path — `PPPThread`, `Proto_PPP.c:90-108`

`PPPThread` is declared at `Proto_PPP.c:25`; the echo handling is inside its main
dataloop (`while (true)` at line 72).

```c
if (p->CurrentPacket->Lcp->Code == PPP_LCP_CODE_ECHO_REQUEST && PPP_STATUS_IS_UNAVAILABLE(p->PPPStatus) == false)
{
    // Immediately return the echo response to the echo request
    PPP_PACKET *pp2 = ZeroMalloc(sizeof(PPP_PACKET));

    pp2->IsControl = true;
    pp2->Protocol = PPP_PROTOCOL_LCP;
    pp2->Lcp = NewPPPLCP(PPP_LCP_CODE_ECHO_RESPONSE, p->CurrentPacket->Lcp->Id);
    pp2->Lcp->Data = Clone(p->CurrentPacket->Lcp->Data, p->CurrentPacket->Lcp->DataSize);
    pp2->Lcp->DataSize = p->CurrentPacket->Lcp->DataSize;

    if (PPPSendPacketAndFree(p, pp2) == false)
    {
        PPPSetStatus(p, PPP_STATUS_FAIL);
        WHERE;
    }

    receivedPacketProcessed = true;
}
```

Codes are `PPP_LCP_CODE_ECHO_REQUEST 9` / `PPP_LCP_CODE_ECHO_RESPONSE 10`
(`Proto_PPP.h:74-75`) — RFC 1661 values.

Three properties that matter to the client:

- **The reply is immediate and unconditional** within the state gate below — no
  rate limit, no "only after IPCP", no magic-number check.
- **`Id` is echoed back** (line 97), so replies can be correlated with requests.
- **`Data` is cloned verbatim** (lines 98-99). This is the trap — see below.

An Echo-Response *received* by the server is accepted and ignored
(`Proto_PPP.c:109-113`), as are LCP `DROP` (114-118) and `IDENTIFICATION`
(119-124).

### 2. When the reply path is switched off

Gate: `PPP_STATUS_IS_UNAVAILABLE(p->PPPStatus) == false`, expanded at
`Proto_PPP.h:37`:

```c
#define PPP_STATUS_IS_UNAVAILABLE(c) ((c) == PPP_STATUS_FAIL || (c) == PPP_STATUS_AUTH_FAIL || (c) == PPP_STATUS_CLOSING || (c) == PPP_STATUS_CLOSING_WAIT || (c) == PPP_STATUS_CLOSED)
```

So the server replies in `CONNECTED (0x1)`, `BEFORE_AUTH (0x10)`,
`AUTHENTICATING (0x11)`, `AUTH_SUCCESS (0x19)` and `NETWORK_LAYER (0x20)`
(`Proto_PPP.h:132-141`), and stops replying once the session is failing or
closing.

**Note it replies from `BEFORE_AUTH` onward — before authentication and before
IPCP.** W1-5c gates Echo on LCP reaching `opened`, which is stricter than the
server requires. That is a fine choice, just not a forced one.

### 3. The independent timer — `Proto_PPP.c:474-488`

```c
if (PPP_STATUS_IS_UNAVAILABLE(p->PPPStatus) == false || p->PPPStatus == PPP_STATUS_CLOSING_WAIT)
{
    PPPProcessRetransmissions(p);
    PPPSendEchoRequest(p);
}

tubes[0] = p->TubeRecv;

if (p->PPPStatus == PPP_STATUS_NETWORK_LAYER && p->Ipc != NULL && IsIPCConnected(p->Ipc))
{
    r = GetNextIntervalForInterrupt(p->Ipc->Interrupt);
    tubes[1] = p->Ipc->Sock->RecvTube;
    WaitForTubes(tubes, 2, MIN(r, PPP_PACKET_RESEND_INTERVAL));
}
else
{
    WaitForTubes(tubes, 1, 300); // Increasing timeout to make the ticks a bit slower
}
```

**`WaitForTubes` has a finite timeout in both branches** — `MIN(r, 3000)` ms once
the network layer is up, a flat `300` ms before that. The loop therefore turns on
its own, with no client traffic required, and calls `PPPSendEchoRequest` on every
pass.

This is a real thread, not a callback:

- `Proto_PPP.c:644` — `t = NewThread(PPPThread, p);`
- `Proto_SSTP.h:117` — `THREAD *PPPThread;  // PPP module thread`
- `Proto_SSTP.c:286-289` — the SSTP session creates the PPP session (and thread)

### 4. What the server's own Echo-Request contains — `Proto_PPP.c:758-795`

```c
UINT64 now = Tick64();
if (p->NextEchoSendTime == 0 || now >= p->NextEchoSendTime)
{
    PPP_PACKET *pp;
    char echo_data[] = "\0\0\0\0Aho Baka Manuke";

    p->NextEchoSendTime = now + (UINT64)PPP_ECHO_SEND_INTERVAL;
    ...
    pp->Lcp = NewPPPLCP(PPP_LCP_CODE_ECHO_REQUEST, 0);

    pp->Lcp->Data = Clone(echo_data, sizeof(echo_data));
    pp->Lcp->DataSize = sizeof(echo_data);
```

- `PPP_ECHO_SEND_INTERVAL 4792` ms (`Proto_PPP.h:45`).
- **Magic-Number is `0x00000000`** — the four leading NULs — followed by ASCII
  filler. 20 bytes total (4 + 15 + the terminating NUL, via `sizeof`).
- **`Id` is always `0`** (line 781), so the server's requests are not uniquely
  identified. A client keyed on `Id` will see every server Echo-Request as
  `Id = 0`; do not use `Id` to deduplicate them.

### 5. `NewPPPLCP` adds nothing — `Proto_PPP.c`

```c
PPP_LCP *NewPPPLCP(UCHAR code, UCHAR id)
{
    PPP_LCP *c = ZeroMalloc(sizeof(PPP_LCP));
    c->Code = code;
    c->Id = id;
    c->OptionList = NewListFast(NULL);
    return c;
}
```

Zeroed, then only `Code`/`Id`/`OptionList` set. `Data` stays `NULL` until
assigned, which confirms the Echo-Response payload is *exactly* the client's own
request payload and nothing else.

### 6. The 20-second data timeout genuinely runs — `Proto_PPP.c:506`

```c
// Time-out inspection
if ((p->LastRecvTime + (UINT64)p->DataTimeout) <= now)
{
    // Communication time-out occurs
    PPPLog(p, "LP_DATA_TIMEOUT");
    break;
}
```

`p->DataTimeout = PPP_DATA_TIMEOUT` (`Proto_PPP.c:606`), which is `20 * 1000` ms
(`Proto_PPP.h:46`). `LastRecvTime` is refreshed on any successfully parsed
inbound packet (`Proto_PPP.c:2652`; malformed packets `goto LABEL_LOOP` without
refreshing) and initialised at `Proto_PPP.c:67`.

Because this check sits in the same self-timed loop, **the PPP-layer 20 s
timeout is enforced on a clock that actually ticks** — unlike the SSTP-layer
timer of N3/N11. The client must send *something* every 20 s or the server tears
the session down and logs `LP_DATA_TIMEOUT`. Client-driven LCP Echo at 8-10 s
satisfies this with margin.

---

## Consequences for the plan

### A6 resolves to **yes**. §7's fallback wording is not needed.

The plan reserved language for A6 being false ("liveness only proves our own
writer and the TLS path are alive"). Delete that contingency: at the PPP layer
there is a genuine two-way oracle *and* unsolicited peer traffic.

### ★ A collision between W1-5b and W1-5c that nobody flagged

The server's Echo-Response **clones the client's `Data` verbatim**, so the reply
carries **the client's own Magic-Number**, not the server's. RFC 1661 §5.8 has
the replier insert *its own* Magic-Number, so this is a deviation — and it breaks
two plausible client implementations:

1. **A client that validates "the Echo-Reply must carry the peer's
   Magic-Number" rejects every reply**, concludes two consecutive misses, and
   declares a healthy peer dead. The primary liveness oracle inverts.
2. **Worse — RFC 1661 loopback detection.** W1-5b implements "magic loopback
   detection → abort": seeing your own Magic-Number come back means the link is
   looped. Against SoftEther, **every single Echo-Reply contains the client's own
   Magic-Number.** A naive implementation aborts the session on the first
   successful liveness check — and it would abort *faster* the healthier the link
   is.

**Required:** W1-5b's loopback detection must **exclude LCP Echo-Response
packets** from the "own magic seen" rule, and W1-5c must **not** require the
peer's magic in a reply. Both need a fixture built from this behaviour
(reply payload == request payload, including our magic). This is a concrete,
reachable bug, not a theoretical one — recommend a red test first.

### Smaller consequences

- **Correlate replies by `Id`, not by payload.** The server preserves the
  client's `Id`, which is the reliable handle.
- **Do not key server-originated Echo-Requests by `Id`** — always `0`.
- **Expect Magic-Number `0` in server Echo-Requests.** A client that requires a
  negotiated non-zero magic in an inbound Echo-Request will reject them.
- **Reply the payload verbatim.** The plan already has the client answering
  inbound Echo-Requests; mirroring `Data` (as the server does) is the safe
  convention, and it round-trips the server's ASCII filler.
- **W2-4 arithmetic checks out.** 4792 ms over 120 s idle ≈ 25 unsolicited
  server Echo-Requests, so a client sending at 8-10 s and answering everything it
  receives clears "≥12 LCP Echo exchanges" with room to spare.
- **W1-5c's `opened` gate is stricter than needed** — the server replies from
  `BEFORE_AUTH`. Keep the gate if it simplifies the state machine, but know it is
  a choice.
- **N10 still applies.** This is SoftEther's behaviour. Windows RRAS may differ,
  and RRAS interop is out of MVP scope.

## Still to measure at runtime

Source reading establishes intent; it does not prove wire behaviour. W2-4 remains
the empirical check — in particular:

1. that Echo-Replies actually arrive over the SSTP/TLS transport with the
   payload this document predicts (the round-trip through `Proto_SSTP.c` framing
   is not covered by the reading above), and
2. that unsolicited server Echo-Requests really do arrive during a *fully idle*
   tunnel at roughly 4.8 s spacing.

D10's learned fail-open should stay in place until (2) is observed against the
live server (**W5-2**), because production may be 4.x (**I7**), where none of the
line numbers above apply.
