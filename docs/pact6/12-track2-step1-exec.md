# 12 — Track 2 Step 1: collapse the engine dispatch to Pact-5-only (execution spec)

Status: **exec-ready**, read from the working tree on branch `chainweb-4.0`, 2026-12-26.
Implements Step 1 of [`08-pact4-removal-order.md`](08-pact4-removal-order.md). Builds on it; the
classification, dependency order, and the deferred-type analysis there are assumed, not re-derived.

All line numbers were read from this tree and verified. They will drift as edits land — treat them
as anchors, re-grep before each edit.

---

## 0. Scope decision (read this first)

"Collapse the engine dispatch" is done at **two cleanly separable layers**. Step 1 touches exactly
one of them:

* **Layer A — the runtime engine *selection* (IN SCOPE).** The `SomeBlockM`/`Pair` chooser in
  `Chainweb.Pact.PactService.Checkpointer`, every Pact-4 *engine arm* in
  `Chainweb.Pact.PactService`, and the dead `Pact4Upgrade` guard in `Pact5/TransactionExec`. After
  Step 1 **no block can execute on the Pact-4 engine** — the engine is unreachable from the
  orchestrator.

* **Layer B — the compile-time *version tag* types (DEFERRED, §4).** `PactVersion`,
  `PactVersionT`, `ForSomePactVersion`/`ForPact4`/`ForPact5`, `BlockInProgress pv`,
  `_blockInProgressPactVersion`, and the `Pact4`-indexed type families in `Chainweb.Pact.Types`.
  These are type-level tags with a wide consumer set (miner, REST, web-service, `BlockValidation`,
  bench, the Pact-4 test tree). Collapsing them is a mechanical "un-wrap the existential" refactor
  that is **independent of engine removal** and carries no replay benefit (on Stoa they are already
  Pact-5-only in behaviour). Doing it in Step 1 would balloon the diff across ~8 modules plus tests
  for zero semantic gain. It gets its own step.

**Consequence of the split:** Step 1 leaves the Layer-B types in place, always instantiated at
`Pact5`. Where a GADT match on `PactVersionT` must stay total (it is still *typed* as possibly
`Pact4`), the `Pact4T` arm becomes an `error`/`internalError` bottom — exactly the idiom the tree
already uses at `PactService.hs:572–573`. This is not new debt; it is the same placeholder, moved
one level out, and it is deleted wholesale when Layer B collapses.

The **`Internal` checkpointer** (`Chainweb.Pact.PactService.Checkpointer.Internal`) is **NOT
touched**. Its `readFrom`/`restoreAndSave` stay generic over `PactVersionT pv`; after Step 1 they are
only ever *called* with `Pact5T` / `Pact5RunnableBlock`. The consensus-critical state machine is
therefore byte-for-byte unchanged — only the thin selection wrapper above it is hard-wired to Pact 5.
This is the whole safety argument for Step 1's replay gate.

Established fact this rests on (`00-PROGRAM.md` §2.1, `Version/Stoa.hs:94` `_ → ForkAtGenesis`):
Stoa runs Pact 5 from genesis, so `pact5 v cid height` is **always `True`** on Stoa and the Pact-4
arm of every chooser is already dead code at runtime. Step 1 deletes dead arms; it does not change
which arm executes. **It also ends Kadena mainnet/testnet/devnet replay capability** (those versions
have real pre-Pact-5 history) — accepted per `00-PROGRAM.md` R4; those versions are removed in
Step 7.

---

## 1. Dispatch inventory — every Pact4-vs-Pact5 branch, exact site

### 1a. The chooser type and its selection logic (`Chainweb.Pact.PactService.Checkpointer`)

| site | construct | role |
|---|---|---|
| `Checkpointer.hs:115` | `newtype SomeBlockM logger tbl a = SomeBlockM (Product (Pact4.PactBlockM logger tbl) (Pact5.PactBlockM logger tbl) a)` | the dispatch carrier: a `Pair` of a Pact-4 and a Pact-5 block action |
| `Checkpointer.hs:117–118` | `instance MonadIO (SomeBlockM …)` → `liftIO a = SomeBlockM $ Pair (liftIO a) (liftIO a)` | lifts IO into both arms |
| `Checkpointer.hs:186–197` | `readFrom`: `execPact4`/`execPact5` helpers; `case doRead of SomeBlockM (Pair forPact4 forPact5) \| pact5 v cid currentHeight → execPact5 … \| otherwise → execPact4 …` | **the height-gated engine selector** (read path) |
| `Checkpointer.hs:225–240` | `restoreAndSave`: `S.map (\case (height, SomeBlockM (Pair p4 p5)) \| pact5 v cid height → Pact5RunnableBlock … \| otherwise → Pact4RunnableBlock …)` | **the height-gated engine selector** (write/replay path) |
| `Checkpointer.hs:357–359` | `rewindToIncremental`→`playChunk`: `SomeBlockM $ Pair (void $ Pact4.execBlock …) (void $ Pact5.execExistingBlock …)` | fork-replay block runner |

Supporting imports in this file: `:54` `Data.Functor.Product`, `:76` `…Pact4.ExecBlock as Pact4`
(for `Pact4.execBlock`/`Pact4.runPactBlockM`), `:84` `Chainweb.Pact4.Types as Pact4` (for
`Pact4.PactBlockM`).

### 1b. The ten `SomeBlockM $ Pair` / `PactVersionT` dispatch sites in `Chainweb.Pact.PactService`

| # | function | site | Pact-4 arm (removed) → collapses to |
|---|---|---|---|
| 1 | `initializeCoinContract` | `:279–285` | `unless (pact5 …) $ … readFrom … (SomeBlockM $ Pair Pact4.readInitModules (error "pact5")) …; Pact4.updateInitCache …` → `return ()` (Pact 5 primes no init-module cache) |
| 2 | `execNewBlock` | `:500–532` | Pact-4 coinbase + `BlockInProgress{…Pact4T}` + `ForPact4 <$> Pact4.continueBlock` → keep only the Pact-5 arm `:535–559` |
| 3 | `execContinueBlock` | `:569–573` | `case _blockInProgressPactVersion of Pact4T → Pair (Pact4.continueBlock …) (error …)` → `Pact4T → SomeBlockM (error "Pact 4 engine removed")`; `Pact5T → SomeBlockM (Pact5.continueBlock …)` |
| 4 | `execNewGenesisBlock` | `:585–601` | Pact-4 `checkParse`+`execTransactions`+`toPayloadWithOutputs Pact4T` → keep only Pact-5 arm `:602–634` |
| 5 | `execReadOnlyReplay.play` | `:715–719` | `Pair (void $ Pact4.execBlock …) (void $ Pact5.execExistingBlock …)` → `SomeBlockM (void $ Pact5.execExistingBlock …)` |
| 6 | `execLocal` | `:960–961`; `localPact4` body `:784–858` | `SomeBlockM $ Pair localPact4 localPact5` → `SomeBlockM localPact5`; delete the `localPact4` binding |
| 7 | `execValidateBlock.runForkBlockHeaders` | `:1065–1067` | `Pair (void $ Pact4.execBlock forkBh …) (void $ Pact5.execExistingBlock forkBh …)` → `SomeBlockM (void $ Pact5.execExistingBlock forkBh …)` |
| 8 | `execValidateBlock.runThisBlock` | `:1073–1081` | `Pair (Pact4.execBlock headerToValidate …) (Pact5.execExistingBlock …)` → `SomeBlockM (Pact5 arm `:1078–1081`)` |
| 9 | `execPreInsertCheckReq` | `:1156–1210`; `attemptBuyGasPact4` `:1223–1260` | `SomeBlockM $ Pair (Pact4 validate+buyGas) (Pact5 …)` → `SomeBlockM (Pact5 arm `:1174–1210`)`; delete the `attemptBuyGasPact4` where-binding |
| 10 | `execLookupPactTxs` | `:1272–1280` | `SomeBlockM $ Pair (Pact4._cpLookupProcessedTx …) (Pact5.lookupPactTransactions …)` → `SomeBlockM (Pact5 arm)` |

Also in this file, not a `Pair` but a Pact-4 tag write removed with its arm:
`_blockInProgressPactVersion = Pact4T` at `:526`; `toPayloadWithOutputs Pact4T` at `:600`.

### 1c. The dead upgrade guard (`Chainweb.Pact5.TransactionExec`)

`TransactionExec.hs:561–562`, in `applyUpgrades`:
`| Just Pact4Upgrade{} <- v ^? versionUpgrades . atChain cid . ix currentHeight = error "Expected Pact 4 upgrade, got Pact 5"`.
Pattern-matches the `Chainweb.Version` constructor only; references **no** Pact-4 engine code.

### 1d. The one non-test, non-engine build-breaker outside `src/` (`bench`)

`bench/Chainweb/Pact/Backend/ApplyCmd.hs:77–78` constructs `SomeBlockM $ Pair …` directly (and
`:63` imports `Data.Functor.Product`; `:70–73` import Pact-4 types for `applyCmd4`). This is the only
`SomeBlockM $ Pair` outside `PactService.hs`/`Checkpointer.hs`. The Pact-4 test tree does **not**
reference `SomeBlockM` (it drives the engine directly) — see §3.

---

## 2. Exact edits

### 2a. `Chainweb.Pact.PactService.Checkpointer` — collapse the carrier (do this first)

1. **`:115`** — `newtype SomeBlockM logger tbl a = SomeBlockM (Pact5.PactBlockM logger tbl a)`
   (drop the `Product`/`Pact4.PactBlockM` factor). Keep `deriving newtype (Functor, Applicative, Monad)`.
2. **`:117–118`** — `liftIO a = SomeBlockM (liftIO a)`.
3. **`:177–197` `readFrom`** — delete the `execPact4` helper (`:186–189`); delete the local bindings
   that only fed the height guard (`bh`, `v`, `cid`, `currentHeight`); replace the final `case` with
   ```haskell
   case doRead of
       SomeBlockM forPact5 -> execPact5 forPact5
   ```
   `execPact5` keeps calling `Internal.readFrom cp ph Pact5T …` unchanged.
4. **`:217–240` `restoreAndSave`** — delete `v`, `cid`, `firstBlockHeight`, and the
   `S.zip (S.iterate succ firstBlockHeight)`; the stream map becomes
   ```haskell
   $ blocks & S.map
       (\(SomeBlockM pact5Block) ->
           Pact5RunnableBlock $ \dbEnv mph blockHandle -> runPact $ do
               pactParent <- getPactParent mph
               let isGenesis = isNothing mph
               Pact5.runPactBlockM pactParent isGenesis dbEnv blockHandle pact5Block)
   ```
   (`Internal.restoreAndSave` and the `Pact4RunnableBlock`/`Pact5RunnableBlock` type are untouched.)
5. **`:357–359`** — `SomeBlockM (void $ Pact5.execExistingBlock blockHeader (CheckablePayload payload))`.
6. **Imports** — drop `:54` `Data.Functor.Product`, `:76` `…Pact4.ExecBlock as Pact4`,
   `:84` `Chainweb.Pact4.Types as Pact4` (all now unused). `:57`'s `hiding (Product(..))` becomes
   moot but is harmless — leave or tidy.

Result: `SomeBlockM` ≡ `Pact5.PactBlockM`; the `pact5 v cid …` selector is gone; the file names no
Pact-4 symbol.

### 2b. `Chainweb.Pact.PactService` — delete every Pact-4 engine arm

Apply the right column of the §1b table at each site. The non-obvious ones:

* **Site 1 (`:276–288`)** — the whole `then` branch becomes `then return ()`. Keep the `else`
  (`validateGenesis`) branch. Rationale: `pact5 … (succ height)` is always `True` on a
  Pact-5-at-genesis chain, so `unless True (…) ≡ return ()` — the Pact-4 init-module-cache priming it
  guarded is genuinely nothing-to-do under Pact 5.
* **Site 3 (`:569–573`)** — keep the `case` total:
  `Pact4T -> SomeBlockM (error "Pact 4 engine removed; Stoa is Pact-5-only")`,
  `Pact5T -> SomeBlockM (Pact5.continueBlock mpAccess blockInProgress)`.
  (`execContinueBlock`'s signature `BlockInProgress pv -> … (Historical (BlockInProgress pv))`
  is unchanged — Layer B deferred.)
* **Site 2/4 (`execNewBlock`/`execNewGenesisBlock`)** — the surviving Pact-5 arm still returns
  `ForPact5 …` / `finalizeBlock …`, so the return types `Historical (ForSomePactVersion BlockInProgress)`
  and `PayloadWithOutputs` are unchanged. `execNewGenesisBlock` keeps its `Vector Pact4.UnparsedTransaction`
  parameter and the `GasLimit (Pact4.ParsedInteger 999_999_999)` literal (both deferred, §4).
* **Site 6/9** — delete the `localPact4` (`:784–858`) and `attemptBuyGasPact4` (`:1223–1260`)
  bindings entirely, plus the now-orphaned `pm` binding at `:769` (only `localPact4` used it; `cmd`
  at `:768` stays — `localPact5` uses it at `:873/885/938`).

No signature in this module changes in Step 1. The only type touched is the carrier `SomeBlockM`
(in `Checkpointer`, §2a).

### 2c. `Chainweb.Pact5.TransactionExec:561–562` — drop the dead guard

Delete the `| Just Pact4Upgrade{} <- … = error …` alternative. The `| Just Pact5Upgrade{…}` and
`| otherwise = return ()` alternatives remain; the function stays total. **Keep the `Pact4Upgrade`
*constructor*** in `Chainweb.Version` — removing it is gated on the Kadena versions (`08` §6 / R1,
MEMORY `stoa-forkatgenesis-forward-hazard`). This edit is inert on Stoa (`_versionUpgrades =
AllChains mempty`) and references no engine code; it is bundled here only because `08` Step 1 lists
it. If a reviewer prefers to keep it as a defensive assertion, that is acceptable — it is not
load-bearing for the collapse.

### 2d. `bench/Chainweb/Pact/Backend/ApplyCmd.hs` — keep bench compiling

`:76–79` becomes a single benchmark:
```haskell
bench rdb = C.bgroup "applyCmd"
    [ C.bench "Pact5" $ benchApplyCmd pact5Version rdb (SomeBlockM applyCmd5) ]
```
Delete the `"Pact4"` line, the `applyCmd4` and `pact4Version` bindings, `:63`
`import Data.Functor.Product`, and the now-unused `Pact.Types.{Command,Gas,Runtime,SPV} as Pact4`
imports (`:70–73`). `benchApplyCmd`'s signature is unchanged.

---

## 3. Build-breakers and the order that keeps the tree compiling

`-Wall -Werror` (library + node, per CLAUDE.md) means **every import left unused by a deletion is a
hard error**. Treat the compiler as the oracle: make the edits, build, and let `-Werror` enumerate
the unused imports — then drop exactly those. Below is the *predicted* set so the reviewer knows what
"correct" looks like and which look-droppable imports must be **kept**.

**Edit order (each item leaves the previous set compiling):**

1. **`Checkpointer.hs` first (§2a).** Collapsing the carrier is the keystone; nothing else typechecks
   against the new `SomeBlockM` until this lands. After it, `Checkpointer.hs` compiles on its own.
2. **`PactService.hs` (§2b).** With the carrier already Pact-5-only, each `SomeBlockM (…)` site now
   expects a single Pact-5 action — removing the Pact-4 arms is what makes the file typecheck again.
3. **`Pact5/TransactionExec.hs` (§2c).** Independent one-liner.
4. **`bench/…/ApplyCmd.hs` (§2d).** Only needed for the bench target / full `cabal build`.

**Predicted unused imports to DROP from `PactService.hs`** (all their symbols lived only in removed
arms): `:77` `Pact.Gas as Pact4`, `:93` `Chainweb.Pact4.TransactionExec`, `:94`
`Chainweb.Pact4.Validations`, `:105` + `:124` `Chainweb.Pact.PactService.Pact4.ExecBlock`, `:106`
`Chainweb.Pact4.Backend.ChainwebPactDb`, `:109` `Chainweb.Pact4.SPV`, `:125` `Chainweb.Pact4.Types`,
and `:83` `Pact.Types.Pretty` (only `Pact4.renderCompactText`, in `localPact4`). **Likely also `:118`
`Chainweb.Version.Guards`** — its only uses were `pact5` (`:279`, removed) and the
`validPPKSchemes`/`isWebAuthnPrefixLegal` in `localPact4` (removed); verify no other Guards symbol
survives before dropping the whole-module import.

**Imports that look removable but MUST be KEPT** (they back deferred Layer-B / shared-hub types, or
feed a surviving Pact-5 arm):

* `:114` `Chainweb.Pact4.Transaction as Pact4` — `UnparsedTransaction` in the signatures of
  `execNewGenesisBlock`/`execLocal`/`execPreInsertCheckReq` (`:582/756/1147`), `payloadObj`/`payloadBytes`
  used by `localPact5` (`:768/898`). (Deferred to `08` Step 6.)
* `:80` `Pact.Types.Command as Pact4` — `cmdToRequestKey` at `:1150` (outside any arm) and
  `cmdPayload`/`pMeta`/`pmGasLimit`/`_cmdHash` inside `localPact5`.
* `:81` `Pact.Types.Hash as Pact4` — `unHash`/`toUntypedHash` inside `localPact5` (`:862/929`).
* `:82` `Pact.Types.Runtime as Pact4` — provides `Pact4.Gas`, still in `execValidateBlock`'s return
  type `(:1008)` and in `execValidateBlock`'s caller chain. (Gas type is deferred to `08` Step 4.)
* `:139` `Pact.Parse as Pact4` — `ParsedInteger` in the genesis gas literal (`:627`).

**`Checkpointer.hs` drops:** `:54`, `:76`, `:84` (§2a.6).

**What does NOT break (and why that matters for the AncientIntel gate):**

* **`Internal.hs`** is untouched; the Pact-4 backend it references still exists (deleted only in
  Step 7), so it compiles.
* **The Pact-4 engine source** (`Chainweb.Pact4.*`, `…PactService.Pact4.ExecBlock`) is **not
  deleted** in Step 1 — only unreferenced from the orchestrator. It still compiles.
* **The Pact-4 test tree** drives the engine directly and uses `ForPact4`/`forAnyPactVersion`
  (Layer B, still present) — it does **not** import `SomeBlockM`, so it still compiles after Step 1.

So the Step-1 tree is fully green except for the one bench file (§2d).

---

## 4. Deferred — do NOT touch in Step 1

| deferred item | why it waits | `08` step |
|---|---|---|
| `PactVersion`, `PactVersionT(..)`, `Pact4T`, `ForSomePactVersion`/`ForPact4`/`ForPact5`, `forAnyPactVersion`, `ForBothPactVersions` (`Version.hs:407–448`) | Layer B; wide consumer set — collapsing is an existential-unwrap refactor, engine-independent | its own later step |
| `_blockInProgressPactVersion` + `BlockInProgress pv` polymorphism (`Pact.Types.hs:1162` and consumers `:1008/1051/1167/1203/1219/1256`) | Layer B; flows through `newBlock`/`continueBlock`/`finalizeBlock` and the miner/REST/web-service | later |
| `ForSomePactVersion` consumers: `MinerResources.hs:161–163`, `Miner/RestAPI/Server.hs:208/233`, `WebPactExecutionService.hs:60/66/71/76/80`, `Service/BlockValidation.hs:55`, `Pact.Types.hs:1008` | fall out of the Layer-B collapse, not Step 1 | later |
| `Internal` checkpointer `PactVersionT pv` generality + `Pact4RunnableBlock` + `emptyPact4BlockHandle` (`Internal.hs:154/169–197`, `Checkpointer.hs:236`) | kept generic; only ever called with `Pact5T` now; simplify when Layer B lands | later |
| `Pact4Upgrade` **constructor** + `pact4Upgrade` (`Version.hs:454–482`) | gated on removing the Kadena versions that still carry Pact-4 upgrade lists (R1) | `08` §6 |
| Shared hub types — `GasLimit`/`GasPrice` (`Pact4.Gas`, `Pact4.ParsedInteger`), `UnparsedTransaction`, `KeySet`, verifier-plugin interface | `08` §1b/§2 class (b); re-root only after the engine is gone | `08` Steps 3–6 |
| The ~18 `Chainweb.Pact.Transactions.*` upgrade modules, the Kadena versions, `cwtools`, the Pact-4 engine source + test tree | the long pole | `08` Steps 7–8 |

Step 1 writes code against none of these except to leave them exactly as they are (the Layer-B tags
simply always carry `Pact5`/`Pact5T` at runtime now).

---

## 5. Build-verification checklist

Toolchain is Linux-only (MEMORY `stoachain-build-box`): run on **AncientIntel** at `~/stoa-build`
(GHC 9.10.1 / Cabal 3.14.1.1); sync with `tar` over ssh. Windows has no toolchain.

**Gate (must pass — this is "Step 1 compiles"):**

```bash
cabal build lib:chainweb          # the library carries the whole dispatch; this is the real gate
cabal build chainweb-node         # the node binary (inherits the library)
cabal list-bin chainweb-node      # sanity: binary path prints
```

**Full-tree (should also pass after §2d):**

```bash
cabal build bench                 # needs the ApplyCmd.hs edit (§2d)
cabal build                       # everything; tests included
```

**Expectations / reading the result:**

* The library + node gate must be **clean under `-Werror`**. If it fails, it will be a
  *now-unused-import* error — cross-check against the DROP list in §3 (the compiler is the oracle;
  the list is the prediction).
* `chainweb-tests` is expected to still **compile** (the Pact-4 test tree and `ForPact4` survive
  Step 1). If a test-suite fails to *run*, baseline-diff first — MEMORY `chainweb-tests-known-failures`
  says ~21–25 failures are pre-existing upstream goldens; name them before blaming this change.
* **Correctness gate (the one that carries the whole track, `08` §6):** full replay from genesis on
  Stoa must be byte-identical. On Stoa every removed arm was dead (`pact5 … ≡ True`), so this is the
  proof that Layer-A collapse changed nothing. Do **not** attempt mainnet/testnet/devnet replay —
  Step 1 ends their replay capability by design (R4).

Do not run `cabal build`/`cabal test` as part of producing this spec; this section is the hand-off
for whoever executes on AncientIntel.

---

## 6. Watch-items

* **Keystone ordering.** `Checkpointer.hs` (§2a) before `PactService.hs` (§2b). The reverse order
  leaves `PactService.hs` passing a two-arm `Pair` to a one-arm carrier (or vice versa) and nothing
  compiles mid-edit.
* **Keep the GADT matches total.** Site 3 (`execContinueBlock`) and any other `case … of PactVersionT`
  must retain the `Pact4T` alternative as an `error` bottom until Layer B is removed — dropping it is
  a non-exhaustive-pattern `-Werror`.
* **`pact5` guard vs. `Chainweb.Version.Guards` import.** Removing site 1 removes the last `pact5`
  call in `PactService.hs`; the whole-module `Guards` import (`:118`) then likely goes too. Verify no
  other Guards symbol survives — if `localPact4`'s removal also took the last `validPPKSchemes`
  /`isWebAuthnPrefixLegal`, the import is fully dead.
* **This step carries the track (`08` §6).** Every later shared-type swap is single-consumer *because*
  Step 1 removed the second engine. If the Stoa replay gate is not byte-clean, stop — nothing
  downstream is valid.
* **MEMORY `stoa-forkatgenesis-forward-hazard`.** Leaving the `Pact4Upgrade` constructor and the
  `Version/Stoa.hs` `_ → ForkAtGenesis` wildcard untouched is correct and intentional for Step 1.

---

## 7. VALIDATION — 2026-12-26 (Step 1 landed + both gates green)

Committed as `27a128c8a` on `chainweb-4.0`. Edits applied exactly per §2 (carrier
collapse in Checkpointer, all 10 PactService dispatch sites, the Pact5/TransactionExec
guard, bench). 14 now-dead imports pruned via `-Werror` (the compiler was the oracle;
the unqualified `Chainweb.Pact.PactService.Pact4.ExecBlock` import predicted droppable
in §3 was in fact still used and kept). Net -297 lines.

**Compile gate (AncientIntel, GHC 9.10.1) — PASS.** `cabal build chainweb:lib:chainweb
chainweb-node` links clean under -Werror; `cabal build bench` compiles. (Target note:
`chainweb-node` is its own package, not `chainweb:chainweb-node`.)

**R2 replay gate (the correctness proof) — PASS.** Read-only full-history replay of the
live Stoa DB (7.3 GB snapshot, `~/replay-db` → copy `~/replay-run`) under the
Pact-4-removed binary, via the existing `~/replay-good.sh` procedure:

    chainweb-node --chainweb-version stoa --read-only-replay --database-directory ~/replay-run ...

Replayed genesis → tip on all 10 chains (initial cut height 550,567-550,568), logged
`finished fast forward replay`, exit 0, with NO mismatch / validation-failure / exception.
On Stoa `pact5 v cid h` is True from genesis, so every removed Pact-4 arm was dead at
runtime; the gate confirms the Layer-A collapse changed nothing on-chain. ~3.5 min at
~3000 blocks/sec/chain.

Per §6 the track is now unblocked: the later Track 2 steps (`08`) may layer on. The
binary used is kept at `~/chainweb-node-p4removed` on the box.
