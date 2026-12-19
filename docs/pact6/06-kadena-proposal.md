# 06 — The three-phase post-quantum proposal, assessed

A three-phase post-quantum roadmap for Kadena, folded into the research record
and responded to phase by phase.

---

## 0. Provenance — read this before weighting it

The source is **KDA Community Edition**, a community publication. It is not a
KIP, not a Kadena engineering roadmap, and not a commitment by Kadena the
company. Q17 remains open on whether any KIP exists.

This also resolves a loose end from the incoming handoff, which listed the `q:`
and `x:` principal prefixes as "MY PROPOSALS, not existing code" and warned not
to grep for them. They are not the handoff author's invention — they come from
this proposal. The warning still stands (no such prefixes exist in any tree),
but the provenance is now established, and it means the prefix idea has at least
some community circulation behind it rather than none.

Treat the proposal as a serious, well-reasoned community position. Its Phase 2
observation in particular is the sharpest thing in any of the source material we
have, and it identifies a gap that nothing else we have read had noticed.

---

## 1. Phase 1 — SPHINCS+, `q:` and `x:` accounts

> Add SPHINCS+ (SLH-DSA, FIPS 205) alongside Ed25519 in three variants; reserve
> `q:` for single-key SPHINCS+ accounts and `x:` for SPHINCS+ multisig; mixed
> SPHINCS+/Ed25519 multisig continues to use `w:`. Fully backward compatible,
> nobody forced to migrate.

### 1.1 Correct the parameter-set name before it reaches code

The proposal lists "Sha-128s, Sha-196s, Sha-256s". **FIPS 205 has no 196 set.**
The parameter sets are 128s/128f, 192s/192f, 256s/256f. The middle one is
**192s**, not 196s.

This is a typographical slip in prose, but it is exactly the kind that gets
copied verbatim into an enum constructor and then into a wire format, where it
becomes permanent. Flagged here so it does not.

### 1.2 Where the proposal is right

- **Hash-only security is the conservative choice**, and the case for it is
  stronger now than it was a month ago. The lattice papers of 30 Nov 2026 and
  Cloudflare's "galactic" assessment of 1 Dec 2026 do not threaten ML-DSA in
  practice — the constants put the crossover far beyond any realistic target —
  but they are a good argument against a lattice *monoculture*. SPHINCS+ rests
  only on hash function properties. That is a real and durable advantage.
- **The design pedigree is real.** Bernstein and Aumasson are not a marketing
  line; SPHINCS+ has had more adversarial attention from people who break things
  than most candidates got.
- **Backward compatibility framed as "a new option, not a migration" is exactly
  right**, and it is the part most proposals get wrong. Nothing is forced, Ed25519
  stays supported, and long-term storage is the use case that wants this first.
- **Naming post-quantum accounts distinctly has a real benefit** the proposal
  does not state: it makes the chain's post-quantum adoption *auditable from
  outside*. Anyone can count `q:` accounts. With a scheme hidden inside a guard,
  nobody can see adoption without parsing every row.

### 1.3 Where it understates the cost

The proposal's "important drawback" — higher gas consumption and reduced TPS —
is correct but names the smaller half of the problem. The larger half is
**block capacity and propagation**, which is a different constraint:

| Parameter set | Public key | Signature |
|---|---|---|
| SLH-DSA-128s | 32 B | 7,856 B |
| SLH-DSA-192s | 48 B | 16,224 B |
| SLH-DSA-256s | 64 B | **29,792 B** |

An `x:` multisig with three SLH-DSA-256s signers carries roughly **90 KB of
signatures in a single transaction.** At a 30 s block delay that is a
propagation question, not a gas question, and gas does not price it — gas is
charged on verification work, and SLH-DSA verification is *cheap*. So the
protocol's own cost control does not see the thing that actually hurts.

**This escalates Q5 (transaction size limit) from "needed before a decision" to
"blocks Phase 1 entirely."** Until we know the current limit and what a 30 KB
signature does to propagation, Phase 1 cannot be promised at the 256s set.
It may turn out that 128s and 192s are adoptable and 256s is not, which would be
a perfectly good outcome — but it has to be measured, not assumed.

A second understated cost: these keys land in ledger state. A `q:` guard holds a
32–64 B public key, which is actually *smaller* than the handoff's dual-family
estimate and smaller than an ML-DSA key. **On state growth, SPHINCS+ is the best
choice available, not the worst.** The size problem is entirely in the
signature, which is transient, not in the key, which is permanent. That is worth
stating plainly because it inverts the usual intuition and it is a genuine point
in Phase 1's favour.

### 1.4 Where I disagree, and it is not where it looks

My own recommendation in [`02`](02-primitives-drawer.md) §3.2 was ML-DSA-65 as
the daily driver with SLH-DSA-192s as insurance. The proposal says SPHINCS+
only. **These are less opposed than they appear**, and the honest reconciliation
is a sequencing argument rather than a disagreement:

- For **long-term storage**, SPHINCS+ is simply correct. Size does not matter
  for a key you use twice a decade, and the conservatism is worth everything.
- For **daily transactional use**, 8–30 KB per signature is a real tax on a
  chain's throughput, and ML-DSA's 3,309 B is the answer.
- The proposal does not say ML-DSA will never be added. It says SPHINCS+ comes
  first.

**Revised position: adopt the proposal's ordering.** SLH-DSA first, ML-DSA
second as the transactional option, keysets free to combine them. Adding the
conservative family first is defensible on its own terms, and it means that if
the lattice picture ever worsens, the chain never had a window where lattice was
its only post-quantum option.

### 1.5 The real disagreement: `q:`/`x:` prefixes versus rotation

This is the decision that matters, and the proposal and
[`02`](02-primitives-drawer.md) §4 are genuinely incompatible on it.

A principal account's name is **derived from its guard**. So:

- **(a) New prefixes — the proposal.** `q:` and `x:` are new principal kinds for
  new guards. Clean, auditable, no change to what `k:` means. But an existing
  `k:<ed25519>` holder cannot become post-quantum *in place* — they must create
  a `q:` account and **move their funds**. Every holder must act, with a
  post-quantum-capable wallet, before the key they are abandoning becomes
  forgeable. That is the forced migration the proposal's own §1 says it is
  avoiding — avoided for people who do nothing, required of everyone who wants
  protection.
- **(b) Relax rotation —** [`02`](02-primitives-drawer.md) §4. Permit a `k:abc`
  account to rotate to a `keys-all` guard that still *requires* `abc`, plus new
  post-quantum keys. No funds move, no holder is stranded. But `k:abc` now means
  "requires key abc, at minimum" rather than "is exactly key abc," which is a
  semantic change to an existing prefix that tooling may rely on.
- **(c) (b), done coherently.** Relax rotation *and* update `validate-principal`
  so a `k:abc` name validates against any `keys-all` guard whose key set
  contains `abc`. This is the version where the name and the validator agree
  rather than the validator being weakened around the name. It is more work and
  it is the only one of the three that is internally consistent.

**These cannot all be true at once and the choice should be made deliberately.**
My read: (a) is cleaner and will be chosen by anyone optimising for protocol
tidiness; (c) is better for actual holders, which is what the migration is for.
The proposal's backward-compatibility argument is in tension with its own prefix
choice, and that tension is worth putting to its authors.

Note also that (a) and (c) differ in *who bears the cost*: (a) pushes it onto
every account holder, (c) onto the protocol engineers once. For a chain our
size, (c) is the better trade. For Kadena mainnet with exchange integrations
keyed on principal formats, (a) probably is.

### 1.6 NIST Category 1 claim

"Post-quantum ready, Category 1, secure for at least one century" — Category 1
is the claim the parameter sets support, and it is honest. Note that Category 1
is *equivalent to AES-128*, i.e. the floor of the NIST scheme, not a strong
claim. The proposal is upfront that Phases 2 and 3 are what raise it. That is
intellectually honest and it is why the three phases hang together.

---

## 2. Phase 2 — widen transaction hashes to 512 bits

> To avoid creating a weak point for Cat-3 and Cat-5 SPHINCS+ signatures,
> transaction hashes must be extended to 512 bits. Support both 256 and 512 for
> backward compatibility.

### 2.1 This is the best observation in the proposal, and it is correct

Verified in this tree: the transaction hash is **Blake2b-256**, in three
independent places —
[`PactService.hs:815`](../../src/Chainweb/Pact/PactService.hs:815),
[`RestAPI/Server.hs:416`](../../src/Chainweb/Pact/RestAPI/Server.hs:416),
[`Pact4/Validations.hs:250`](../../src/Chainweb/Pact4/Validations.hs:250).

The argument: Grover's algorithm gives a quadratic speedup on preimage search,
so a 256-bit hash offers roughly 2^128 quantum preimage resistance — Category 1.
Signing a Category 5 signature over a Category 1 hash gives you Category 1. The
signature strength is wasted on a commitment that is weaker than it is.

Nothing else in our source material noticed this. It is the kind of gap that
makes a post-quantum migration look complete while leaving the actual security
level unchanged, and it deserves credit.

### 2.2 One correction to the mechanism

The binding constraint is **preimage and second-preimage resistance, not
collision resistance.** Quantum collision finding (BHT and successors) requires
enormous quantum memory and is not considered to offer a practical advantage
over classical birthday search; a 256-bit hash gives ~2^128 collision resistance
against both classical and quantum adversaries. So the reason to widen is
Grover on preimages, and the conclusion stands — but stating it as "collisions"
would be wrong and would invite a correct rebuttal.

### 2.3 A finding that makes Phase 2 more tractable than it sounds

The transaction hash covers **`_cmdPayload` only — not the signatures.** Visible
in the verification call itself:

```haskell
let payloadBS = SB.fromShort (Pact4._cmdPayload $ Pact4.payloadBytes <$> cwtx)
let validated = Pact4.verifyHash @'Pact4.Blake2b_256 (Pact4._cmdHash cmd) payloadBS
```

So widening is a change to how the *payload* is committed, not a restructuring
of the signature envelope. That is a narrower change than "upgrade the
transaction hash" implies.

**This also answers Q11.** Because the hash excludes the signature, a malleable
signature scheme would yield two valid signatures under *the same request key* —
which is good for request-key stability but means a third party can rebroadcast
a mutated form of someone's transaction. For a SUF-CMA scheme this is not
exploitable. It becomes a live concern only if a malleable scheme is ever
adopted, which is now an explicit requirement on any L2 addition.

### 2.4 The cost the proposal does not name

**The transaction hash is the request key.** It is what `/poll` and `/listen`
take, what explorers index, what wallets store in history, and what every
integration logs. Widening it changes the format of the single most
widely-consumed identifier the chain produces.

That is a larger ecosystem break than Phase 1 — Phase 1 adds an option nobody
has to take, while Phase 2 changes an identifier everybody already handles.
Supporting both widths, as the proposal says, is not merely nice; it is the only
way this ships. And "support both" means every consumer must handle
variable-length request keys, which is precisely the kind of change that breaks
a fixed-width column in somebody's database.

### 2.5 Verdict

Correct, worth doing, **after** Phase 1 and gated. Sequence it as a fork of its
own, not bundled, because its blast radius is entirely different from Phase 1's.
Note that it only becomes *necessary* if 192s or 256s are adopted — at 128s the
256-bit hash and the signature are both Category 1 and matched. So Phase 2's
urgency is a function of Phase 1's parameter choice, and if Q5 forces us to
128s, Phase 2 can wait indefinitely.

---

## 3. Phase 3 — widen the block header hash to 512 bits

> The most complex phase, requiring a block header format upgrade. Not
> account-related but supply-related, so no immediate urgency. Completing it
> brings the whole chain to Category 5.

### 3.1 This is where I would push back hardest

The proposal is right that it is the most complex and least urgent. It does not
make the case that it is *worth doing at all*, and I do not think it is.

**What would a quantum adversary actually gain?**

- **Grover against proof of work** is a quadratic speedup on a brute-force
  search. It is well studied and the mainstream conclusion is that it does not
  meaningfully threaten PoW chains: the speedup is per-device, it does not
  compose with the massive parallelism that ASIC farms exploit, and whatever
  advantage it confers shows up as **hashrate**, which the difficulty adjustment
  absorbs by construction. A faster miner is not a break. It is a miner.
- **Finding a block-hash collision** to substitute a different block requires
  producing valid proof of work for the substitute — which is the same work as
  mining it honestly. The hash width is not the binding constraint; the work is.
- **Second-preimage against a historical header** would let an attacker present
  an alternative header with the same hash, but again it must also carry
  sufficient work, and the chain's security against history rewriting rests on
  accumulated work, not on hash width.

So the threat Phase 3 addresses is, as far as I can tell, not a threat. If
quantum mining ever becomes economically real, **the correct response is a
difficulty adjustment, which happens automatically.**

### 3.2 And the cost is the highest on the entire list

`PowHash` is 32 bytes as a **type-level natural**
([`PowHash.hs:57`](../../src/Chainweb/PowHash.hs:57)):

```haskell
type PowHashBytesCount = 32
powHashBytesCount = natVal $ Proxy @PowHashBytesCount
```

Doubling it touches the type level, `decodePowHash`, the merkle log instance,
the header binary encoding, the cut encoding, and the P2P wire format. As
[`04`](04-mining-drawer.md) §3 argues, a block header fork is strictly worse than
a Pact fork, because it breaks *peer compatibility* rather than execution
semantics — every node must upgrade in lockstep, and headers already on disk
must still decode under the old shape.

Highest cost available. Weakest justification on the list.

### 3.3 One thing to preserve from it

If Phase 3 ever does happen, it must be the **same fork** as multi-algo PoW
([`04`](04-mining-drawer.md)), because both require a header format change and
nobody should pay that cost twice. Record it as a constraint now so that
whichever is attempted first does not foreclose the other.

### 3.4 Verdict

**Do not plan it.** Revisit only if a concrete quantum-mining threat model
appears that difficulty adjustment does not answer. If it is ever done, bundle
it with the header fork `04` would need anyway.

---

## 4. Summary

| Phase | Claim | Verdict | Blocked on |
|---|---|---|---|
| **1** — SPHINCS+, `q:`/`x:` | Post-quantum accounts, backward compatible | **Adopt the ordering** (SPHINCS+ first), settle prefixes-vs-rotation (§1.5), fix the 192s typo | **Q5 — transaction size limit.** Now blocking, not deferred. |
| **2** — 512-bit tx hash | Cat-3/5 signatures over a 256-bit hash are wasted | **Correct. Adopt, separately gated, after Phase 1.** Narrower than it sounds (hash excludes signatures) | Request-key format break across the whole ecosystem |
| **3** — 512-bit header hash | Chain-wide Cat 5 | **Do not plan.** Threat is absorbed by difficulty adjustment; cost is the highest on the list | — (if ever, bundle with `04`'s header fork) |

### Net effect on [`02`](02-primitives-drawer.md)

- §3.2's recommendation is **re-ordered, not reversed**: SLH-DSA first, ML-DSA
  second. The dual-family keyset goal is unchanged — it is reached by adding the
  conservative family first instead of the fast one.
- §4's rotation relaxation is now in **direct competition** with the `q:`/`x:`
  prefix design, not complementary to it. §1.5 above is the decision.
- The state-growth worry in §6 is **softer than written** for SPHINCS+: a 32–64 B
  public key is smaller than Ed25519-plus-anything-lattice. The cost moved from
  permanent state to transient transaction size, which is a better place for it
  to be — but transaction size is not gas-priced, so it needs its own limit.
