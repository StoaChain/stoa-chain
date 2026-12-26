# 14 — Pluggable mining-algorithm interface

> Companion to [`04`](04-mining-drawer.md). Doc 04 answers *should we* and *what
> breaks* (difficulty-vector problem, header hard fork, the emergency-DA
> prerequisite, braiding, honest cost). This doc is the *engineering* half: the
> exact `file:line` map of the PoW path, every point where the algorithm is
> hard-wired, a concrete registry interface that mirrors the verifier-plugin
> pattern, and the Stoa fork-gating mechanics. It does **not** re-argue doc 04;
> where a point is settled there, it is cited, not repeated.

The headline refinement over doc 04: the registry refactor is **separable from**
and **much cheaper than** multi-algo. It cleanly enables a *single active
algorithm per (chain, height), switchable at a fork* with **no header change** —
because height already determines the algorithm, validators need no in-header
tag. The expensive parts doc 04 enumerates (in-header algorithm tag, difficulty
vector, cross-algorithm work normalisation) are exactly the parts that only
*multi*-algo needs. Keep the two tiers apart.

---

## 1. How Proof-of-Work works today (with `file:line`)

### 1.0 Three different hashes — only one is PoW

A recurring confusion, worth killing up front. Chainweb uses three unrelated
hash functions:

| Role | Algorithm | Where | In scope here? |
|---|---|---|---|
| **PoW / mining hash** | **Blake2s-256** | `_blockPow` [`Internal.hs:982`](../../src/Chainweb/BlockHeader/Internal.hs:982), `localPOW` [`Miners.hs:154`](../../src/Chainweb/Miner/Miners.hs:154) | **Yes — this doc** |
| Merkle / structural hash (block hash, payload hashes, SPV) | SHA-512/256 (`ChainwebMerkleHashAlgorithm`) | [`MerkleUniverse.hs:56`](../../src/Chainweb/MerkleUniverse.hs:56) | No — different, deeper fork |
| Pact transaction command hash | Blake2b-256 | `Pact4.verifyHash @'Blake2b_256` [`PactService.hs:815`](../../src/Chainweb/Pact/PactService.hs:815) | No — unrelated ([`04`](04-mining-drawer.md) §1) |

Making mining pluggable means touching **only the first row**. The block hash
and payload hashes stay SHA-512/256; they are not mined and are out of scope.

### 1.1 The PoW hash function and its definition

The hash primitive is already *parametric* in the algorithm:

```haskell
-- src/Chainweb/PowHash.hs:129-130
cryptoHash :: forall a . HashAlgorithm a => B.ByteString -> PowHash
cryptoHash = PowHash . SB.toShort . BA.convert . C.hash @_ @a
```

`PowHash` is a 32-byte `ShortByteString` newtype with a **type-level** width:

```haskell
-- src/Chainweb/PowHash.hs:67,73
type PowHashBytesCount = 32
newtype PowHash = PowHash SB.ShortByteString
```

So the *container* is algorithm-agnostic in representation — but fixed at 32
bytes. The algorithm **choice** is made at exactly one canonical site, the
block's PoW:

```haskell
-- src/Chainweb/BlockHeader/Internal.hs:981-983
_blockPow :: BlockHeader -> PowHash
_blockPow h = cryptoHash @Blake2s_256
    $ runPutS $ encodeBlockHeaderWithoutHash h
```

The **preimage** is the serialised block header *without* its Merkle block hash
(`encodeBlockHeaderWithoutHash`). The nonce and creation time are inside that
preimage, so bumping the nonce changes the PoW hash. This is the definition both
validators and (implicitly) external miners must agree on.

### 1.2 Where target / difficulty is checked

The PoW hash is interpreted as a little-endian 256-bit integer and compared
against the block's target:

```haskell
-- src/Chainweb/Difficulty.hs:238-240
checkTarget :: HashTarget -> PowHash -> Bool
checkTarget (HashTarget target) h = powHashNat h <= target
```

- `powHashNat :: PowHash -> PowHashNat` reinterprets the 32 bytes as a
  `Word256` ([`Difficulty.hs:140-146`](../../src/Chainweb/Difficulty.hs:140)).
  `PowHashNat = Word256` ([`:129`](../../src/Chainweb/Difficulty.hs:129)),
  `HashTarget = PowHashNat` ([`:201`](../../src/Chainweb/Difficulty.hs:201)),
  `maxTarget = maxBound` = easiest ([`:222-226`](../../src/Chainweb/Difficulty.hs:222)).
- Difficulty (block **weight** / fork-choice unit) is `maxTarget / target`:
  `targetToDifficulty` [`Difficulty.hs:293-296`](../../src/Chainweb/Difficulty.hs:293).
  Retargeting is the scalar epoch adjustment `adjust` / `legacyAdjust`
  [`Difficulty.hs:313,343`](../../src/Chainweb/Difficulty.hs:313), over
  `_versionWindow` (Stoa 120) and `_versionBlockDelay` (Stoa 30 s).

The consensus validation predicate:

```haskell
-- src/Chainweb/BlockHeader/Validation.hs:710-715
prop_block_pow :: BlockHeader -> Bool
prop_block_pow b
    | isGenesisBlockHeader b = True
    | b ^. chainwebVersion . versionCheats . disablePow = True   -- homunculus/mock knob
    | otherwise = checkTarget (view blockTarget b) (view blockPow b)
```

Two call sites drive it:

- `validateIntrinsic` → flagged `IncorrectPow`
  [`Validation.hs:658`](../../src/Chainweb/BlockHeader/Validation.hs:658).
- fast-fail on solved work in `extendCut`
  [`Cut/Create.hs:439-440`](../../src/Chainweb/Cut/Create.hs:439), throwing
  `InvalidSolvedHeader bh "Invalid POW hash"`.

Note `prop_block_pow` already resolves the `ChainwebVersion` **from the header**
(`b ^. chainwebVersion …`). That is the hook the modular selector reuses (§3.3):
everything the selector needs — version, chain, height, fork number — is already
reachable from the header alone.

### 1.3 The in-node mining loop (actual hashing)

```haskell
-- src/Chainweb/Miner/Miners.hs:153-154  (localPOW — "ONLY USE FOR TESTING", :78)
go :: WorkHeader -> IO SolvedWork
go = mine @Blake2s_256 (Nonce 0)
```

`mine` itself is parametric and uses incremental hashing from `Crypto.Hash.IO`:

```haskell
-- src/Chainweb/Miner/Core.hs:94-99
mine :: forall a . HashAlgorithm a => Nonce -> WorkHeader -> IO SolvedWork
```

Inside it:
- nonce injected at byte offset `noncePosition = 278`
  ([`Core.hs:81-83,164-166`](../../src/Chainweb/Miner/Core.hs:81)); timestamp at
  `timestampPosition = 8` ([`:85-87,177-179`](../../src/Chainweb/Miner/Core.hs:85));
- digest size from the type: `powSize = hashDigestSize @a`
  ([`Core.hs:147`](../../src/Chainweb/Miner/Core.hs:147));
- target compared limb-by-limb as **four** `Word64`s, most-significant first —
  `fastCheckTarget` / `fastCheckTargetN n` for `n = 3..0`
  ([`Core.hs:185-213`](../../src/Chainweb/Miner/Core.hs:185)). This hard-assumes
  a 256-bit digest.

`localTest` does no hashing — it sleeps a geometric delay and returns the work
unchanged ([`Miners.hs:83-118`](../../src/Chainweb/Miner/Miners.hs:83)); it is
irrelevant to algorithm choice.

Production mining is **external**: on mainnet the node never runs `mine`. A
remote miner/ASIC computes the Blake2s hash itself over the work bytes. So the
algorithm is baked into the external client ecosystem too ([`04`](04-mining-drawer.md)
§6) — a fact with no `file:line` in this repo, but load-bearing for rollout.

### 1.4 The mining-coordination API (work headers, nonce)

REST surface ([`Miner/RestAPI.hs:47-57`](../../src/Chainweb/Miner/RestAPI.hs:47)):

| Endpoint | Body → result | Handler |
|---|---|---|
| `GET mining/work?chain=` | `Miner` → `WorkBytes` | `workHandler` [`Server.hs:75-92`](../../src/Chainweb/Miner/RestAPI/Server.hs:75) |
| `POST mining/solved` | `HeaderBytes` → `NoContent` | `solvedHandler` [`Server.hs:97-118`](../../src/Chainweb/Miner/RestAPI/Server.hs:97) |
| `mining/updates` (SSE) | `ChainBytes` → event stream | `updatesHandler` [`Server.hs:128`](../../src/Chainweb/Miner/RestAPI/Server.hs:128) |

- **Work** is assembled by the coordinator `work` → `newWork` → `newWorkHeader`
  ([`Coordinator.hs:331,194`](../../src/Chainweb/Miner/Coordinator.hs:331);
  [`Cut/Create.hs:290-328`](../../src/Chainweb/Cut/Create.hs:290)).
- `WorkHeader { _workHeaderChainId, _workHeaderTarget :: HashTarget,
  _workHeaderBytes }` ([`Create.hs:262-269`](../../src/Chainweb/Cut/Create.hs:262)).
  The wire `WorkBytes = ChainId ‖ HashTarget ‖ header-without-hash`
  (`encodeWorkHeader` [`Create.hs:273-277`](../../src/Chainweb/Cut/Create.hs:273)),
  "the last 8 bytes are the nonce; creation time is bytes 8–15" ([`:267-268`](../../src/Chainweb/Cut/Create.hs:267)).
  **There is no algorithm field in the wire format.**
- **Solved** work is `SolvedWork BlockHeader` ([`Create.hs:380`](../../src/Chainweb/Cut/Create.hs:380)),
  decoded and fed to `solve` → `publish` → `extend` → `extendCut` →
  `prop_block_pow` ([`Coordinator.hs:429,272`](../../src/Chainweb/Miner/Coordinator.hs:429);
  §1.2). So the solve path's PoW check is the same `_blockPow`/`checkTarget` as
  validation — one dispatch site covers both.

### 1.5 Data-flow summary

```
work request ──► newWorkHeader ──► WorkBytes(chain‖target‖header) ──► miner
                                                                         │ (hashes @Blake2s_256,
                                                                         │  bumps nonce @offset 278)
solved header ◄──────────────────────────────────────────────────────────┘
      │
      ▼
extendCut ─► prop_block_pow ─► checkTarget (blockTarget) (_blockPow=cryptoHash @Blake2s_256)
      (same predicate runs in full block validation via validateIntrinsic)
```

---

## 2. Every point where the PoW algorithm is hard-coded

Doc 04 says "two places." Precisely, it is **two algorithm-*choice* sites plus a
256-bit-*width* assumption in three more**, plus two off-repo/implicit facts:

| # | Site | `file:line` | What is fixed |
|---|---|---|---|
| H1 | `_blockPow` | [`Internal.hs:982`](../../src/Chainweb/BlockHeader/Internal.hs:982) | `cryptoHash @Blake2s_256`. The canonical choice; feeds validation **and** fork-choice weight. |
| H2 | `localPOW` | [`Miners.hs:154`](../../src/Chainweb/Miner/Miners.hs:154) (+ import [`:39`](../../src/Chainweb/Miner/Miners.hs:39)) | `mine @Blake2s_256`. In-node CPU miner (test/dev only). |
| H3 | `PowHash` width | [`PowHash.hs:67`](../../src/Chainweb/PowHash.hs:67) | `PowHashBytesCount = 32`. The whole `PowHash`→`PowHashNat`→`HashTarget` stack is 32 B / 256 bit. |
| H4 | `powHashToWord256` | [`Difficulty.hs:144-146`](../../src/Chainweb/Difficulty.hs:144) | Reads the digest as exactly one `Word256`. |
| H5 | `fastCheckTarget` | [`Core.hs:185-213`](../../src/Chainweb/Miner/Core.hs:185) | 4×`Word64` little-endian comparison — assumes 256-bit output. |
| H6 | Wire format | [`RestAPI.hs:47`](../../src/Chainweb/Miner/RestAPI.hs:47), [`Create.hs:273`](../../src/Chainweb/Cut/Create.hs:273) | `WorkBytes` carries **no algorithm tag**. |
| H7 | Header encoding | [`Internal.hs:982-983`](../../src/Chainweb/BlockHeader/Internal.hs:982) | the header commits **no** algorithm identifier; `_blockPow` picks it from a compiled-in constant, not from data. |

**Reading of the table.** H1/H2 are trivial to abstract (parametric functions,
just a `@Blake2s_256` literal). H3–H5 mean a plugged algorithm with the **same
256-bit output width** (RandomX, SHA3-256, Blake3-256, Keccak-256, yescrypt@32B)
is a *small* change; an algorithm with a **different width** forces a redesign of
the `PowHash`/`PowHashNat`/target stack and is a much larger change. H6/H7 are
the cost doc 04 §3 flags — and, per the tiering below, are **only** needed for
true multi-algo, not for a height-gated swap.

**Practical constraint:** keep the first alternative algorithm at 256-bit
output. That confines the change to H1/H2 + the registry, and dodges H3–H5
entirely.

---

## 3. A modular interface mirroring the verifier-plugin registry

### 3.1 The pattern being copied (verifier plugins)

| Piece | Verifier plugins | `file:line` |
|---|---|---|
| Interface record | `newtype VerifierPlugin{ runVerifierPlugin :: … }` | [`VerifierPlugin.hs:49`](../../src/Chainweb/VerifierPlugin.hs:49) |
| Global name→impl registry | `allVerifierPlugins :: Map VerifierName VerifierPlugin` | [`Utils.hs:478`](../../src/Chainweb/Version/Utils.hs:478) |
| Version holds **names only** (plain data, no functions) | `_versionVerifierPluginNames :: ChainMap (Rule ForkHeight (Set VerifierName))` | [`Version.hs:560`](../../src/Chainweb/Version.hs:560) |
| Fork-gated per-height active set | `verifiersAt v cid fn bh = restrictKeys allVerifierPlugins …` | [`Utils.hs:462-472`](../../src/Chainweb/Version/Utils.hs:462) |
| Registration validation | `validateVersion` / `validateForkHeights` | [`Registry.hs:100-126`](../../src/Chainweb/Version/Registry.hs:100) |

The design rule this encodes (and which the mining interface must also obey):
`ChainwebVersion` stays **plain, orderable data with no functions inside** — the
version carries *names*, the global registry maps names to code. See the comment
at [`Utils.hs:474-477`](../../src/Chainweb/Version/Utils.hs:474).

### 3.2 Where mining is **not** like verifiers (honest disanalogies)

Copy the shape, not the semantics. Four differences change the types:

1. **Cardinality.** Many verifiers are valid simultaneously (`Set VerifierName`).
   A single-algorithm chain has exactly **one** canonical PoW per (chain,
   height). → the version field is a single `PowAlgorithmName`, not a `Set`, in
   tier 1. (Multi-algo re-introduces a `Set`; §3.6.)
2. **Blast radius.** A mis-selected verifier rejects one transaction. A
   mis-selected PoW algorithm **forks the network** and corrupts fork-choice
   weight (§1.2). The selector must be total and height-deterministic.
3. **Locus.** Verifier plugins run *inside* Pact's gas-metered `ST`
   ([`VerifierPlugin.hs:62-70`](../../src/Chainweb/VerifierPlugin.hs:62)). PoW
   hashing is outside Pact entirely ([`04`](04-mining-drawer.md) §1) — no gas,
   no `ST`, no `VerifierError`.
4. **Timing.** A verifier acts on an already-formed transaction. A miner must
   know the algorithm *before the header exists*. For a height-gated single
   algorithm this is free (height ⇒ algorithm); for multi-algo the header must
   carry the tag (H7) so the validator can know what the miner chose.

### 3.3 The interface types (draft)

New chainweb-side module, e.g. `Chainweb.PowHash.Algorithm` (mining is **not**
in Pact — no pact-5/6 dependency, unlike the crypto drawer in [`10`](10-crypto-primitives.md)):

```haskell
-- stable wire/JSON identity, exactly like VerifierName
newtype PowAlgorithmName = PowAlgorithmName Text
    deriving stock (Eq, Ord, Show, Generic)
    deriving anyclass (NFData, Hashable)

-- the dictionary a PoW algorithm must supply (analogue of VerifierPlugin:49)
data PowAlgorithm = PowAlgorithm
    { powHashOfHeaderBytes :: B.ByteString -> PowHash
        -- ^ hash the header-without-hash preimage (replaces `cryptoHash @Blake2s_256`, H1)
    , powCheckTarget       :: HashTarget -> PowHash -> Bool
        -- ^ target predicate; default = Difficulty.checkTarget. A scheme that
        --   defines "work" differently supplies its own — but see §4.4: the
        --   moment this differs per algorithm, cross-algo weight stops being
        --   comparable (doc 04 §2).
    , powDigestWidthBytes  :: Natural
        -- ^ MUST equal powHashBytesCount (32) today; a different width trips H3-H5.
    }
instance NFData PowAlgorithm where rnf !_ = ()
```

Global registry (analogue of `allVerifierPlugins`, [`Utils.hs:478`](../../src/Chainweb/Version/Utils.hs:478)):

```haskell
allPowAlgorithms :: Map PowAlgorithmName PowAlgorithm
allPowAlgorithms = M.fromList
    [ ( PowAlgorithmName "blake2s_256"
      , PowAlgorithm (cryptoHash @Blake2s_256) checkTarget 32 )
    -- , ( PowAlgorithmName "randomx", PowAlgorithm randomxHash checkTarget 32 )   -- future
    ]
```

Version record (names only; analogue of `_versionVerifierPluginNames`,
[`Version.hs:560`](../../src/Chainweb/Version.hs:560)):

```haskell
-- new field in data ChainwebVersion
, _versionPowAlgorithm :: ChainMap (Rule ForkHeight PowAlgorithmName)
```

Note `Rule ForkHeight PowAlgorithmName` (one name), **not** `Rule … (Set …)`.
This is the tier-1 shape (§3.2 point 1).

### 3.4 The selection point

Mirror `verifiersAt` ([`Utils.hs:462-472`](../../src/Chainweb/Version/Utils.hs:462))
with an identical `ruleSeek`/`ruleZipperHere` walk, returning a single algorithm:

```haskell
-- src/Chainweb/Version/Utils.hs  (next to verifiersAt)
powAlgorithmAt :: ChainwebVersion -> ChainId -> ForkNumber -> BlockHeight -> PowAlgorithm
powAlgorithmAt v cid fn bh =
    allPowAlgorithms M.! activeName   -- total: validateVersion guarantees the name is registered (§4.3)
  where
    activeName
        = snd $ ruleZipperHere
        $ snd $ ruleSeek (\h _ -> searchKey >= h)
        $ _versionPowAlgorithm v ^?! atChain cid
    searchKey = ForkAtBlockHeight bh `max` ForkAtForkNumber fn
```

The one dispatch edit that matters — `_blockPow` resolves the algorithm from the
header instead of hard-coding it (reusing the header→version hook from §1.2):

```haskell
-- src/Chainweb/BlockHeader/Internal.hs  (replaces :982)
_blockPow h = powHashOfHeaderBytes algo (runPutS (encodeBlockHeaderWithoutHash h))
  where algo = powAlgorithmAt (h ^. chainwebVersion) (_chainId h) (headerForkNumber h) (view blockHeight h)
```

and `prop_block_pow` uses the algorithm's own target predicate:

```haskell
-- src/Chainweb/BlockHeader/Validation.hs  (replaces :715)
| otherwise = powCheckTarget algo (view blockTarget b) (view blockPow b)
```

Edit map:

| Pt | Site | Change |
|---|---|---|
| A | `_blockPow` [`Internal.hs:982`](../../src/Chainweb/BlockHeader/Internal.hs:982) (H1) | look up `powAlgorithmAt`; hash via `powHashOfHeaderBytes`. |
| B | `prop_block_pow` [`Validation.hs:715`](../../src/Chainweb/BlockHeader/Validation.hs:715) | `powCheckTarget algo …` instead of fixed `checkTarget`. |
| C | `localPOW` [`Miners.hs:154`](../../src/Chainweb/Miner/Miners.hs:154) (H2) | drive the CPU miner from `powHashOfHeaderBytes algo` (see §3.5). |
| D | `_versionPowAlgorithm` | new field + `Ord`/`Eq`/validation housekeeping (§4.3). |
| E | `extendCut` [`Create.hs:439`](../../src/Chainweb/Cut/Create.hs:439), `validateIntrinsic` [`Validation.hs:658`](../../src/Chainweb/BlockHeader/Validation.hs:658) | **unchanged** — they call A/B, which now dispatch. |

### 3.5 The one wrinkle: `mine`'s type-level vs value-level hashing

`mine @a` selects the algorithm at the **type** level and uses mutable
incremental hashing (`hashMutableInit @a`, [`Core.hs:104,150-156`](../../src/Chainweb/Miner/Core.hs:104)).
A value-level `PowAlgorithm` dictionary instead carries a pure
`ByteString -> PowHash`. These don't unify for free.

This matters **only for the in-node CPU miner** (`localPOW`), which is
test/dev-only ([`Miners.hs:78,20-25`](../../src/Chainweb/Miner/Miners.hs:78)) —
production mining is external (§1.3), so the node's `mine` performance is
irrelevant on mainnet. Resolution: let `localPOW` call `powHashOfHeaderBytes`
per nonce (slower, fine for CPU test mining), and leave `mine @a`'s fast path for
whatever single algorithm a test version pins. No consensus code depends on
`mine`. External production miners are driven by the registry **name** published
out-of-band (§4.5), not by this function.

### 3.6 Forward-compatibility with multi-algo (tier 2)

The same `PowAlgorithm` dictionary serves multi-algo unchanged. What changes:

- the version field becomes `ChainMap (Rule ForkHeight (Set PowAlgorithmName))`
  (back to a `Set`, like verifiers);
- `_blockPow` reads the active algorithm from an **in-header tag** (H7) rather
  than from height — because at one height several algorithms are valid, so the
  block must say which it used;
- `WorkBytes` gains the tag (H6);
- `HashTarget`/difficulty becomes a **vector**, one target per algorithm, each
  retargeted independently (doc 04 §2), and `powCheckTarget` diverging per
  algorithm breaks the single-`PowHashNat` weight comparison (§4.4).

Tier 1 (single swap) needs none of H6/H7/vector. Ship the registry first; it is
the common substrate and is independently useful.

---

## 4. Consensus / fork implications and Stoa fork-gating

Switching or adding a mining algorithm **is** a consensus change — a block valid
under one algorithm is invalid under another, and weight (fork choice) depends on
it. It must be fork-gated exactly like Chainweb32 and StoaMinGasPrice.

### 4.1 A new `Fork` constructor, named explicitly

Add to `data Fork` **at the end** (the comment at [`Version.hs:217,243`](../../src/Chainweb/Version.hs:217)
is a hard rule — order is the `Enum`/`Bounded` wire identity):

```haskell
-- src/Chainweb/Version.hs  (append after StoaMinGasPrice:242)
    | StoaPowAlgoV2
```

with matching `toText`/`fromText` arms ([`Version.hs:284,322`](../../src/Chainweb/Version.hs:284)).

### 4.2 The `ForkAtGenesis` forward-hazard — the whole point of item 4

Stoa's fork table ends in a wildcard:

```haskell
-- src/Chainweb/Version/Stoa.hs:46,94
, _versionForks = tabulateHashMap $ \case
    Chainweb32      -> AllChains (ForkAtBlockHeight (BlockHeight 516_500))
    StoaMinGasPrice -> AllChains (ForkAtBlockHeight (BlockHeight 600_000))
    _               -> AllChains ForkAtGenesis   -- ◄ catches EVERY unlisted Fork
```

`ForkAtGenesis = minBound` ([`Version.hs:339`](../../src/Chainweb/Version.hs:339)),
so a guard `height >= ForkAtGenesis` is **always true**. If `StoaPowAlgoV2` is
left to the wildcard, the algorithm switch is gated at genesis: every validator
recomputes **all historical blocks' PoW under the new algorithm**, every stored
target now fails `checkTarget`, replay rejects our own chain — the node bricks.
This is the hazard the in-code comment at [`Stoa.hs:39-45`](../../src/Chainweb/Version/Stoa.hs:39)
spells out and the same class as the MigratePlatformShare warning in project
memory.

**Rule: any PoW-algorithm fork must be listed explicitly above the wildcard,
with a height ahead of the live tip:**

```haskell
    StoaPowAlgoV2 -> AllChains (ForkAtBlockHeight (BlockHeight H))   -- H > current tip
```

### 4.3 The `_versionPowAlgorithm` rule and its housekeeping

Gate the algorithm swap on the **same** height, with Blake2s preserved for all
prior history. The closest existing precedent is `_versionInitialGasModel`
([`Stoa.hs:127-129`](../../src/Chainweb/Version/Stoa.hs:127)), which swaps an
implementation at a fork height the same way:

```haskell
-- src/Chainweb/Version/Stoa.hs
, _versionPowAlgorithm = AllChains $
    (ForkAtBlockHeight (BlockHeight H), PowAlgorithmName "randomx") `Above`
    Bottom (minBound, PowAlgorithmName "blake2s_256")
```

The `Bottom (minBound, "blake2s_256")` is **mandatory and safe** — `minBound`
here is correct *because the value at minBound is the original algorithm*, so
history is unchanged. This is the identical discipline as
`Bottom (minBound, pre31GasModel)` and its comment at [`Stoa.hs:115-129`](../../src/Chainweb/Version/Stoa.hs:115).
(Contrast §4.2: a bare `ForkAtGenesis` would make the *new* algorithm apply at
minBound — the opposite, and fatal.)

Registration housekeeping — miss any and validation silently skips the new
field:

- add the field to the `Ord` instance fold ([`Version.hs:591-611`](../../src/Chainweb/Version.hs:591),
  pattern of `:607`) — `ChainwebVersion` must stay orderable;
- extend `validateForkHeights` to iterate its `ruleElems`
  ([`Registry.hs:103-105`](../../src/Chainweb/Version/Registry.hs:103)) and
  `validateVersion`'s `ruleValid` + `hasAllChains` checks
  ([`Registry.hs:119-126`](../../src/Chainweb/Version/Registry.hs:119)); these
  enforce "heights don't decrease" and "no fork-number 0";
- (optional but recommended) add a validation that every `PowAlgorithmName` in
  the rule is a key of `allPowAlgorithms`, so a typo fails at registration
  (`registerVersion`, called from [`ChainwebNode.hs:496`](../../node/src/ChainwebNode.hs:496))
  rather than at the fork height. This keeps `powAlgorithmAt`'s `M.!` (§3.4)
  total.

### 4.4 Fork-choice / weight is where it gets subtle

Fork choice compares **accumulated `HashDifficulty`**, and difficulty is
`maxTarget / target` over a single `PowHashNat` space
([`Difficulty.hs:293`](../../src/Chainweb/Difficulty.hs:293)). For a **tier-1
swap** this is fine: before `H` all weight is Blake2s-denominated, after `H` all
weight is RandomX-denominated, and the retarget (`adjust`) re-centres difficulty
to the new algorithm's hashrate within one window — one scalar throughout. For
**tier-2 multi-algo**, the instant `powCheckTarget` differs per algorithm, summed
difficulty across algorithms stops being physically meaningful — doc 04 §2's
"difficulty is a vector / there is no correct exchange rate" problem, and the
fork-choice attack surface it names. The registry does not solve this; it is a
governance/normalisation decision that tier 2 must make and tier 1 avoids.

### 4.5 Sequencing (adds one swap-specific point to doc 04 §4)

Doc 04 §4 makes emergency difficulty adjustment (EDA) a non-negotiable
prerequisite for *multi*-algo. The **single-algorithm swap is also exposed**, in
a way worth stating because it is not obvious: at height `H`, Blake2s hashrate
becomes worthless instantly. If RandomX hashrate is not already positioned, the
chain stalls at `H` with no block to trigger a retarget — and Stoa has **no EDA**
(memory: Homunculus mocknet). Mitigations, in order of safety:

1. land EDA first (doc 04 §4 — independently valuable, smaller work); or
2. overlap: publish the new algorithm's miner and recruit hashrate *before* `H`,
   so the cut-over is seamless; and
3. pick `H` far enough ahead for external miners/ASICs to deploy — the same
   wallet/client-adoption constraint that set StoaMinGasPrice's height
   ([`Stoa.hs:77-91`](../../src/Chainweb/Version/Stoa.hs:77)), but harder,
   because it is a hardware/software ecosystem, not a config flip.

Use `ForkAtBlockHeight` (admin-chosen), not `ForkAtForkNumber` (miner-voted) — a
chicken-and-egg vote by the very miners being switched off is not a mechanism you
want for this. This matches all existing Stoa consensus gates.

---

## 5. Cost and sequence (tie-back to doc 04)

| | Tier 1 — registry + single swap | Tier 2 — true multi-algo |
|---|---|---|
| Hard-coded sites touched | H1, H2 (+ registry field D) | H1–H7 |
| Header fork? | **No** (height ⇒ algorithm) | **Yes** — in-header tag (doc 04 §3) |
| Difficulty | stays scalar | **vector**, per-algo retarget (doc 04 §2) |
| Fork-choice normalisation | none | governance policy (doc 04 §2, §4.4) |
| EDA prerequisite | strongly advised (§4.5) | non-negotiable (doc 04 §4) |
| External-miner ecosystem | one new client | N clients, ongoing |

The registry (`PowAlgorithm` + `allPowAlgorithms` + `_versionPowAlgorithm` +
`powAlgorithmAt`) is the shared substrate for both tiers and the only part that
cleanly mirrors verifier plugins. Build it first; it makes a 256-bit algorithm
swap a bounded, fork-gated change. Everything doc 04 calls "highest cost, do it
last" is the tier-2 column — header fork, difficulty vector, normalisation — and
is unchanged by this design. This doc does not revisit *whether* to do tier 2
([`04`](04-mining-drawer.md) §6); it makes tier 1 cheap and keeps the door open.
