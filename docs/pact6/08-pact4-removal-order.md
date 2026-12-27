# 08 — Pact 4 removal: the dependency-ordered plan

Status: **plan**, derived from the tree at `upgrade/chainweb-3.2.1` on 2026-12-26.
This is Track 2 of [`00-PROGRAM.md`](00-PROGRAM.md). Builds on the established facts
in §2 there; does not re-derive them.

All line numbers were read from this working tree and verified. Pact-4 types live
in the `pact` package (`Pact.Types.*`, `Pact.Parse`, `Pact.Gas`); Pact-5 types live
in `pact-tng` (`Pact.Core.*`); `Pact.JSON.*` is the shared `pact-json` package and is
**not** in scope — keep it.

---

## 0. What this plan removes, and what "clean" means here

The job is to make the Pact-5 execution path, the mempool, and the `/send` surface
stop naming any `pact` (Pact-4) type, then delete the Pact-4 engine and unlink the
package. Because Stoa executed **zero** blocks under Pact 4 (`00-PROGRAM.md` §2.1),
the Pact-4 engine is deleted, not kept as a historical engine — the clean Pact 5 that
survives is the historical engine. No execution semantics on our chain change.

Two things the task's framing ("six modules, then the mempool/REST surface") under-counts,
and this plan makes explicit:

1. The six modules sit on top of **shared hub types** — `GasLimit`/`GasPrice` in
   `Chainweb.Pact.Types` + `Chainweb.Mempool.Mempool`, the verifier-plugin interface in
   `Chainweb.VerifierPlugin`, the `KeySet` inside `Chainweb.Miner.Pact.Miner`. These are
   consumed by **both** engines today, so they cannot be re-rooted on Pact 5 until the
   Pact-4 engine stops consuming them.
2. `pact` cannot be unlinked after only the six modules + mempool/REST are converted.
   The **long pole** is the in-tree Kadena versions (`mainnet`, `testnet04`,
   `recapDevnet`, `devnet`) and their ~18 `Chainweb.Pact.Transactions.*` upgrade-payload
   modules — all `[Pact4.Transaction]` — plus the Pact-4 test tree and the Pact-4 uses in
   `cwtools`. See §5.

---

## 1. The complete Pact-4 surface (enumerated, with replacements)

### 1a. The six Pact-5-path modules

| # | site | Pact-4 thing | `pact-tng` replacement | class |
|---|---|---|---|---|
| 1 | `Pact5/Transaction.hs:20,39,93,95` | export + `import Chainweb.Pact4.Transaction qualified as Pact4`; `parsePact4Command :: Pact4.UnparsedTransaction -> …`; `codecEncode Pact4.rawCommandCodec bs` | new Pact-5 carrier `Chainweb.Pact5.Transaction.UnparsedTransaction` (newtype over the serialised `Command Text` bytes) + its codec; body becomes `parseCommand` (already present at `:83`) | **a** |
| 2 | `Pact5/Validations.hs:66,67,83` | `import Pact.Types.Gas as Pact4`; `import Pact.Parse as Pact4`; `Pact4.GasLimit (Pact4.ParsedInteger bgl) <- view psBlockGasLimit` | `psBlockGasLimit` becomes `Pact.Core.Gas.Types.GasLimit`; the `ParsedInteger` unwrap vanishes (Pact-5 `GasLimit` wraps `Gas Word64` directly). `:93` already converts to `P.GasLimit $ P.Gas …` — that line becomes the identity | **b** (via the `GasLimit` retype, step 4) |
| 3 | `Pact5/TransactionExec.hs:124,132,133,134,135` + `196–228` + `561` | imports `Pact.Types.{Gas,Verifier,Capability,Names,Runtime} as Pact4`; `runVerifiers` builds `pact4TxVerifiers` (`Pact4.ModuleName/QualifiedName/Verifier/SigCapability/ParsedVerifierProof`) and calls `runVerifierPlugins` with `Pact4.Gas`; `:561` `Just Pact4Upgrade{} -> error "Expected Pact 4 upgrade, got Pact 5"` | delete the Pact5→Pact4 verifier down-conversion once the plugin interface is Pact-5 (`Pact.Core.Verifiers.Verifier`, `Pact.Core.Capabilities.CapToken`, `Pact.Core.Names.{QualifiedName,ModuleName}`, `Pact.Core.Gas.Types.Gas`); delete the `Pact4Upgrade` guard when that constructor is removed | **b** (verifier) / **a** (dead guard) |
| 4 | `Pact5/Backend/ChainwebPactDb.hs:69,131,705–706,773` | `import Pact.Types.Persistence qualified as Pact4`; `toPactTxLog :: Pact.TxLog Pact.RowData -> Pact4.TxLog Pact.RowData`; `blockHistoryInsert :: Pact4.TxId -> …` | `Pact.Core.Persistence.TxId`; **delete** `toPactTxLog` — it is exported (`:69`) but has **no consumer anywhere in `src/`** (dead adapter) | **a** |
| 5 | `Pact5/Templates.hs:41,98` | `import Pact.Types.KeySet as Pact4`; `convertKeySet :: Pact4.KeySet -> PactValue` | `Pact.Core.Guards.KeySet`; drop the `StableEncoding . decodeOrThrow . J.encode` JSON bridge once `Miner.Pact.MinerKeys` is Pact-5 (step 6) | **b** |
| 6 | `Pact/PactService/Pact5/ExecBlock.hs:74,79,274,277,322,548–549,596,599` | `import Pact.Types.Gas as Pact4`; `import Chainweb.Pact4.Transaction as Pact4`; `execNewTransactions :: Miner -> Pact4.GasLimit -> … -> (…, Pact4.GasLimit, Bool)`; `fromIntegral @Pact5.SatWord @Pact4.GasLimit`; `InsertErrorUndersized (Pact4.GasPrice (ParsedDecimal …)) (Pact4.GasPrice …)`; `validateRawChainwebTx :: … -> Pact4.UnparsedTransaction -> ExceptT InsertError IO Pact5.Transaction`; `Pact5.parsePact4Command tx` | `GasLimit`/`GasPrice` → `Pact.Core.Gas.Types.*` (steps 4); the two `fromIntegral`/`GasLimit` bridges at `:281,:322` collapse to identity; `Pact4.UnparsedTransaction` → the new carrier; `parsePact4Command` → `parseCommand` | **b** (gas) / **a** (envelope) |

### 1b. The shared hub types the six modules stand on

| site | Pact-4 thing | replacement | note |
|---|---|---|---|
| `Chainweb.Pact.Types:506` | `_psBlockGasLimit :: !Pact4.GasLimit` (in **shared** `PactServiceEnv`) | `Pact.Core.Gas.Types.GasLimit` | read by `PactService.hs:197,494`, `Pact5/ExecBlock.hs:168`, `Pact5/Validations.hs:83`, and the Pact-4 `ExecBlock.hs:729` |
| `Chainweb.Pact.Types:551` | `_pactNewBlockGasLimit :: !Pact4.GasLimit` | same | fed from config |
| `Chainweb.Pact.Types:1159` | `_blockInProgressRemainingGasLimit :: !Pact4.GasLimit` | same | |
| `Chainweb.Pact.Types:471` | `MempoolPreBlockCheck Pact4.UnparsedTransaction to` | new carrier | |
| `Chainweb.Chainweb.Configuration:391` | `_configBlockGasLimit :: !Mempool.GasLimit` (re-exported Pact-4 `GasLimit`) | `Pact.Core.Gas.Types.GasLimit` | default `1_600_000` (`:456`) |
| `Chainweb.Mempool.Mempool:136,210,213,230,231–233` | `import Pact.Types.Gas (GasLimit,GasPrice)`; `txGasPrice :: t -> GasPrice`; `txGasLimit :: t -> GasLimit`; `InsertErrorOversized GasLimit`; `InsertErrorUndersized GasPrice GasPrice` | `Pact.Core.Gas.Types.{GasLimit,GasPrice}` | `InsertError`/`TransactionConfig` are the mempool's public vocabulary |
| `Chainweb.VerifierPlugin:38–41,56,72–79` | `import Pact.Types.{Capability,Gas,PactValue,Verifier}`; `STRef s Gas`; `runVerifierPlugins :: … -> Gas -> [Verifier ParsedVerifierProof] -> IO (Either VerifierError Gas)` | `Pact.Core.Gas.Types.Gas`, `Pact.Core.Verifiers.{Verifier,ParsedVerifierProof}`, `Pact.Core.PactValue.PactValue`, `Pact.Core.Capabilities` | `VerifierError` is already Pact-5 (`Pact.Core.Errors`) — the interface is a 4/5 chimera |
| plugins: `VerifierPlugin/Allow.hs`, `Hyperlane/Announcement.hs`, `Hyperlane/Message/{After225,Before225}.hs`, `SignedList.hs` | Pact-4 `Gas`/`PactValue`/`Verifier` | Pact-5 equivalents | 5 of the 8 plugin files |
| `Chainweb.Miner.Pact:65,80` | `import Pact.Types.KeySet as Pact4`; `newtype MinerKeys = MinerKeys Pact4.KeySet` | `Pact.Core.Guards.KeySet` | `Miner` embeds this; it flows into coinbase, config, mining coordination |
| `Chainweb.Version:453–465,482` | `data PactUpgrade where Pact4Upgrade { _pact4UpgradeTransactions :: [Pact4.Transaction], … } \| Pact5Upgrade { … [Pact5.Transaction] }`; `pact4Upgrade` | drop the `Pact4Upgrade` constructor and `pact4Upgrade` | gated on removing every version that uses it (§5) |

### 1c. The wire envelope → mempool → `/send` surface

The mempool transaction type is `Pact4.UnparsedTransaction = Command (PayloadWithText PublicMeta Text)` (`Chainweb.Pact4.Transaction:98`). It threads through:

| site | Pact-4 thing |
|---|---|
| `Chainweb.Pact4.Transaction:98,129` | `UnparsedTransaction`; `rawCommandCodec :: Codec UnparsedTransaction` |
| `Chainweb.hs:273,276,777` | `Mempool.InMemConfig Pact4.UnparsedTransaction`; `_inmemTxBlockSizeLimit = gl` (a `GasLimit` wearing the word "size"); `mempoolsToServe :: [(ChainId, MempoolBackend Pact4.UnparsedTransaction)]` |
| `Chainweb.Mempool.Consensus:60,119–120,171,183,193` | `mpcMempool :: MempoolBackend Pact4.UnparsedTransaction`; `HashableTrans (PayloadWithText PublicMeta Text)`; `toCWTransaction = codecDecode Pact4.rawCommandCodec` (fork-recovery re-insert) |
| `Chainweb.WebPactExecutionService:42,51,52,111,132` | `Pact4.UnparsedTransaction`; `Vector (Pact4.Command (Pact4.PayloadWithText Pact4.PublicMeta Text))` |
| `Chainweb.Pact.RestAPI.Server:147,259–272,282,306,328,613` | `_pactServerDataMempool`; `sendHandler :: … -> MempoolBackend Pact4.UnparsedTransaction -> Pact4.SubmitBatch -> Handler Pact4.RequestKeys` (Pact-4 end-to-end, carries `-- TODO: convert to Pact 5` at `:255`); `checkResult :: … (Either InsertError Pact4.UnparsedTransaction)`; `pollHandler`/`listenHandler` take the Pact-4 mempool but already speak `Pact5.PollRequest`/`ListenRequest` |
| `Pact5/ExecBlock.hs:596` | `validateRawChainwebTx :: … -> Pact4.UnparsedTransaction -> ExceptT InsertError IO Pact5.Transaction` — the mempool→block seam |

Replacement for the whole column: a Pact-5-native carrier. The thinnest correct form is a
newtype over the serialised `Command Text` bytes with a codec mirroring `rawCommandCodec`,
exposing `txGasPrice`/`txGasLimit`/`txMetadata`/hash via `Pact.Core.Command.Types` accessors.
`/send`'s batch/response types move to `Pact.Core.Command.Server.*` (already imported for
poll/listen at `Server.hs:138`).

---

## 2. Classification, with justification

**Class (a) — pure newtype/alias swap over identical bytes; replay-safe by construction.**

- **Wire envelope** (items 1, 6-envelope, 1c). Justified by `00-PROGRAM.md` §2.2:
  `parsePact4Command` round-trips the mempool bytes through `rawCommandCodec` back into
  `Aeson.decodeStrict'` and hands them to Pact 5's own `parseCommand`. The serialised
  bytes never change; the hash (`txHasher`) is taken over those same bytes
  (`Pact4.Transaction:119–125` hashes `_cmdHash`). A newtype carrying the same
  `ShortByteString` reproduces every byte and every hash.
- **`TxId`** (item 4). Pact-4 and Pact-5 `TxId` are both integer newtypes; the value is
  only ever written as a SQLite `SInt` column (`ChainwebPactDb.hs:778`). The on-disk datum
  is the integer, not the Haskell type.
- **`toPactTxLog`** (item 4) and the **`Pact4Upgrade` guard** (item 3, `:561`): dead on our
  chain — no `src/` consumer / no Stoa upgrade exists — so these are deletions, not swaps.

**Class (b) — representation change; prove bit-identical by full replay (R2) before fleet.**

- **`GasLimit`** (items 2, 6, 1b). Pact-4 `GasLimit = GasLimit ParsedInteger` (an `Integer`)
  vs Pact-5 `GasLimit = GasLimit (Gas Word64)`. Different carrier type **and** different JSON
  encoding. It is a consensus parameter (block validation `assertBlockGasLimit`, mempool
  admission). The tree already bridges the two with `fromIntegral`
  (`Validations.hs:93`, `Pact5/ExecBlock.hs:281,322`), which is exactly why a canonical swap
  must be proven, not assumed. **This is the same type the gas redesign changes
  (`00-PROGRAM.md` §4 / `07-gas-and-block-size.md`) — coordinate the two.**
- **`GasPrice`** (items 6, 1b). Pact-4 `GasPrice ParsedDecimal` vs Pact-5 `GasPrice Decimal`.
  Lives in `InsertError`/`TransactionConfig` and the min-gas-price floor (Yin engine).
  It drives mempool **admission ordering**, which selects block contents — so the check is
  admission-equivalence, not only pure replay.
- **Verifier interface** (item 3, 1b). Re-typing `runVerifierPlugins` + the 5 plugins from
  Pact-4 `Gas`/`Verifier`/`Capability`/`PactValue` to Pact-5 changes the gas-accounting path
  inside verification; verifier gas is charged to the tx and decides tx success → block
  outputs. Highest semantic risk item in the track. (`TransactionExec.hs:runVerifiers`
  currently does a Pact5→Pact4 down-conversion *precisely because* the interface is Pact-4;
  removing that conversion is the change under test.)
- **`KeySet`** (items 5, 1b). The miner keyset is injected into coinbase/fund-tx data as a
  `PactValue` (`Templates.hs:90–100`) and `Miner` is JSON-serialised. Re-rooting
  `MinerKeys` on `Pact.Core.Guards.KeySet` is safe only if the resulting `PactValue` and
  the `Miner` JSON are byte-identical.

---

## 3. Dependency order

Principle: **a shared type that the Pact-4 engine still consumes cannot be re-rooted on
Pact 5 until that engine is gone.** `GasLimit`, `GasPrice`, `KeySet`/`Miner` are all consumed
by both engines today, and the mempool cannot yield a Pact-5 carrier while the Pact-4 block
builder still reads `Pact4.UnparsedTransaction` from it. So the Pact-4 **engine dispatch** is
collapsed early (safe on Stoa — the branch was never taken), which turns every subsequent
shared-type swap into a single-consumer change.

Each step below is the minimal set of files that compiles as a unit and is replay-checkable
on its own. Steps 4–7 are individually large but cannot be split finer without leaving the
tree non-compiling.

**Step 0 — add the Pact-5 carrier (no wiring).** New `Chainweb.Pact5.Transaction.UnparsedTransaction`
+ codec, mirroring `rawCommandCodec` over identical bytes. Compiles alongside Pact 4; nothing
uses it yet. *Verify:* codec round-trips a corpus of live mempool bytes to identical output. (a)

**Step 1 — collapse the engine dispatch to Pact-5-only.** In `Chainweb.Pact.PactService`
delete the Pact-4 arm of the `SomeBlockM $ Pair Pact4.readInitModules (error "pact5")`
dispatch (`:281`) and the Pact-4 coinbase/exec branches (`:504–518`), drop
`import … PactService.Pact4.ExecBlock`; delete the `Pact4Upgrade{}` guard at
`TransactionExec.hs:561`. *Verify:* full replay from genesis — on Stoa the Pact-4 arm was
never reached (Pact 5 at genesis), so output is unchanged. (a for Stoa; it also ends
Kadena-mainnet replay capability — accepted per `00-PROGRAM.md` R4.)

**Step 2 — `TxId`/`TxLog`** (`Pact5/Backend/ChainwebPactDb.hs`). Swap `Pact4.TxId` →
`Pact.Core.Persistence.TxId` at `:773`; delete the dead `toPactTxLog` (`:69,705–706`).
Touches only this module + the checkpointer-internal caller of `blockHistoryInsert`.
*Verify:* integer column identical; trivial replay. (a)

**Step 3 — verifier-plugin interface** (`Chainweb.VerifierPlugin` + the 5 plugins + the
`runVerifiers` call site in `Pact5/TransactionExec.hs:196–228`). Re-type `Gas`/`Verifier`/
`Capability`/`PactValue` on `pact-tng`; delete the Pact5→Pact4 down-conversion. *Verify:*
replay every block containing a verifier tx (Hyperlane / SignedList / Allow); verifier-gas
and tx outcomes must match. (b)

**Step 4 — `GasLimit`/`GasPrice`** across the now-single-consumer shared hub:
`Chainweb.Pact.Types` (`:506,:551,:1159`), `Chainweb.Chainweb.Configuration:391`,
`Chainweb.Mempool.Mempool` (`InsertError`, `TransactionConfig`), and the collapse of the
`fromIntegral`/`GasLimit` bridges in `Pact5/Validations.hs:83,93` and
`Pact5/ExecBlock.hs:281,322`. *Verify:* full replay (block-gas-limit is consensus) **and**
a mempool-admission diff on a captured tx stream (GasPrice ordering). Co-design with the gas
workstream. (b)

**Step 5 — `KeySet`/`Miner`** (`Chainweb.Miner.Pact:80`, `Pact5/Templates.hs:98`). Re-root
`MinerKeys` on `Pact.Core.Guards.KeySet`; simplify `convertKeySet`. *Verify:* `Miner` JSON
byte-identical; replay coinbase outputs. (b)

**Step 6 — wire envelope + mempool + REST + consensus + web service.** Swap
`Pact4.UnparsedTransaction` → the Step-0 carrier in `Chainweb.hs` (`:273,276,777`),
`Chainweb.Chainweb.ChainResources`, `Chainweb.Mempool.{Mempool,InMem,Consensus}`,
`Chainweb.WebPactExecutionService`, `Chainweb.Pact.Types:471`,
`Pact5/ExecBlock.hs:596` (`validateRawChainwebTx`), and `Chainweb.Pact.RestAPI.Server`
(`/send`, `/poll`, `/listen`, `:147,259–272,282,306,328,613`). `parsePact4Command` →
`parseCommand`; `/send` batch/response types → `Pact.Core.Command.Server.*`. *Verify:*
bytes/hash identical (a, §2.2); admission getters already covered by Step 4. This is the
largest diff but semantically a newtype swap. (a)

**Step 7 — delete the Pact-4 engine** (§5) and the Pact-4-only machinery left in
`Chainweb.Pact.Types` (`CommandResultFor Pact4`, `ModuleCacheFor Pact4`,
`TransactionFor Pact4`, `Pact4GasPurchaseFailure`, `hashPact4TxLogs`, `pact4CommandToBytes`,
`pactLoggers`, `_Pact4LocalResult*`). After this the Pact-5 path names no `pact` type.

**Step 8 — unlink `pact`** (§5, last). Nothing compiles against it; remove the dependency.

Steps 1–6 are each reversible and independently shippable behind replay; Step 1 is the only
one whose correctness rests on the Stoa-specific fact (no Pact-4 blocks), so it carries the
replay burden for the whole track.

---

## 4. What unlinks `pact`, and the full gate list

**The unlink itself** is four edits:

- `chainweb.cabal:436` — `, pact >= 4.2.0.1` (library `build-depends`).
- `chainweb.cabal:565` — `, pact` (the `chainweb-tests` test-suite `build-depends`).
- `cabal.project:64–68` — the `package pact` stanza (`ghc-options`, flags).
- `cabal.project:95–98` — the `source-repository-package` for `https://github.com/StoaChain/pact.git`
  (tag `ef859d8b…`). Leave the `pact-5` SRP at `:100–103` and `pact-json` untouched.

**But the unlink only type-checks once every `pact` consumer below is gone.** After the six
modules + mempool/REST (Steps 1–6) these still reference `pact`:

1. **The Pact-4 engine source** — `src/Chainweb/Pact4/*` (9 files) + `src/Chainweb/Pact/PactService/Pact4/ExecBlock.hs`. Remove from `chainweb.cabal` exposed-modules
   (`:254,306,327,334,339–344`).
2. **`Chainweb.Pact.Types` Pact-4-only machinery** — the type-family instances and helpers
   listed in Step 7.
3. **The verifier plugins' residue** — once Step 3 is done, none; confirm.
4. **The in-tree Kadena versions (the long pole)** — `Chainweb.Version.{Mainnet,Testnet04,Development,RecapDevelopment}` use `pact4Upgrade` and import `Pact.Types.{Runtime,Verifier}` (e.g. `Mainnet.hs:26–27,206–210`). They are **wired into the registry**: `Chainweb.Version.Registry` seeds `[(mainnet,…),(testnet04,…)]` (`:60`), refuses to unregister them (`:78–79`), and `knownVersions = [mainnet, testnet04, recapDevnet, devnet, stoa]` (`:204`). Dropping `pact` therefore requires either deleting these versions (and rewriting the registry's baked-in defaults + `findKnownVersion`/`knownVersions`) or porting their genesis+upgrades to Pact 5. This is the open "one repo or two" question in `00-PROGRAM.md` §9.
5. **The upgrade-payload modules** — `Chainweb.Pact.Transactions.*`: `CoinV3..V6`, `FungibleV2`, `Mainnet0..9`, `MainnetKAD`, `Other`, `RecapDevelopment` (~18 modules, `chainweb.cabal:351–368`), each `transactions :: [Pact4.Transaction]` (e.g. `CoinV3Transactions.hs:10,13`). They feed only the Kadena versions in (4); they fall with them.
6. **Kadena Pact-4 genesis payloads** — the non-Pact5 `Chainweb.BlockHeader.Genesis.*` modules imported by the versions in (4).
7. **The Pact-4 test tree** — §5.
8. **`cwtools`** — `cwtools/cwtools.cabal` lists `pact` for `compact`/`ea`/`header-dump`/`db-checksum`/`pact-diff` (`:135,165,224,314`); sources `ea/Ea.hs`, `header-dump/Main.hs`, `txstream/Main.hs`, `db-checksum/Main.hs` import Pact-4. `ea` (the genesis generator) and `pact-diff` need porting or their Pact-4 paths removed before `pact` leaves `cwtools.cabal`.

The `node/` executable links no `pact` directly (`node/chainweb-node.cabal` has no `pact`
entry) — it inherits from the library, so it is **not** a gate.

---

## 5. The Pact-4 source + test footprint to delete

**Engine source (10 files).**
`src/Chainweb/Pact4/`: `Backend/ChainwebPactDb.hs`, `ModuleCache.hs`, `NoCoinbase.hs`,
`SPV.hs`, `Templates.hs`, `Transaction.hs`, `TransactionExec.hs`, `Types.hs`,
`Validations.hs` (9 files, ≈4,038 lines per `00-PROGRAM.md` §2.3) **plus**
`src/Chainweb/Pact/PactService/Pact4/ExecBlock.hs` (the Pact-4 block executor, separate dir).

**Test tree (22 files, ≈11,286 lines).**
`test/lib/Chainweb/Test/Pact4/`: `Utils.hs`, `VerifierPluginTest/Transaction.hs`,
`VerifierPluginTest/Transaction/Message/{After225,Before225}.hs`,
`VerifierPluginTest/Transaction/Utils.hs`, `VerifierPluginTest/Unit.hs` (6).
`test/unit/Chainweb/Test/Pact4/`: `Checkpointer`, `DbCacheTest`, `GrandHash`,
`ModuleCacheOnRestart`, `NoCoinbase`, `PactExec`, `PactMultiChainTest`, `PactReplay`,
`PactSingleChainTest`, `RemotePactTest`, `RewardsTest`, `SPV`, `SQLite`, `TTL`,
`TransactionTests`, `VerifierPluginTest` (16).
Remove the matching `chainweb.cabal` entries at `:507–512` and `:645–660`.

**Kadena-version baggage (the long pole, §4 items 4–6).** Deleted or Pact-5-ported together
with the registry rewrite: `Chainweb.Version.{Mainnet,Testnet04,Development,RecapDevelopment}`,
the ~18 `Chainweb.Pact.Transactions.*` modules (`chainweb.cabal:351–368`), and their Pact-4
genesis payloads.

**Keep:** the whole `Chainweb.Pact5.*` tree (≈2,953 lines), `Chainweb.Version.Stoa` and its
Pact-5 genesis payloads, `pact-tng`, `pact-json`, and the Stoa coin contract.

---

## 6. Watch-items

- **R1 interaction.** Removing the `Pact4Upgrade` constructor (Step 1 / `Chainweb.Version`)
  is a change to the shared fork/upgrade vocabulary. It is safe on Stoa (`_versionUpgrades = AllChains mempty`) but is gated on the Kadena-version decision in §4(4). Do not remove the
  constructor while any registered version still carries a `pact4Upgrade` list.
- **Step 1 carries the track.** Every later shared-type swap is clean *because* Step 1
  removed the second consumer. If Step 1's replay is not clean, stop — nothing downstream is
  valid.
- **Gas coupling.** Step 4 (`GasLimit`) and `07-gas-and-block-size.md` edit the same type.
  Sequence them as one design, or Step 4 will be redone when the gas model lands.
- **Verifier replay corpus.** Step 3 needs blocks that actually exercised each plugin;
  if the live chain has none for a given plugin, construct them on Homunculus before trusting
  the swap.

---

## 7. CORRECTION — 2026-12-26 (found while attempting Step 2)

Step 1 landed and passed its replay gate (see `12` §7). Attempting **Step 2 (TxId/TxLog)**
revealed that §3's premise — "Step 1 turns every subsequent shared-type swap into a
single-consumer change" — is **false for any type the dead-but-still-present Pact-4 engine
SOURCE still names.** Specifically:

- `BlockHandle (pv)` in `Chainweb.Pact.Backend.Types:148` has `_blockHandleTxId :: !Pact4.TxId`.
  It is a **shared** type (both engines' block handles) and `Pact5/Backend/ChainwebPactDb.hs`
  bridges it to Pact-5 `TxId` via a `coerced` lens (`latestTxId`, :494). Retyping the field,
  or `blockHistoryInsert`'s signature, breaks that bridge AND the Pact-4 engine source
  (`Pact4/Backend/ChainwebPactDb.hs:840` uses the same shared handle).

Consequence: collapsing the engine **dispatch** (Step 1) does NOT make the shared types
single-consumer, because the Pact-4 engine **source** still compiles and names them. The
class-(b)/shared re-roots (TxId, GasLimit, GasPrice, KeySet, verifier interface) are only
genuinely single-consumer once the **Pact-4 engine source is deleted (Step 7)**. So the
clean order is: Step 1 (done) → **delete the Pact-4 engine source + its test tree early**
(the part NOT gated on the Kadena versions) → then the shared-type re-roots become trivial.

The only truly-isolated part of Step 2 is deleting the dead `toPactTxLog` adapter
(`Pact5/Backend/ChainwebPactDb.hs`, no consumer anywhere) — fold it into whichever step
touches that file next. The Step-7 engine-source deletion is itself gated on the
"one repo or two" Kadena-version decision (`00-PROGRAM.md` §9) — a maintainer call.

---

## 8. VERIFIER RESIDUALS after A4/A5 — 2026-12-27

A4/A5 (`14e67a1c0`) re-typed `Chainweb.VerifierPlugin` and its five plugins onto
`Pact.Core.*` and deleted the Pact-5 -> Pact-4 down-conversion that used to sit at
`Pact5/TransactionExec` (`convertPactValue`, a JSON round-trip through `fromJuste`).
Two behaviour changes survive that swap. Both are **forward-only**: a scan of the
replayed payload store through the library found **0 of 4,458 transactions in all of
Stoa history (genesis -> 550,567, 10 chains)** carrying a `verifiers` field or naming
any plugin, so no historical digest depends on either. Positive control for that scan:
4,458/4,458 payloads contain `\"networkId\"` (a raw grep over the SST files finds
nothing — they are snappy-compressed, which is why the scan goes through the library).

### 8.1 Error text reaching tx outputs

The hyperlane plugins embed `sshow` of a `PactValue` in their `VerifierError` messages,
and those messages reach transaction outputs, so they are consensus-visible. Pact 4's
`Literal` declared its fields with **record syntax**, so its derived `Show` rendered
`LString {_lString = "x"}`; Pact 5's is positional and renders `LString "x"`. A
historical block holding a *failing* `hyperlane_v3_message` verifier tx would therefore
hash differently. `test/unit/Chainweb/Test/Pact5/HyperlanePluginTests.hs` had this
Pact-4 rendering frozen in a golden and caught the change; the golden was updated.

### 8.2 signed_list hashes a Decimal, and the scale is part of the preimage

`VerifierPlugin/SignedList.hs:138` folds `T.encodeUtf8 (T.pack (show d))` into
SHA3-256. `Data.Decimal`'s `Show` honours `decimalPlaces`, so `1.00` and `1` are the
same number with different preimages and different digests.

Which scale reaches the plugin is decided by `Pact.Core.Legacy.LegacyCodec.decimalCodec`
**before** the plugin sees the value — and that module is **byte-identical between
pact-tng and pact-6**, so this is one mechanism, not two:
- `enc`, for a mantissa within +/-(2^53-1), emits a bare JSON number and **discards**
  trailing-zero scale; beyond that it emits `{"decimal": "<show d>"}`, which **keeps** it.
- `dec (Number n)` canonicalises via `fromRational . toRational`.
- `dec (Object o)` uses `readMaybe`, which **preserves the scale as written**.

The removed bridge re-encoded and re-decoded, so it applied `enc`-then-`dec` once more.
Measured preimages on both sides of the swap (`show d`, which *is* the preimage
component, so no hashing is involved in the comparison):

| client wrote                      | pre-A4 preimage       | post-A4 preimage      |         |
|-----------------------------------|-----------------------|-----------------------|---------|
| `1.0` (bare)                      | `1`                   | `1`                   | same    |
| `1.00` (bare)                     | `1`                   | `1`                   | same    |
| `{"decimal":"1"}`                 | `1`                   | `1`                   | same    |
| `{"decimal":"1.00"}`              | `1`                   | `1.00`                | DIFFERS |
| `{"decimal":"1.0000"}`            | `1`                   | `1.0000`              | DIFFERS |
| `{"decimal":"9007199254740.991"}` | `9007199254740.991`   | `9007199254740.991`   | same    |
| `{"decimal":"9007199254740.9910"}`| `9007199254740.9910`  | `9007199254740.9910`  | same    |

So the divergence is **exactly** the escape form carrying trailing zeros with a safe
mantissa. Bare numbers are byte-identical because the value was already canonical before
the bridge, making the bridge idempotent. An **unsafe** mantissa is byte-identical too —
`enc` uses the escape form there, so the bridge never flattened it. Post-A4 the node
honours the scale the client actually wrote, which is the more defensible contract; but
it is a change, and `signed_list` **is** in Stoa's enabled set
(`Version/Stoa.hs:142` = `hyperlane_v3_message`, `allow`, `signed_list`), so it is live
going forward even though it is unexercised to date.

`allow` touches no `Decimal`. Hyperlane `After225`'s only `Decimal` use is
`properFraction d` for an integer threshold, which is scale-independent. `signed_list`
is the only plugin whose behaviour depends on `Decimal` scale.

**Consequence for the Pact 6 arm: any change to `LegacyCodec` is a consensus change for
`signed_list`.** That is the reviewable form of the constraint — "do not let the codecs
drift" is not something a reviewer can check.

To make the preimage assertable at all, `Chainweb.VerifierPlugin.SignedList` now exports
`hashListPreimage`. It is needed because no end-to-end fixture can isolate this: with one
frozen signature, every scale rendering fails indistinguishably from a genuinely bad
signature.

### 8.3 Resolution: the preimage canonicalises the amount (B2)

`foldHashList` now folds `show (normalizeDecimal d)` rather than `show d`, and hands
the canonicalised value back as the stripped message part. Minimal scale, nothing else.

**What the `Decimal` actually is.** A `signed_list` message part that is a `Decimal` is
the amount in a FinP2P instruction -- the fixtures are
`["issue","finp2p","citi:102:<uuid>","finId",<pubkey>,<amount>]`. So the question is not
abstract: it is whether `1`, `1.00` and `1.000000000000` of an asset are the same amount.
They are, and before this change they produced three digests, so a genuine institutional
signature over a padded amount failed as `"Signature verification failed"` -- indistinguishable
from a forgery.

**Padded amounts are the normal case, not an edge case.** Pact's `round`/`floor`/`ceiling`
with a precision argument are implemented with `Data.Decimal`'s `roundTo'`, which sets the
scale to *exactly* the requested precision and pads with zeros. `(round amount 12)` -- the
standard token-precision idiom -- therefore yields `1.500000000000`. `*` and `/` normalise
(their `Num`/`Fractional` instances call `normalizeDecimal`), but `+` and `-` use `roundMax`
and inherit the wider operand's scale, and the `{"decimal": "..."}` wire form preserves
whatever was written.

**It also removes a contradiction inside the plugin.** `Data.Decimal`'s `Eq` is value-based
(`roundMax`, then compare mantissas), so the `strippedMsgParts == capMsgParts` check at the
plugin's entry point was *already* scale-blind. Only the digest was not. The plugin therefore
asserted both "`1.00` and `1` are the same list" (capability check) and "they are different
lists" (signature check). This is the reviewable form of the fix: the digest now agrees with
the equality the plugin already relies on.

**Why minimal scale and not "exactly one trailing zero on whole amounts".** The proposal on
the table was to render whole amounts as `2.0`, to keep them visibly distinct from integers.
Two findings killed that half:

1. It is unnecessary. `parseHashListNode` has **no integer case** -- `PLiteral (LInteger _)`
   falls through to `"Invalid PactValue type for hashing"` and the whole message is rejected.
   Every number in a signed list is necessarily a `Decimal`, so there is no integer for `2.0`
   to distinguish itself from. (On the wire the distinction is not the decimal point either:
   `integerCodec` encodes integers as `{"int": n}`, so a **bare** JSON number decodes as a
   `Decimal`.)
2. It is expensive. Forcing scale 1 rewrites `1` to `1.0`, changing the preimage of every
   whole amount and invalidating every existing signature vector. **There is no private key in
   the repo** -- only `slPubKey` and `slSignature`, inherited from upstream -- so those vectors
   cannot be regenerated, only replaced with ones we mint ourselves. They are the only
   independent check that our digest matches upstream's implementation.

Minimal scale costs neither: a bare `1` already arrives at scale 0 (`dec (Number n)` is
`fromRational . toRational`) and `normalizeDecimal` leaves it there, so the upstream vectors
keep verifying. Confirmed by the gate: all five `Pact5 SignedList Plugin Tests` pass,
`signedListValidatorTestNested` (the FinP2P amount fixture) among them, and
`signedListValidatorTest - bad signature` still fails -- the change converges representations
without weakening verification.

**Scope.** Plugin-local, deliberately. The same canonicalisation inside `LegacyCodec` would
change every `Decimal` in Pact, coin balances included. Not that.

**Two residuals in the same function. The first is now FIXED -- see 8.4; the second is still
open.** Neither is caused by this change and
both share its window -- free to change while verifier coverage is zero, fork-gated from the
first transaction that uses the plugin:

- **No domain separation.** `foldHashList` does `BS.concat chunks` with no delimiter and no
  type tag, so the string `"1.0"` and the decimal `1.0` produce identical preimages, and
  `["ab","c"]` collides with `["a","bc"]`. A nested list contributes a bare 32-byte digest,
  so a 32-byte string collides with it too. Now exhibited rather than argued, as group H9 of
  the verifier corpus: each case feeds a *different* message list with a matching capability
  and the one frozen signature still verifies. No private key was needed, because a collision
  is precisely the case where the existing signature keeps verifying -- which is also why
  these could not have been written as success-path vectors.

  **This commit widens the reach of the string/decimal leg, and that is worth stating
  plainly.** Canonicalising funnels every rendering of an amount onto one preimage, so where
  before only a scale-0 decimal shared bytes with the string `"1"`, now `1`, `1.00` and
  `1.000000000000` all do. The number of collisions per value is unchanged -- each rendering
  always collided with the string spelling it -- but an attacker no longer has to know the
  scale the signer used, so substitution became *reliable* rather than merely possible. That
  is not an argument against canonicalising: the alternative was rejecting genuine signatures
  over padded amounts, the collision already existed at the canonical scale, and the
  capability comparison was already assuming scale did not matter. It does mean H9 wants
  deciding at the `Pact6Fork` flip rather than after it.

  **What bounds a collision is the consuming Pact module, and nothing else.** An earlier
  revision of this section named `strippedMsgParts == capMsgParts` as the backstop. That is
  wrong, and the correction matters more than the original claim did. Both sides of that
  comparison are sender-supplied in the same transaction: `runVerifierPlugins` takes the caps
  from each `Verifier` record's `_verifierCaps` (`VerifierPlugin.hs:127`), and that record
  comes off `payload ^. pVerifiers` (`Pact5/TransactionExec.hs:659`) -- the same field as the
  proof. The comparison therefore forces the sender to be *self-consistent* (to declare the
  parts they are in fact presenting) and tests nothing against the off-chain signer's intent.
  Structurally it cannot: there is no third input for it to test against.

  The real bind is one level up, in `enforce-verifier`: it resolves the verifier name in
  `eeMsgVerifiers` and then requires `anyCapabilityBeingEvaluated verCaps`
  (`pact-6 .../CEK/CoreBuiltin.hs:1971`), so the `(K args)` the module is currently acquiring
  must itself be among the sender's declared caps. That chains the signature to *whatever
  argument values the module's own call site uses*. Hence:

  - A module that **fixes or derives** the parts it enforces -- from its own state, or
    hardcoded -- removes the sender's freedom to *choose* the target. It does not eliminate
    the collision: the sender then needs a signature whose bytes concatenate to that specific
    list's concatenation, read differently, which is still a real attack wherever a signer's
    intended list happens to concatenate the same way as the module's fixed one. The weaker
    claim is the correct one -- "binds the attestation to those values" does not survive
    someone working the example. This is the exception, not the default.
  - A module that **passes caller-supplied parts through** to `with-capability` binds nothing:
    the caller picks the parts, declares matching caps and supplies a matching proof, all
    three consistent with each other and anchored to nothing. This is the default shape, and
    the one a mint function is most likely to be written in.

  Two details make "the module's call site" a reviewable object rather than a figure of
  speech, and both tighten the bound:

  - `anyCapabilityBeingEvaluated` (`IR/Eval/Runtime/Utils.hs`) tests against
    `esCaps . csCapsBeingEvaluated` -- the capability **mid-acquisition**, not one already
    granted. So it is the defcap currently being acquired that must be among the sender's
    declared caps, which is stronger than "some granted capability matches".
  - `enforceStackTopIsDefcap` rejects any stack top whose `_sfFnType` is not `SFDefcap`, so
    `enforce-verifier` cannot be called from an ordinary defun at all. The call site is
    structurally forced to be a defcap body.

  **This bound does not move at the flip.** The same `coreEnforceVerifier` logic is present in
  pact-6 at `pact/Pact/Core/IR/Eval/CEK/CoreBuiltin.hs:1965` and, with identical semantics, in
  the Direct evaluator at `pact-repl/Pact/Core/IR/Eval/Direct/CoreBuiltin.hs:1958` -- the check
  is the same in both, only the error plumbing differs (`throwUserRecoverableError` against
  `returnCEKError`). The verifier-corpus lane reports the same in pact-tng 5.4.1, the live
  Pact-5 arm, at the same two locations; that half is their verification rather than one made
  here, since only the pact-6 tree is checked out locally.

  What is never bypassed is the signature itself -- a collision cannot invent an attestation.
  What it permits is taking a genuinely signed byte sequence and presenting it **re-split**, so
  the module reads different values out of the same signed bytes. The signer signed bytes, not
  a structure. For a list shaped `["issue", <asset>, <account>, ..., <amount>]`, re-reading it
  is the entire attack surface.

  This makes H9 partly a **contract-guidance** item and not only a digest item, and it changes
  what "accept it" costs: accepting means committing to guidance -- every Stoa module consuming
  `signed_list` fixes the parts it enforces rather than passing them through -- with nothing in
  the protocol enforcing that guidance. Worth settling before the first consuming module is
  written rather than after.

  **Sequencing.** Fixing this (a length or type prefix per node) changes every preimage and
  so invalidates every signature vector, exactly as forcing a trailing zero would have. It
  therefore depends on the corpus lane's vector generator, which is what would give us the
  ability to regenerate vectors at all -- so the generator is decided first, then this. It is
  also a deliberate divergence from upstream's digest, which is a product decision and not a
  cleanup: nothing upstream is live (Kadena reverted their own enablement) and Stoa usage is
  zero, so it is free today and fork-gated from the first transaction that uses the plugin.
- **The fold is unmetered.** The only charge is the flat `Gas 650` for signature verification;
  hex decoding and SHA3 are free at any input size, and this change adds per-node `Rational`
  work on top. Verifier gas belongs to the lane that owns `Chainweb.Test.Stoa.VerifierGas`.

**Note for the verifier-corpus lane.** Two cases in `Chainweb.Test.Stoa.VerifierGas` pinned
the pre-fix behaviour and now assert the wrong thing -- the `{"decimal":"1.00"}` and
`{"decimal":"1.0000"}` cases expecting `"Signature verification failed"`. Both should now
expect the flat-650 charge. The bare-number cases, the `{"decimal":"1"}` case and
"the capability check itself is scale-insensitive" are all unaffected.

### 8.4 Resolution: the preimage is domain-separated (H9)

`foldHashList` now folds `tag || length (8 bytes, big-endian) || payload` for each message
part instead of a bare payload. Three tags: `0x01` string, `0x02` decimal, `0x03` digest.
The length is what makes the concatenation injective -- every chunk is self-delimiting, so a
concatenation parses back to exactly one list of parts -- and the tags are what separate types.
All three collisions close, verified by the generator rather than argued:

| shape | before | after |
|---|---|---|
| string `"1"` vs decimal `1` | identical | distinct |
| `["ab","c"]` vs `["a","bc"]` | identical | distinct |
| 32-byte string vs a `0x` node of those bytes | identical | distinct |

**Three tags, not four, and this is the load-bearing design choice.** A `0x` node and a nested
list deliberately share `tagDigest`. Their interchangeability is what the plugin is built
around: `simpleExampleMsgProof` and `simpleExampleMsgProof2` carry the *same signature*
because proof 2's inner list digests to proof 1's leading `0x` node. That is selective
disclosure -- reveal the parts, or commit to them with their digest -- and separating the tags
would delete the feature while closing no collision. The two remain distinguishable to the
consuming module by the mechanism in 8.3: a `0x` node is stripped from the capability
arguments and a revealed list is not. The generator asserts the equivalence still holds, and
it does: both fixtures digest to `533a1e01..1eb7`.

**Not fork-gated.** `Pact6Fork` exists and is `AllChains ForkNever` on Stoa, and the plugin
does receive `(ChainwebVersion, ChainId, BlockHeight)`, so gating was available. Gating there
would have shipped the fix inert until someone schedules the fork, which is not a fix. It is
unconditional instead, consistent with 8.3, and rides chainweb-4.0's own coordinated
transition -- that branch deletes the Pact-4 engine outright, so it cannot be half-deployed
regardless, and a sub-change needs no independent gate when the enclosing transition is
coordinated and the sub-change has zero usage.

**The vectors are now regenerable, which they never were.** Every signature vector died with
this change, and the upstream fixtures carried no private key -- only `slPubKey` and
`slSignature` -- so they could only ever be discarded, not recomputed. That constraint shaped
8.3's decision too. It is now gone: the fixtures are signed with a **fixed, published test
key** recorded in the test module's header, and regenerating after a future preimage change is
signing `fst <$> hashListPreimage parts` with it.

**What makes the new vectors trustworthy.** The generator computes digests through
`hashListPreimage` -- the plugin's own fold -- so a vector cannot drift from the implementation
it pins. That alone would be circular, so before emitting anything the generator reimplements
the *old, untagged* fold and checks it reproduces the committed upstream constant
`faf3fd67..825d`, which upstream's implementation produced. It matches. That is the only
available evidence that the structure walk is faithful, now that the upstream signature can no
longer verify, and it is what distinguishes "regenerated correctly" from "regenerated
consistently with my own mistake".

**An incidental improvement.** The pubkey string appeared in two roles in the fixtures: the
verification key (9 occurrences) and the `finId` carried *inside* the FinP2P message (3). They
were the same string upstream. Only the verification key was rotated, so they now differ --
which means an implementation that confused the message's `finId` with the key it verifies
against would fail these fixtures, where before it would have passed.

**The dead `HLHashHex` arm is deliberately untouched.** `plugin` destructures
`[PList lst, LString pk, LString sig]` and then calls `parseHashList (PList msgParts)`, so a
`PObject` never arrives: `parseHashList`'s `PObject` branch and `foldHashList`'s top-level
`HLHashHex` arm are unreachable from the plugin, and only the inspection-only
`hashListPreimage` reaches them. That arm returns the decoded bytes as the digest *with no
SHA3 at all*, so were it reachable it would hand a caller direct control of the digest a
signature is checked against, under a capability that says nothing -- strictly worse than any
collision here. Hardening it was considered and rejected: it is dead, the intent behind a
"precomputed top-level digest" escape is ambiguous, and changing dead code on a guess about
intent is worse than leaving it with a test on the entry-point pattern. The verifier-corpus
lane pins that rejection, so a future relaxation of the destructuring trips a test rather than
quietly opening an attacker-supplied-digest path.

**What this does not fix.** A collision was never the only way to re-read a signed
instruction, and 8.3 is unchanged by this: the signature still covers bytes, and which
*values* a module reads out of them is still bounded only by what that module enforces about
its capability's arguments. H9 removes the sender's ability to manufacture an alternative
reading of the same bytes; it does not give the signer a structure.
