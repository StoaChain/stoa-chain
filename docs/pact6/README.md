# Pact 6 — preparation folder

Status: **research / design only.** Nothing here is committed to, scheduled, or
gated. No fork constructor has been added. No code outside this folder has been
touched.

Opened 2026-12-19.

---

## What this folder is for

Six motivations were stated for a Pact 6. This folder exists to work out which
of them actually require a new language, what each one costs, and in what order
they should be attempted.

The first and most useful finding is a negative one, recorded up front so nobody
re-derives it:

> **Five of the six motivations do not require Pact 6.**

| # | Motivation | Needs a rewrite? | Where it actually lives |
|---|---|---|---|
| 1 | DALOS curve primitives | **No** | Additive Pact builtin, fork-gated. [`02-primitives-drawer.md`](02-primitives-drawer.md) |
| 2 | Missing math (`mod-inverse`, …) | **No** | Additive Pact builtin + gas table entry. Same doc. |
| 3 | Post-quantum signature schemes | **No** | `validPPKSchemes` registry already exists and already took a second scheme. Same doc, plus [`06`](06-kadena-proposal.md). |
| 4 | Maximum speed / optimisation | — | This *is* the rewrite. See the caveat below. |
| 5 | Fold in our fixes + audit findings | **No** | Normal patching of the current pins. [`_private` note](#audit-carry-forward). |
| 6 | Chain-fired autonomous transactions | **No** | Pure chainweb work. No Pact change at all. [`03-automatons.md`](03-automatons.md) |

Items 1, 2, 3 and 5 are additive changes to the engine we already run. Item 6 is
in `Chainweb.Pact.PactService` and the payload layer, not in Pact. Only item 4
is the rewrite, and the performance case for item 4 is the weakest of the six —
the evaluator is probably no longer the dominant cost in a block, and the
structural wins that produced Pact 4 → 5's factor of ten have already been
spent. See [`01-migration.md`](01-migration.md) §1.

**This does not mean Pact 6 is a bad idea.** It means the honest argument for it
is not speed. The strongest version of the argument is the one implied by the
"no engines in the barn" requirement:

> The node currently links and dispatches **two** interpreters, for a chain that
> has only ever executed one. `Pact5Fork` is at genesis on Stoa. 4,038 lines of
> `Chainweb.Pact4.*` and both the `pact` and `pact-tng` packages are carried for
> history we do not have. Deleting them is a maintainability and audit-surface
> win that stands on its own, independent of any performance claim.

That is a real goal, it is achievable, and [`01-migration.md`](01-migration.md)
is about how. But it is reached by a **state snapshot**, not by replaying
history under a new engine — and the reasoning for that is the single most
important thing in this folder, because it contradicts the stated preference.
[`01` §2.0](01-migration.md) answers the strongest objection to it directly:
yes, `(+ 1.0 2.0)` is `3.0` under both engines, and that is exactly why the
*state* is portable and the *history* is not.

There is also a fourth thing item 4 might mean, worth naming because it is a
legitimate project that gets lost between the other options: **a pure
implementation optimisation** — same gas table byte-for-byte, same error
strings, no repricing, nothing observable changed, only faster. That version
*can* replay history, needs no fork, and lowers node operating cost. It also
raises throughput by exactly zero, because block capacity is denominated in gas.
See [`01` §2.0](01-migration.md), last subsection.

---

## Contents

| File | What it settles |
|---|---|
| [`01-migration.md`](01-migration.md) | How you get from here to a Pact-6-only node. Why bit-exact replay of Pact 5 history is the expensive direction, not the cheap one. Recommended gate sequence. |
| [`02-primitives-drawer.md`](02-primitives-drawer.md) | The "drawer" design, split into the three layers people conflate. Post-quantum signature decisions, with the incoming handoff's facts re-verified and corrected. **Contains the answer to handoff R6.** |
| [`03-automatons.md`](03-automatons.md) | Chain-fired autonomous transactions. Prior art, why the coinbase is the wrong shape (verified), and a design that needs no payload-format change. |
| [`04-mining-drawer.md`](04-mining-drawer.md) | Multi-algorithm PoW. Where Blake2s actually lives, what the header needs, and the one requirement that makes or breaks it. |
| [`05-open-questions.md`](05-open-questions.md) | Consolidated research tasks, priority-ordered, with what is already verified struck through. |
| [`06-kadena-proposal.md`](06-kadena-proposal.md) | The KDA Community Edition three-phase post-quantum proposal (SPHINCS+ with `q:`/`x:` accounts, 512-bit transaction hashes, 512-bit header hashes), assessed phase by phase. **Changes `02`'s scheme ordering and puts its rotation design in competition with the prefix design.** |

Read `01` first. If the migration story does not hold, nothing else in the
folder matters.

---

## Ground truth verified in this tree

Everything below was read out of this working copy on 2026-12-19, not recalled.
Cite these rather than re-grepping.

| Fact | Location |
|---|---|
| `Pact5Fork` is a fork constructor; Stoa's catch-all is `_ -> AllChains ForkAtGenesis` | [Version.hs:233](../../src/Chainweb/Version.hs:233), [Stoa.hs](../../src/Chainweb/Version/Stoa.hs) |
| Two interpreters dispatched via `Pair x (error "pact5")` | [PactService.hs:572](../../src/Chainweb/Pact/PactService.hs:572) |
| Wire envelope is still Pact 4's `Command` | [Transaction.hs:93](../../src/Chainweb/Pact5/Transaction.hs:93) |
| DB encoding is fork-versioned by height | [Guards.hs:344](../../src/Chainweb/Version/Guards.hs:344) |
| Signature-scheme registry, already fork-gated, already took WebAuthn | [Guards.hs:310](../../src/Chainweb/Version/Guards.hs:310) |
| Coinbase failure is **fatal** under Pact 5 — no `EnforceCoinbaseFailure` escape | [ExecBlock.hs:639](../../src/Chainweb/Pact/PactService/Pact5/ExecBlock.hs:639) |
| Payload has exactly three content fields; the encoder feeds the payload hash | [Payload.hs:1280](../../src/Chainweb/Payload.hs:1280), [Payload.hs:661](../../src/Chainweb/Payload.hs:661) |
| PoW hash is type-level hardcoded Blake2s, in chainweb not Pact | [Internal.hs:982](../../src/Chainweb/BlockHeader/Internal.hs:982), [Miners.hs:154](../../src/Chainweb/Miner/Miners.hs:154) |
| Principal accounts **cannot** rotate to a different guard | [coin.pact:322](../../pact/coin-contract/coin.pact:322), [new-coin.pact:627](../../pact/stoa-coin/new-coin.pact:627) |
| Block gas cap 2,000,000 | [Stoa.hs:114](../../src/Chainweb/Version/Stoa.hs:114) |
| `mod-inverse` does not exist anywhere | (grep: no hits in `src/`, `pact/`) |

### Corrections to the incoming post-quantum handoff

The handoff was written against a different checkout and three of its facts are
now stale. They matter.

1. **We are not pinned to `kadena-io`.** `cabal.project` pins
   `github.com/StoaChain/pact` @ `ef859d8b` and `github.com/StoaChain/pact-5` @
   `72f42760` — our own forks, not `4208012e` / `bfc5310c`. Handoff task R1
   ("diff the pins against upstream HEAD") is therefore a **three**-way diff:
   upstream HEAD vs the fork point vs our commits. We may already carry local
   changes that upstream would conflict with.
2. **`Stoa.hs` is no longer 73 lines with every fork at genesis.** Two real
   mid-chain forks have shipped: `Chainweb32` at 516,500 and `StoaMinGasPrice`
   at 600,000. The handoff's risk note — "no migration machinery has ever been
   exercised here" — is **false as of now**, and that materially lowers the risk
   it was flagging. We have done this twice.
3. **Handoff R6 is answered, and the answer is in the "serious structural
   problem" bucket it feared.** See [`02-primitives-drawer.md`](02-primitives-drawer.md) §4.

---

## Audit carry-forward

Motivation 5 includes folding in the findings from our upstream audit. **Those
findings must not be written into a tracked file in this repository.**

`.gitignore` already establishes the convention — lines 62–76 ignore
`docs/stoa/_private/` wholesale plus four named audit deliverables. The Pact 6
audit carry-forward note lives there:

    docs/stoa/_private/pact6-audit-carryforward.md

It is untracked by the existing rule and will not be committed. Nothing in
`docs/pact6/` references any finding's content, only its existence.

Note also that motivation 5 cuts **against** the rewrite, not for it. Every fix
we have shipped — including the 5.4.1 security fixes gated behind `Chainweb32`
at 516,500 — encodes a bug found the hard way. A from-scratch Pact 6 starts
knowing none of that. Rewrites are efficient machinery for reintroducing a class
of bug you have already closed.

---

## Naming

If Pact 6 ends up semantically distinct from Pact 5 — which the recommended
migration in `01` implies — then calling it "Pact 6" is misleading, since the
version number promises a continuity that will not exist. That is a product
decision, not a technical blocker, and it is deliberately not settled here.
Everything in this folder uses "Pact 6" as a working label only.
