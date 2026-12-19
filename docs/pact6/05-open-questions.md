# 05 — Open questions

Consolidates the incoming post-quantum handoff's research tasks with the ones
raised by `01`–`04`. Answered items are kept, marked, with the answer — so
nobody re-runs them.

Priority column: **P0** blocks other work, **P1** needed before a decision,
**P2** needed before implementation, **P3** background.

---

## Answered in this tree (2026-12-19)

| id | Question | Answer |
|---|---|---|
| **R6** | Can `coin.rotate` replace a guard with a *different* scheme's keyset, keeping the account name? | **No.** `enforce (or (not (is-principal account)) (validate-principal new-guard account))` — [`coin.pact:322`](../../pact/coin-contract/coin.pact:322), and identically in Stoa's `UEV_PureRotate` [`new-coin.pact:627`](../../pact/stoa-coin/new-coin.pact:627). Principal accounts may only rotate *back to their own derived guard*. Vanity accounts rotate freely. This is the handoff's feared outcome. Mitigation in [`02`](02-primitives-drawer.md) §4. |
| — | Are mining algorithms in Pact? | **No.** Type-level hardcoded `Blake2s_256` in chainweb: [`Internal.hs:982`](../../src/Chainweb/BlockHeader/Internal.hs:982), [`Miners.hs:154`](../../src/Chainweb/Miner/Miners.hs:154). |
| — | Is coinbase failure fatal? | **Yes, unconditionally, under Pact 5** — [`ExecBlock.hs:639`](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:639). Pact 4's `EnforceCoinbaseFailure` escape hatch no longer exists. |
| — | Does `mod-inverse` exist? | **No.** No hits in `src/` or `pact/`. |
| — | Has Stoa ever executed a Pact 4 block? | **No.** `Pact5Fork` resolves via `_ -> AllChains ForkAtGenesis`. Both engines are nonetheless linked and dispatched. |
| — | Which pact forks are we pinned to? | **Our own**, not `kadena-io`: `StoaChain/pact` @ `ef859d8b`, `StoaChain/pact-5` @ `72f42760`. Corrects the handoff. |
| — | Has Stoa exercised mid-chain fork machinery? | **Yes, twice** — `Chainweb32` @ 516,500 and `StoaMinGasPrice` @ 600,000. Corrects the handoff's risk note. |
| **R10/Q11** | Does Chainweb's transaction hash cover the signature? | **No.** It covers `_cmdPayload` only — `verifyHash @'Blake2b_256 (_cmdHash cmd) payloadBS` at [`PactService.hs:815`](../../src/Chainweb/Pact/PactService.hs:815). So a malleable scheme yields two valid signatures under **one request key**. Not exploitable for a SUF-CMA scheme; becomes a hard requirement on any future L2 addition. |
| — | How wide is the transaction hash? | **Blake2b-256**, in three places ([`PactService.hs:815`](../../src/Chainweb/Pact/PactService.hs:815), [`Server.hs:416`](../../src/Chainweb/Pact/RestAPI/Server.hs:416), [`Validations.hs:250`](../../src/Chainweb/Pact4/Validations.hs:250)). Confirms the premise of proposal Phase 2 — see [`06`](06-kadena-proposal.md) §2. |
| — | Where do `q:` / `x:` prefixes come from? | **KDA Community Edition's proposal**, not the handoff author's invention as its note stated. Still not present in any code. Provenance established; status still community, not KIP. |

---

## P0 — blocking

**Q1. Profile a real Stoa block.** What fraction of block execution time is
actually inside the Pact evaluator, versus signature verification, merkle
hashing, SQLite, payload serialisation, mempool and P2P?
*Why it blocks:* it is the entire empirical basis for motivation 4. If the
evaluator is a small share, the performance argument for a rewrite is answered
and Pact 6 must justify itself on the maintainability grounds in the README
instead. Cheap to run; gates the largest item on the list.
*Where:* Homunculus, against cloned live state.

**Q2 (was R1). Three-way diff of the pact pins.** `StoaChain/pact` @ `ef859d8b`
and `StoaChain/pact-5` @ `72f42760`, against their fork points, against
`kadena-io` HEAD.
*Why it blocks:* three separate things ride on it — (a) has Kadena landed
post-quantum scheme work, in which case motivation 3 is a rebase rather than a
build; (b) what local changes do we already carry that an upstream rebase would
conflict with; (c) whether anything from our audit has been silently fixed
upstream. The handoff called this the highest-value single action and that is
still right, with the correction that it is now three-way rather than two-way.
*Note:* policy is to patch only from tagged upstream releases, never open PRs,
and nothing has been released since 3.2.1 — so "landed upstream" means "landed
on `master`, unreleased", which does not change what we ship but does change what
we should write ourselves.

**Q3. Convert the fork table's catch-all to an exhaustive match.** Not a
question so much as a standing hazard: `_ -> AllChains ForkAtGenesis` means any
new fork constructor — ours or from a rebase — activates at genesis on Stoa and
retroactively rewrites history.
*Why it blocks:* every item on the six-item list adds a fork constructor.
*Resolution:* make a missing entry a compile error. Small, safe, independently
valuable, no fork needed.

**Q3a (escalated from Q5/R4). Transaction size limit and propagation.** Moved to
P0 because it now **blocks proposal Phase 1 outright**, not merely a decision.
An SLH-DSA-256s signature is 29,792 B; an `x:` multisig with three signers
carries ~90 KB in one transaction. Gas does not price this — SLH-DSA
verification is cheap, and gas is charged on verification — so the protocol's
own cost control is blind to the constraint that actually binds.
*Needed:* the current maximum transaction size (not found by grep in
`Mempool.hs` or `Pact4/Validations.hs` — locate it properly), and measured
propagation behaviour at a 30 s block delay.
*Possible outcome, and a fine one:* 128s and 192s are adoptable and 256s is not.
That would also defer proposal Phase 2 indefinitely, since at 128s the signature
and the 256-bit hash are both Category 1 and matched.

**Q3b. Prefixes or rotation — settle it.** [`06`](06-kadena-proposal.md) §1.5.
`q:`/`x:` new principal kinds (every existing holder moves funds) versus relaxing
rotation so a `k:` account can acquire additional required keys in place. The
two designs are **mutually exclusive**, both have live advocates, and almost
everything else in the post-quantum plan hangs off the answer — including
whether Q7 is load-bearing or moot.
*Why P0:* it determines the registry of principal kinds, the wallet work, the
exchange-integration impact, and whether any existing account can be protected
without its holder acting.

---

## P1 — needed before a decision

**Q4 (was R3). Enumerate every file the `chainweb221Pact` fork touched to add
WebAuthn.** That list is the work plan for adding ML-DSA. Include the `pact`-side
`PPKScheme` changes, not just chainweb.

**Q5 — escalated to P0 as Q3a.** See above. Left here as a signpost: it is no
longer a "before a decision" item, it gates proposal Phase 1 entirely.

**Q6 (was R5). Gas schedule for signature verification.** Today's cost, and
projected ML-DSA / SLH-DSA cost. Note the asymmetry: SLH-DSA is slow to **sign**
and fast to **verify**, and gas is charged on verification — so the gas story may
be much better than the size story. Confirm rather than assume.

**Q7. Is the `UEV_PureRotate` superset-relaxation sound?** Proposal in
[`02`](02-primitives-drawer.md) §4: permit a principal account to rotate to a
`keys-all` guard that still *requires* the original key. Needs a security review
answering: does it create any account whose name misrepresents its control? Does
it interact with `enforce-reserved` / `check-reserved`? Must it be restricted to
`keys-all` targets, and what breaks if someone targets `keys-any`?
*Why it matters:* without it, no existing `k:` account can ever become
post-quantum protected except by moving funds. With it, every account can, via a
contract upgrade and no node change. Probably the highest-value single piece of
work in the post-quantum effort.

**Q8. Snapshot or no snapshot — settle it.** [`01`](01-migration.md) recommends
state snapshot with offline replay attestation, against the stated preference
for historical replay. Everything in `02`–`04` assumes that conclusion. If it is
rejected, `01` §2 is where to argue.
*Coupled to Q7:* a snapshot is the one moment guards can be rewritten wholesale
without asking any holder. If a snapshot happens, the PQ guard migration should
ride on it; if not, Q7 becomes load-bearing.

**Q9 (was R7). Status of FIPS 206 / FN-DSA.** Has it finalised since the
handoff? If so the size analysis changes substantially and
[`02`](02-primitives-drawer.md) §3.2 needs revisiting — though the floating-point
determinism objection stands independently of standardisation status.

---

## P2 — needed before implementation

**Q10 (was R9). Implementation sourcing for ML-DSA / SLH-DSA.** Is there a
reviewed constant-time Haskell implementation, or does this mean FFI to `liboqs`
or a Rust crate? What does that do to the build, to reproducibility, and to
cross-platform determinism?
*Specific concern:* the node build was not reproducible at all until a freeze
file was recovered from the fleet image. An FFI dependency reopens that unless
the pinning is deliberate from day one.

**Q11 (was R10) — half answered.** The hash question is settled: it covers
`_cmdPayload` only, **not** the signature (see the answered table). Consequence
is the inverse of what was feared — not two request keys for one transaction,
but **one request key for two valid signatures**, so a third party can
rebroadcast a mutated form of someone's transaction.
*Still open:* is ML-DSA strongly unforgeable (SUF-CMA) as specified in FIPS 204,
and is SLH-DSA? Not exploitable for a SUF-CMA scheme, so this becomes a
**standing acceptance requirement** on every L2 scheme rather than a one-off
check: no malleable scheme may be adopted while the hash excludes the signature.

**Q11a. Does widening the transaction hash break request keys everywhere?**
Proposal Phase 2 ([`06`](06-kadena-proposal.md) §2.4). The transaction hash *is*
the request key — what `/poll` and `/listen` consume, what explorers index, what
wallets store, what integrations log. Supporting both 256 and 512 bit widths
means every consumer must handle variable-length request keys, which breaks any
fixed-width column downstream.
*Needed:* an inventory of what consumes request keys and in what format, before
Phase 2 is costed. Larger ecosystem impact than Phase 1, because Phase 1 adds an
option nobody must take while Phase 2 changes an identifier everybody handles.

**Q11b. Phase 3 — is there any threat model at all?**
[`06`](06-kadena-proposal.md) §3 argues there is not: Grover against PoW is a
quadratic per-device speedup that does not compose with ASIC-farm parallelism
and shows up as hashrate, which difficulty adjustment absorbs by construction;
and a block-hash collision still needs valid work for the substitute.
*Open only as an invitation to refute.* If nobody can produce a threat model
that difficulty adjustment does not answer, Phase 3 is closed. If it ever
proceeds, it must share a fork with [`04`](04-mining-drawer.md)'s header change —
nobody pays for a header fork twice.

**Q12 (was R8). Confirm SLH-DSA 'f' parameter-set sizes** from the FIPS 205
text, not secondary sources. The 's' sizes in the handoff are verified; the 'f'
numbers are not.

**Q13. Automaton authority model — settle (a) vs (b).**
[`03`](03-automatons.md) §4.4 recommends module-guard execution over
pre-installed managed capabilities. Needs a decision before the Stage 1 contract
is written, because it determines the registry schema.

**Q14. Automaton gas cap sizing.** What fraction of the 2,000,000 block limit
should automatons be allowed? Starting proposal 10%. Needs a model of expected
registry size and firing frequency.

**Q15. Does `cwtools/compact` output everything a re-genesis needs?** It
collapses Pact state to latest-row-per-key. Does that include every user-defined
table, every module, every keyset, every pact (defpact) continuation in flight?
An in-flight cross-chain transfer at the snapshot height is the awkward case:
initiated on one chain, not yet completed on another.
*This is a real correctness question for [`01`](01-migration.md) §3B and it has
not been asked before.*

**Q16. State growth budget under dual-family guards.** ~60x on the guard field
per account ([`02`](02-primitives-drawer.md) §6). What does that do to the
`compact` figure — Phase 0's 155 MB is an Ed25519-world number — and to RocksDB
and SQLite growth at the current account-creation rate?

---

## P3 — background

**Q17 (was R2). Is there a KIP for post-quantum signatures?** Status, and what
it specifies. Everything currently held about Kadena's intentions came from a
community Medium article, not a primary source, and is unverified.

**Q18. Normalisation policy for multi-algo cumulative work.**
[`04`](04-mining-drawer.md) §2: there is no physically correct exchange rate
between a Blake2s hash and any other algorithm's hash. Any mapping is a
governance parameter. What is the policy, and what stops an attacker buying work
at a discount through an overvalued cheap algorithm?

**Q19. Emergency difficulty adjustment.** A prerequisite for multi-algo
([`04`](04-mining-drawer.md) §4) and independently valuable. Does any upstream
design exist to borrow, or is this ours to specify?

**Q20. Does Pact 6 keep the Pact 4 `Command` wire envelope?**
[`01`](01-migration.md) §5 argues it should, because it makes the change
invisible to anything that only submits and polls — which is most of the
ecosystem. Slightly absurd, probably correct, worth deciding deliberately rather
than discovering late.

---

## Not questions — closed

- **QKD.** Produces shared symmetric key material between two fixed endpoints.
  No signatures. Cannot authenticate a transaction. Unrelated; recorded only
  because the handoff originated in a QKD folder and the association will recur.
- **Bigger classical keys.** Shor's algorithm scales polynomially in key size.
  A 1600-bit ECC key is a constant factor, not a security level. DALOS is worth
  adding as an L1 builtin on its own merits and provides zero quantum
  resistance.
- **Stateful hash-based signatures (XMSS, LMS) for user accounts.** Signing
  twice with one key leaks it; a wallet restored from an old backup silently
  self-destructs. Disqualifying. Expect the proposal to recur because the key
  sizes are attractive.
