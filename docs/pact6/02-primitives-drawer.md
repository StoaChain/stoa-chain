# 02 — The primitives drawer

Covers motivations 1 (DALOS curve), 2 (missing math) and 3 (post-quantum
signatures), plus the incoming PQ handoff, re-verified against this tree.

---

## 1. Three layers, routinely conflated

The word "cryptographic primitive" is doing three different jobs in the
motivation list. They have different homes, different risk, and different
change processes. Conflating them is how this kind of project goes wrong.

| Layer | What it is | Where it lives | What breaks if it is wrong |
|---|---|---|---|
| **L1 — Pact builtins** | Arithmetic and curve operations callable from contract code: `mod-inverse`, point addition, scalar multiply over a named curve | `CoreBuiltin` enum + eval case + gas table, in `pact-5` | A contract computes a wrong answer. Bad, contained. |
| **L2 — Consensus signature schemes** | Which signature types authorise a transaction | `PPKScheme` in `pact`, registry in [`Guards.hs:310`](../../src/Chainweb/Version/Guards.hs:310) | **Chain split**, or forged authority over accounts. |
| **L3 — Application crypto** | Protocols contracts build *using* L1 | Contract code only | Normal contract bug. |

Motivation 1 (DALOS) is **L1**. Motivation 3 (post-quantum) is **L2**. They are
different projects with almost nothing in common, and the handoff's trap 6.2
exists because people merge them:

> A from-scratch elliptic curve over a prime large enough for 1600-bit keys
> provides **zero** quantum resistance. Shor's algorithm scales polynomially in
> key size. A bigger classical key buys a constant factor, not a security level.

Both are worth doing. Neither helps the other. Keep them in separate gates so a
problem in one does not hold the other hostage.

---

## 2. L1 — additive builtins (motivations 1 and 2)

**This needs no rewrite.** Adding a builtin to Pact 5 is already a small,
well-trodden change:

1. new constructor in `CoreBuiltin`;
2. implementation in the builtin eval table;
3. **a gas table entry** — not optional, see below;
4. `Pact.Core.Builtin` instances (parse, pretty, arity);
5. a fork gate in `chainweb` so the builtin is unresolvable before height H;
6. `.repl` tests (run on AncientIntel — pact 5.4.1 is there; Windows has no pact).

`mod-inverse` does not exist anywhere in `src/` or `pact/` — verified by grep.
It is a genuinely missing, genuinely useful primitive and a good first exercise
of the whole pipeline: small enough to get right, complete enough to prove the
process.

### The gas-table entry is the dangerous part

A builtin with a wrong gas cost is a denial-of-service vector: if `mod-inverse`
on a 2048-bit modulus charges what a 64-bit one costs, a transaction can consume
unbounded real CPU inside its gas budget. Gas must be charged **as a function of
operand size**, benchmarked, not guessed. For modular inverse that means
charging on bit length, and for curve operations on the specific curve, since
field size dominates.

### The fork gate is also not optional

A new builtin changes what programs are *valid*. Before the gate a contract
calling `mod-inverse` fails to resolve the name; after it, it runs. If the
builtin existed from genesis in a newly built binary, replay of historical
blocks could accept a transaction that the chain originally rejected. Same
retroactive-rewrite failure as a fork height in the past. Gate it.

### DALOS specifically

Adding DALOS curve operations as L1 builtins is reasonable and orthogonal to
everything else here. Two notes:

- Scope it as **curve arithmetic available to contracts**, not as a transaction
  signature scheme. If it ever became L2 it would need the determinism
  treatment in §5, and it would still provide no quantum resistance.
- A from-scratch field implementation in consensus code is exactly the category
  that §5 is about. The existing Schnorr verification being "solid work" is not
  the bar; the bar is "every node, every platform, every compiler version
  computes the identical result."

---

## 3. L2 — post-quantum signatures (motivation 3)

### 3.1 The registry already exists

Verified in this tree, unchanged from what the handoff reported:

```haskell
validPPKSchemes :: ChainwebVersion -> ChainId -> BlockHeight -> [PPKScheme]
validPPKSchemes v cid bh =
  if chainweb221Pact v cid bh
  then [ED25519, WebAuthn]
  else [ED25519]
```

WebAuthn (ECDSA/P-256) was added at `chainweb221Pact`. **That diff is the work
plan.** Adding ML-DSA is the same shape of change, not a research project.
Handoff R3 — enumerate every file that fork touched — remains the right first
engineering task.

Touch points, all confirmed present: `PPKScheme` (in `pact`, not chainweb),
`validKeyFormats`, `assertValidateSigs`, `verifyUserSig`, and the explicit
upstream TODO at [`Pact/Utils.hs:91`](../../src/Chainweb/Pact/Utils.hs:91)
where the `k:` principal hard-codes the Ed25519 assumption.

### 3.2 Scheme decisions

> **Superseded in ordering by [`06`](06-kadena-proposal.md) §1.4.** The KDA
> Community Edition proposal argues for SPHINCS+ first, and that argument is
> accepted: **SLH-DSA is adopted first, ML-DSA second.** The dual-family goal in
> §3.3 below is unchanged — it is reached by adding the conservative family
> first rather than the fast one. The per-scheme reasoning below still stands;
> only the sequence changed.

Taking the handoff's survey as read, and deciding rather than re-surveying:

**Adopt ML-DSA-65 as the daily driver.** FIPS 204, 1,952 B public key, 3,309 B
signature. The -44 set is adequate today but the whole point is a 2035 horizon;
-87 triples the state cost for a security level nothing in the threat model
needs. -65 is the defensible middle.

**Adopt SLH-DSA-192s as the insurance policy, not the default.** FIPS 205, 48 B
public key, 16,224 B signature. Its security rests only on hash function
properties, with no structured-lattice assumption. Slow to sign, fast to verify
— and gas is charged on *verification*, so the gas story is much better than the
size story. See R5.

**Do not adopt FN-DSA/FALCON.** The size numbers are the best available by a
wide margin, and the Gaussian sampler needs floating point, which makes
constant-time implementation genuinely hard and has produced real side-channel
results. Floating point in consensus-critical verification is also a determinism
hazard in its own right (§5). Track FIPS 206; do not build on it. If it has
finalised since the handoff, revisit — it changes the size analysis
substantially.

**Do not adopt stateful hash-based schemes (XMSS, LMS) for user accounts, ever.**
Signing twice with the same one-time key leaks the private key. A user restoring
a wallet from an old backup silently destroys their own security. Disqualifying.
Expect this proposal to recur, because the key sizes are attractive.

**Skip code-based and isogeny signatures.** Not standardised; SIKE fell to
classical cryptanalysis in 2022.

### 3.3 Cryptographic-family independence comes free

The handoff's central architectural finding, endorsed without modification: a
Pact keyset holding **one lattice key and one hash-based key** under the
existing `keys-all` predicate requires both signatures to authorise.

```
(define-keyset "..." (read-keyset 'ks))
; ks = { "keys": [<ml-dsa-pk>, <slh-dsa-pk>], "pred": "keys-all" }
```

If lattice assumptions fall, the hash-based key holds. If SHA-2/SHAKE falls,
everything falls and the lattice key is the least of the problem. This is the
strongest available answer to "what if the one scheme we picked is broken," and
it costs one existing predicate — no new guard type, no new predicate, no Pact
language change. **Start here and argue your way off it, not onto it.**

### 3.4 The clock, stated correctly

Three things get conflated; keep them apart.

- **Harvest-now-decrypt-later does not apply to signatures.** It applies to
  encryption. A signature forged in 2035 against a 2026 key matters only if that
  key is still authoritative in 2035.
- Therefore **the migration deadline is set by key lifetime, not data
  lifetime** — and on a blockchain an account's key is authoritative
  indefinitely, until the holder rotates it.
- **NIST IR 8547** (classical signatures deprecated 2030, disallowed 2035) is a
  *compliance* clock, not a cryptanalysis clock. Nothing breaks in 2030;
  institutional counterparties stop being permitted to accept it.

Which makes rotation capability worth more than primitive choice. If every
account can cheaply rotate its guard, the chain can change primitives whenever
it likes. If it cannot, every primitive decision is permanent.

So the handoff was right that R6 is the most important question in the brief.

---

## 4. R6, ANSWERED — and it is the bad answer

**Principal accounts cannot rotate to a different guard.** Verified in both coin
contracts in this tree.

Upstream, [`coin.pact:317`](../../pact/coin-contract/coin.pact:317):

```lisp
(defun rotate:string (account:string new-guard:guard)
  (with-capability (ROTATE account)
    ; Allow rotation only for vanity accounts, or
    ; re-rotating a principal account back to its proper guard
    (enforce (or (not (is-principal account))
                 (validate-principal new-guard account))
      "It is unsafe for principal accounts to rotate their guard")
    ...
```

Stoa's own coin has the identical restriction, refactored into a named
validator — [`new-coin.pact:627`](../../pact/stoa-coin/new-coin.pact:627),
`UEV_PureRotate`, called from `UEV_Rotate`, called from `rotate`. Same `enforce`,
same message.

### Consequences

1. **No `k:` account can ever become post-quantum protected by rotation.** A
   `k:<ed25519-pubkey>` account may only rotate back to its own derived guard.
   `w:` keyset principals are the same.
2. The migration path for existing principal accounts is therefore **transfer
   the balance to a new account**, which requires every holder to act, with a
   wallet that supports the new scheme, before the key they are abandoning
   becomes forgeable.
3. Only **vanity accounts** (non-principal names) can rotate freely today.

This is precisely the "serious structural problem" the handoff feared, and it
should reshape the recommendation as the handoff said it would.

### But it is cheaper to fix than the handoff assumed

The restriction is at the **contract** layer, not the protocol layer. It is an
`enforce` inside `coin`, and Stoa already has an established contract-upgrade
pipeline (`pact/stoa-coin/upgrades/`). No node change is required to relax it.

And there is a relaxation that is sound rather than merely convenient:

> **Permit rotation only to a guard that still requires the original key.**
> A `k:abc` account may rotate to a `keys-all` keyset containing `abc` plus
> additional keys, but not to one that drops `abc`.

That is strictly security-increasing — the new guard is a superset of the old
requirement — and the account name stays honest: "requires key `abc`, among
others." It solves the PQ migration for every existing principal account without
anyone moving funds, and it does not reopen the hole the original `enforce` was
closing (an account named for a key it no longer requires).

The predicate needs care: it must verify that the old key remains *required*
under the new predicate, not merely *present*. Under `keys-all` presence implies
requirement; under `keys-any` or `keys-2` it does not. So the relaxation should
permit only `keys-all` targets, at least initially.

**This belongs in `05-open-questions.md` as a design task with a security review
attached, and it is probably the highest-value single piece of work in the whole
post-quantum effort** — more valuable than the choice of scheme, for exactly the
reason §3.4 gives.

> **In direct competition with the `q:`/`x:` prefix design.** The KDA Community
> Edition proposal answers the same problem by giving post-quantum accounts new
> principal prefixes, which means existing `k:` holders **move their funds**
> rather than rotating in place. The two designs are mutually exclusive and the
> choice is laid out in [`06`](06-kadena-proposal.md) §1.5, which is where it
> should be settled. Do not treat this section and the prefix proposal as
> complementary — they are not.

### The interaction with Pact 6 that nobody has noticed

If a snapshot migration happens at all (`01` §3B), **it is the one moment when
guards can be rewritten wholesale without asking anyone.** Re-genesis emits
every account's row; what guard it emits is a choice.

So the two projects are coupled after all, in exactly one place: either accounts
get migrated to dual-family guards at the snapshot, or they get migrated one
holder at a time over years. If a snapshot is going to happen, the PQ guard
migration should ride along with it. If one is not, the `UEV_PureRotate`
relaxation above becomes load-bearing.

---

## 5. Determinism — the risk almost nobody raises

Every node must agree on whether a signature is valid. A verification
implementation that differs across platforms, compiler versions or FFI bindings
is a **chain-split bug**, not a performance bug.

There is no reviewed, constant-time Haskell implementation of ML-DSA or SLH-DSA
that can simply be depended on (R9 — verify current state). Realistically this
means FFI to `liboqs` or a Rust crate, which puts a C/Rust toolchain into the
node's build, and that collides with something we already fixed once: the node
build was not reproducible until a freeze file was recovered from the fleet
image. Adding an FFI dependency re-opens that wound unless the pinning is done
deliberately.

Requirements for any L2 scheme, non-negotiable:

- **Byte-exact test vectors** from the FIPS specification, run in CI on every
  target platform the fleet uses.
- **A differential harness** across at least two independent implementations,
  fuzzed, including malformed and edge-case encodings — the interesting failures
  are in parsing, not in the mathematics.
- **Encoding validation before verification.** `validKeyFormats` must reject
  anything not canonically encoded, because a scheme that accepts two encodings
  of one key accepts two account names for one owner.
- **No floating point anywhere in the verification path.** (This alone
  disqualifies naive FALCON implementations.)
- **Explicit malleability analysis.** R10: is ML-DSA strongly unforgeable
  (SUF-CMA) as specified in FIPS 204, and does Chainweb's transaction hash cover
  the signature? If the hash excludes the signature and the scheme is malleable,
  the same logical transaction has two request keys.

---

## 6. State cost, budgeted rather than engineered away

Handoff trap 6.1, confirmed by reading the contract: **large public keys cannot
be kept off the ledger by naming.** The guard — containing the literal public
keys — is written into the account row at creation
([`coin.pact:296`](../../pact/coin-contract/coin.pact:296)) and read back by
`details` ([`coin.pact:307`](../../pact/coin-contract/coin.pact:307)). The
account name is a principal *derived from* the guard; it does not replace it.

Today's guard holds a 32-byte Ed25519 key. A dual-family ML-DSA-65 +
SLH-DSA-192s guard holds ~2,000 B. That is roughly **60x on that field, per
account**, and it is unavoidable. Budget it:

> **Softer than written, if SPHINCS+ goes first.** An SLH-DSA public key is
> 32–64 B — the same order as Ed25519, and far smaller than any lattice key. A
> SPHINCS+-only guard barely grows state at all. The cost moves from *permanent
> ledger state* to *transient transaction size*, which is the better place for
> it — except that transaction size is **not gas-priced**, so it needs its own
> limit rather than being controlled by the gas model. See
> [`06`](06-kadena-proposal.md) §1.3.

- state growth per new account, at the fleet's current account creation rate;
- the effect on `compact` output size — Phase 0's 155 MB figure is from an
  Ed25519 world and will not survive the transition unchanged;
- transaction size: an SLH-DSA-192s signature is 16,224 B, and R4 is still open
  on whether that fits the current transaction size limit and what it does to
  block propagation at a 30 s block delay.

The gas story is likely much better than the size story, because SLH-DSA is slow
to sign and fast to verify, and gas is charged on verification. Confirm with R5
before relying on it.

---

## 7. QKD is not related to this

Noted because the handoff came out of a QKD folder and the association will
recur. Quantum key distribution produces shared *symmetric* key material between
two fixed endpoints. It produces no signatures and cannot authenticate a
blockchain transaction. None of it bears on this question.
