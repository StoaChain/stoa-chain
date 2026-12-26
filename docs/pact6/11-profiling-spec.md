# 11 — Q1 profiling spec: where does a Stoa block's time actually go?

Status: **runnable spec, not yet executed.** Track 1, wave 1.
Written 2026-12-26 by `track1-profiling-spec`.

This is the measurement plan for **Q1** (`00-PROGRAM.md` §7, Track 1): of the
wall-clock time to process one real Stoa block, what fraction is spent *inside
the Pact evaluator* versus everything else — consensus/cut handling, RocksDB +
SQLite I/O, P2P, SPV, serialisation.

Q1 gates the engine-speed track (Pact 6 motivation 4). If the evaluator is a
small slice of block time, a faster evaluator buys proportionally little, and
the lever is elsewhere (gas re-denomination — `07`; persistence / F-12 — §5 of
`00-PROGRAM.md`). This doc says exactly how to get the number, where the probes
go, and what each outcome means for the plan.

**This doc contains no code changes and must not be executed against Homunculus.**
Run it later, under supervision, on AncientIntel, over a *copied* DB snapshot
(§8).

---

## 1. The pipeline being measured

The block-validation path (the path a syncing node and a replay both take):

```
PactService.serviceRequests                 (service loop, one block = one ValidateBlockMsg)
  └─ trace' "…execValidateBlock"            PactService.hs:355   ← TOTAL block wall-time (already traced)
       └─ execValidateBlock                 PactService.hs:1003
            └─ Checkpointer.restoreAndSave   PactService.hs:1087
                 └─ Internal.restoreAndSave  Checkpointer/Internal.hs:271
                      ├─ beginSavepoint      Internal.hs:274     ← SQLite: savepoint
                      ├─ rewindDbTo          Internal.hs:279     ← SQLite: rewind (no-op at tip)
                      ├─ runBlock → execExistingBlock  Internal.hs:362 / ExecBlock.hs:605
                      │     ├─ pact5TransactionsFromPayload  ExecBlock.hs:614  ← DESERIALISE (wire→Command)
                      │     ├─ validateParsedChainwebTx loop ExecBlock.hs:625  ← VALIDATE (sigs/hash/chain/time/gasprice + 1 DB read)
                      │     ├─ runCoinbase                   ExecBlock.hs:638  ← evaluator + DB
                      │     ├─ applyPactCmd loop             ExecBlock.hs:649  ← the per-tx hot loop
                      │     │    └─ trace' "applyCmd"        ExecBlock.hs:416  ← per-tx wall-time (already traced)
                      │     │         └─ doPact5DbTransaction ExecBlock.hs:417  ← opens the PactDb (DB callbacks live here)
                      │     │              └─ applyCmd        TransactionExec.hs:332
                      │     │                   ├─ buyGas      TransactionExec.hs:389  → evalExecTerm :821  (evaluator + DB)
                      │     │                   ├─ runPayload  TransactionExec.hs:380  → evalExec :652 / evalContinuation :667  (THE evaluator)
                      │     │                   └─ redeemGas   TransactionExec.hs:408/432 → evalExecTerm :897  (evaluator + DB)
                      │     └─ validateHashes                 ExecBlock.hs:660  ← SERIALISE outputs + hash compare
                      └─ commitBlockStateToDatabase           Internal.hs:374 / ChainwebPactDb.hs:708  ← SQLite: WRITE flush
```

**The decisive subtlety.** `evalExec`/`evalContinuation` (TransactionExec.hs:652/667)
are handed `db` (a `PactDb`) and call *back into it* during evaluation — every
module load, keyset read, row read/write is a callback. So evaluator wall-time
and DB I/O are **interleaved**, not sequential. Bracketing `evalExec` alone
measures evaluator-plus-its-DB-callbacks, not the evaluator. Every callback
funnels through one function — `runOnBlockGassed` (ChainwebPactDb.hs:304) — which
is therefore the single place to meter all in-evaluation DB time and subtract it.

**Where writes really hit disk.** `doWriteRow` (ChainwebPactDb.hs:555) writes to
an *in-memory* pending store; the actual SQLite `INSERT OR REPLACE` happens only
at `commitBlockStateToDatabase` (ChainwebPactDb.hs:708, the `execMulti` at :760),
*after* `execExistingBlock` returns. So "SQLite write I/O" is a block-commit
cost, outside every per-tx `applyCmd` trace. Reads, by contrast, hit SQLite
inline inside `doReadRow` (ChainwebPactDb.hs:349; the `qry` SELECT via
`lookupInDb`, ~:412) — but only on a miss against the in-memory store (:356),
and a read also *decodes* the row (Serialise.hs) which is itself a
Pact-6-relevant cost (§5 / F-12), landing in the DB-callback bucket.

### 1.1 Bucket taxonomy (what we are attributing time to)

| Bucket | Definition | Primary site(s) |
|---|---|---|
| **EVAL** | pure evaluator CPU: `eval*` wall **minus** DB callbacks fired inside it | TransactionExec.hs:652, :667, :821, :897, :500 |
| **DB-read** | SQLite SELECT + row decode during evaluation | ChainwebPactDb.hs:304 → doReadRow :349 (`lookupInDb`) |
| **DB-write** | SQLite INSERT flush at commit | ChainwebPactDb.hs:708 (`execMulti` :760) |
| **DB-ctl** | savepoint / rewind / history / table-create | Internal.hs:274,:279; ChainwebPactDb doCommit :671 |
| **SERgen** | wire→Command decode (input) | ExecBlock.hs:614 (`pact5TransactionsFromPayload`) |
| **SERval** | output encode + payload-hash compare | ExecBlock.hs:660 (`validateHashes` → `toPayloadWithOutputs`) |
| **VALID** | sig/hash/chain/time/gasprice checks (crypto) + 1 uniqueness DB read | ExecBlock.hs:473 (`validateParsedChainwebTx`) |
| **SPV** | continuation-proof verification (only cont txs) | Pact5.pactSPV, ExecBlock.hs:411 |
| **CONS/P2P** | cut validation, braiding, header checks, networking — *outside PactService* | §6 (separate node vantage) |

EVAL, DB-read, SERgen/SERval, VALID and most DB-write/DB-ctl live under the
single `execValidateBlock` trace — that trace is the tight denominator. CONS/P2P
is not under it and needs the §6 vantage.

---

## 2. What instrumentation already exists (so we add the minimum)

There is **no EKG, no Prometheus, no `System.Metrics`** in the tree (searched).
The node's telemetry is two home-grown systems:

- **`Utils.Logging.Trace`** (`src/Utils/Logging/Trace.hs`). `trace'` (:95) wraps
  an action in `Control.StopWatch.stopWatch` (monotonic `System.Clock`) and emits
  a JSON `Trace {action, param, weight, time_µs}` at `Info`. Routed to the
  `@Trace` telemetry backend (`ChainwebNode.hs:403`, enabled via the telemetry
  log config). Its own header warns it "is not meant to replace a profiling."
- **`Chainweb.Counter`** (`src/Chainweb/Counter.hs`) — event counters
  (e.g. `psTxFailuresCounter`, ExecBlock.hs:405). Count, not time.

Trace points **already in place** we exploit directly:

| Trace `action` | file:line | Gives |
|---|---|---|
| `Chainweb.Pact.PactService.execValidateBlock` | PactService.hs:355 | **total block wall** + total gas (weight) |
| `applyCmd` | ExecBlock.hs:416 | **per-tx wall** (doPact5DbTransaction + evaluator) + gas + ok/fail (param) |
| `…execNewBlock` / `…execContinueBlock` | PactService.hs:342 / :348 | mining-side block build wall (for Q20 contrast) |

Also already emitted as telemetry and worth capturing for cross-checks:
`DbStats`, `DbCacheStats`, `PactQueueStats`, `QueueStats`, `BlockUpdate`
(`ChainwebNode.hs:406-413`).

So **Method A below needs zero code** — only one new probe at the commit call to
close the books. Methods B/C/D add detail.

---

## 3. Methods, tradeoffs, recommendation

**A — existing traces + one commit probe (coarse, zero perturbation).**
Turn on telemetry, replay a window, read `execValidateBlock` and `applyCmd`
times from the JSON log. Add one `trace'` around the `commitBlockStateToDatabase`
call (Internal.hs:374) to get DB-write. Split per block:
`EVAL+DB-read ≈ Σ applyCmd`; `DB-write = commit trace`;
`SERgen+SERval+VALID+DB-ctl = execValidateBlock − Σ applyCmd − commit`.
Tradeoff: cannot separate EVAL from DB-read, nor SER from VALID. But it is
honest (production timing, no profiling skew) and answers the headline question
"is the evaluator even a *plausibly* large slice?" immediately.

**B — surgical monotonic probes (the real answer).** Add ~7 accumulators
(§4) using `System.Clock getTime Monotonic` (already a dep via StopWatch),
each an `IORef Word64` of nanoseconds reset per block and logged with the
block. This is the method that yields the full EVAL / DB-read / DB-write / SER /
VALID breakdown, including the subtract-DB-from-eval step. Tradeoff: touches
hot-path code (must be `-Werror` clean; accumulate with `atomicModifyIORef'` or a
plain `IORef` under the single pact thread), negligible (<1%) overhead if probes
are coarse (per-tx, per-phase — **not** per-gas-op).

**C — GHC cost-centre profiling (independent cross-check).** Build the replay
with `-prof -fprof-late`, run `+RTS -p`. The `.prof` attributes % time to
cost-centres: compare `Pact.Core.Eval*` / `Pact.Core.Builtin*` (EVAL) vs
`Chainweb.Pact5.Backend.ChainwebPactDb` + `direct-sqlite` (DB) vs
`…Serialise` / `toPayloadWithOutputs` (SER). Tradeoff: profiling perturbs timing
(expect ~1.5–2× slowdown and some inlining changes); treat **relative shares** as
indicative and absolute times as unreliable. `-fprof-late` (GHC 9.10) keeps
optimisation, so shares are far more trustworthy than old `-fprof-auto`.

**D — eventlog + user markers (timeline, low overhead).** Build with
`-eventlog`, emit `Debug.Trace.traceEventIO "beg:eval"` / `"end:eval"` at the
§4 boundaries, run `+RTS -l`, analyse the `.eventlog` with `ghc-events` /
`eventlog2html`. Tradeoff: lower overhead than C and shows *when* in the block
each phase runs (useful for Q21 propagation reasoning), but attribution is
coarser than B unless markers are dense.

**Recommendation.** Run **A first** (one afternoon, no rebuild beyond the one
probe) to get the headline fraction and decide whether the engine-speed track is
even in contention. Then **B** for the authoritative breakdown, with **C** as an
independent cross-check on the same replay window. **D** only if Q21
(propagation/timeline) needs it. All four run over the same copied snapshot (§8).

---

## 4. Method B — exact probe placements

Each probe = `t0 <- getTime Monotonic` … `t1 <- getTime Monotonic`,
`atomicModifyIORef' acc (\n -> (n + toNanoSecs (diffTimeSpec t1 t0), ()))`.
Accumulators live in `PactServiceEnv`/`BlockHandlerEnv` (already threaded
everywhere the probes sit), reset at the top of `execExistingBlock`
(ExecBlock.hs:610) and logged as one JSON record at its return (:662), keyed by
block height + hash so each line is one block.

| # | Bucket | Wrap / accumulate at | file:line |
|---|---|---|---|
| P1 | EVAL-wall (user exec) | around `runPayload` call | TransactionExec.hs:380 |
| P2 | EVAL-wall (gas) | around `buyGas` (:389) and `redeemGas` (:408 & :432) | TransactionExec.hs:389,408,432 |
| P3 | EVAL-wall (coinbase) | around `applyCoinbase`'s `evalExecTerm` | TransactionExec.hs:500 |
| P4 | **DB-callback** (subtrahend) | inside `runOnBlockGassed`, around the `modifyMVar` body | ChainwebPactDb.hs:306 |
| P4r | DB-read-only split (optional) | around `lookupInDb` in `doReadRow` | ChainwebPactDb.hs:~412 |
| P5 | DB-write | around `commitBlockStateToDatabase` call | Internal.hs:374 |
| P6 | DB-ctl | around `beginSavepoint`+`rewindDbTo` and `doCommit` | Internal.hs:274,279; ChainwebPactDb.hs:671 |
| P7 | SERgen | around `pact5TransactionsFromPayload` call | ExecBlock.hs:614 |
| P8 | SERval | around `validateHashes` call | ExecBlock.hs:660 |
| P9 | VALID | around the `validateParsedChainwebTx` fold | ExecBlock.hs:625 |

**Attribution math, per block:**

```
T_total      = execValidateBlock trace                       (PactService.hs:355)
T_evalwall   = P1 + P2 + P3                                  (evaluator incl. its DB callbacks)
T_db_in_eval = fraction of P4 that fired inside P1..P3       (see note)
EVAL         = T_evalwall − T_db_in_eval                     ← pure evaluator CPU  ← the Q1 numerator
DB_read      = T_db_in_eval  (≈ P4; optionally P4r = pure SQLite vs decode)
DB_write     = P5
DB_ctl       = P6
SER          = P7 + P8
VALID        = P9   (minus its one uniqueness read if P4 is scoped to exclude it)
RESID        = T_total − (EVAL + DB_read + DB_write + DB_ctl + SER + VALID)
```

Note on `T_db_in_eval`: simplest correct implementation is to make P4 a
*nested-aware* accumulator keyed by a thread-local "current phase" set by P1–P3;
i.e. P4 adds into `db_in_eval` when the current phase is EVAL, else into a
generic `db_other`. Since all callbacks and all `eval*` calls run on the single
pact-service thread (serviceRequests is sequential), a plain `IORef` phase flag
is race-free. This avoids trying to subtract two independently-measured totals.

---

## 5. Build flags (on AncientIntel — the only toolchain box)

GHC 9.10.1 / Cabal 3.14.1.1. `cabal.project` already sets `debug-info: 2` and
`package chainweb { benchmarks: True }`. The node already links `-threaded
-rtsopts -with-rtsopts=-N -H1G -A64M` (node/chainweb-node.cabal:86-88).

**Method A / B (production-timing build — no profiling skew):**
```bash
cabal build chainweb-node            # plus the A/B probe diffs applied locally, NOT committed
cabal list-bin chainweb-node
```

**Method C (cost-centre profiling):** add to a local `cabal.project.local`
(do not commit):
```
profiling: True
profiling-detail: late-toplevel      -- i.e. -fprof-late; keeps optimisation
package pact-tng
  profiling-detail: late-toplevel     -- so Pact.Core.Eval* cost-centres appear
package pact
  profiling-detail: late-toplevel
```
```bash
cabal build --enable-profiling chainweb-node
```
Run adds `+RTS -p -RTS` (cost-centre `.prof`) or `-pj` (JSON for tooling).

**Method D (eventlog):** `cabal.project.local`:
```
package chainweb-node
  ghc-options: -eventlog
```
Run adds `+RTS -l -RTS`; markers via `Debug.Trace.traceEventIO`.

---

## 6. Run flags & workload

### 6.1 Primary — instrumented read-only replay over a copied snapshot

`--read-only-replay` drives real historical Stoa blocks through the exact
`execExistingBlock` path (Chainweb.hs:514-532 → `_pactReadOnlyReplay` →
`execReadOnlyReplay` → `play` → `Checkpointer.readFrom` → `execExistingBlock`),
then the process **exits without starting P2P or mining** (`withChainweb`
returns `Replayed`, handled as a no-op at ChainwebNode.hs:336). This is the
representative "real transaction mix" workload: it *is* the chain's own blocks.

Bounds come from the cut-height limits:
`--initial-block-height-limit <LOW>` (lower, Configuration.hs:251) and
`--fast-forward-block-height-limit <HIGH>` (upper, :255); optional
`--sync-pact-chains <cids>` (:578) to restrict chains.

```bash
chainweb-node \
  --chainweb-version stoa \
  --read-only-replay \
  --database-directory /srv/stoa-profile-snapshot \      # a COPY — never Homunculus's dir (§8)
  --initial-block-height-limit <LOW> \
  --fast-forward-block-height-limit <HIGH> \
  --log-level info \
  --disable-pow                                            # inert on replay; harmless (MEMORY)
  +RTS -N -H1G -A64M -RTS \
  > /srv/stoa-profile-snapshot/replay.jsonl 2>&1
# Method C: add +RTS -p ; Method D: add +RTS -l
```

Window selection: pick a contiguous **Pact-5 region** (all of Stoa is Pact 5 —
`00-PROGRAM.md` §2.1, so any height works) that is *representative*, not cherry-
picked: a band of **~2,000 consecutive blocks** off the live tip height (read the
tip from the snapshot's header-dump, not from Homunculus), plus a second band
over a known-busy stretch if one is identifiable, so the mix spans both near-
empty and gas-heavy blocks. Empty blocks are skipped by replay (Chainweb.hs
`isPayloadEmpty`), so the window must contain real transactions to be meaningful.

Caveat to record with the result: `readFrom` is **speculative — it does not
commit**, so the replay path exercises EVAL + DB-read + SER + VALID but **not**
`commitBlockStateToDatabase` (DB-write). To measure DB-write, run the same window
through the **validate+save** path once — either `execValidateBlock` via a
throwaway syncing node (§6.3) or a small harness calling
`Checkpointer.restoreAndSave` — and read probe P5. Report DB-write from that run,
the rest from the replay.

### 6.2 Secondary — criterion microbench (controlled compute-vs-payload contrast, ties Q20/Q22)

The bench suite already has the harnesses (`chainweb.cabal:865`, modules
`Chainweb.Pact.Backend.ApplyCmd`, `ForkingBench`, `PactService`).
`ApplyCmd.hs` already benchmarks `Pact5.applyCmd` end-to-end via `readFrom`
(bench/…/ApplyCmd.hs:172-189) on a trivial `(fold + 0 [1 2 3 4 5])`. Extend it
(locally, uncommitted) with two contrasting commands built via the existing
`Pact5.CmdBuilder`:
- **compute-dominated**: a deep `fold`/recursion that burns execution gas with
  near-zero payload and no DB writes → isolates EVAL.
- **payload-dominated**: a ~300 KB module deploy (per `07` §2, ~14% of the 2.0M
  cap) → isolates SERgen + DB-write + module-decode, answers Q22 ("is deployment
  really compute-light?").
```bash
cabal bench bench --benchmark-options='-p "applyCmd" --output /srv/stoa-profile-snapshot/applycmd.html'
```
Criterion gives per-command mean wall-time with CI; pair with probe output to
confirm the EVAL/SER split holds under controlled inputs.

### 6.3 Tertiary — throwaway syncing node (bounds the CONS/P2P share replay omits)

Replay measures only the PactService denominator. To size consensus/cut/P2P
*relative to* Pact, start **one** throwaway full node (separate `--database-
directory`, non-default `--service-port`/`--p2p-port`, **never** Homunculus's
19848) that syncs a few thousand blocks from the public bootstrap, with telemetry
on. Compare, per block: `execValidateBlock` time (Pact) vs the cut-processing
trace (`Chainweb.Chainweb.MinerResources` trace, MinerResources.hs:234) and
`BlockUpdate`/`QueueStats` timestamps (gap from "cut received" to "block
validated"). This yields EVAL's share of the *loose* denominator (end-to-end),
which is ≤ its share of the tight (PactService) denominator.

### 6.4 What to record

Per block (one JSONL line): height, hash, tx-count, total-gas, payload-bytes,
`T_total`, and buckets EVAL, DB-read, DB-write, DB-ctl, SER, VALID, RESID.
Aggregate across the window: per-bucket **median and p95 share of `T_total`**,
plus **µs-per-gas actuals** (`T_total / total-gas` and `EVAL / execution-gas`)
to compare against the 2.5 µs/gas assumption in `07` §1.

---

## 7. Output format

Primary deliverable is this table (filled from the aggregate), one row per
bucket, plus the gas cross-check:

```
Stoa block-time breakdown — replay window [LOW..HIGH], N blocks, M txs, 2026-xx-xx
┌────────────┬───────────────┬────────────┬──────────────────────────────────────┐
│ bucket     │ median %Ttot  │ p95 %Ttot  │ notes                                  │
├────────────┼───────────────┼────────────┼──────────────────────────────────────┤
│ EVAL       │     xx.x%      │   xx.x%    │ pure evaluator CPU (P1-3 − P4-in-eval) │
│ DB-read    │     xx.x%      │   xx.x%    │ SQLite SELECT + row decode             │
│ DB-write   │     xx.x%      │   xx.x%    │ commit flush (from validate+save run)  │
│ DB-ctl     │     xx.x%      │   xx.x%    │ savepoint/rewind/history               │
│ SER        │     xx.x%      │   xx.x%    │ wire decode + output encode/hash       │
│ VALID      │     xx.x%      │   xx.x%    │ sig/hash/time/gasprice                 │
│ RESID      │     xx.x%      │   xx.x%    │ unattributed (should be small)         │
└────────────┴───────────────┴────────────┴──────────────────────────────────────┘
EVAL share of end-to-end node time (§6.3): yy.y%   (loose denominator)
Gas cross-check: Ttot/gas = ?.? µs/gas (vs 2.5 assumed);  EVAL/exec-gas = ?.? µs/gas
Method C agreement: Pact.Core.Eval* = zz% of .prof time (± vs EVAL above)
```

Report **two denominators explicitly**: EVAL as a fraction of (1) PactService
block wall (`execValidateBlock`), and (2) end-to-end node block processing
including CONS/P2P. (1) is the upper bound on what a faster evaluator can touch
within Pact; (2) is the upper bound on what it can touch for the whole node.

---

## 8. Running it without disturbing Homunculus

Homunculus is the single shared PoW-off mocknet (service API 127.0.0.1:19848),
a serialized resource. This spec **never touches it**:

- **Operate on a filesystem copy of the DB, never the live directory.** Take a
  snapshot of a *stopped* node's `--database-directory` (rocksDb + pact SQLite),
  or use a `stoa-compact`ed copy (MEMORY: 4.5 GB → 155 MB in ~9 s) when the
  window is recent — note compaction discards state below its height, so deep
  windows need the full copy. Copy to a distinct path (e.g.
  `/srv/stoa-profile-snapshot`). Do **not** point `--database-directory` at any
  directory a running node (Homunculus or fleet) has open.
- **Replay self-terminates and runs no network.** `--read-only-replay` opens
  RocksDB read-only (prune=none, ChainwebNode.hs:325-329), replays, and exits
  (`Replayed`); it never dials peers and never mines.
- **Distinct ports for the §6.3 throwaway node.** Never 19848 / Homunculus's
  P2P port. Separate DB dir. It is a transient sync-and-discard node.
- **Build + run on AncientIntel.** It is the only GHC box and a serial gate
  (EXECUTION.md); the profiling build is large — schedule it so it does not
  starve other Track builds. Nothing here runs on the Windows host.
- **Read the tip height from the snapshot** (header-dump on the copy), not by
  querying Homunculus, so even window selection is Homunculus-free.

---

## 9. Decision thresholds — what each outcome does to the Pact 6 plan

Let **E** = EVAL's median share of the PactService denominator (table row 1).

| Outcome | Reading | Action |
|---|---|---|
| **E < 25%** | Evaluator is a minor slice; a faster engine is capped at <25% block-time win. | **Deprioritise the engine-speed track** (motivation 4). Redirect effort to whichever of DB / SER dominates (below). Pact 6's value then rests on correctness, modular crypto, and gas re-denomination, not raw speed. |
| **25% ≤ E < 50%** | Evaluator matters but is co-equal with I/O. | Engine speed is worth doing but **not alone** — schedule it alongside the persistence/F-12 and gas-denomination work; neither dominates. |
| **E ≥ 50%** | Evaluator is the primary cost. | **Engine speed is the top lever.** Prioritise the Pact 6 evaluator; a 2× engine is close to a 2× block. |

Independent of E, the largest *non*-EVAL bucket redirects the rest of the plan:

- **DB-read + DB-write dominant** → the persistence redesign (`00-PROGRAM.md` §5)
  and **F-12** (charge-the-delta vs re-encode-whole-row) are the highest-value
  Pact 6 work; co-design versioned row encoding there. This is the most likely
  outcome given writes re-encode whole rows today.
- **SER dominant** → output encoding / payload-hash path is the lever; relevant
  to Q21 (large-block propagation) and the block-size denomination in `07`.
- **VALID dominant** (unlikely, but possible with many signers) → signature
  verification cost feeds directly into the crypto-primitive sizing in `02`/`10`
  and the post-quantum signature-size question (`07` §5.2).

Gas cross-check consequence: if measured **µs/gas ≪ 2.5**, blocks are I/O-bound
rather than compute-bound, which independently corroborates a low **E** and
strengthens the case that re-denominating capacity (`07`) — not a faster engine —
is what converts work into throughput. Feed the measured µs/gas and the per-
bucket shares to `track3-gas-model` (`09`) and to the Wave-2 persistence design.

---

## 10. Summary of concrete edits this spec implies (for the later execution run — not applied here)

1. One `trace'` (Method A) around `commitBlockStateToDatabase` at Internal.hs:374.
2. Probes P1–P9 (Method B) at the file:lines in §4, logging one JSONL record per
   block from `execExistingBlock` (ExecBlock.hs:610/662).
3. `cabal.project.local` for Methods C/D (§5) — never committed.
4. Two extra commands in `bench/Chainweb/Pact/Backend/ApplyCmd.hs` (§6.2).

All of 1–4 are local, uncommitted, `-Werror`-clean changes applied on AncientIntel
at execution time. This doc commits none of them.
