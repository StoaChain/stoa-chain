# 01 — Migration: how a Pact-6-only node is reached

The stated goal: `src/Chainweb/Pact4/` and `src/Chainweb/Pact5/` are deleted,
`pact` and `pact-tng` leave `chainweb.cabal`, and one `Pact6` tree remains that
can run everything the chain has ever executed.

The stated preference for getting there: **replay the existing Pact 4/5 history
under the Pact 6 engine, as if Pact 6 had existed from block 1** — so no state
snapshot is needed.

This document argues that the preference is the expensive direction, that the
snapshot is the one that actually achieves the goal, and that for Stoa
specifically the snapshot is unusually cheap. If you disagree with this
document, stop here and settle it, because `02`–`04` all assume its conclusion.

---

## 1. First, the premise behind motivation 4

A rewrite justified by speed should be preceded by a measurement, and the
measurement has not been taken.

The Pact 4 → 5 factor of ten came from four changes, all of which were
*representation* changes that Pact 4 was structurally forbidden from making:
values and syntax sharing one `Term` type; name resolution happening during
evaluation (a `Text`-keyed map lookup per variable access) instead of at
desugar time; naive recursive tree-walking instead of a CEK machine; and modules
stored as JSON of the whole resolved AST instead of a compact binary encoding.

Pact 5 does not carry that debt. Realistic remaining interpreter headroom is
2–4x with serious effort, in specific places:

- flat bytecode with a register file instead of CEK over an IR tree, with the
  compiled form cached **on disk**, not only in the module cache;
- a small-integer fast path for `Decimal`, which is `DecimalRaw Integer` —
  arbitrary-precision heap allocation for every arithmetic operation, when
  essentially all contract arithmetic fits in `Int64` at fixed scale;
- batching `PactDb` round-trips behind a per-block write-through cache.

And then Amdahl's law applies. In a chainweb block the evaluator shares the
budget with signature verification, merkle hashing, SQLite reads and writes,
payload serialisation at the API boundary, mempool admission and P2P. A 10x
evaluator on a workload that is 25% evaluator buys 1.3x end to end.

**Prerequisite, before any of this is scheduled:** profile a real Stoa block and
find out what fraction is actually in the evaluator. If it is 15%, motivation 4
is answered and the rewrite proceeds — if at all — on the maintainability
argument in the README instead. This is cheap to do and it gates everything.

The change that does contain a genuine order of magnitude is **parallel
transaction execution** — speculative concurrent execution with read/write-set
conflict detection and fixed-order commit, as in Block-STM. It is deterministic
because commit order is fixed. It requires no new language: only that Pact's
effects be reified rather than applied straight to the DB, which the `PactDb`
abstraction already nearly provides. It belongs in `ExecBlock` and
`ChainwebPactDb`, and it should be sequenced **ahead** of any rewrite.

---

## 2. Why "replay history under Pact 6" is the hard direction

### 2.0 "But `(+ 1.0 2.0)` is 3.0 under both engines"

It is. The objection is correct and the inference from it is the natural one, so
it gets answered first and in full, because everything else in this section
depends on seeing why it does not hold.

`(+ 1.0 2.0)` evaluates to `3.0` under Pact 4, Pact 5, and any Pact 6 worth
building. Addition is addition. If replaying a block only meant recomputing the
*answers*, replay would be trivial and this document would not exist.

**The problem is that a block does not commit to the answers. It commits to the
receipts.**

What goes into `_blockPayloadHash` — and therefore into the block header, and
therefore into the cut — is the full `CommandResult` for every transaction, not
just its return value:

| Field | Same under Pact 6? |
|---|---|
| `_crResult` — the returned `PactValue` | **Yes.** `3.0` is `3.0`. This is the part the objection is right about. |
| `_crGas` — gas consumed | **No, and deliberately not.** |
| `_crLogs` — hash of the `TxLog`s | Only if write order is identical |
| `_crEvents` — emitted events | Only if emission order is identical |
| `_crContinuation`, `_crTxId`, `_crMetaData` | Mostly, but not guaranteed |

So Pact 6 agrees with Pact 5 about every answer and disagrees about the
receipts. The chain hashes the receipts.

#### Why the gas disagreement is not a bug to be fixed

This is the part that makes it structural rather than a matter of care.

Gas is meant to track real resource consumption. **The entire purpose of the
rewrite is to make operations consume fewer resources.** A Pact 6 that is
genuinely faster and *still charges Pact 5's exact gas numbers* is a Pact 6
whose gas model is a deliberate fiction — charging for work it does not do.
And that fiction costs you the thing you were buying:

> **Block capacity is measured in gas, not in seconds.** If the block limit is
> 2,000,000 gas and the gas numbers did not change, the block holds exactly as
> many transactions as before. A faster engine with a frozen gas table reduces
> node operators' CPU bills and raises throughput by zero.

To convert speed into throughput you must reprice. To reprice you must fork. Once
you fork, historical blocks no longer recompute. **The performance goal and the
replay goal are in direct opposition** — not accidentally, but because they are
the same quantity measured from two ends.

#### The other three ways it diverges

1. **Error text.** `(+ 1.0 "a")` fails, and the failure *message* is in
   `_crResult` as a `PactError`, which is in the payload. Reword an error,
   change a source span, format a type name differently — the hash moves. A
   rewrite that reproduces Pact 5's error strings verbatim, typos and awkward
   phrasings included, is doing archaeology.
2. **Gas changes state, not just receipts.** A transaction that previously
   exhausted its gas limit and failed — rolling everything back — may now
   succeed under cheaper gas and commit. That is not a different receipt for the
   same outcome; it is a different outcome. Every transaction that ever ran out
   of gas is a potential state divergence, and on a live chain there are many.
3. **Observable ordering.** `TxLog` order, event emission order, and the
   traversal order of anything a contract iterates. All hashed.

#### Where this leaves the objection — and why it supports the snapshot

The objection is not refuted; it is **relocated**, and it turns out to be the
reason the recommended migration works.

Because `(+ 1.0 2.0)` is `3.0` under both engines, **state is portable.**
`coin-table` holds balances. Balances are `PactValue`s. Keysets are
`PactValue`s. Module code is source. None of that depends on either engine's gas
table, error wording or traversal order — it depends only on the arithmetic and
data semantics being the same, which is exactly what the objection asserts and
exactly what is true.

So:

> **Because the same operation gives the same answer, the *state* is portable.
> Because the receipts differ, the *history* is not.**

That is the whole argument in two lines, and it is why §3B — snapshot the state,
archive the history — is the recommendation rather than a compromise. The
snapshot asks the two engines to agree about values, which they do. Replay asks
them to agree about costs, which they must not, or the rewrite was pointless.

#### The one variant where replay does work

For completeness, because it is a real option and it may be what is actually
wanted for some of the goals: **a pure implementation optimisation.** Same gas
table, byte-identical, same error strings, no new builtins, no repricing —
nothing observable changes, only how fast the node computes it. That genuinely
can replay history, because nothing in the receipt moves.

It is a legitimate and useful project. It lowers node operating cost, improves
sync and replay times, and needs no fork at all. But it is not Pact 6 — it is
Pact 5 with a better interior — and it buys **zero** additional TPS, for the
reason in the box above. Worth naming so the choice is explicit rather than
discovered halfway through.

### 2.1 What replay actually requires

Replaying a historical block means recomputing its payload and getting the same
answer, because `_blockPayloadHash` is in the header and the header is in the
cut. So Pact 6 would have to reproduce, bit for bit:

- **gas consumed**, per transaction — it is in `PactResult`, which is in the
  transaction output, which is merkle-hashed into the payload;
- **error message strings**, verbatim — failures are in the output too, so a
  reworded error changes the payload hash;
- **`TxLog` ordering and content**, exactly;
- **the serialised encoding of every stored value**, byte-identical;
- **`Decimal` rounding behaviour** at every operation;
- **evaluation order** for anything observable, including map/fold traversal
  order and the order in which writes hit the log.

Reproduce all of that and Pact 6 does not replace Pact 5 — it **contains an
emulator of Pact 5**. You now maintain two implementations' worth of
bug-compatibility inside one codebase, with the original deleted, so there is
nothing left to diff against when they disagree. That is strictly worse than
keeping the Pact 5 code, because the Pact 5 code is *known* to produce the right
answers: it produced them, and they are on the chain.

### 2.2 The CPU analogy cuts the other way

A new CPU runs decade-old code faster because the ISA is a **frozen, published,
exhaustively specified contract**. Intel can build a wildly different
microarchitecture because x86-64 is written down.

Pact has no such document. **Pact's specification is its implementation.**
Nothing states what gas `(fold (+) 0 [1 2 3])` costs; the answer is "whatever
`StoaChain/pact-5` at `72f42760` computes." So "reimplement the ISA" means
"reverse-engineer an undocumented ISA out of a 50,000-line implementation, bit
exactly, bugs included." Possible — nothing in software is impossible — but it
is the most expensive available path to a goal that has a cheap path.

A corollary worth stating: if someone *did* want this, the first deliverable
would not be an interpreter. It would be **a written specification of Pact 5's
observable behaviour**, extracted from the implementation and validated against
it by differential fuzzing. That document is useful on its own, it is the
precondition for any reimplementation, and it is the single largest piece of
work in the project. Nobody ever budgets for it.

### 2.3 The variant that does work, and what it costs

There is a third option not in the original framing: **replay-and-recommit.**
Do not require Pact 6 to match Pact 5's outputs. Replay the transaction
*inputs* — the signed commands, which are immutable and genuinely user-signed —
accept that gas and error text differ, and produce a new chain whose blocks
carry the same transactions with new outputs and new payload hashes.

Properties:

- Full transaction history is retained and is independently verifiable from
  block 1 under Pact-6-only code. No trust discontinuity on the inputs.
- Every block hash changes. It is a new chain. Old explorer links, old block
  hashes and all accumulated PoW are dead.
- You cannot re-mine 600k blocks. Either re-mine at difficulty 1 (worthless on
  the historical segment — anyone can forge an alternative history just as
  cheaply) or anchor the old chain's final block hash into the new genesis, so
  the history is attested by the old chain's work. The anchor is a checkpoint,
  and it is the honest version.
- **The killer:** different gas means different balances. Someone's balance
  moves. Pinning gas to match Pact 5 puts you straight back in §2.1.

So replay-and-recommit preserves history at the cost of the economics. Which
leaves the snapshot.

---

## 3. The three shapes, with Stoa-specific notes

### A. Fork-gated upgrade, keep every engine

`Pact6Fork` in the fork table; three interpreters in the binary; three-way
dispatch; legacy decoders forever. Preserves verifiable-from-genesis replay.
Rejected against the stated goal — it is the opposite of deleting the folders.

**Hazard, and it is live right now.** Stoa's fork table ends with
`_ -> AllChains ForkAtGenesis`. Any new fork constructor added to the enum —
by us or by an upstream rebase — is **active at genesis on Stoa by default**.
A `Pact6Fork` added without an explicit Stoa entry retroactively applies Pact 6
semantics to the entire history, replay recomputes every block, payload hashes
move, and the node rejects its own chain. This is the same shape as the
`MigratePlatformShare` forward-hazard and the same shape the fork table's own
comments warn about. Any Pact 6 work starts by **converting that catch-all to an
exhaustive match** so a missing entry is a compile error rather than a silent
chain-brick. That is a small, safe, independently valuable change and it should
land whatever else is decided.

### B. State snapshot, re-genesis at height H — **recommended**

Take the Pact state as authoritative, because it is: it is what the network
agreed on. Snapshot it at height H, and start a chain whose genesis block
carries that state, executed only by Pact 6.

This is the only shape that achieves the stated goal, and the reason is
structural: the snapshot **does not require Pact 6 to agree with Pact 5 about
anything historical.** It only requires the two to agree about the *state* at
one instant, which is checkable by comparing values, not by reproducing
computations.

We already own the primitive. `cwtools/compact` does exactly "collapse the Pact
state to the latest row per key at a target height" — Phase 0 took 4.5 GB to
155 MB in ~9 s, verified on two hosts. That is the snapshot.

What is missing is that chainweb genesis is a `PayloadWithOutputs` produced by
*executing* transactions (`pact/genesis/stoa/*.yaml` → `cwtools/ea` →
`Stoa0Payload`). There is no "genesis is this state blob." Two ways out:

- **genesis-as-snapshot** — a new genesis kind whose payload is a state root
  plus the compacted tables, root committed in the genesis header so the
  snapshot is hash-verifiable;
- **genesis-as-redeployment** — regenerate the genesis YAML *from live state*:
  every `coin-table` row, every keyset, emitted as Pact 6 genesis transactions.
  Larger and slower, but it goes through the existing `ea` pipeline and the
  result is **executable and auditable** rather than an opaque blob.

Redeployment is tractable for Stoa and for almost nobody else, because the
contract surface is essentially one contract. A chain with 400 deployed
contracts cannot do this. (Settle the `stoa-coin` copy divergence first —
`stoa-genesis-4.pact` is the authoritative one and `CLAUDE.md` currently points
at the orphan.)

**What is lost, stated plainly rather than engineered around:** verifiability
from genesis. A node syncing the post-migration chain cannot derive the opening
balances from the chain itself. It trusts the snapshot.

**What makes that acceptable** is that the verification happens *once, offline*,
rather than forever, by every node:

1. Publish the snapshot hash and commit the state root in the new genesis header.
2. Keep the pre-migration chain archived and independently replayable by an
   archive binary that still contains Pact 4 and Pact 5.
3. Publish a replay attestation: the old binary, replaying the old chain from
   genesis, arrives at the snapshot.

Anyone can check the transition once. The live node never needs a legacy engine
again. **That is how the folders get deleted** — the legacy code moves to an
archive binary that is pinned, frozen and never shipped to the fleet.

**The non-negotiable precondition** is a conservation proof, and it is the real
deliverable of the whole migration — not the interpreter:

- total supply before == total supply after;
- per-account balance diff empty;
- every keyset preserved;
- every module's code hash accounted for;
- every table, including every user-defined table, enumerated and carried.

That is a few hundred lines of checking tool. It is what makes the migration
credible, and it should be written **before** anything else.

### C. Lazy in-place migration

Pact 6 runs new transactions; any row still in Pact 5 encoding is decoded by the
legacy decoder, re-desugared into Pact 6 IR and written back on first touch. The
hot path becomes Pact 6 without a big bang. You still cannot *delete* Pact 5
(replay needs it), so this does not meet the goal — but note that
`pact5Serialiser` (in [Guards.hs](../../src/Chainweb/Version/Guards.hs)) did a
miniature version of it, switching `serialisePact_lineinfo_pact50` → `_pact51`
at `chainweb228Pact`. That switch is gone now: stoa has the fork at genesis, and
the pact50 variant went with the engine's Pact 4 format decoders, so
`pact5Serialiser` always returns `_pact51`, keeping its arguments for a future
height-keyed choice. The mechanism for "storage format changes at a fork
height" has been exercised. Useful as a stepping stone; not an endpoint.

---

## 4. Recommended sequence

Ordered so that each step is independently valuable and nothing is wasted if the
next step is abandoned.

| # | Step | Needs a fork? | Why it is first |
|---|---|---|---|
| 0 | **Profile a real block.** Establish the evaluator's actual share. | No | May end the performance argument for ~nothing. Gates everything. |
| 1 | **Make the fork table exhaustive.** Delete `_ -> AllChains ForkAtGenesis`. | No | Removes a live chain-brick hazard. Valuable on its own. |
| 2 | **Write the conservation checker.** Supply, balances, keysets, modules, tables. | No | The deliverable that makes any migration credible. Runs against the live DB today. |
| 3 | **Additive builtins** — `mod-inverse`, DALOS curve ops. | Yes, gate | Motivations 1 and 2, delivered without a rewrite. See `02`. |
| 4 | **PQ scheme registration** via `validPPKSchemes`. | Yes, gate | Motivation 3, delivered without a rewrite. See `02`. |
| 5 | **Automatons**, contract half then node half. | Yes, gate | Motivation 6, no Pact change. See `03`. |
| 6 | **Parallel block execution.** | Yes, gate | The only change with a real 10x in it. |
| 7 | **`PactDb` batching + `Decimal` fast path.** | Gas repricing only | Local, measurable, no language change. |
| 8 | **Pact 6 itself**, if still wanted — and then by snapshot (B). | Yes | Only justified by new *language* or by deleting the legacy trees, not by speed. |
| 9 | Multi-algo PoW. | Yes, header fork | Heaviest, least connected to Pact. See `04`. |

Steps 0–2 need no fork, no coordination and no client changes. They should
start regardless of whether Pact 6 ever happens.

---

## 5. The constraint that is not technical

The fork table already records it, in the `StoaMinGasPrice` comment: the binding
constraint on activation height was **wallet** upgrades — Chrome extension and
mobile both needing store review and user adoption — not node upgrades. That was
for a *gas price change*, which is backward compatible right up to the fork
height.

A new language is a vastly larger client-side break: SDKs, wallets, the
explorer, every integration that constructs or parses a `Command`. Note that the
wire envelope is *still* Pact 4's `Command`
([Transaction.hs:93](../../src/Chainweb/Pact5/Transaction.hs:93)) — which is
good news, because it means a Pact 6 that keeps the envelope is invisible to
anything that only submits and polls. **Keeping the Pact 4 command envelope,
even in Pact 6, is probably the single highest-leverage compatibility decision
available.** It is also slightly absurd, and worth being explicit about rather
than discovering late.

---

## 6. Rig we already have

Homunculus — the live DB cloned into a renamed, PoW-off node — is precisely the
harness this needs: replay real history under two engines and diff. It was built
for something else. For a migration it is the primary instrument, and the
conservation checker (step 2) should be developed against it rather than against
synthetic state.
