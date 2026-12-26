# 13 — Chainweb 4.0 ↔ Pact 6 integration: how the host consumes and dispatches two engines

Status: design / decision record.
Scope: the **mechanical** wiring by which `chainweb-4.0` links `pact-6` *alongside* the
retained `pact-tng` (Pact 5) engine, gates a `Pact6Fork`, and dispatches block execution
by height — Pact 5 for blocks `< P6`, Pact 6 for blocks `≥ P6`, existing SQLite DB
untouched.

This is the **shape-A** ("fork-gated upgrade, keep every engine") integration from
[`01-migration.md`](01-migration.md) §3A. `01` recommends shape B (state snapshot) as the
*long-run* way to actually delete Pact 5. The two are not in conflict: shape A is the
correct **transition** mechanism and the thing the Chainweb 4.0 task asks for; the
archive-binary endgame of `01` §3B still applies afterward. Everything here is about making
the transition period build and run correctly, not about carrying three engines forever.

---

## TL;DR — the one finding that dominates everything else

> **`pact-6` and `pact-tng` expose byte-identical module namespaces.** Both ship
> `Pact.Core.*` (and `Pact.Crypto.*`, and `Pact.Core.Command.*` in their `pact-request-api`
> sub-libraries), because `pact-6` was seeded from Pact 5. The instant both appear in one
> cabal component's `build-depends`, every unqualified `import Pact.Core.X` in that
> component is **ambiguous and fails to compile.** This is the crux of the whole
> integration. It is *not* the situation we have today — today only `pact-tng` owns
> `Pact.Core.*`; the legacy `pact` (Pact 4) package lives in the disjoint `Pact.Types.*` /
> `Pact.*` namespace, which is why Pact 4 and Pact 5 coexist with no clash. Pact 6 is the
> **first** same-namespace collision this tree has ever had.

**Recommendation:** rename `pact-6`'s modules to a distinct `Pact6.Core.*` prefix at the
dependency boundary with a cabal `mixins:` stanza (§1.3, option B), and isolate the
engine-touching code into separate internal sub-libraries so only the thin dispatch module
sees both engines (§1.4). Do **not** rename the namespace inside the `pact-6` repo
(option C) — it severs the Pact 5 lineage the engine depends on for fix cherry-picks.
`PackageImports` (option A) already works in-tree and is the fallback, but it scales to
*every* `Pact.Core.*` import in the library, not a handful.

Everything in §2 (the fork) and §3 (the dispatch) is mechanical and low-risk by comparison;
the namespace problem is the only thing that can make this project structurally painful.

---

## 1. The dependency

### 1.1 How pact is pinned today (exact file:line)

All engines are `source-repository-package` git pins in
[`cabal.project`](../../cabal.project):

| Engine | Package name | Namespace | `cabal.project` pin |
|---|---|---|---|
| Pact 4 (legacy) | `pact` | `Pact.*`, `Pact.Types.*` | lines **95–98** — `location: github.com/StoaChain/pact`, `tag: ef859d8b…` |
| Pact 5 (current) | `pact-tng` | `Pact.Core.*`, `Pact.Crypto.*` | lines **100–103** — `location: github.com/StoaChain/pact-5`, `tag: 72f42760…` |

Per-package build tweaks sit above, at `cabal.project` **64–68** (`package pact`) and
**70–73** (`package pact-tng`): each gets `ghc-options: -Wwarn` and
`flags: +cryptonite-ed25519 -build-tool`. Note neither the `pact` nor the `pact-5` pin
carries a `--sha256:` line (unlike the `kda-community/*` pins at 114/119/126/131/140/147).

The host side consumes them in [`chainweb.cabal`](../../chainweb.cabal): the library
`build-depends` lists `pact >= 4.2.0.1` (line **436**), `pact-tng` (**441**) and
`pact-tng:pact-request-api` (**442**); the test/bench components repeat this at 565–568,
731–737 and 906–908. The `Chainweb.Pact4.*` and `Chainweb.Pact5.*` module trees are
registered at 254–255, 306–307, 334–350.

### 1.2 Adding the `pact-6` pin

`pact-6` is package `pact-6` v`6.0.0` (`Z:/StoaChain/_infra/pact-6/pact-6.cabal:2-3`). Add,
**after** the Pact 5 stanza (`cabal.project:103`):

```cabal
source-repository-package
    type: git
    location: https://github.com/StoaChain/pact-6
    tag: <commit-sha>
    --sha256: <nix-prefetch-git hash>
```

and a `package pact-6` stanza mirroring `pact-tng` (after line 73):

```cabal
package pact-6
    ghc-options: -Wwarn
    flags: +cryptonite-ed25519 -build-tool
```

Then, in `chainweb.cabal`, add `pact-6` (and `pact-6:pact-request-api`) to the library
`build-depends` next to the `pact-tng` lines at 441–442 — **but do not do this naively; see
§1.3**, because that single line is what triggers the namespace collision.

**`--sha256` / nix note.** The existing `StoaChain/pact` and `StoaChain/pact-5` pins omit
`--sha256`, so `nix build` currently derives their hashes another way. For reproducibility
(cf. the "node build was not reproducible" learning) decide this consistently: either add
`--sha256` to all three StoaChain pins via `nix-prefetch-git` (the recipe is the comment at
`cabal.project:91-93`) or to none. Don't leave `pact-6` as the odd one out.

### 1.3 The namespace collision — analysis and options

`pact-6`'s module surface (`pact-6.cabal`):

- main library (`211-301`): `Pact.Core.Compile`, `Pact.Core.Builtin`, `Pact.Core.Evaluate`,
  `Pact.Core.Persistence*`, `Pact.Core.Serialise*`, `Pact.Core.Gas*`, `Pact.Core.PactValue`,
  … plus `Pact.Crypto.WebAuthn.*` and `Pact.Crypto.Hyperlane` (`291-297`);
- `pact-6:pact-request-api` (`176-190`): `Pact.Core.Command.*`, `Pact.Core.Crypto.WebAuthn.*`;
- `pact-6:pact-crypto` (`149-153`): `Pact.Core.Crypto.*`.

Every one of those names is **also** exposed by `pact-tng` / `pact-tng:pact-request-api`.
GHC identifies a module by name within the set of exposed packages; two exposed packages
offering `Pact.Core.Builtin` make an unqualified `import Pact.Core.Builtin` ambiguous
(`Could not load module … it is a member of the hidden package / ambiguous` class of
error). There is no "last one wins". The four ways out:

**Option A — `PackageImports` on every colliding import.** Already proven in this tree:
`{-# LANGUAGE PackageImports #-}` is used in 4 files / 9 imports, e.g.
`import "pact-tng" Pact.Core.ChainData` ([Pact5/Transaction.hs:32-36](../../src/Chainweb/Pact5/Transaction.hs))
and the forced `import "pact" Pact.Types.SQLite`
([Backend/Compaction.hs:59-60](../../src/Chainweb/Pact/Backend/Compaction.hs)). The
mechanism works and the toolchain supports it. **The problem is scale:** once the `chainweb`
library depends on *both* `pact-tng` and `pact-6`, *every* `Pact.Core.*` import anywhere in
that library — the entire existing `Chainweb.Pact5.*` tree, not just new code — must carry a
`"pact-tng"` qualifier or stop compiling. That is a large mechanical retrofit plus a
permanent discipline (an unqualified import is a build error — loud, at least, not silent).
Fallback, not first choice.

**Option B — cabal `mixins:` renaming (recommended).** Leave `pact-tng` exposing
`Pact.Core.*` unchanged. Bring `pact-6` in under a distinct prefix at the `build-depends`
boundary:

```cabal
build-depends:
    , pact-tng
    , pact-tng:pact-request-api
    , pact-6
    , pact-6:pact-request-api
mixins:
    pact-6 ( Pact.Core.Compile    as Pact6.Core.Compile
           , Pact.Core.Evaluate   as Pact6.Core.Evaluate
           , Pact.Core.Builtin    as Pact6.Core.Builtin
           , Pact.Core.Persistence as Pact6.Core.Persistence
           , Pact.Core.Serialise  as Pact6.Core.Serialise
           , Pact.Core.PactValue  as Pact6.Core.PactValue
           , Pact.Core.Errors     as Pact6.Core.Errors
           , Pact.Core.Gas        as Pact6.Core.Gas
           -- … every pact-6 module chainweb imports …
           ),
    pact-6:pact-request-api ( Pact.Core.Command.Types as Pact6.Core.Command.Types
                            , Pact.Core.Command.RPC   as Pact6.Core.Command.RPC
                            -- … etc …
                            )
```

Result: the new `Chainweb.Pact6.*` tree writes `import Pact6.Core.Compile` — no collision,
no `PackageImports`, and the existing `Chainweb.Pact5.*` tree is **untouched** (still
`import Pact.Core.*` → `pact-tng`). Cost: the rename list must enumerate each module
chainweb imports from pact-6 (modules not listed in the `mixins` renaming become hidden —
which is exactly what we want). It is verbose but static, lives in one file, and is purely
mechanical. This is the standard Haskell answer to "two versions of the same package in one
build" and it keeps the collision out of the source entirely.

**Option C — rename the namespace inside the `pact-6` repo (reject).** Changing
`Pact.Core.*` → `Pact6.Core.*` in pact-6 itself makes the host trivial, but it rewrites ~80
modules and all their internal imports, and — fatally — **severs the Pact 5 lineage**: the
engine is "seeded from Pact 5" precisely so fixes and audit findings can be moved between
them (cf. [`01-migration.md`](01-migration.md) audit-carry-forward; the pact-6 design docs
keep the two deliberately close). Every future cherry-pick from `pact-tng` would conflict on
every file. Only consider this once the lineage is intentionally abandoned for good.

**Option D — Backpack signatures.** Overkill. Backpack solves "abstract over an
*interchangeable* implementation", but here the two engines are deliberately **not**
interchangeable (different gas, different receipts — see §4). Nothing to abstract. Skip.

### 1.4 Component isolation (pairs with B)

Independent of A vs B, shrink the blast radius: put the engine-specific host code in
separate internal sub-libraries —

- `chainweb-pact5` sub-lib → depends on `pact-tng`, **not** `pact-6`;
- `chainweb-pact6` sub-lib → depends on `pact-6` (renamed), **not** `pact-tng`;
- the thin **dispatch** module (`Chainweb.Pact.PactService.Checkpointer`, see §3) → the only
  place that depends on both, so the rename/qualification burden lives in one small file.

Each `Chainweb.PactN.*` module already imports from exactly one engine, so this split is
natural and makes the "two `Pact.Core.*`" problem a property of one component rather than the
whole library.

### 1.5 Two consequences of distinct types (important, and partly a *safeguard*)

Even after B, `pact-tng:Pact.Core.PactValue.PactValue` and
`Pact6.Core.PactValue.PactValue` are **distinct Haskell types** with distinct `TypeRep`s and
instances. This is correct and desirable:

1. You **cannot** pass a value from one engine where the other is expected; the type checker
   forbids it. The only legitimate interchange is via **serialised `ByteString`** — the
   on-disk CBOR row blob (§4) and the shared `Command` wire envelope. The type system turns
   "did we accidentally mix engines?" into a compile error. Good.
2. The corollary cost: **no code that touches `Pact.Core` types is reusable across the
   boundary.** The whole `Chainweb.Pact5.*` tree (TransactionExec, Validations, ExecBlock,
   ChainwebPactDb, SPV, Templates, …) must be *duplicated and adapted* as `Chainweb.Pact6.*`
   against the renamed types, not shared. That is the bulk of the real engineering, and it is
   new code, ~the size of the existing Pact 5 tree.

Shared transitive deps (`pact-json`, `pact-time`, `Decimal`, `crypton`, `cborg`, `serialise`)
must still **unify to one version each** across both engines (cabal's one-version-per-plan
rule). Because pact-6 was seeded from pact-5 the bounds are nearly identical today, but any
shared-dep bump in pact-6 must stay compatible with pact-tng or the plan won't solve. Flag
this on every pact-6 pin bump.

---

## 2. The fork

### 2.1 Add `Pact6Fork` to the `Fork` enum — at the end, nowhere else

[`src/Chainweb/Version.hs`](../../src/Chainweb/Version.hs): the `Fork` type is **201–245**.
The last real constructor is `StoaMinGasPrice` (**242**); the `deriving` is **244**. Add
`Pact6Fork` **after** `StoaMinGasPrice`:

```haskell
    | StoaMinGasPrice
    | Pact6Fork            -- NEW — always at the end
    -- always add new forks at the end, not in the middle of the constructors.
    deriving stock (Bounded, Generic, Eq, Enum, Ord, Show)
```

The "end only" rule (stated at 198–199, 217, 243) is load-bearing: `Fork` derives
`Enum`/`Ord`/`Bounded`, and the fork map is `tabulateHashMap` keyed by the constructor.
Inserting mid-list renumbers every later constructor and desynchronises anything that depends
on the ordering (fork-vote numbering, `_versionForkNumber`). Append only.

Add the text representation alongside the others — `toText Pact6Fork = "pact6"` near line
**284** (next to `StoaMinGasPrice = "stoaMinGasPrice"`), and `fromText "pact6" = return
Pact6Fork` in the `fromText` block (from 286). `"pact6"` does not collide with `Pact5Fork`'s
`"pact5"` (**278**).

### 2.2 Gate it in Stoa — the explicit arm is mandatory

[`src/Chainweb/Version/Stoa.hs`](../../src/Chainweb/Version/Stoa.hs): the fork table is
`_versionForks = tabulateHashMap $ \case` at **46**, with explicit arms for `Chainweb32`
(**67**) and `StoaMinGasPrice` (**92**), and the catch-all **`_ -> AllChains ForkAtGenesis`
at line 94**.

Add an explicit arm **above line 94**:

```haskell
        Pact6Fork -> AllChains (ForkAtBlockHeight $ BlockHeight <P6>)   -- P6 > live tip, never genesis
```

**Why this is non-negotiable** (the "Stoa ForkAtGenesis forward-hazard", also
[`01-migration.md`](01-migration.md) §3A): `ForkAtGenesis` is `minBound`. A `Pact6Fork`
constructor that falls through to the wildcard resolves to `ForkAtGenesis` → Pact 6 active
from block 0 → every historical block is re-interpreted under Pact 6 → gas, error text,
`TxLog` order and payload hashes all move → replay recomputes a different `_blockPayloadHash`
→ **the node rejects its own chain.** Silent, total, and it bricks on first replay. The
constructor compiles fine; only the chain breaks. Same failure class the file's own banner
(39–45) and the `Chainweb32` comment (63–66) warn about.

The height discipline is identical to `Chainweb32` and `StoaMinGasPrice`: P6 **must stay
ahead of the live tip** (a past height retroactively rewrites existing blocks — same brick,
smaller window) and **must not be genesis**. Moving P6 further out is always safe; moving it
earlier is safe only while it is still ahead of the tip.

**Strongly recommended companion change (from `01` §3A):** delete the `_ -> AllChains
ForkAtGenesis` catch-all and make Stoa's fork match **exhaustive**, so a future unlisted fork
constructor is a `-Wall -Werror` compile error instead of a silent genesis-brick. The
non-Stoa versions already do this — [`Mainnet.hs`](../../src/Chainweb/Version/Mainnet.hs) and
[`Testnet04.hs`](../../src/Chainweb/Version/Testnet04.hs) enumerate every fork (e.g.
`StoaMinGasPrice -> AllChains ForkNever`, Mainnet **160**, Testnet **140**) with no wildcard,
so the compiler forces an arm. Stoa is the lone exception, and it is the only chain Pact 6
will actually activate on, which is the worst place for the hazard to live. This cleanup is
small, independently valuable, and should land first.

### 2.3 `ForkNever` everywhere else

`Pact6Fork` is StoaChain-only. On `mainnet01`, `testnet04`, `development` and
`recapDevelopment`, add `Pact6Fork -> AllChains ForkNever`, exactly as those versions already
do for `Chainweb31` / `Chainweb32` / `StoaMinGasPrice`. Because those tables are exhaustive
(§2.2), adding `Pact6Fork` to the enum makes each a non-exhaustive match → compile error →
the build *forces* you to add the `ForkNever` arm. That is the safety property we want Stoa
to have too.

---

## 3. The dispatch

### 3.1 How the two-engine dispatch works today

The type-level machinery is in [`Version.hs`](../../src/Chainweb/Version.hs) **407–448**:

```haskell
data PactVersion = Pact4 | Pact5                     -- 407  (a kind, via DataKinds)
data PactVersionT (v :: PactVersion) where           -- 409  singleton GADT
    Pact4T :: PactVersionT Pact4
    Pact5T :: PactVersionT Pact5
data ForSomePactVersion f = forall pv. ForSomePactVersion (PactVersionT pv) (f pv)   -- 418
pattern ForPact4 / ForPact5 ; {-# COMPLETE ForPact4, ForPact5 #-}                    -- 428-440
data ForBothPactVersions f = ForBothPactVersions { _forPact4 :: f Pact4, _forPact5 :: f Pact5 }  -- 441
```

Per-version payload types are **type families** keyed on `PactVersion`
([Pact/Types.hs](../../src/Chainweb/Pact/Types.hs)): `CommandResultFor` (1147), `PactDbFor`,
`TransactionFor` (1299), `ModuleCacheFor`. `BlockInProgress pv` carries the runtime witness
`_blockInProgressPactVersion :: PactVersionT pv` (1162).

The **engine chooser** is one boolean guard
([Guards.hs:319-320](../../src/Chainweb/Version/Guards.hs)):

```haskell
pact5 :: ChainwebVersion -> ChainId -> BlockHeight -> Bool
pact5 = checkFork atOrAfter Pact5Fork
```

The **dispatch carrier** holds *both* engines' block actions and runs one, in
[`Checkpointer.hs`](../../src/Chainweb/Pact/PactService/Checkpointer.hs):

```haskell
newtype SomeBlockM logger tbl a =                                        -- 115
    SomeBlockM (Product (Pact4.PactBlockM logger tbl) (Pact5.PactBlockM logger tbl) a)
    deriving newtype (Functor, Applicative, Monad)
```

(`Product`/`Pair` is `Data.Functor.Product`.) The two height-keyed dispatch sites:

```haskell
-- readFrom, 195-197
SomeBlockM (Pair forPact4 forPact5)
    | pact5 v cid currentHeight -> execPact5 forPact5
    | otherwise                 -> execPact4 forPact4

-- restoreAndSave, 229-239
(height, SomeBlockM (Pair pact4Block pact5Block))
    | pact5 v cid height -> Pact5RunnableBlock $ …Pact5.runPactBlockM…
    | otherwise          ->  Pact4RunnableBlock $ …Pact4.runPactBlockM…
```

plus the deep-fork fast-forward builder (357–359), the low-level
[`Checkpointer/Internal.hs:149-210`](../../src/Chainweb/Pact/PactService/Checkpointer/Internal.hs)
`readFrom` which takes a `PactVersionT pv` and branches `Pact4T`/`Pact5T` with cross-check
guards (`Pact4T | pact5 … -> internalError "Pact 4 readFrom … after Pact 5 fork"`, 170–172),
`execContinueBlock` ([PactService.hs:572-573](../../src/Chainweb/Pact/PactService.hs)) which
dispatches on `_blockInProgressPactVersion`, `toPayloadWithOutputs` (Pact/Types.hs 1256–1297),
and `RunnableBlock` (Pact/Types.hs 290–291).

### 3.2 Extending to three engines

Minimal type-safe shape — mirror Pact 5 at every site:

1. **Kind + singleton** (Version.hs 407–416): `data PactVersion = Pact4 | Pact5 | Pact6`;
   add `Pact6T :: PactVersionT Pact6`; extend the `NFData`/`Eq`/`Show` instances. Add
   `ForPact6`/`_ForPact6` and extend `{-# COMPLETE #-}` (440). Replace `ForBothPactVersions`
   with a 3-field record (or add `ForAllPactVersions`).
2. **Type families** (Pact/Types.hs 1147+): `CommandResultFor Pact6 = …`, `PactDbFor`,
   `TransactionFor`, `ModuleCacheFor` arms for `Pact6`, pointing at the new
   `Chainweb.Pact6.*` types (which wrap `Pact6.Core.*`).
3. **Guard** (Guards.hs, next to 319–320):
   ```haskell
   pact6 :: ChainwebVersion -> ChainId -> BlockHeight -> Bool
   pact6 = checkFork atOrAfter Pact6Fork
   ```
   and a `pact6Serialiser` mirroring `pact5Serialiser` (344–347) — see §4.
4. **Carrier** (Checkpointer.hs 115–118): widen `SomeBlockM` to a 3-way product
   (`Product3`, or nested `Product (Product P4 P5) P6`) and update its
   Functor/Applicative/Monad/MonadIO instances. Add `Pact6RunnableBlock` to `RunnableBlock`
   (Pact/Types.hs 290–291).
5. **Dispatch sites** (readFrom 195–197; restoreAndSave 229–239; fast-forward 357–359;
   Internal.readFrom 169–210; execContinueBlock 572–573; toPayloadWithOutputs 1256–1297):
   three-way branch.

### 3.3 THE dispatch trap — order the guards most-recent-fork-first

The fork heights are ordered `P5 ≤ P6`, and `atOrAfter` is monotone, so **`pact6 v cid h`
implies `pact5 v cid h`** for every block at or beyond P6. Therefore the guards are **not**
mutually exclusive, and testing `pact5` first sends every post-P6 block to the Pact 5 engine.
Always test the latest fork first:

```haskell
    | pact6 v cid h -> execPact6 forPact6     -- MOST RECENT FIRST
    | pact5 v cid h -> execPact5 forPact5
    | otherwise     -> execPact4 forPact4
```

Inverting these two lines is a silent **consensus** bug (wrong engine → wrong receipts →
fork), not a crash. To make it unwriteable-wrong, define the ordering **once**:

```haskell
pactVersionAt :: ChainwebVersion -> ChainId -> BlockHeight -> ForSomePactVersion PactVersionT
pactVersionAt v cid h
    | pact6 v cid h = ForPact6 Pact6T
    | pact5 v cid h = ForPact5 Pact5T
    | otherwise     = ForPact4 Pact4T
```

and route every dispatch site through it, so no site re-expresses the precedence. The
existing `Internal.readFrom` cross-check guards (170–172) must gain the analogous
invariants: `Pact4T` errors if `pact5` or `pact6`; `Pact5T` errors if `pact6` (a post-P6
block must not run Pact 5) or if `not pact5`; `Pact6T` requires `pact6`. These asserts are
what catch an ordering regression at runtime instead of at the next cut.

### 3.4 The GADT exhaustiveness checker is your migration checklist

Because every `case … of { Pact4T; Pact5T }` is a total match today, adding `Pact6` makes
each one non-exhaustive, and under the library's `-Wall -Werror`
([CLAUDE.md](../../CLAUDE.md) "warning flags are strict") that is a build error at every site
that must handle Pact 6. That is the payoff of the singleton-GADT design: the compiler
enumerates the full set of edits for you. The flip side — you cannot land Pact 6 *half*-wired;
the change touches all of §3.2's files in one shot (short of temporary `CPP` or a wildcard
arm, and a wildcard arm in the fork table is exactly the §2.2 hazard — don't).

---

## 4. Database usability across the fork (brief)

The task's hard requirement — "keep the existing DB usable" — is already answered by the
pact-6 persistence design
([`pact-6/docs/design/03-persistence.md`](file:///Z:/StoaChain/_infra/pact-6/docs/design/03-persistence.md)),
**option (a): Pact 6 reads *and writes* Pact 5's exact CBOR row encoding.** The on-disk blob
is a self-describing versioned CBOR envelope (`0x00`-tagged V1_CBOR); the decoder already
tolerates legacy-JSON and V1-CBOR rows. If Pact 6 keeps emitting V1 bytes, the existing
SQLite pact DB needs **zero migration** and P6 carries **zero persistence consensus change**.

Host-side mechanics for dual operation:

- The row bytes are **consensus-critical** (hashed into the per-block output Merkle root via
  `hashPact5TxLogs` → `toPayloadWithOutputs`, and into the pact-state GrandHash) — so the
  encoder is picked by **height**, exactly like `pact5Serialiser`
  ([Guards.hs:344-347](../../src/Chainweb/Version/Guards.hs)). Add `pact6Serialiser` as one
  more guard arm; at/after P6 it returns a Pact-6 `PactSerialise` whose `_encodeRowData`
  still writes the V1 envelope.
- `PactDbFor Pact6` binds to the **same** SQLite tables through pact-6's
  `Pact6.Core.Persistence.SQLite` backend reading the same blobs. The checkpointer's
  savepoint and `txid` semantics must be **continuous** across the boundary — `txid` is a
  monotonic counter, not reset at P6; the Pact 6 backend must continue it, not restart it, or
  the GrandHash `<I>` field and latest-version reads diverge.
- A *new* on-disk encoding (the `V2_CBOR` writer, or an eager migration) is a **separate,
  profiling-gated hard fork** per that doc's §3–§5 and
  [`11-profiling-spec.md`](11-profiling-spec.md). **Do not bundle it with the P6 cutover.**
  Keep P6 about execution semantics; leave storage bytes alone.

---

## 5. Risks & open questions

1. **(CRUX) Two `Pact.Core.*` packages.** §1.3. Resolve with `mixins:` rename (B) +
   component isolation (D). This is the only part of the project that is structurally hard;
   everything else is mechanical. Decide B-vs-A **before** adding the pact-6 `build-depends`
   line, because the naive add breaks the build immediately.
2. **No code sharing across the type boundary.** §1.5. The entire `Chainweb.Pact6.*` host
   tree is new code (~the size of `Chainweb.Pact5.*`), because the engine types are distinct.
   Budget for it; it is larger than the wiring.
3. **Shared-dep unification.** `pact-json` / `pact-time` / `crypton` / `cborg` / `serialise` /
   `Decimal` must resolve to one version across both engines. A pact-6 bump that diverges from
   pact-tng won't solve. Re-check on every pin bump.
4. **Dispatch guard ordering.** §3.3. `pact6` must be tested before `pact5`; inverting is a
   silent consensus fork. Centralise the precedence in one `pactVersionAt` helper.
5. **Fork wildcard hazard.** §2.2. `Pact6Fork` needs an explicit Stoa arm; and delete Stoa's
   `_ -> ForkAtGenesis` catch-all so the compiler enforces future arms. `ForkNever` on every
   other version (the compiler forces this since they are exhaustive).
6. **All-at-once landing.** §3.4. The GADT exhaustiveness + `-Werror` means the dispatch
   change cannot be merged partially. Plan one coherent PR for §3.2, not a trickle.
7. **nix reproducibility of the new pin.** §1.2. Match the `--sha256` convention across all
   three StoaChain pins (cf. the build-reproducibility learning).
8. **Build/link weight.** The node now links three engines (`pact`, `pact-tng`, `pact-6`);
   bigger binary, longer build. pact-6 builds `-Wwarn` (like pact-tng) so it won't trip the
   host's `-Werror`.
9. **Open — is shape A the endgame?** This design is the fork-gated dual-engine transition
   the task asks for. [`01-migration.md`](01-migration.md) argues the *long-run* goal
   (delete Pact 5, one engine) is reached by a state snapshot + archive binary (shape B), not
   by carrying engines indefinitely. Reconcile explicitly: A is the bridge, B is the
   destination; the archive binary that still contains Pact 4/5 is where the legacy trees
   eventually go. If the intent is actually "Pact 6 only, forever, replaying all history",
   re-read `01` §2 first — that is the expensive direction and this dual-engine wiring does
   not achieve it.
10. **Open — service/mempool boundary.** The wire `Command` envelope is shared (still Pact
    4's `Command`, per `01` §5), which is the key compatibility win — a P6 that keeps the
    envelope is invisible to submit/poll clients. But the request-api *parsing* types differ
    per engine (`pact-tng:Pact.Core.Command.*` vs `Pact6.Core.Command.*`); decide which
    engine owns API decode/encode on each side of P6, and whether the mempool admits under
    P5 or P6 rules in the blocks straddling the fork.

---

## Appendix — file:line index (verified in this tree, 2026-12-26)

**`stoa-chain`**
- `cabal.project:64-68` / `70-73` — `package pact` / `package pact-tng` stanzas
- `cabal.project:95-98` — `pact` (Pact 4) pin
- `cabal.project:100-103` — `pact-5` pin (package `pact-tng`)
- `chainweb.cabal:436` / `441-442` — library deps `pact`, `pact-tng`, `pact-tng:pact-request-api`
- `chainweb.cabal:254-255,306-307,334-350` — `Chainweb.Pact4.*` / `Chainweb.Pact5.*` modules
- `src/Chainweb/Version.hs:201-245` — `Fork` enum (`StoaMinGasPrice` 242, `deriving` 244)
- `src/Chainweb/Version.hs:278,284` — `toText` for `Pact5Fork` / `StoaMinGasPrice`
- `src/Chainweb/Version.hs:407-448` — `PactVersion`, `PactVersionT`, `ForSomePactVersion`, `ForBothPactVersions`
- `src/Chainweb/Version/Stoa.hs:46` — `_versionForks` head; `:67` `Chainweb32`; `:92` `StoaMinGasPrice`; **`:94` `_ -> AllChains ForkAtGenesis`** (the hazard)
- `src/Chainweb/Version/Mainnet.hs:154,160` / `Testnet04.hs:134,138-140` — exhaustive fork tables, `ForkNever` arms
- `src/Chainweb/Version/Guards.hs:319-320` — `pact5` guard; `:344-347` — `pact5Serialiser`
- `src/Chainweb/Pact/PactService/Checkpointer.hs:115-118` — `SomeBlockM`; `:172-197` `readFrom`; `:211-240` `restoreAndSave`; `:357-359` fast-forward
- `src/Chainweb/Pact/PactService/Checkpointer/Internal.hs:149-210` — low-level `readFrom` (`Pact4T`/`Pact5T` arms + cross-check guards)
- `src/Chainweb/Pact/PactService.hs:279` — `pact5` guard use; `:572-573` `execContinueBlock` dispatch
- `src/Chainweb/Pact/Types.hs:290-291` — `RunnableBlock`; `:1147-1149` `CommandResultFor`; `:1153-1163` `BlockInProgress`; `:1256-1297` `toPayloadWithOutputs`; `:1299` `TransactionFor`
- `src/Chainweb/Pact5/Transaction.hs:24-39` — `PackageImports` style (`import "pact-tng" Pact.Core.*`)
- `src/Chainweb/Pact/Backend/Compaction.hs:59-60` — forced `import "pact" Pact.Types.SQLite`

**`pact-6`**
- `pact-6.cabal:2-3` — package `pact-6`, version `6.0.0`
- `pact-6.cabal:211-301` — main library exposed `Pact.Core.*` + `Pact.Crypto.*` (collides with `pact-tng`)
- `pact-6.cabal:176-190` — `pact-6:pact-request-api` exposes `Pact.Core.Command.*` (collides with `pact-tng:pact-request-api`)
- `pact-6.cabal:149-153` — `pact-6:pact-crypto` exposes `Pact.Core.Crypto.*`
- `docs/design/03-persistence.md` — option (a): Pact 6 reads+writes Pact 5's row encoding; DB needs no migration

---

## VALIDATION — 2026-12-26 (de-risk experiment, BUILD_EXIT=0)

Proven on AncientIntel: pact6 (`Pact6.Core.*`) and Pact 5 / pact-tng (`Pact.Core.*`)
build together in one chainweb library component. `lib:chainweb` compiled 241/241
under GHC 9.10.1; `Chainweb.Version.Guards` imported both engines' `Pact.Core.*`
(pact-tng as `Pact5`, pact6 as `Pact6`) with zero ambiguity. Option B (mixins
rename at the boundary) is confirmed.

### Validated stanza (chainweb.cabal main library)

    build-depends:
        ..., pact-tng, pact-tng:pact-request-api, pact6
    mixins:
        pact6 (Pact.Core.Names as Pact6.Core.Names)

Full integration extends the parenthesised module list. A machine-local pin is
used on the build box (`cabal.project.local: packages: ~/pact6-src`) because it
has no private-repo creds.

### Corrections to this doc (would break a copy-paste)
1. The package is **`pact6`**, not `pact-6` (cabal rejects `pact-6`). Use `pact6`
   / `pact6:pact-request-api` in build-depends and mixins.
2. pact6 has **no** `cryptonite-ed25519` / `build-tool` flags — do not mirror
   pact-tng's `flags:` line (it errors). Use `package pact6 / ghc-options:
   -Wwarn -Wno-missed-extra-shared-lib`.

### Shared-dep unification (risk the doc raised): held
pact6's own cabal.project is ignored as a local package; chainweb's pins govern,
and pact6 compiled against chainweb's pact-json / ethereum-bridge / ralist with
no manual reconciliation. Re-check on every pact6 pin bump.

### Pre-existing blocker flagged (not pact6-related)
`cabal.project.freeze` in the chainweb repo is a GHC **9.10.2** freeze, but the
build box has GHC **9.10.1** — the freeze cannot configure a fresh build. Install
9.10.2 or regenerate the freeze on 9.10.1.
