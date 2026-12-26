# 10 — Crypto primitives: the current wiring and a modular extension

Status: **research / design only**, same as the rest of this folder.
Opened 2026-12-26.

This file is the engineering companion to [`02`](02-primitives-drawer.md)
(the L1/L2/L3 layering, scheme choices, rotation problem) and
[`06`](06-kadena-proposal.md) (the `q:`/`x:` prefix proposal). Those two decide
*which* schemes and *which* account-naming policy. This one answers the
mechanical question the program frame ([`00`](00-PROGRAM.md) §7, Track 3) puts on
the table:

> new cryptographic signature primitives, reachable in **both** account-creation
> strings (`k:` / `w:`) **and** transaction verification, behind a **modular**
> interface so further primitives are additive rather than surgical.

So this file does three things:

1. Maps, with `file:line`, where ED25519 and WebAuthn verification, prefix
   binding, gas, and the version record actually live today.
2. Inventories every closed sum type / hard-coded case that makes adding a scheme
   surgical rather than additive.
3. Proposes a registration interface and names the exact edit sites.

Scope note on L-layers (from [`02`](02-primitives-drawer.md) §1): a *signature
scheme that authorises a transaction* is **L2** — a chain-split / forged-authority
risk. This whole file is about L2. Contract-callable curve math (DALOS,
`mod-inverse`) is **L1** and is a different, additive-by-construction change
covered in [`02`](02-primitives-drawer.md) §2; it does not touch anything below.

Line numbers in our tree are exact. Line numbers in `pact-5` are from the pinned
tag `72f4276` (`cabal.project:103`, `https://github.com/StoaChain/pact-5`), read
from source at that revision; treat them as "at the pin," not permanent.

---

## 1. How a transaction signature is verified today

There are **two** code paths, because the tree is still a Pact-4/Pact-5 chimera.
Stoa runs Pact 5 from genesis ([`00`](00-PROGRAM.md) §2.1), so the **Pact 5 path
is the only one that matters for Stoa**, and it is the one Chainweb 4.0 keeps as
the clean historical engine. The Pact 4 path is listed because it is where the
*scheme-admission gate still physically lives* (finding §2.3), and Track 2 is
deleting it.

### 1.1 Pact 5 path (the live one)

Chainweb does **not** verify signature cryptography itself. It calls into
`pact-5`:

| Step | Location | What it does |
|---|---|---|
| Entry (block validation) | `src/Chainweb/Pact5/Validations.hs:269` `assertCommand` | checks payload hash, then signatures |
| Entry (mempool / `/local`) | `src/Chainweb/Pact5/Validations.hs:75` `assertPreflightMetadata` → `:107` `sigValidate` | same, for admission |
| Signer/sig pairing | `src/Chainweb/Pact5/Validations.hs:212` `assertValidateSigs` | zips signers with sigs, calls verify per pair |
| **The actual verify call** | `src/Chainweb/Pact5/Validations.hs:228` `P.verifyUserSig hsh sig signer` | delegates to pact-5 |

The crypto itself, in `pact-5` (pinned `72f4276`):

| Symbol | Location | Shape |
|---|---|---|
| `verifyUserSig :: Hash -> UserSig -> Signer -> Either String ()` | `pact-request-api/Pact/Core/Command/Types.hs:211` | **closed `case (sig, scheme)`** |
| → `(ED25519Sig _, ED25519)` | `…/Command/Types.hs:214` | calls `verifyEd25519Sig` |
| → `(WebAuthnSig _, WebAuthn)` | `…/Command/Types.hs:223` | calls `verifyWebAuthnSig` |
| → `_ ->` reject | `…/Command/Types.hs:233` | any other pair is invalid |
| `verifyEd25519Sig` | `pact-request-api/Pact/Core/Command/Crypto.hs:156` | wraps `Ed25519.verify` |
| `verifyWebAuthnSig` | `pact-request-api/Pact/Core/Command/Crypto.hs:193` | wraps COSE `WAVerify.verify` |
| `data UserSig = ED25519Sig … | WebAuthnSig …` | `pact-request-api/Pact/Core/Command/Crypto.hs` | **closed sum** |
| `_siScheme :: Maybe PPKScheme` (defaulted to `defPPKScheme`) | `pact-request-api/Pact/Core/Signer.hs` | scheme tag on the signer |

The header comment in `Command/Crypto.hs` says "Scheme class," but **there is no
typeclass and no registry** — each scheme is a hard-coded function, and the
dispatch is the closed `case` above. This is the single most important fact in
the file: *verification is a closed sum, not a plug-in point.*

### 1.2 The scheme vocabulary itself

```haskell
-- pact-5 @72f4276  pact/Pact/Core/Scheme.hs:24
data PPKScheme = ED25519 | WebAuthn
  deriving (Show, Eq, Ord, Generic, Bounded, Enum)
-- :41
defPPKScheme = ED25519
```

It derives `Bounded` and `Enum`, and its `FromJSON` (`Scheme.hs:34`) rejects any
string other than `"ED25519"`/`"WebAuthn"`. Every one of those is a closed-world
assumption that a third constructor must chase down.

### 1.3 The Pact 5 path has **no chainweb-side scheme gate**

This is a finding, not a restatement. In the **Pact 4** path, chainweb passes an
explicit list of permitted schemes into verification, fork-gated:

- `validPPKSchemes :: … -> [PPKScheme]` — `src/Chainweb/Version/Guards.hs:375`
  (`[ED25519, WebAuthn]` at/after `chainweb221Pact`, else `[ED25519]`).
- threaded into `Pact4.assertCommand … (validPPKSchemes …) (isWebAuthnPrefixLegal …)`
  at `src/Chainweb/Pact/PactService.hs:820`, `src/Chainweb/Pact/RestAPI/Server.hs:721`,
  `src/Chainweb/Pact/PactService/Pact4/ExecBlock.hs:384`, `src/Chainweb/Pact4/Validations.hs:92`.

In the **Pact 5** path, `assertValidateSigs` (`Validations.hs:212`) takes no
scheme list — `verifyUserSig` decides admissibility entirely inside pact-5. So
**which schemes are legal at a given height is, for Pact 5, baked into the linked
`pact-5` version and not gated by `ChainwebVersion` at all.** Any new scheme on
the Pact 5/6 path therefore needs a *new* fork gate re-introduced on this side
(or inside Pact 6), because the one that exists only covers the engine we are
deleting. See §4, integration point E.

---

## 2. How an account prefix binds to a scheme

### 2.1 The principal type is a closed sum, prefixes are string literals

```
-- pact-5 @72f4276  pact/Pact/Core/Principal.hs:24
data Principal = K !PublicKeyText        -- k:  (single key)
               | W !Text !Text           -- w:  (keyset-ref hash + predicate)
               | R !Text | U !Text !Text | M !Text !Text | P !Text !Text | C !Text
```

- Prefix literals: parser `Principal.hs:82–106`, renderer `mkPrincipalIdent`
  `Principal.hs:52–58`, type-name `Principal.hs:62–68`. `k:`→82/53, `w:`→86/54.
- **`k:` is hard-wired to an Ed25519-shaped key**: `hexKeyFormat` accepts exactly
  64 hex chars (= 32 bytes) — `Principal.hs:112`. There is no scheme tag in the
  string; the format *is* the implicit scheme.
- **`w:` is a Blake2b-256 hash** (43 chars unpadded base64url) of the multisig
  key-list + predicate — `Principal.hs:118`. Scheme-agnostic in form, but its
  members are `PublicKeyText`s validated by the key-format predicates below.

### 2.2 The chainweb-side `k:` helper also hard-codes Ed25519

`src/Chainweb/Pact/Utils.hs` carries a second, chainweb-local copy of the `k:`
assumption:

- `validateKAccount` — `Pact/Utils.hs:67` — `T.take 2 == "k:"` then
  `ed25519HexFormat`.
- `pubKeyToKAccountKeySet` — `Pact/Utils.hs:92` — with the explicit comment at
  `Pact/Utils.hs:91`: *"Note: We are assuming the k: account is ED25519."*

### 2.3 Key-format predicates (the account-creation admission set)

```haskell
-- src/Chainweb/Version/Guards.hs:387
validKeyFormats v cid bh =
  if chainweb222Pact v cid bh then [ed25519HexFormat, webAuthnFormat]
                              else [ed25519HexFormat]
-- import at Guards.hs:87  Pact.Types.KeySet (…, ed25519HexFormat, webAuthnFormat)
-- import at Guards.hs:88  Pact.Types.Scheme (PPKScheme(ED25519, WebAuthn))   -- pact-4
```

Note `Guards.hs` imports the **pact-4** `PPKScheme`/formats. As with §1.3, this
list is consumed only by the Pact 4 path; on the Pact 5 path key-format
acceptance lives inside pact-5's principal parser (`Principal.hs:112/118`) and the
`enforce-keyset` / `create-principal` builtins.

### 2.4 Net: account→scheme binding is closed in three independent places

1. `Principal` sum + prefix literals + `hexKeyFormat`/hash parser (pact-5 `Principal.hs`).
2. `validKeyFormats` / `validPPKSchemes` (chainweb `Guards.hs`, Pact 4 only).
3. `validateKAccount` et al. (chainweb `Pact/Utils.hs`, Ed25519 hard-coded).

A new scheme reachable from an account string must be made additive in all three
(or the design must choose the `q:`/`x:` *new-prefix* route from
[`06`](06-kadena-proposal.md) §1.5, which adds constructors rather than widening
`k:` — but that is still editing the closed `Principal` sum, just more honestly).

---

## 3. The verifier plugin system — template, not seam

### 3.1 What it is, with `file:line`

- Interface: `newtype VerifierPlugin { runVerifierPlugin :: (ChainwebVersion,
  ChainId, BlockHeight) -> PactValue -> Set SigCapability -> STRef s Gas ->
  ExceptT VerifierError (ST s) () }` — `src/Chainweb/VerifierPlugin.hs:49`.
- Dispatcher: `runVerifierPlugins` — `src/Chainweb/VerifierPlugin.hs:72`;
  charges gas via `chargeGas` `:62`.
- Global registry (name → impl): `allVerifierPlugins` —
  `src/Chainweb/Version/Utils.hs:478` (`allow`, `hyperlane_v3_announcement`,
  `hyperlane_v3_message`, `signed_list`).
- Per-version active set, fork-gated: `verifiersAt` —
  `src/Chainweb/Version/Utils.hs:462`, selecting over
  `_versionVerifierPluginNames`.
- In the `ChainwebVersion` record: `_versionVerifierPluginNames` —
  `src/Chainweb/Version/Stoa.hs:140` (Stoa enables
  `hyperlane_v3_message`, `allow`, `signed_list`).
- Invoked per tx: `runVerifiers` — `src/Chainweb/Pact5/TransactionExec.hs:187`
  (note it still bounces through Pact 4 `Verifier` types at `:209–228` — a chimera
  seam Track 2 removes).

### 3.2 Why it is the right *shape* to copy

The verifier registry is exactly the additive pattern we want, and it already
satisfies the program's standing rules:

- global `Map Name Impl` with `ChainwebVersion` holding only *names* (plain data,
  no functions in the version — see the comment at `Utils.hs:474`);
- a `Rule`-based per-height active set, so a plugin "turns on" at a fork height
  (`R1`/`R3`, [`00`](00-PROGRAM.md) §6);
- a gas budget threaded through an `STRef`.

**Adopt this structure for signature schemes** (§4).

### 3.3 Why it is **not** the seam to reuse directly

A transaction's authorising signatures do **not** flow through
`runVerifierPlugins`. They are verified earlier and elsewhere — `verifyUserSig`
(§1.1) — against the signers named in `_pSigners`, and they feed the keyset /
principal / `k:` machinery. Verifier plugins instead consume `_pVerifiers`
(`TransactionExec.hs:222`), run *after*, produce `SigCapability`s, and never touch
account authorisation or principal derivation.

Consequence, stated precisely:

- A verifier plugin **can** bolt post-quantum verification onto the
  *capability* side: carry a PQ signature as a verifier proof, verify it in a
  plugin, grant a cap. This needs **no** change to `PPKScheme`/`UserSig`/
  `Principal` and could ship as an interim PQ capability path today.
- A verifier plugin **cannot** satisfy requirement (a): it does not make a PQ key
  an account authoriser, cannot appear in a `k:`/`w:`/keyset guard, and cannot be
  named by a principal. The account-string requirement forces the closed
  `PPKScheme`/`UserSig`/`Principal`/keyset path open regardless.

So: verifier plugins are the **architectural precedent** for the registry in §4
and a **complementary** PQ-capability path, but signatures are a separate, more
hard-coded path that a real modular interface has to address on its own.

---

## 4. The gas seam

```haskell
-- src/Chainweb/Pact5/InitialGasModel.hs:35
_signatureCost :: PPKScheme -> Rational
-- :74–77  (post32GasModel, live on Stoa at height 516,500 — Stoa.hs:127–129)
_signatureCost = \case
    ED25519  ->  21.0   -- benchmarked at 52 ns
    WebAuthn -> 526.0   -- benchmarked at 1.315 ms (worst case)
```

- Charged per signature in `initialGasOf` —
  `src/Chainweb/Pact5/TransactionExec.hs:983` — as
  `sum (map (signatureCost . fromMaybe defPPKScheme . view siScheme) signers)`.
- **This `\case` is closed**: a new scheme that is not matched is a compile error
  under `-Wall -Werror` (CLAUDE.md) — which is the *good* failure mode, but it is
  still a hard-coded site.
- Signature **size** is priced separately and automatically: `_signatureSizeFactor`
  (`InitialGasModel.hs:72`, `1.0` in `post32GasModel`) multiplies total signature
  bytes in `sizeCost` (`TransactionExec.hs:978–980`). A new scheme gets byte
  pricing for free; it only needs a `_signatureCost` *verification* entry.
- Gas constant discipline: the value must be a **benchmarked verification cost**,
  not a guess. A too-cheap entry is a DoS vector exactly as
  [`02`](02-primitives-drawer.md) §2 warns for L1 builtins. It must be measured on
  fleet hardware before it becomes a constant, and it must be identical on every
  node (determinism, [`02`](02-primitives-drawer.md) §5).

---

## 5. Inventory: every closed point a new scheme must open

| # | Closed construct | Location | Today | Must become |
|---|---|---|---|---|
| C1 | `data PPKScheme` (closed sum, `Bounded`/`Enum`, strict `FromJSON`) | pact-5 `pact/Pact/Core/Scheme.hs:24,34,41` | `ED25519 | WebAuthn` | registry-keyed scheme tag |
| C2 | `data UserSig` (closed sum) | pact-5 `pact-request-api/Pact/Core/Command/Crypto.hs` | `ED25519Sig | WebAuthnSig` | tagged `(schemeTag, sigBytes)` |
| C3 | `verifyUserSig` closed `case (sig,scheme)` | pact-5 `…/Command/Types.hs:211,214,223,233` | 2 arms + reject | registry lookup + dispatch |
| C4 | per-scheme verify fns | pact-5 `…/Command/Crypto.hs:156,193` | hand-written pair | one `verify` field per registered scheme |
| C5 | `data Principal` + prefix literals + fixed key/hash formats | pact-5 `pact/Pact/Core/Principal.hs:24,82–118` | `K/W/…`, 64-hex key, 43-char hash | prefix→scheme table + per-scheme key format |
| C6 | `_signatureCost` closed `\case` | chainweb `src/Chainweb/Pact5/InitialGasModel.hs:74` | 2 arms | registry lookup |
| C7 | `validPPKSchemes` / `validKeyFormats` (Pact 4 only) | chainweb `src/Chainweb/Version/Guards.hs:375,387` | fork-gated lists | fold into C-level registry; **re-introduce on the Pact 5/6 path** |
| C8 | `validateKAccount` Ed25519 assumption | chainweb `src/Chainweb/Pact/Utils.hs:67,91,92` | `k:` ⇒ Ed25519 | per-scheme key format, or delete with Pact 4 |
| C9 | no scheme set in the version record (Pact 5) | `ChainwebVersion` / `src/Chainweb/Version/Stoa.hs` | implicit in linked pact-5 | add `_versionActiveSignatureSchemes`, fork-gated |

C1–C5 are in `pact-5` and belong to the **Pact 6 engine** ([`00`](00-PROGRAM.md)
§3; Pact 6 owns its crypto, no Pact 4/5 dependency). C6–C9 are chainweb-side and
belong to **Chainweb 4.0 integration** (Track 5).

---

## 6. Proposed modular interface

### 6.1 The dictionary a scheme must supply

Mirror `VerifierPlugin` (§3.2): a record of functions plus metadata, registered
by a stable tag. Minimal field set — nothing optional is included:

```haskell
-- new module, Pact 6 side (e.g. Pact.Core.Signature.Scheme)
data SignatureScheme = SignatureScheme
  { schemeTag        :: SchemeTag          -- stable wire/JSON identity (replaces a PPKScheme constructor)
  , principalPrefix  :: Maybe PrefixChar   -- Nothing = not usable as a single-key principal
  , validPublicKey   :: ByteString -> Bool -- canonical-encoding check; rejects non-canonical (det. requirement)
  , parsePublicKey   :: ByteString -> Either String PublicKey
  , parseSignature   :: ByteString -> Either String Signature
  , verify           :: Hash -> PublicKey -> Signature -> Either String ()
  , sigVerifyCost    :: Rational           -- benchmarked gas per verification (feeds _signatureCost)
  , expectedPkBytes  :: SizeBound          -- fixed Int or range; for state/limit sizing
  , expectedSigBytes :: SizeBound          -- for the explicit size limit (finding 07 §3)
  }
```

The five things the task asks a scheme to "provide," mapped to fields:
**verify fn** = `verify` (+`parse*`); **key/prefix** = `validPublicKey` +
`principalPrefix`; **gas cost** = `sigVerifyCost`; **serialisation** =
`parse*`/`expected*Bytes`.

### 6.2 The registry and version record (copy the verifier pattern exactly)

```haskell
-- global, all functions here (analogue of allVerifierPlugins, Utils.hs:478)
allSignatureSchemes :: Map SchemeTag SignatureScheme

-- per-height active set (analogue of verifiersAt / _versionVerifierPluginNames)
-- lives in ChainwebVersion as plain data: a fork-gated Set SchemeTag
schemesAt :: ChainwebVersion -> ChainId -> ForkNumber -> BlockHeight -> Map SchemeTag SignatureScheme
```

- Add `_versionActiveSignatureSchemes :: ChainMap (Rule ForkPoint (Set SchemeTag))`
  to the version record, selected exactly like `_versionVerifierPluginNames`
  (`Stoa.hs:140`, `Utils.hs:462`). This is integration point **E** and it is how
  `R1`/`R2`/`R3` ([`00`](00-PROGRAM.md) §6) are satisfied: a scheme is `minBound`-safe
  because, absent from the active set, it is simply not dispatchable, and it
  "turns on" at an explicit height named in `Stoa.hs`.

### 6.3 Integration points (where each field plugs in)

| Pt | Edit site | Change |
|---|---|---|
| **A — verify** | pact-5/6 `…/Command/Types.hs:211` (C3) | replace closed `case` with `lookup (sigScheme) activeSchemes >>= verify`; `UserSig` (C2) becomes `(SchemeTag, ByteString)` |
| **B — account/prefix** | pact-5/6 `Principal.hs:24,82–118` (C5) | prefix→scheme table keyed by `principalPrefix`; `validPublicKey` replaces `hexKeyFormat`; decide §6.4 |
| **C — gas** | chainweb `InitialGasModel.hs:74` (C6) | `_signatureCost tag = sigVerifyCost (activeSchemes ! tag)` |
| **D — key-format admission** | chainweb `Guards.hs:387` (C7) + `Pact/Utils.hs` (C8) | derive from registry; delete Pact-4 copies with Track 2 |
| **E — version record + gate** | `ChainwebVersion`, `Stoa.hs` (C9) | `_versionActiveSignatureSchemes`, fork-gated; **re-adds the Pact 5/6 scheme gate that §1.3 shows is missing** |
| **F — size limit** | chainweb (finding 07 §3/§4) | feed `expectedSigBytes` into the explicit per-tx/per-block byte cap; gas does not bound size (§7) |

Points A, B belong to Pact 6; C–F to Chainweb 4.0. This is the same "touch all of
1/4/5/6/7 together" coupling CLAUDE.md warns about for a version bump, now made
explicit for crypto.

### 6.4 The one policy decision this interface does **not** make

Whether `principalPrefix` for a PQ scheme is a **new** char (`q:`/`x:`,
[`06`](06-kadena-proposal.md) §1.5 option (a)) or whether `k:`/`w:` are widened
and rotation relaxed ([`02`](02-primitives-drawer.md) §4 / [`06`](06-kadena-proposal.md)
§1.5 option (c)). The registry supports either: option (a) is a new
`principalPrefix` + new `Principal` constructor; option (c) is a `k:`-reusing
scheme plus the `validate-principal` relaxation in the coin contract. That choice
is settled in [`06`](06-kadena-proposal.md) §1.5, not here. The interface's job is
only to not foreclose it.

---

## 7. Post-quantum sizing

Authoritative sizes (bytes). ML-DSA = FIPS 204, SLH-DSA = FIPS 205, FN-DSA/Falcon
= Falcon spec / FN-DSA draft. "Payload gas/sig" is the *linear* term only,
`feePerByte × signatureSizeFactor × sigBytes = 0.01 × sigBytes` under
`post32GasModel` (§4); it is what one signature contributes to `initialGas`
before the 7th-power penalty, which [`07`](07-gas-and-block-size.md) shows is
negligible at these sizes.

| Scheme | Param set | Public key | Signature | Linear payload gas / sig | Verify-cost class |
|---|---|---:|---:|---:|---|
| Ed25519 | — | 32 | 64 | 0.6 | fast (21 gas / 52 ns, in-tree) |
| WebAuthn (ECDSA P-256) | — | ~33–65 | ~70–140* | ~1 | slow (526 gas / 1.3 ms, in-tree) |
| **ML-DSA** | 44 | 1,312 | 2,420 | 24 | fast |
| **ML-DSA** | **65** | **1,952** | **3,309** | **33** | fast |
| **ML-DSA** | 87 | 2,592 | 4,627 | 46 | fast |
| **SLH-DSA** | 128s | 32 | 7,856 | 79 | moderate |
| **SLH-DSA** | **192s** | **48** | **16,224** | **162** | moderate |
| **SLH-DSA** | 256s | 64 | 29,792 | 298 | moderate |
| SLH-DSA | 128f / 192f / 256f | 32 / 48 / 64 | 17,088 / 35,664 / 49,856 | 171 / 357 / 499 | moderate |
| FN-DSA / Falcon | 512 | 897 | 666 | 7 | fast (float hazard) |
| FN-DSA / Falcon | 1024 | 1,793 | 1,280 | 13 | fast (float hazard) |

\* WebAuthn carries authenticator/client-data alongside the raw ECDSA sig, so its
on-wire signature is larger and variable; the in-tree 526-gas figure reflects its
worst-case *verification* cost, not its size.

Recommended sets are bold, per [`02`](02-primitives-drawer.md) §3.2 and
[`06`](06-kadena-proposal.md) §1.4: SLH-DSA-192s first (hash-only insurance),
ML-DSA-65 second (transactional daily driver), keysets free to combine them for
cryptographic-family independence ([`02`](02-primitives-drawer.md) §3.3). Falcon
is **not** adopted — the Gaussian sampler needs floating point, a determinism
hazard in consensus verification ([`02`](02-primitives-drawer.md) §3.2, §5).

### 7.1 What the sizes imply, given finding 07

1. **Gas does not throttle PQ.** The largest signature here (SLH-DSA-256s,
   29,792 B) contributes ~298 linear gas, and [`07`](07-gas-and-block-size.md) §5
   measures ~90 KB of signatures at ~983 gas total — rounding error against a
   2,000,000 cap. Because gas is charged on *verification* and every adopted
   scheme verifies cheaply, the protocol's own cost control **does not see
   signature size at all**. This is the crux of [`06`](06-kadena-proposal.md) §1.3.

2. **Signature size is a transport problem, and transport has no protocol limit.**
   [`07`](07-gas-and-block-size.md) §3 shows the only byte ceilings are the 2 MB
   HTTP middleware limiters (`Chainweb.hs:968`, `P2P/Node/Configuration.hs:114`),
   which no consensus rule references. An `x:` multisig of three SLH-DSA-256s
   signers is ~90 KB in one tx; at a 30 s block delay across a braided graph the
   binding question is propagation/orphan rate, not gas. **This escalates the
   explicit size limit (finding 07 §4, design A; integration point F) from
   nice-to-have to a precondition for adopting the large SLH-DSA sets** — exactly
   [`06`](06-kadena-proposal.md) §1.3's conclusion, now with the gas arithmetic
   attached.

3. **Public-key size is the permanent cost, and it inverts the usual intuition.**
   The guard (containing literal public keys) is written into the account row
   ([`02`](02-primitives-drawer.md) §6). ML-DSA keys are 1.3–2.6 KB **per key,
   permanently in ledger state**; SLH-DSA keys are 32–64 B — Ed25519-class. So on
   *state growth* SLH-DSA is the best choice available and ML-DSA the worst; on
   *transaction size* it is the reverse. The two recommended schemes are chosen so
   that the one you use rarely (SLH-DSA, big sig / tiny key) is the storage-cheap
   insurance, and the one you use daily (ML-DSA, small sig / big key) keeps
   per-tx bytes down.

4. **512-bit tx hash is a function of the SLH-DSA parameter choice**, not of this
   interface. At 192s/256s the 256-bit Blake2b tx hash is the weak link
   ([`06`](06-kadena-proposal.md) §2); at 128s it is matched. Sequenced separately
   there; noted here only so the sizing table is read with it in mind.

---

## 8. Determinism and the non-negotiables (pointer)

Every field in §6.1 that parses or verifies is consensus-critical: a disagreement
across platforms is a chain split, not a bug ([`02`](02-primitives-drawer.md) §5).
Binding on any scheme added through this interface, repeated here so the interface
is not read in isolation:

- `validPublicKey` / `parse*` must reject non-canonical encodings (two encodings
  of one key = two account names for one owner).
- byte-exact FIPS/Falcon test vectors in CI on every fleet target platform.
- a differential harness across two independent implementations, fuzzed on
  malformed encodings.
- no floating point in the verify path (disqualifies naive Falcon).
- `sigVerifyCost` benchmarked, not guessed (§4); SUF-CMA / malleability checked
  against the fact that the tx hash excludes the signature
  ([`06`](06-kadena-proposal.md) §2.3).

Realistically `verify` is FFI to `liboqs`/a Rust crate, which re-opens the
build-reproducibility wound ([`02`](02-primitives-drawer.md) §5); the pin must be
deliberate.

---

## 9. Summary

- **Verification today** is a closed `case` in pact-5 `verifyUserSig`
  (`…/Command/Types.hs:211`), over a closed `PPKScheme`/`UserSig`
  (`Scheme.hs:24`, `…/Command/Crypto.hs`). Chainweb only *calls* it
  (`Pact5/Validations.hs:228`) and, for Pact 5, **does not gate which schemes are
  legal** — a gap that must be closed (§1.3, point E).
- **Account binding** is closed in three places (§2.4): the pact-5 `Principal`
  sum + hard-coded `k:` 64-hex format, chainweb's `Guards.hs` format lists, and
  chainweb's `Pact/Utils.hs` Ed25519 assumption.
- **Verifier plugins** (`VerifierPlugin.hs:49`, `Utils.hs:478`, version record at
  `Stoa.hs:140`) are the right *registry pattern to copy* and a viable
  *complementary* PQ-capability path, but **not** the seam for account-authorising
  signatures (§3.3).
- **The interface** (§6) is a `SignatureScheme` dictionary + a global registry +
  a fork-gated `Set SchemeTag` in `ChainwebVersion`, plugged in at six sites A–F,
  leaving the `q:`/`x:`-vs-rotation policy to [`06`](06-kadena-proposal.md) §1.5.
- **Sizing** (§7): gas is blind to signature size, so the explicit byte limit
  (finding 07) is the real gate on the large SLH-DSA sets; SLH-DSA is state-cheap
  (32–64 B keys), ML-DSA is transaction-cheap (3.3 KB sigs), and the dual-family
  keyset uses each where it is cheapest.
