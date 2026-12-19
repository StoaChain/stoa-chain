# 04 — Mining algorithm drawer (multi-algo PoW)

> "I don't know if the mining algorithms are also here in the pact code, like
> the blake2s the chain currently mines on, but if they are, they have to be
> moved in a similar modularized drawer."

---

## 1. Answer to the question as asked: no, it is not in Pact

Mining has nothing to do with Pact. The PoW hash is in chainweb, and it is
**hardcoded at the type level** in two places:

[`BlockHeader/Internal.hs:982`](../../src/Chainweb/BlockHeader/Internal.hs:982)
```haskell
_blockPow :: BlockHeader -> PowHash
_blockPow h = cryptoHash @Blake2s_256
```

[`Miner/Miners.hs:154`](../../src/Chainweb/Miner/Miners.hs:154)
```haskell
go = mine @Blake2s_256 (Nonce 0)
```

`Chainweb.PowHash` wraps the digest as a 32-byte `ShortByteString` and is
algorithm-agnostic in its *representation* — `powHashBytesCount` is a type-level
natural. So the container is already generic; the choice of algorithm is not.
Blake2b-256 also appears, but only as Pact's *transaction* hash, which is
unrelated to mining.

So a drawer is possible. It is the heaviest item on the list, for reasons that
have nothing to do with the hash function.

---

## 2. The requirement that makes or breaks it

> "through a common denominator scoring engine, all such miners can mine the
> network"

The instinct is right, and the implementation of "common denominator" is the
whole problem. There is exactly one way it works and several ways it fails.

**A single difficulty shared across multiple algorithms collapses immediately.**
Miners mine whichever algorithm offers the most expected reward per unit cost.
If all algorithms face the same target, the cheapest-per-hash algorithm takes
essentially 100% of blocks within hours, and the others are decorative. Worse,
"cheapest" tracks hardware markets, so the winner changes without warning and
the chain's security profile changes with it.

**The working design is independent difficulty per algorithm, each retargeted to
hit its own share of blocks.** This is what Myriadcoin and DigiByte do, and it
is the actual content of "common denominator scoring engine": every algorithm
gets its own difficulty adjustment, tuned so that algorithm *i* produces its
target fraction of blocks. A miner on any algorithm then faces a difficulty that
reflects that algorithm's own hashrate, and no algorithm can crowd out the
others.

Consequences that follow directly:

- Difficulty becomes a **vector**, not a scalar. `Chainweb.Difficulty` and the
  retargeting logic change shape, and so does every place that compares or sums
  work.
- **Cumulative work across algorithms needs a common unit.** Comparing two cuts
  requires comparing total accumulated work, and work done under algorithm A must
  be commensurable with work done under algorithm B. This is the genuinely hard
  design question, and the honest answer is that any mapping is a *policy choice*
  — there is no physically correct exchange rate between a Blake2s hash and a
  RandomX hash. Pick a normalisation, write down why, and accept that it is a
  governance parameter.
- Fork-choice gets a new attack surface: if the normalisation overvalues a
  cheap algorithm, an attacker buys work at a discount.

---

## 3. Header changes

The algorithm used must be committed in the header, or validators cannot know
which hash to check.

`BlockHeader` already carries a 64-bit field that is *almost* right:
`_blockFlags :: ForkState` — a `Word64`, encoded little-endian
([`ForkState.hs:96`](../../src/Chainweb/ForkState.hs:96)), present in the merkle
log and in the binary encoding
([`Internal.hs:848`](../../src/Chainweb/BlockHeader/Internal.hs:848)).

**Do not repurpose its bits.** That field is semantically claimed by upstream's
miner fork-voting mechanism — the same mechanism documented in
[`docs/stoa/miner-fork-voting.md`](../stoa/miner-fork-voting.md) — and
overloading a voting field with an algorithm tag will collide the first time a
fork vote is held. Allocate explicitly, as its own field, and accept that this
is a **block header hard fork**: the header encoding changes, the merkle log
instance changes, every peer must upgrade in lockstep, and headers already on
disk must still decode under the old shape (height-gated decode, as the payload
serialiser already does for Pact state).

A header fork is the single most invasive change on the whole six-item list. It
is strictly worse than a Pact fork, because it breaks P2P wire compatibility
rather than just execution semantics.

---

## 4. The Stoa-specific danger

**Stoa has no emergency difficulty adjustment.** On a single-algorithm chain,
losing most of the hashrate means blocks slow down until the next retarget, and
if the loss is severe enough the chain effectively halts until the retarget
arrives — which it cannot, because the retarget needs blocks.

Multi-algo makes this *more* likely, not less, because it multiplies the number
of ways it can happen. Each algorithm has its own hashrate and its own
difficulty. If one algorithm's miners leave — a pool shuts down, an ASIC
generation retires, a more profitable chain appears — that algorithm's share of
blocks stalls and its difficulty cannot fall until its own blocks arrive.
On a single-algo chain that is a chain halt. On a multi-algo chain it is a
partial halt that degrades block time by that algorithm's share, which is less
catastrophic but far more likely, because there are now N ways for it to happen
instead of one.

> **Emergency difficulty adjustment must land before multi-algo, not after.**

This is a hard sequencing constraint, not a preference. It is also independently
valuable — the chain should have it regardless — and it is much smaller work.

---

## 5. Braiding interaction

Chainweb produces blocks across a 20-chain braid, and cut advancement depends on
all chains progressing. An unanswered design question:

**Is algorithm choice per-chain or global?**

- *Global* (any miner may mine any chain with any algorithm) is simpler and
  keeps the braid homogeneous, but means per-algorithm difficulty must be
  tracked per chain — 20 chains x N algorithms difficulty values.
- *Per-chain* (chain 0 is Blake2s, chain 1 is RandomX, …) is tempting and
  **should be rejected**: it makes individual chains independently attackable at
  a fraction of total hashrate, and the braid's security depends on its weakest
  chain, since a cut cannot advance past a stalled chain.

Global, with per-chain-per-algorithm difficulty. Note that this multiplies the
difficulty state by N and touches every cut comparison.

---

## 6. Honest assessment

| | |
|---|---|
| **Feasible?** | Yes. Several chains have shipped it. |
| **Connected to Pact 6?** | Not at all. Different subsystem, different fork type, no shared code. |
| **Cost** | Highest of the six items: block header hard fork + difficulty redesign + fork-choice normalisation policy + miner API + the whole external mining-client ecosystem. |
| **Prerequisite** | Emergency difficulty adjustment. Non-negotiable (§4). |
| **Sequence** | Last. |

The stated benefit — "multiple miner types secure the network, people use
whatever kind they find useful" — is real, and the decentralisation argument for
it is sound. But it should be evaluated against its actual alternative, which is
"one algorithm, more miners on it." Multi-algo divides hashrate across
algorithms; it does not multiply it. A chain with 100 units of hashrate split
five ways has five attack surfaces at 20 units each, and an attacker only needs
to beat one algorithm's share to disrupt the braid. The decentralisation gain is
in *who can participate*; the security cost is in *how concentrated each
algorithm's share becomes*. Both are real and they point in opposite directions.

Worth doing eventually. Worth doing after everything else on the list.
