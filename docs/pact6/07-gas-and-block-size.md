# 07 — Gas composition, payload pricing, and block size

Status: **research / design only**, same as the rest of this folder.
Opened 2026-12-26.

This file is the workstream `01`–`06` do not cover: how block capacity is
*denominated*. It matters more than its late arrival suggests, because the
README's verdict on motivation 4 — a faster Pact "raises throughput by exactly
zero, because block capacity is denominated in gas" — is a statement about
**this** file's subject, not about the evaluator. Change the denomination and
that verdict changes with it.

---

## 1. The premise, verified

Gas on a transaction is two different things added together:

    initialGas = ceiling (sizeCost + sizePenaltyCost + sigsCost)   -- "payload gas"
    + execution gas charged by the evaluator                        -- "computational gas"

Both are charged against one budget, `_versionMaxBlockGasLimit`, which on Stoa
is **2,000,000** ([`Stoa.hs:114`](../../src/Chainweb/Version/Stoa.hs:114)).

`initialGasOf` ([`Pact5/TransactionExec.hs:967`](../../src/Chainweb/Pact5/TransactionExec.hs:967)):

    sizeCost        = feePerByte * (rawPayloadSizeFactor * rawSize
                                 + proofSizeFactor      * proofSize
                                 + signatureSizeFactor  * sigsSize)
    sizePenaltyCost = sizePenalty sizeCost

and in all three gas models
([`InitialGasModel.hs`](../../src/Chainweb/Pact5/InitialGasModel.hs)):

    _feePerByte  = 0.01
    _sizePenalty = \x -> (x / 512) ^ (7 :: Integer)

So with `feePerByte = 0.01`, payload gas is

    0.01 * bytes  +  (bytes / 51200) ^ 7

**The 2.5 µs/gas figure applies only to the execution term.** A transaction
whose gas is mostly `initialGas` does not take proportional wall-clock time:
the bytes are parsed once, not evaluated. The inference that 2,000,000 gas
implies ~5 s of computation is therefore an upper bound that only a
compute-saturated block approaches.

---

## 2. What the 7th power actually costs — measured, not estimated

| payload | linear term | 7th-power term | total gas | share of 2.0 M cap |
|---|---|---|---|---|
| 50 KB | 512 | 1 | 513 | 0.03% |
| 100 KB | 1,024 | 128 | 1,152 | 0.06% |
| 200 KB | 2,048 | 16,384 | 18,432 | 0.92% |
| 250 KB | 2,560 | 78,125 | 80,685 | 4.03% |
| 300 KB | 3,072 | 279,936 | 283,008 | 14.15% |
| 350 KB | 3,584 | 823,543 | 827,127 | 41.36% |
| **400 KB** | 4,096 | 2,097,152 | **2,101,248** | **105%** |
| 1 MB | 10,486 | 1,511,157,275 | 1.51 **billion** | 75,558% |
| 2 MB | 20,972 | 193,428,131,138 | 193 **billion** | 9,671,408% |

Maximum single-transaction payload, by cap:

| | cap | max payload |
|---|---|---|
| Kadena mainnet | 180,000 | **281.0 KB** |
| Stoa default | 1,600,000 | 384.7 KB |
| **Stoa max** | **2,000,000** | **397.2 KB** |

### 2.1 The conclusion that redirects the proposal

**Stoa carries 11.1× Kadena's gas cap and gets 1.41× the payload for it.**

The binding constraint on payload is not the block limit. It is the exponent.
Separating computational and payload budgets — giving payload its own 2,000,000
— moves the ceiling from 397 KB to 397 KB, because the same curve applies inside
the new budget. A 2 MB module needs ~193 billion gas; no limit split reaches it.

> **The lever is the penalty function, not the limit split.**

This does not refute the original observation — payload gas and computational
gas genuinely do measure different real costs, and the audit's F-12 is a
*separate* proof that the pricing is wrong in the other direction. It relocates
the fix.

---

## 3. The finding that reframes everything: there is no size limit

Searched for a byte-denominated transaction or block limit. **There is none.**

- `_inmemTxBlockSizeLimit` ([`InMemTypes.hs:64`](../../src/Chainweb/Mempool/InMemTypes.hs:64))
  is typed `GasLimit`, not bytes, and is set to the block gas limit
  ([`Chainweb.hs:276`](../../src/Chainweb/Chainweb.hs:276)). The mempool's
  "size" check at [`InMem.hs:432`](../../src/Chainweb/Mempool/InMem.hs:432) is a
  gas check wearing the word *size*.
- The **only** byte ceilings in the system are the HTTP request limiters, and
  both are exactly **2 MB**:
  - service API — [`Chainweb.hs:968`](../../src/Chainweb/Chainweb.hs:968)
  - P2P API — [`P2P/Node/Configuration.hs:114`](../../src/P2P/Node/Configuration.hs:114)

So chainweb does not have a block size limit. It has a gas curve acting as one,
plus an incidental 2 MB transport ceiling in middleware that no protocol rule
references — and whose own comment asks *"can we make this smaller and still let
the mempool work?"*

**The 2 MB figure proposed from proof-of-work intuition is already the de facto
ceiling, arrived at independently.** That is a strong argument for making it
explicit and protocol-level rather than incidental and transport-level.

---

## 4. Design directions

### A. Make size explicit, price it linearly
Replace `(x/512)^7` with a linear or mildly superlinear byte price, and add a
real byte cap per transaction and per block (2 MB is the value the transport
already enforces). Achieves the anti-storage goal the exponent was built for —
you cannot exceed the cap at any price — with a cost model that is legible and
does not price a 400 KB module at the whole block.

### B. Two budgets
Computational gas against `_versionMaxBlockGasLimit`; payload bytes against a
separate byte budget. **Only works in combination with A** — see §2.1.

### C. Dynamic, Monero-style
Block size bounded by a function of the median of the last N, with a penalty
above it. Adapts to real capacity; much harder to reason about, interacts with
difficulty adjustment, and Stoa has no emergency difficulty adjustment.

**Recommendation: A, with B as the follow-on.** C is a research note, not a
candidate for this cycle.

---

## 5. Why this is the keystone, not a side quest

The README establishes that a faster evaluator yields no throughput gain,
because capacity is denominated in gas. That makes this workstream the
precondition for motivation 4 having any value at all:

1. **It is what makes optimisation pay.** Re-denominating capacity in the
   resources that are actually scarce — CPU time, bytes on the wire — is what
   converts a faster evaluator into more transactions per block.
2. **It gates the post-quantum work.** `Q3a` identifies signature size as the
   binding constraint on SLH-DSA. Confirmed, with a refinement: signature bytes
   *are* priced (`_signatureSizeFactor = 1.0` in `post32GasModel`) but the
   exponent is negligible at those sizes — 90 KB of signatures costs ~983 gas.
   So `Q3a`'s conclusion stands; the obstacle is transport and propagation,
   which is exactly what an explicit size limit is for.
3. **It needs no new language.** Gas models are already fork-versioned per
   height (`pre31`/`post31`/`post32GasModel`). A `stoaGasModel` is an additive
   change to machinery that has shipped three times.

---

## 6. Open questions

**Q20 (P0). Measure, do not inherit.** Benchmark payload-dominated versus
compute-dominated blocks on our own hardware: wall-clock to validate a block of
N × 300 KB deployments versus one saturated with execution gas. The entire
premise is that these differ by a wide margin. Pairs with `Q1`.

**Q21 (P0). What does a 2 MB block actually cost on our topology?** Propagation
across 10 braided chains at a 30 s block delay, and the orphan rate it produces.
Braiding means a slow chain stalls its neighbours, so the cost is not per-chain.
Measurable on Homunculus with an artificial second node.

**Q22 (P1). Is module deployment really compute-light?** The assumption is that
a deployment is "payload, no computation". Deployment parses, typechecks and
persists the module, and every later load deserialises it. Quantify before
pricing deployment as if it were inert bytes.

**Q23 (P1). Does an explicit size limit subsume the exponent, or complement it?**
If a hard cap makes storage abuse impossible, the exponent's remaining job is
only to price the approach to the cap — a much weaker requirement.

**Q24 (P2). Interaction with the Yin engine.** `StoaMinGasPrice` makes the
minimum price a function of time. Re-denominating what gas *measures* changes
what that floor prices. Both must be reasoned about together.

**Q25 (P2). Does F-12's fix change this?** F-12 charges the delta while
re-encoding the whole row. Its fix changes what a write costs. Settle F-12
first — it is in the audit release, which ships before any of this.
