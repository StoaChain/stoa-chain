# 03 — Automatons: transactions the chain fires itself

Motivation 6. The requirement, restated:

> Today, scheduled on-chain actions are driven by *cronotons* — a server that
> submits transactions on a timer. If that server is down, the actions stop.
> The chain should be able to hold registered "automatons" and fire them
> itself, the way the coinbase is fired by the chain rather than by a user —
> but **without** the coinbase's property that a failure stalls the block, and
> **with** proper gas accounting and explorer visibility.

**Short answer: yes, this is buildable, and it needs no Pact change at all.**
It is entirely chainweb work. It is also the item on the list with the clearest
payoff relative to its cost, and the only one that removes an external
dependency rather than adding a capability.

---

## 1. Prior art — the claim is *nearly* right

"No blockchain I know of has this" is true of every major proof-of-work chain
and of the entire EVM ecosystem. It is not true in general, and the exceptions
are worth copying from rather than rediscovering.

| Chain | Has it? | Mechanism | Worth stealing |
|---|---|---|---|
| **Internet Computer** | **Yes** — the best existing version | Canister timers and `canister_heartbeat`; the canister pays from its own cycle balance and halts when it runs dry | **The economics.** Prepaid balance per automaton, automatic pause on exhaustion. This is the right model. |
| **Polkadot / Substrate** | **Yes** | `pallet_scheduler` dispatches a stored call at a target block number | **Scheduling on block *number*, not time.** |
| **Neutron (Cosmos)** | **Yes** | A `cron` module executing registered CosmWasm calls at block intervals, governance-gated | Registration is governance-gated, not open. Relevant to spam. |
| Cosmos SDK generally | Partly | `BeginBlock`/`EndBlock` hooks — but for *native modules*, not user contracts | The hook position in the block lifecycle. |
| Ethereum / EVM | **No** | Gelato, Chainlink Automation, Keep3r — all external keepers | This is the gap. Same gap the cronotons fill today. |
| Solana | No | Clockwork attempted it and shut down | Why it is hard without a payer model. |
| Cardano | No | eUTXO makes it structurally awkward | — |

So: rare, absent from everything in our neighbourhood, and solved twice in ways
we can learn from. ICP's cycles model is the one to copy.

---

## 2. Why the coinbase is the wrong shape — verified

The instinct that this must be "similar to the coinbase, but which if it fails
doesn't stall the whole chain" is correct, and the code confirms why.

Under Pact 5, coinbase failure is **unconditionally fatal**
([`ExecBlock.hs:639`](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:639)):

```haskell
Left err -> throwM $ CoinbaseFailure (Pact5CoinbaseFailure err)
```

Pact 4 at least had an escape hatch — `EnforceCoinbaseFailure` was a `Bool` that
could be set `False`
([`Pact4/ExecBlock.hs:191`](../../src/Chainweb/Pact/PactService/Pact4/ExecBlock.hs:191)).
Pact 5 removed it. There is no "coinbase failed, carry on" path.

So anything coinbase-shaped that executes registered user code is a loaded gun
pointed at block production: one bad automaton halts the chain. The automaton
slot must have its own failure semantics from the start, and the design below is
built around that.

---

## 3. Design: injected transactions, not a new payload slot

### 3.1 The choice

The obvious design is a fourth content field in the payload —
`_payloadWithOutputsAutomatons` alongside the coinbase. **Reject it.**
`PayloadWithOutputs` has exactly three content fields
([`Payload.hs:1280`](../../src/Chainweb/Payload.hs:1280)) and
`encodePayloadWithOutputs` ([`Payload.hs:661`](../../src/Chainweb/Payload.hs:661))
feeds the payload hash. Adding a field is a payload-format hard fork touching
the merkle log instance, `PayloadStore`, and the payload REST API — and the
explorer would need to learn a new object type to show them.

**Instead: automatons are ordinary transactions that the node injects at the
front of the block.** Positions `[0..n)` of `_payloadWithOutputsTransactions`
are node-generated. No payload-format change. No merkle-log change. No new REST
shape.

The validation rule is one line of consensus:

> The first `n` transactions of a block must be exactly
> `automatonsForHeight(parentState, h)`, in that order, where that function is
> a pure, deterministic computation over the parent block's Pact state.

Every node computes the same set independently and compares. A block whose
injected prefix does not match is invalid, exactly as a block with a wrong
coinbase is.

### 3.2 Why this is the right call

It satisfies a requirement that would otherwise need extra work: **"no way to
see it in explorer."** An injected transaction is a transaction. It has a request
key, an output, a gas record, a result. It appears in `/poll`, in
`/txs`, and in the explorer with no explorer change whatsoever. The cronotons'
best property — that their effects are ordinary, inspectable transactions —
is preserved.

---

## 4. The four hard problems

### 4.1 Who pays? — prepaid escrow

A coinbase needs no payer because it mints. An automaton calling arbitrary Pact
code consumes real resources and must be charged. Options considered:

- *Miner-subsidised from the block reward* — creates a direct incentive to skip
  automatons. Rejected.
- *Free with a global cap* — simplest, but unbounded free computation invites
  registration spam. Rejected as the primary model.
- **Prepaid escrow** — adopted, copying ICP.

Registration locks funds into an escrow account owned by the automaton. Each
firing debits actual gas consumed at the prevailing minimum gas price. When the
escrow cannot fund the *next* firing, the automaton **pauses** — it does not
fail, it is simply not in the set that height. Topping the escrow up resumes it.

Two properties this buys:

- Running dry is a non-event. It produces no failed transaction, no error, no
  noise — the automaton just stops being scheduled.
- Cost is visible and predictable to the registrant, in the same unit as
  everything else they pay.

Note the interaction with the Yin engine: the minimum gas price is a function of
time from height 600,000 onward. An escrow sized at today's price funds fewer
firings later. The registration UI must express the balance in *firings at
current price*, not in raw funds, or every automaton owner will be surprised
exactly once.

### 4.2 Determinism — fire on height, never on time

**Automaton eligibility must be a pure function of block height.** Not of
`_blockCreationTime`.

Block creation time is miner-chosen within validity bounds. An automaton
specified as "00:00 UTC daily" and evaluated against block time can be
legitimately evaluated differently by two nodes building on the same parent at
the same real-world instant, because they disagree about what time the block
claims to be. That is a consensus fault, and it would be intermittent and
extremely hard to diagnose.

Schedule on height intervals. At Stoa's 30 s block delay:

| Period | Blocks |
|---|---|
| hour | 120 |
| day | 2,880 |
| week | 20,160 |

Eligibility is then `(h - registrationHeight) mod period == 0` — integer
arithmetic on a number already in the header. Drift against wall-clock time is
real (the chain's observed block time has been 30.77 s, so a "daily" automaton
drifts ~74 s per day) and should be documented rather than corrected, because
correcting it would require consulting block time and reintroduce the fault.

**Ordering must be a total order with no implementation dependence.** Sort by
`(registrationHeight, automatonId)`. Never by map or hash-table iteration order
— that is the classic way a Haskell consensus change splits a chain, and it
survives every test that runs on one machine.

**Eligibility must not call Pact.** The predicate is arithmetic on the registry
row. An automaton whose *eligibility computation* is itself a contract call
would let a registrant make block *construction* expensive for every node, for
free, whether or not the automaton ever fires. Keep the gate arithmetic.

### 4.3 Failure isolation — the explicit requirement

Each automaton executes in its own Pact transaction with its own savepoint.
On failure:

1. that automaton's writes roll back;
2. gas actually consumed is debited from its escrow;
3. the failure and its error are recorded in that transaction's output;
4. execution continues to the next automaton;
5. **the block remains valid.**

This is not new machinery. It is exactly what already happens to a failed user
transaction — gas charged, writes rolled back, error in the output. The
automaton path reuses it rather than inventing a parallel one. The only new
thing is that the *failure is still consensus-relevant*: every node must agree
that it failed and agree on the error, because the error is in the payload.
Which means error text determinism matters here as much as it does in `01` §2.1.

A policy decision to settle before implementation: should repeated failure
auto-disable an automaton? **Yes** — after N consecutive failures it should be
marked paused in the registry. Otherwise a permanently-broken automaton burns
its escrow in full, one block at a time, producing a failed transaction in every
block forever. N should be small (3) and resuming should require an explicit
re-enable.

### 4.4 Authority — what can an automaton do?

The subtlest problem. **An automaton has no signer.** Nobody signs at firing
time, so it cannot carry the registrant's keyset signature, so `enforce-guard`
on a user keyset cannot succeed. Two viable models:

**(a) Pre-installed managed capability.** At registration the owner signs a
capability with a total budget — say `(TRANSFER from to 1000.0)` as a managed
cap — and each firing consumes from the managed amount. Pact's managed
capabilities with a `defcap` manager function are a genuinely good fit for this,
because the depletion logic already exists and is already consensus-safe.

**(b) Module-guard execution.** The automaton runs *as the module*, not as a
user. It may only call code in a module whose own governance it satisfies, and
that module uses `with-capability` on its own module guard.

**Recommend (b) as the primary model**, with (a) available for the narrower
"spend from my account on a schedule" case. (b) has the cleaner security story:
the authority boundary is the module's published code, which is auditable by
anyone, rather than a capability granted in a transaction nobody will re-read.
It also means the blast radius of a compromised registry is bounded by what the
target modules allow, instead of by what owners once signed.

Either way, the registry must store **what the automaton may invoke**, not
arbitrary code — a module reference, a function name, and literal arguments.
Not a code string. An automaton that can execute arbitrary submitted Pact at
module authority is a privilege-escalation primitive.

---

## 5. Resource bounds

- **A per-block automaton gas cap, carved out of the 2,000,000 block limit, not
  added to it.** Otherwise automatons inflate the effective block size and every
  node's per-block cost rises without the limit reflecting it. Suggest starting
  at 10% and tuning.
- **Round-robin across heights when the eligible set exceeds the cap.** Eligible
  automatons that do not fit this block are deferred, deterministically, by the
  same `(registrationHeight, automatonId)` order, with a cursor stored in the
  registry. Never drop silently.
- **A registration fee, and a registry size cap.** Registration writes a
  permanent row that every node evaluates every block. It must cost more than a
  normal write.
- **A minimum period.** An automaton firing every block is a standing tax on
  block production. Floor it at, say, 120 blocks (one hour) initially.

---

## 6. Reorgs

An automaton that fired in an orphaned block un-fires: its state changes roll
back with everything else in that block, and it becomes eligible again on the
replacement block at the same height. This is automatic and correct.

The exposure is the same as any transaction's, with one wrinkle: an automaton
performing a cross-chain transfer (SPV) initiates on one chain and completes on
another, and a reorg of the initiating chain after the completion has been
submitted is the standard cross-chain reorg hazard. Nothing automaton-specific,
but automaton owners will not be thinking about it. Document it.

---

## 7. Staged rollout — the part that makes this safe

The registry can be built and proven **before any consensus change**, which is
unusual and should be exploited.

**Stage 1 — contract only, no node change.** Deploy the automaton registry as an
ordinary Pact module: the table, the registration and cancellation functions,
the escrow accounting, the eligibility predicate as a *read-only* function, the
authority model. The existing cronotons keep firing the actions, but now they
read the on-chain registry to decide what to fire, and the escrow debits
happen on-chain.

This gets the entire data model, the economics and the authority design into
production and under real use, with the server still in the loop. Everything
except autonomy is testable, and any design error surfaces while it is still
cheap to fix with a contract upgrade.

**Stage 2 — node-side firing, fork-gated.** The node begins computing
`automatonsForHeight` from the same registry and injecting the prefix. Cronotons
are switched off at the fork height. Their failure mode inverts: they are no
longer the mechanism, they are a monitor that alerts if the chain *stops* firing.

**Stage 3 — cronotons retired**, once stage 2 has run long enough to trust.

The fork gate rules from `01` §3A apply in full: the height must stay ahead of
the tip, must not be at genesis, and — because the catch-all is still
`_ -> AllChains ForkAtGenesis` — the new constructor must get an explicit Stoa
entry or it brick-activates at genesis.

---

## 8. What this is worth

Of the six motivations, this is the one that:

- removes an operational dependency rather than adding a feature;
- needs no change to Pact, to the payload format, to the explorer, or to
  wallets;
- can be two-thirds built and proven before any consensus change;
- has working prior art in two production systems to copy from.

It is also the only one that is genuinely novel in our neighbourhood. If
exactly one thing on the list gets built, it should probably be this —
and notably, **it does not require Pact 6 at all.**
