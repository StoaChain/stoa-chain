# 09 — Pact 6 gas-model design inputs

Status: **research / design inputs only.** No fork constructor, no code, no
height. Produces the menu and the ordered decision list for the Pact 6 gas
model; the *final* model is deliberately not fixed here because it depends on
measurements that do not exist yet (§3).

Opened 2026-12-26. Builds on [`07-gas-and-block-size.md`](07-gas-and-block-size.md)
(the denomination analysis) and sits under the program frame in
[`00-PROGRAM.md`](00-PROGRAM.md) (Track 3, "Gas model, informed by Track 1").

Measurement inputs are tagged `M1`..`M7` and tied to the profiling spec being
written separately as `docs/pact6/11-profiling-spec.md` (Track 1 / `Q1`).

---

## 1. The current gas composition, exact

### 1.1 Where gas is computed and what it is made of

A transaction's gas is **payload gas + execution gas**, summed into one budget:

    totalTxGas = initialGasOf(...)              -- payload gas: size/sig derived, charged up front
               + gas charged by the evaluator   -- execution gas: computational

Both draw down a single per-block budget, `_versionMaxBlockGasLimit`
(Stoa: **2,000,000**, [`Stoa.hs:114`](../../src/Chainweb/Version/Stoa.hs:114)).
There is no second budget and no byte budget — see §1.5 and
[`07` §3](07-gas-and-block-size.md).

**Payload gas** — `initialGasOf`
([`Pact5/TransactionExec.hs:967`](../../src/Chainweb/Pact5/TransactionExec.hs:967)):

```haskell
initialGasOf :: ChainwebVersion -> V.ChainId -> BlockHeight -> ForkNumber -> Transaction -> Gas
initialGasOf v cid bh fn tx = Gas $ ceiling $ sizeCost + sizePenaltyCost + sigsCost
  where
    model           = activeInitialGasModel v cid fn bh            -- :970
    proofSize       = <length of continuation proof, else 0>       -- :971-973
    rawSize         = payloadBytes - proofSize                     -- :975
    sigsSize        = sum (encoded length of each signature)       -- :976
    sizeCost        = feePerByte * ( rawPayloadSizeFactor * rawSize
                                   + proofSizeFactor      * proofSize
                                   + signatureSizeFactor  * sigsSize)   -- :978-980
    sizePenaltyCost = sizePenalty sizeCost                         -- :981
    sigsCost        = sum (signatureCost scheme) over signers      -- :983-984
```

The `ceiling` of a `Rational` sum is the whole of payload gas. Every term is a
field of the active `InitialGasModel`.

### 1.2 The tunable constants — all three model variants

`InitialGasModel` is six fields
([`InitialGasModel.hs:24-37`](../../src/Chainweb/Pact5/InitialGasModel.hs:24)):

| field | controls |
|---|---|
| `_feePerByte` | base price per byte, multiplies the whole size term |
| `_rawPayloadSizeFactor` | weight on raw payload bytes (payload minus proof) |
| `_proofSizeFactor` | weight on SPV continuation-proof bytes |
| `_signatureSizeFactor` | weight on the serialized signature bytes |
| `_sizePenalty` | `Rational -> Rational`, the superlinear penalty on `sizeCost` |
| `_signatureCost` | `PPKScheme -> Rational`, fixed gas per signature (verification CPU) |

Three variants are defined, named for the Chainweb 3.1 / 3.2 fork boundaries:

| constant | `feePerByte` | `rawPayload` | `proof` | `sig size` | `sizePenalty` | `signatureCost` |
|---|---|---|---|---|---|---|
| `pre31GasModel` ([:45-53](../../src/Chainweb/Pact5/InitialGasModel.hs:45)) | `0.01` | `1.0` | **`0.0`** | **`0.0`** | `(x/512)^7` | **`const 0.0`** |
| `post31GasModel` ([:56-64](../../src/Chainweb/Pact5/InitialGasModel.hs:56)) | `0.01` | `1.0` | **`1.0`** | `0.0` | `(x/512)^7` | `const 0.0` |
| `post32GasModel` ([:67-77](../../src/Chainweb/Pact5/InitialGasModel.hs:67)) | `0.01` | `1.0` | `1.0` | **`1.0`** | `(x/512)^7` | **per-scheme (below)** |

`post32GasModel._signatureCost`
([:74-77](../../src/Chainweb/Pact5/InitialGasModel.hs:74)):

| scheme | gas | in-code benchmark note |
|---|---|---|
| `ED25519` | `21.0` | `-- \| Benchmarked at 52 ns` ([:75](../../src/Chainweb/Pact5/InitialGasModel.hs:75)) |
| `WebAuthn` | `526.0` | `-- \| Benchmarked at 1.315 ms (worst case)` ([:76](../../src/Chainweb/Pact5/InitialGasModel.hs:76)) |

Two constants are **invariant across all three** and are the real levers
(see [`07` §2.1](07-gas-and-block-size.md)): `_feePerByte = 0.01` and
`_sizePenalty = \x -> (x / 512) ^ 7`. Nothing in the fork history has ever
changed either. The ancestor of this formula is the Pact 4 `initialGasOf`
([`Pact4/TransactionExec.hs:1333-1353`](../../src/Chainweb/Pact4/TransactionExec.hs:1333)),
same `0.01` fee and same `(x/512)^power` shape; Pact 6 inherits the shape from
the Pact 5 variants, not from Pact 4.

### 1.3 What each fork changed (cumulative)

- **pre31 → post31**: `proofSizeFactor` `0.0 → 1.0`. SPV continuation-proof
  bytes become priced. (Closes the audit item "unmetered SPV proof size".)
- **post31 → post32**: `signatureSizeFactor` `0.0 → 1.0` **and** `signatureCost`
  `const 0.0 → per-scheme`. Signature *bytes* become priced, and per-signature
  *verification CPU* becomes priced (ED25519 21, WebAuthn 526). (Closes
  "unmetered signature size" and "unmetered verification CPU".)

So cumulatively: pre31 prices raw payload bytes only; post31 adds proof bytes;
post32 adds signature bytes + a fixed verification cost per signature.

### 1.4 What Stoa actually wires — only two of the three run

This is the Stoa-specific fact that the generic "pre-32 / 32 / post-32" framing
obscures. `_versionInitialGasModel`
([`Stoa.hs:127-129`](../../src/Chainweb/Version/Stoa.hs:127)):

```haskell
_versionInitialGasModel = AllChains $
    (ForkAtBlockHeight (BlockHeight 516_500), post32GasModel) `Above`
    Bottom (minBound, pre31GasModel)
```

- genesis .. 516,499  → `pre31GasModel`
- 516,500 onward      → `post32GasModel`
- **`post31GasModel` is never instantiated on Stoa.**

Stoa jumps straight from `pre31` to `post32` at a **single** height, 516,500 —
the same height as the `Chainweb32` fork — so proof-size pricing, signature-size
pricing, and per-signature verification cost all turn on together in one fork
(commented at [`Stoa.hs:115-126`](../../src/Chainweb/Version/Stoa.hs:115)). The
two heights are required never to diverge; splitting them would create a second,
untested consensus boundary. Consequence for Pact 6: there is exactly one gas
transition in Stoa's history to preserve, at 516,500.

### 1.5 How the active model is selected, and the block cap

Both the model and the cap are resolved by the same two-axis rule — block height
**or** fork-vote number, whichever is reached first:

```haskell
-- activeInitialGasModel, Guards.hs:367-371
searchKey = ForkAtBlockHeight bh `max` ForkAtForkNumber fn   -- :371
-- maxBlockGasLimit, Guards.hs:354-358
searchKey = ForkAtBlockHeight bh `max` ForkAtForkNumber fn   -- :358
```

`_versionMaxBlockGasLimit :: Rule ForkHeight (Maybe Natural)`
([`Version.hs:545`](../../src/Chainweb/Version.hs:545)); Stoa pins it flat at
`Just 2_000_000` from genesis ([`Stoa.hs:114`](../../src/Chainweb/Version/Stoa.hs:114)),
so unlike the gas model the *cap* has never forked.

The mempool/config default is a separate, lower number:
`_configBlockGasLimit = 1_600_000`
([`Configuration.hs:456`](../../src/Chainweb/Chainweb/Configuration.hs:456)),
typed `Mempool.GasLimit` ([:391](../../src/Chainweb/Chainweb/Configuration.hs:391)),
and must stay ≤ the 2 M hard cap.

**No byte limit exists** (established in [`07` §3](07-gas-and-block-size.md)):
`_inmemTxBlockSizeLimit` is a `GasLimit` wearing the word "size"; the only byte
ceilings are the two incidental **2 MB** HTTP transport limiters. Chainweb has a
gas curve acting as a size limit, not a size limit.

---

## 2. The Pact 6 decision space

### 2.1 What the "faster evaluator buys zero throughput" conclusion forces

Throughput = transactions admitted per block. A block admits transactions until
their summed gas reaches the cap. **Gas is a synthetic unit** — a deterministic
function of the transaction, not a measurement of wall-clock or bytes. So:

- Halve the real CPU cost per gas (a faster evaluator) while leaving the gas
  table and the cap unchanged, and each transaction still costs the *same gas*.
  The block still holds the *same number* of transactions. Throughput is
  unchanged; you only lowered node operating cost and left idle headroom inside
  the 30 s block delay. This is exactly the README's verdict, and it is correct.
- The headroom becomes throughput **only** by changing the denomination: either
  raise the cap, or re-price the table down to the now-cheaper real cost, or
  denominate capacity in the resource that is actually scarce (CPU-seconds in
  the block delay; bytes on the braided wire) instead of synthetic gas.

**Implication for the model.** The gas redesign — not the evaluator rewrite — is
the deliverable that produces throughput. The two are coupled in both
directions: ship the fast evaluator alone and throughput is flat (the README
result); ship a re-denomination without measuring the evaluator and you cannot
set the calibration constant that converts real cost into gas weights (§2.3,
`M3`). Both gate on `Q1` / `11-profiling-spec.md`.

### 2.2 The levers, and what each one can and cannot do

From [`07` §4](07-gas-and-block-size.md), made precise for the Pact 6 choice.

**Lever A — re-price within one gas budget.** Change `_feePerByte` and/or the
compute gas table; keep one budget and one cap. *Can:* shift the overall price
level. *Cannot:* decouple payload cost from compute cost — one scalar still
conflates two different scarce resources — and the `(x/512)^7` penalty stays the
binding ceiling on payload size (a 400 KB module ≈ the whole 2 M block,
[`07` §2](07-gas-and-block-size.md)). Cheapest to ship: gas models are already
fork-versioned and have shipped three times.

**Lever B — two budgets: compute-gas vs payload-gas, each with its own cap.**
*Can:* let compute throughput rise with evaluator speed independently of payload
limits. *Cannot, alone:* move the payload ceiling — the same 7th-power curve
just applies inside the new payload budget ([`07` §2.1](07-gas-and-block-size.md)).
Only useful combined with C.

**Lever C — replace the 7th-power penalty with a linear/mild-superlinear byte
price plus an explicit hard byte cap.** *Can:* make the payload cost model
legible and make storage abuse impossible *at any price* (the cap, not the
curve, enforces it). Frees the penalty from the job the exponent was doing (so
it can price only the *approach* to the cap, `Q23`). The natural cap value is
**2 MB** — the ceiling the transport already enforces incidentally
([`07` §3](07-gas-and-block-size.md)), which argues for making it explicit and
protocol-level. **This is the lever on payload size; A and B are not.**

**Lever D — denominate compute capacity in CPU-time directly.** The full
expression of §2.1. *Constraint that dominates the whole design:* consensus gas
must be a **deterministic, hardware-independent** function of the transaction,
because replay on different hardware must produce bit-identical gas (R2). You
therefore cannot denominate consensus capacity in *measured* wall-clock.
"Denominate in CPU-time" can only mean "a gas table whose weights are calibrated
to CPU-time," with the calibration constant (time-per-gas) treated as a
measurement input, never as a consensus quantity. Measured wall-clock may inform
the weights; it may never *be* a weight.

**Lever E — a byte-size cap, alongside or instead of payload gas.** [`07`](07-gas-and-block-size.md)
recommends *alongside*: keep a (re-priced) byte term for smooth pricing, add a
hard cap for the abuse bound. Distinct from C only in whether the penalty
survives at all.

### 2.3 Re-denomination options, side by side

| option | capacity measured in | throughput tracks | reproducible? | effort | notes |
|---|---|---|---|---|---|
| keep post32, optimise evaluator only | gas (unchanged) | nothing | yes, no fork | lowest | README's zero-throughput case; valid as a cost cut |
| A: re-price one budget | gas (re-weighted) | price level | yes, 1 fork | low | conflates payload+compute; penalty still binds payload |
| A+C: linear byte price + hard byte cap | gas + explicit bytes | — | yes, 1 fork | medium | **07's recommendation**; fixes the payload ceiling |
| B+A+C: split budgets + C | compute-gas + payload-bytes | compute w/ evaluator speed | yes, 1 fork | medium-high | the version that converts evaluator speed into throughput |
| D: CPU-time-calibrated compute gas | gas calibrated to CPU-time | compute w/ evaluator speed | yes **iff** weights are static | high | needs `M3`; wall-clock must never enter consensus |

Recommendation inherited from [`07` §4](07-gas-and-block-size.md): **A+C now, B
as the follow-on, C's Monero-style dynamic sizing is a research note, not this
cycle.** 09 adds: D is the honest target that A+C/B approximate, and the only
thing standing between A+C and D is the calibration constant `M3`.

---

## 3. What must be MEASURED before the model can be fixed

None of the following is known today; each gates a decision in §4. All are the
remit of `Q1` / `docs/pact6/11-profiling-spec.md` except where noted.

- **M1 — is the evaluator even on the critical path?** Fraction of block
  wall-clock spent inside the evaluator at all (`Q1`). If it is already a
  minority of block time, re-pricing compute down buys little and the gas
  redesign should target payload/propagation instead. *Gates every claim about
  what a faster evaluator is worth.* → profiling spec, per-block timing.
- **M2 — payload gas vs execution gas, as a fraction of a real block's total
  gas** (`Q20`). We do not know the mix on Stoa. Decides whether splitting
  budgets (lever B) is worth anything and how to size the two caps. → profiling
  spec, per-transaction `initialGasOf` vs evaluator-charged split.
- **M3 — the gas↔time calibration constant.** The two in-code anchors in
  `post32GasModel._signatureCost` are mutually inconsistent as written: ED25519
  `21` gas ↔ "52 ns" ⇒ ~2.48 ns/gas, but WebAuthn `526` gas ↔ "1.315 ms" ⇒
  ~2.5 **µs**/gas — a ~1000× gap. They reconcile only if the ED25519 note
  "52 ns" is read as "52 µs" (a realistic verify time), giving ~2.5 µs/gas for
  both — the figure [`07` §1](07-gas-and-block-size.md) already uses for the
  execution term. The comment's unit at
  [`InitialGasModel.hs:75`](../../src/Chainweb/Pact5/InitialGasModel.hs:75) needs
  confirming, and the constant itself must be re-measured on our hardware: it is
  what converts any CPU-time budget (lever D) into static gas weights. → profiling
  spec, microbench harness.
- **M4 — is module deployment actually compute-light?** (`Q22`). Pricing
  deployment as inert bytes assumes it is; deployment parses, typechecks and
  persists, and every later load deserialises. Measure deploy gas vs deploy
  wall-clock before committing to that assumption. → profiling spec.
- **M5 — what a 2 MB block costs on the braided topology** (`Q21`). Propagation
  across 10 chains at 30 s delay and the orphan rate it produces; braiding means
  a slow chain stalls its neighbours, so the cost is not per-chain. Sets the real
  byte cap for lever C. → **not the profiling spec**; a Homunculus two-node
  propagation experiment.
- **M6 — does F-12's fix change what a write costs?** (`Q25`). F-12 charges the
  delta while re-encoding the whole row; its fix changes write cost, hence the
  compute/state mix M2 measures. Settle F-12 first — it ships in `v3.2.1-stoa.5`
  before any of this (and its resolution co-specifies Pact 6 persistence,
  [`00` §5](00-PROGRAM.md)).
- **M7 — interaction with the Yin min-gas-price floor** (`Q24`).
  `StoaMinGasPrice` (fork at 600,000) makes the minimum price a function of time;
  re-denominating what gas *measures* changes what that floor prices. Reason
  about both together.

`M1`, `M2`, `M3`, `M4` are the core profiling-spec deliverables and should be
cross-referenced from `11-profiling-spec.md`. `M5` is a topology experiment;
`M6`/`M7` are cross-workstream dependencies, not measurements of the evaluator.

---

## 4. Consensus implications

### 4.1 The gas model is consensus-critical — the exact mechanism

`initialGasOf` feeds each transaction's charged gas; in the block executor the
per-transaction result gas is summed and the payload is hash-checked:

- block path calls `initialGasOf` with the **parent** header's height and fork
  number ([`Pact5/ExecBlock.hs:361-364`](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:361));
- the block budget is seeded from `maxBlockGasLimit`
  ([`ExecBlock.hs:645-646`](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:645))
  and drawn down per transaction;
- `totalGasUsed` is summed ([:658](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:658))
  and `validateHashes` checks the payload hash against the header
  ([:660-661](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:660)).

So changing the gas model changes every transaction's result gas → the command
outputs change → the outputs hash changes → the payload hash no longer matches
the header → nodes on the old model **reject the block**. This is precisely the
failure mode documented for the 516,500 fork in
[`RELEASE-v3.2.1-stoa.1.md:258`](../stoa/RELEASE-v3.2.1-stoa.1.md): an un-upgraded
node sails past the fork height looking healthy and then stalls at the first
post-fork block that carries a transaction. (The `/local` preflight path at
[`PactService.hs:920`](../../src/Chainweb/Pact/PactService.hs:920) runs the same
`initialGasOf` but is not consensus.)

### 4.2 Therefore Pact 6 needs its own fork, named explicitly

Any Pact 6 gas model is a new entry in `_versionInitialGasModel` (and, if the cap
or a byte cap changes, in `_versionMaxBlockGasLimit` and/or a new protocol field),
stacked `Above` the current post32 entry with the same shape as
[`Stoa.hs:127-129`](../../src/Chainweb/Version/Stoa.hs:127). Activation can be by
block height or by fork-vote number (whichever first, §1.5).

- **R1 (mandatory):** the new fork constructor (`Pact6Fork`, or a dedicated gas
  fork) **must be listed explicitly in `Stoa.hs`**. The fork table ends
  `_ -> AllChains ForkAtGenesis`, and `ForkAtGenesis` is `minBound`, so any
  unlisted constructor reads as always-true and **retroactively re-prices all
  history** — a bricked chain ([`00` R1](00-PROGRAM.md); MEMORY
  *stoa-forkatgenesis-forward-hazard*).
- **R2 (mandatory):** the frozen clean-Pact-5 engine must keep producing
  bit-identical output for every pre-fork block. The Pact 6 model must be gated
  strictly above the fork so that pre-fork heights continue to resolve to
  `pre31`/`post32` exactly as today; the `max(height, forkNumber)` resolution
  already does this provided the new height stays ahead of the tip (**R3**).
  Validate by full genesis replay with matching payload hashes on Homunculus
  before any fleet rollout.
- **Type coupling with Track 2:** the block gas limit is still a **Pact 4 type** —
  `psBlockGasLimit` is destructured as `Pact4.GasLimit (Pact4.ParsedInteger bgl)`
  ([`Validations.hs:83`](../../src/Chainweb/Pact5/Validations.hs:83),
  enforced via `assertBlockGasLimit` at [:93/:189](../../src/Chainweb/Pact5/Validations.hs:93)),
  and `_configBlockGasLimit :: Mempool.GasLimit`
  ([`Configuration.hs:391`](../../src/Chainweb/Chainweb/Configuration.hs:391)).
  A second budget or a byte cap means introducing chainweb-native types here,
  which is the Track 2 Pact-4-removal seam ([`00` §4](00-PROGRAM.md)) — the gas
  redesign and the Pact 4 removal touch the same type and are **not** independent.
- **Cap changes are themselves consensus:** `_versionMaxBlockGasLimit` is part of
  the version value and `Registry` checks `ruleValid` on it
  ([`Registry.hs:124`](../../src/Chainweb/Version/Registry.hs:124)); it is enforced
  at [`ExecBlock.hs:645-646`](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:645).
  Keeping 2 M and only re-pricing leaves that entry alone; adding a byte cap is a
  new protocol rule needing its own field and validation.

---

## 5. Ordered decision list (not a model)

Dependency-ordered; each item names the measurement or workstream it waits on.

1. **(needs M1)** Decide whether the evaluator is on the critical path at all. If
   not, descope compute re-pricing; aim the redesign at payload/bytes and
   propagation.
2. **(needs M2)** One budget or two (compute-gas vs payload). Determines whether
   lever B is in scope.
3. **(needs M5, Q23)** Fate of the `(x/512)^7` penalty: keep it, or replace with a
   linear/mild-superlinear byte price plus a hard byte cap (lever C). Set the cap
   value — 2 MB is the standing candidate.
4. **(needs M3)** Set the gas↔CPU-time calibration constant and re-weight the
   compute table — only if a compute budget is retained as gas (levers A/B/D).
   Resolve the `InitialGasModel.hs:75` unit ambiguity as part of this.
5. **(needs M6 / F-12)** Fold the corrected write-pricing into the state-cost
   model; co-design with the F-12 resolution and the versioned row encoding
   ([`00` §5](00-PROGRAM.md)).
6. **(needs Track 2)** Choose the chainweb-native `GasLimit` / byte-cap types to
   replace the Pact 4 `ParsedInteger` block-limit type.
7. **Fork mechanics:** one `Pact6Fork` vs a separate gas fork; height band; R1
   registration in `Stoa.hs`; R3 height kept ahead of the tip; single transition
   to preserve at 516,500 (§1.4).
8. **(needs M7)** Reconcile the new denomination with the Yin `StoaMinGasPrice`
   floor at 600,000.

The final model is the output of running this list once the measurements exist;
it is intentionally not written here.
