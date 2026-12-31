# StoaChain-specific documentation

> **Current release: [`v3.3.0-stoa.1`](RELEASE-v3.3.0-stoa.1.md)** (block 877,800). Older notes below describe earlier releases; where they differ about when a fix became active, the v3.3.0 notes are right.

Everything in this directory is StoaChain's own. The parent `docs/` directory holds
upstream Kadena documentation — keeping ours here means upstream cherry-picks and
merges never touch these files.

## Contents

| File | What it is |
|---|---|
| [`chainweb-3.2-audit.md`](chainweb-3.2-audit.md) | Full technical audit of chainweb 3.2 / 3.2.1, every headline claim verified against source |
| [`chainweb-3.2-backport-plan.md`](chainweb-3.2-backport-plan.md) | Wave-by-wave cherry-pick plan with measured (not estimated) conflict status per commit |
| [`miner-fork-voting.md`](miner-fork-voting.md) | How miner fork voting actually works, and what it takes to adopt it for StoaChain |
| [`upgrade-fix-log.md`](upgrade-fix-log.md) | **Running record of every change applied on `upgrade/chainweb-3.2.1`** — one entry per commit, with rationale and revert consequences |
| [`container-build-plan.md`](container-build-plan.md) | Ordered task list for building and shipping the fixed container, including the test gates |
| [`CONTAINER-README.md`](CONTAINER-README.md) | **Package README for `ghcr.io/stoachain/stoa-node`** — what the container fixes, the 516,500 activation, how to verify and upgrade |
| [`RELEASE-v3.2.1-stoa.1.md`](RELEASE-v3.2.1-stoa.1.md) | ⛔ **Superseded release notes** (kept for the verification record) — what ships, the 516,500 activation, how to verify a node is really upgraded, and the full verification record |

## Status as of 2026-08-26 — `v3.2.1-stoa.2` SHIPPED

The container is published and `:latest` points at it:

```
ghcr.io/stoachain/stoa-node:v3.2.1-stoa.2
ghcr.io/stoachain/stoa-node:latest        (same digest)
```

**Superseded.** This describes v3.2.1-stoa.2 (block 516,500: H-1, H-2, H-4). The current release is v3.3.0-stoa.1 (block 877,800), which also switches on the SC-1 and SC-2 fixes; see [`RELEASE-v3.3.0-stoa.1.md`](RELEASE-v3.3.0-stoa.1.md). Issues C-1, H-3 and M-1 are live as soon as the container
starts. See [`CONTAINER-README.md`](CONTAINER-README.md) for the operator view.

**StoaChain was exposed to 8 of the 14 catalogued issues**, including two that
permit outright theft:

- **SC-1 Identity forgery via the `addr` field** — a WebAuthn signer with a forged `addr` impersonates any ED25519 keyset holder. Complete authentication bypass. (fix in force from block 877,800)
- **SC-2 Capability theft via `compose-capability`** — any module can acquire another module's capabilities. (fix in force from block 877,800)

On **H-1** and **H-2** (unmetered signature size and verification CPU) our exposure was *worse*
than Kadena mainnet's, because our block gas limit is roughly 13× theirs (2,000,000 vs 150,000).

### Merge to `main` — deliberately deferred

`main` still holds the pre-upgrade (2.32.0) tree. The merge is **deferred until
after block 516,500 has passed in production and the fork is confirmed healthy**,
decided 2026-08-24, unchanged by the 2026-08-26 hotfix.

The reasoning: leaving `main` untouched keeps a clean, known-good rollback point
for as long as a rollback is still possible. Rollback stops being possible once
516,500 passes, which is exactly when the merge becomes safe to do.

Two consequences to be aware of in the meantime:

1. Anyone cloning `main` builds a node that will stall at 516,500.
2. The GHCR package page renders the README from the **default branch**, so it
   shows the upstream Kadena README rather than [`CONTAINER-README.md`](CONTAINER-README.md).
   The Release page carries the correct documentation.

## Plan

Work happened on a dedicated branch off `main`, never on `main` directly:
**`upgrade/chainweb-3.2.1`**.

Built against **chainweb 3.2.1** (`d89bb530`) and **Pact 5.4.1**
(`StoaChain/pact-5` tag `72f42760`).

### Release sequencing — decided 2026-08-23

**One release, not two.** An interim security-only container carrying just waves 0–3 was
considered and **rejected**: everything ships together, fully tested.

| Release | Contents | Status |
|---|---|---|
| **`v3.2.1-stoa.1`** | Waves 0–6 — closes issues **SC-1, SC-2, C-1, H-1, H-2, H-3, H-4, M-1**, activation at 525,000 | ⛔ **superseded, never deployed** |
| **`v3.2.1-stoa.2`** | Identical tree, activation moved to **516,500**. It did not close SC-2; v3.3.0-stoa.1 did. | ✅ **published 2026-08-26** |
| **`v3.2.1-stoa.3`** | Minimum gas price floor ("Yin engine": 10,000 ANU at genesis, +1 ANU / 3 h, cap 1,000,000 ANU) | live from block 600,000 |

The gas floor is deliberately a **separate release**. Its formula already exists in
`pact/stoa-coin/new-coin.pact` (`UC_MinimumGasPriceANU`) but is currently dead code —
nothing calls it, and chainweb's only floor is the per-node, mempool-only
`_configMinGasPrice = 1e-8`. Making it consensus-enforced needs a `_versionMinGasPrice`
rule checked in `validateParsedChainwebTx`. **No Pact fork is required** — gas price is
transaction metadata validated by chainweb, not by the Pact interpreter.

### What shipped in `v3.2.1-stoa.2`

| | Work | Closes |
|---|---|---|
| ✅ | Waves 0–3 — deps, cut-queue, mempool | C-1, H-3, M-1 |
| ✅ | Wave 4 — ForkNumber machinery | enables 5 & 6 |
| ✅ | Wave 5 — gas model | **H-1, H-2, H-4** |
| ⚠ | Wave 6 — Pact 5.4.1 activation | SC-1, SC-2: added, NOT switched on until v3.3.0-stoa.1 (block 877,800) |
| ✅ | `Stoa.hs` — `Chainweb32` set explicitly above the wildcard | — |
| ✅ | Version strings → `3.2.1` | — |
| ✅ | Activation height chosen: **516,500, all chains** | — |
| ✅ | CRLF fix via `.gitattributes` — also caught a shipping-blocker in `miner_rewards.csv` | — |
| ✅ | Container provenance via OCI labels | — |
| ✅ | Image HEALTHCHECK made functional | — |
| ✅ | Replay against a copy of the live database — 508,079 blocks, all 10 chains hash-exact | gate |
| ✅ | Node driven *through* the activation height — all 10 chains, zero errors | gate |
| ✅ | Gas model measured at the boundary: 87→109 / 88→132 | gate |
| ✅ | `docker build` → GHCR, `:latest` moved | release |

The disclosed exploits being *rejected* was not demonstrated, and the SC-1 and SC-2 fixes turned out not to be in force. See v3.3.0-stoa.1.

## Upgrading the live network without breaking it

Established by audit, all verified against source:

- **Block header format is unchanged** — the `FeatureFlags` → `ForkState` rename happened *at our base*; Merkle tag `0x0006` and header size are identical.
- **RocksDB schema is unchanged** — the `libs/chainweb-storage/` diff is 2 lines, both dependency renames. There is no DB version stamp anywhere, so nothing can refuse an old database.
- **Pact SQLite schema is unchanged** — no `CREATE TABLE` / `PRAGMA` / `user_version` in the diff.
- **No genesis payload changed** ⇒ no genesis hash can move.
- **merkle-log's `src/` is byte-identical** to 0.2.0 ⇒ block hashes cannot move.

⇒ **No resync. No chain restart. A binary swap.** But note three constraints:

1. **A rolling upgrade is fine — provided we do not cherry-pick `ade03946b`.** Our tree has `minAcceptedVersion = NodeVersion [1,2]` (`NodeVersion.hs:88`), so new and old Stoa nodes peer normally and the fleet can be updated node by node. The community version raises this to `>= [3,0]` with a hardcoded Kadena fork date, which *would* force a synchronised restart — another reason that commit stays on the do-not-take list. What still requires coordination is the **activation point**: every node must be on the new image before the fork height lands, or the stragglers stall.
2. **Never activate the Pact fixes at genesis.** `ForkAtGenesis` is `minBound`, so `chainweb32` would read as always-true and apply the fixed semantics to our whole history — diverging replay if any historical transaction used the buggy paths. Gate at a **future block height** (or a fork number, if adopting voting).
3. **Run the replay gate before production.** Boot the new binary against a *copy* of the live database with `--prune-chain-database=full`, then wipe only the Pact SQLite and let it replay from RocksDB. That is the one test that proves gas and Pact determinism against our real history.

Rollback is clean: because no on-disk format changes, the old binary reads the new database.

## Dependency sourcing

Chainweb pins its dependencies as `source-repository-package` entries — git URL plus commit
SHA, fetched at build time. There is no vendoring and no registry.

The `pact-5-special-fix` episode is a live demonstration of the risk: for about a day, the
repository chainweb 3.2 pinned returned **404** to everyone outside the org, which made the
release unbuildable from source. Upstream repositories can be renamed, made private, or
deleted, and our builds break when that happens.

**Recommendation:** keep StoaChain-owned forks of at least `pact-5`, `pact` and `merkle-log`
under the `StoaChain` org, and point `cabal.project` at those. GitHub forks (rather than bare
mirrors) preserve the upstream link, so pulling future fixes stays a normal fetch-and-merge.
Keep the upstream repository *names* so `cabal.project` stays readable.

## Two standing corrections

1. **`CLAUDE.md` is wrong about TLS.** It claims `_disablePeerValidation = True` "allows
   self-signed certificates between peers." It does not — that flag only skips
   `validateP2pConfiguration` and permits reserved/RFC1918 peer addresses. It has nothing to
   do with certificate validation.

2. **Our base is not 2.32.** StoaChain's real upstream base is `4aedec3bb` ("Forks done
   right"), an **ancestor of 3.2** contained in tags 3.1 and 3.2 — despite `chainweb.cabal`
   reading `version: 2.32.0`. That is why upstream commits can be `git cherry-pick`ed directly.
