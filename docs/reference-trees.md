# W0-7 — reference implementation trees

Recorded 2026-08-29. Governed by decision **D11**: only the MIT tree lives in
this repository; GPL trees stay outside it, with their paths and pinned
revisions recorded here.

## Inventory


> **パスの表記について**: 参照ツリーはリポジトリの外に置く。既定の場所は
> **リポジトリの隣の `sstp-reference-trees/`** で、`SSTP_REFERENCE_TREES` 環境変数で
> 上書きできる（`Tests/SSTPCoreTests/PPP/IPCPTests.swift` の
> `referenceTreesRoot` が唯一の解決点）。
> 以前ここには開発機の絶対パスが直接書かれていたが、コミットするとユーザー名と
> ディレクトリ構成が履歴に残るので、`$SSTP_REFERENCE_TREES` 表記に統一した。

| Tree | Licence | Location | Pinned revision |
|---|---|---|---|
| `kittoku/Open-SSTP-Client` | **MIT** | **in repo**: `third_party/open-sstp-client/` | `5f97511c3afff7dcf76b763882e0e29207ad1a36` |
| `SoftEtherVPN/SoftEtherVPN` (5.x) | **Apache-2.0** | outside repo: `$SSTP_REFERENCE_TREES/softether-5x/` | `84069c1238bcd53822a930a292560f58266958e6` |
| `sstp-client 1.0.20` | **GPL-2.0** | outside repo: `$SSTP_REFERENCE_TREES/sstp-client-1.0.20/` | no VCS — see digest below |

The two out-of-repo trees share the parent directory
`$SSTP_REFERENCE_TREES/`,
which is deliberately a **sibling of the repo, not inside it**, so no build,
packaging or `swift test` glob can pick them up by accident.

## Open-SSTP-Client (MIT, in repo)

- Upstream: `https://github.com/kittoku/Open-SSTP-Client`
- Commit: `5f97511c3afff7dcf76b763882e0e29207ad1a36` (2026-08-15, `RLS: 1.10.3`)
- Recorded in `third_party/open-sstp-client/PINNED_COMMIT` as 40 hex characters.
- Licence file retained at `third_party/open-sstp-client/LICENSE`
  (MIT, "Copyright (c) 2019 KOBAYASHI Ittoku"). W0-6's acknowledgements screen
  must render that copyright line.

**Vendored, not submoduled.** The clone's `.git` directory was removed after the
SHA was recorded. This is not cosmetic: a nested `.git` makes git treat the
subtree as an unregistered gitlink, so `third_party/open-sstp-client` would not
actually be *in* the repository — which is exactly what W0-7's DoD requires it to
be. Re-pinning means re-cloning at the new SHA and rewriting `PINNED_COMMIT`.

## SoftEther 5.x (Apache-2.0, outside repo)

- Upstream: `https://github.com/SoftEtherVPN/SoftEtherVPN`
- Commit: `84069c1238bcd53822a930a292560f58266958e6` (2026-08-22, `master`)
- `git describe`: `5.2.5188-139-g84069c12`
- Cloned with `--recursive` (submodules `oqs-provider`, `libhamcore`)

Files that W1-4 … W1-9 and `docs/softether-ppp-liveness.md` cite:
`src/Cedar/Proto_PPP.c`, `src/Cedar/Proto_PPP.h`, `src/Cedar/Proto_SSTP.c`,
`src/Cedar/Proto_SSTP.h`, `src/Cedar/Proto_IPC.c`.

### This commit is the local oracle

`84069c12…` is also the `org.opencontainers.image.revision` of the pinned
`softethervpn/vpnserver` image the W0-1 container runs. **Every `Proto_*.c` line
number cited in this repo refers to code that is actually executing in the local
oracle.** Preserving that is a maintenance obligation: re-pin the image and the
checkout together, or the citations quietly stop meaning anything.

### Licence note

5.x is **Apache-2.0**, so D11's "GPL stays outside the repo" rule does not
strictly compel this tree's location. It is kept outside anyway because D11 also
says the in-repo `third_party/` is **MIT-only**, and because **I7** may yet reveal
production is SoftEther **4.x**, which *is* GPLv2 — in which case the 4.x
checkout must live here and nowhere else. Keeping both editions in the same
out-of-repo place avoids a later scramble.

## sstp-client 1.0.20 (GPL-2.0, outside repo)

- Source: Homebrew tarball obtained during Phase 0; copied out of the session
  scratchpad to the durable path above so it survives scratchpad cleanup.
- Licence: GPL-2.0 (`COPYING`, "GNU GENERAL PUBLIC LICENSE Version 2, June 1991")
- **No commit SHA exists** — this is a release tarball, not a checkout. The
  honest equivalent of a pinned revision is a content digest:

  ```
  b28df8f0ede7657835188d737e5801da9bdf087055928a544e77fe9980049b2d
  ```

  reproduced with:

  ```sh
  find $SSTP_REFERENCE_TREES/sstp-client-1.0.20 \
    -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256
  ```

Files cited by the plan, all confirmed present: `src/sstp-fcs.c`,
`src/sstp-chap.c`, `src/sstp-cmac.c`, `src/sstp-packet.h`, `src/sstp-http.c`.

Spot-checked that the tree matches what W1-4 expects — `src/sstp-fcs.c:205-210`:

```c
    unsigned char byte[] =
    {
        0xff, 0x03, 0xc0, 0x21, 0x01, 0x01, 0x00, 0x18, 0x01, 0x04,
        0x05, 0x78, 0x02, 0x06, 0x00, 0x00, 0x00, 0x00, 0x05, 0x06,
        0x37, 0x67, 0x24, 0xc2, 0x07, 0x02, 0x08, 0x02
    };
```

`ff 03` (PPP address/control) + `c0 21` (LCP) + ConfReq, and `01 04 05 78` is
MRU = `0x0578` = 1400, as the plan's DoD states.

## Rules

1. **No GPL-licensed source file is copied into this repository** — not into
   `Sources/`, not into `Tests/`, not into `third_party/`. Reference trees are
   read, never vendored. GPL-derived *numeric test vectors* are governed
   separately by W0-6 and open input **I8**; see `docs/fixture-provenance.md`.
2. **Cite, do not paste.** Reference a fact as `Proto_PPP.c:90-108` at the pinned
   SHA rather than copying the implementation.
3. **Re-pinning is a change.** Updating a SHA changes every line-number citation
   in `docs/` and in fixture headers. Update this file, the fixture headers, and
   the W0-1 image digest in the same change set.
4. **Paths here are machine-local.** These trees are not in the repo and will not
   exist on a fresh checkout. Anything automated must degrade with a clear
   message rather than silently pass when a tree is absent — an absent tree must
   not read as "nothing to check".
