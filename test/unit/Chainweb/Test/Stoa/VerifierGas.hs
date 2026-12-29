{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.VerifierGas
-- Copyright: Copyright © 2026 Stoa
-- License: MIT
--
-- Verifier-plugin conformance tests for the Stoa verifier set.
--
-- These call 'runVerifierPlugins' directly, against the real 'stoa' version's
-- enabled plugin set, so they assert the verifier's **own** gas charge rather
-- than a whole transaction's @_crGas@. That distinction is the point of the
-- module: the fixture suites in @Chainweb.Test.Pact5.*PluginTests@ run a real
-- transaction, and on any failure @applyCmd@ sets @_crGas = gasLimit@ ("all gas
-- is used when a command fails"). Every failure-path gas assertion there is
-- therefore asserting the limit, not the charge — a verifier that mis-charges
-- on a failing path passes all of them.
--
-- Three assertion shapes are used:
--
--   ['expectCharge'] On success 'runVerifierPlugins' returns the remaining gas,
--     so the charge is exact.
--
--   ['expectExhausted'] On failure the gas is lost, but 'chargeGas'
--     interpolates both the attempted charge and the gas remaining into its
--     exhaustion message. Starting the verifier with a tuned budget therefore
--     reads one step of the charge schedule straight out of the error text.
--
--   ['expectErrorAtZero'] Runs with no gas at all. If the expected error comes
--     back unchanged, nothing was charged before the check that produced it —
--     which pins charge /order/, not just amounts.
--
-- Design, hazard list and case catalogue:
-- @docs/stoa/_private/pact6-planning/B5-verifier-corpus-and-predeploy-matrix.md@
--
module Chainweb.Test.Stoa.VerifierGas
( tests
) where

import Data.Aeson qualified as Aeson
import Data.ByteString qualified as B
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V

import Test.Tasty
import Test.Tasty.HUnit

import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.ForkState (ForkNumber(..))
import Chainweb.Logger
import Chainweb.Utils (decodeB64UrlNoPaddingText, encodeB64UrlNoPaddingText)
import Chainweb.Utils.Serialization (runPutS)
import Chainweb.VerifierPlugin
import Chainweb.VerifierPlugin.Hyperlane.Binary
import Chainweb.VerifierPlugin.Hyperlane.Utils
import Chainweb.VerifierPlugin.SignedList (hashListPreimage)
import Chainweb.Version
import Chainweb.Version.Guards (chainweb225Pact)
import Chainweb.Version.Stoa (stoa)
import Chainweb.Version.Utils (verifiersAt)

import Chainweb.Test.Stoa.VerifierVectors

import Pact.Core.Capabilities (CapToken(..))
import Pact.Core.Errors (VerifierError(..))
import Pact.Core.Gas
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.Core.Signer (SigCapability(..))
import Pact.Core.Verifiers

import Pact.JSON.Encode qualified as J

import System.LogLevel (LogLevel(..))

-- -------------------------------------------------------------------------- --
-- Harness

-- | The real Stoa context. Chain 0, at a height well past genesis so nothing
-- accidentally depends on a genesis special case. Stoa's verifier rule changes
-- the enabled set only at StoaAuditFix (allow and hyperlane_v3_message are not
-- enabled from there on), far above this height — which 'reachabilityTests'
-- asserts rather than assumes.
stoaCtx :: (ChainwebVersion, ChainId, BlockHeight)
stoaCtx = (stoa, unsafeChainId 0, BlockHeight 1_000)

quietLogger :: GenericLogger
quietLogger = genericLogger Error (const (pure ()))

-- | Run verifiers through the real Stoa plugin set.
runStoaVerifiers :: Gas -> [Verifier ParsedVerifierProof] -> IO (Either VerifierError Gas)
runStoaVerifiers startGas vs = runVerifierPlugins stoaCtx quietLogger plugins startGas vs
  where
    (v, cid, bh) = stoaCtx
    plugins = verifiersAt v cid (ForkNumber 0) bh

-- | A budget far larger than any plugin charges, so success cases are never
-- accidentally limit-bound.
budget :: Gas
budget = Gas 1_000_000

-- | Expected remaining gas after a charge of @n@ against 'budget'.
remainingAfter :: Gas -> Gas
remainingAfter (Gas charged) = Gas (1_000_000 - charged)

-- | The verifier must succeed, charging exactly this much.
expectCharge :: Gas -> [Verifier ParsedVerifierProof] -> Assertion
expectCharge charged vs = runStoaVerifiers budget vs >>= \case
    Left (VerifierError e) ->
        assertFailure $ "expected success, got verifier error: " <> T.unpack e
    Right remaining ->
        assertEqual "verifier gas charge" (remainingAfter charged) remaining

-- | The verifier must fail with exactly this message.
expectError :: Gas -> Text -> [Verifier ParsedVerifierProof] -> Assertion
expectError startGas expected vs = runStoaVerifiers startGas vs >>= \case
    Right remaining ->
        assertFailure $ "expected failure, but succeeded with " <> show remaining <> " left"
    Left (VerifierError e) ->
        assertEqual "verifier error message" expected e

-- | Starting from @startGas@, the next charge the verifier attempts must be
-- @charge@, with @leftWhenCharged@ remaining at that point.
--
-- Note this formats its expectation the same way 'chargeGas' does, so it pins
-- the gas /values/ but cannot catch a change in how they render. The
-- \"exhaustion message renders exactly\" case below is the byte-literal that
-- pins the rendering.
expectExhausted :: Gas -> Gas -> Gas -> [Verifier ParsedVerifierProof] -> Assertion
expectExhausted startGas (Gas charge) (Gas leftWhenCharged) =
    expectError startGas $ T.concat
        [ "gas exhausted in verifier. attempted to charge ", T.pack (show charge)
        , " with only ", T.pack (show leftWhenCharged), " remaining."
        ]

-- | The error must be unchanged when the verifier is given no gas at all.
expectErrorAtZero :: Text -> [Verifier ParsedVerifierProof] -> Assertion
expectErrorAtZero expected vs = do
    expectError budget expected vs
    expectError (Gas 0) expected vs

mkVerifier :: Text -> PactValue -> [SigCapability] -> Verifier ParsedVerifierProof
mkVerifier name proof caps = Verifier
    { _verifierName = VerifierName name
    , _verifierProof = ParsedVerifierProof proof
    , _verifierCaps = caps
    }

freeM :: ModuleName
freeM = ModuleName "m" (Just (NamespaceName "free"))

capK :: [PactValue] -> SigCapability
capK = SigCapability . CapToken (QualifiedName "K" freeM)

capG :: SigCapability
capG = SigCapability (CapToken (QualifiedName "G" freeM) [])

plist :: [PactValue] -> PactValue
plist = PList . V.fromList

-- | Decode a 'PactValue' from JSON wire bytes. 'proofFromJson' is the same
-- function; the two names mark whether the value is a whole proof or just its
-- message-parts half.
pactValueFromJson :: Text -> PactValue
pactValueFromJson = proofFromJson

-- | Decode a proof from its JSON wire bytes.
--
-- Proof vectors in this module are written as JSON /text/ rather than built as
-- Haskell values on purpose. The decoding path is itself part of what is under
-- test: whether a decimal arrives as a bare JSON number or in the
-- @{"decimal":"…"}@ escape form determines the scale it carries, and the scale
-- is what `signed_list` has to canonicalise away before hashing. A Haskell
-- literal cannot express that difference — @1.00 :: Scientific@ normalises to
-- @1@ — so the bytes have to come from text.
proofFromJson :: Text -> PactValue
proofFromJson txt = case Aeson.eitherDecodeStrict' (TE.encodeUtf8 txt) of
    Right (ParsedVerifierProof p) -> p
    Left e -> error $ "VerifierGas: bad test proof JSON: " <> e <> "\n  input: " <> T.unpack txt

-- -------------------------------------------------------------------------- --
-- The charge schedule, read from the plugin sources

allowGas, signedListSigGas, hlBase64Gas, hlBranchRootGas, hlRecoverGas :: Gas
allowGas = Gas 100            -- Allow.hs, charged before the proof is parsed
signedListSigGas = Gas 650    -- SignedList.hs, sigVerificationGas
hlBase64Gas = Gas 5           -- After225.hs, base64DecodeGasCost (charged twice)
hlBranchRootGas = Gas 18      -- After225.hs, merkle-root path only
hlRecoverGas = Gas 16_250     -- After225.hs, per signature over `take threshold`

-- | Verifier-internal cost of one hyperlane message verification.
hlCost
    :: Bool  -- ^ merkle-root metadata path (adds 'hlBranchRootGas')
    -> Int   -- ^ threshold, i.e. signatures actually recovered
    -> Gas
hlCost merklePath threshold = Gas
    ( _gas hlBase64Gas * 2
    + (if merklePath then _gas hlBranchRootGas else 0)
    + _gas hlRecoverGas * fromIntegral threshold
    )

-- -------------------------------------------------------------------------- --

tests :: TestTree
tests = testGroup "Stoa verifier plugins (direct gas)"
    [ reachabilityTests
    , allowTests
    , signedListTests
    , hyperlaneTests
    , crossPluginTests
    ]

-- -------------------------------------------------------------------------- --
-- Reachability — what is actually live on Stoa

-- | B-5 findings F1 and F2: guards against a future version or fork-table edit
-- silently changing which plugin code is reachable.
reachabilityTests :: TestTree
reachabilityTests = testGroup "reachability"
    [ testCase "Stoa enables exactly allow / hyperlane_v3_message / signed_list" $ do
        let (v, cid, bh) = stoaCtx
        assertEqual "enabled verifier names"
            [ VerifierName "allow"
            , VerifierName "hyperlane_v3_message"
            , VerifierName "signed_list"
            ]
            (M.keys (verifiersAt v cid (ForkNumber 0) bh))

    , testCase "hyperlane_v3_announcement is registered but not enabled on Stoa" $
        -- F1: it is in `allVerifierPlugins` but not in Stoa's set, so naming it
        -- is rejected before any plugin code runs and nothing is charged. It
        -- therefore needs no corpus of its own — only this.
        expectErrorAtZero "verifier does not exist: hyperlane_v3_announcement"
            [mkVerifier "hyperlane_v3_announcement" (PString "anything") []]

    , testCase "Chainweb225Pact is at genesis on Stoa, so After225 always runs" $ do
        -- F2: `Chainweb225Pact` is not named in Stoa's fork table and falls to
        -- the `_ -> AllChains ForkAtGenesis` catch-all, which makes
        -- `Hyperlane/Message/Before225.hs` unreachable on our chain. Should this
        -- ever become False, Before225 goes live and needs its own vectors.
        let (v, cid, _) = stoaCtx
        assertBool "at genesis" (chainweb225Pact v cid (BlockHeight 0))
        assertBool "at height 1M" (chainweb225Pact v cid (BlockHeight 1_000_000))
    ]

-- -------------------------------------------------------------------------- --
-- allow

allowTests :: TestTree
allowTests = testGroup "allow"
    [ testCase "valid proof, matching capability" $
        expectCharge allowGas [mkVerifier "allow" (allowProofOf capG) [capG]]

    , testCase "frozen Pact-4-era proof string still parses" $
        -- `allow`'s proof is a JSON-encoded capability, decoded with
        -- `eitherDecodeStrict'`. A4 retargeted that decode from Pact-4's
        -- SigCapability to Pact.Core.Signer.SigCapability. The two instances
        -- look compatible ({"name","args"}), which is exactly why this asserts a
        -- byte-frozen string rather than a round-trip: if the StableEncoding of
        -- QualifiedName or of an argument renders differently, every proof any
        -- client has ever built stops verifying, and nothing in replay would
        -- show it.
        expectCharge allowGas
            [ mkVerifier "allow"
                (PString "{\"name\":\"free.m.G\",\"args\":[]}")
                [capG]
            ]

    , testCase "frozen proof string carrying arguments" $
        expectCharge allowGas
            [ mkVerifier "allow"
                (PString "{\"name\":\"free.m.K\",\"args\":[\"sender00\",{\"decimal\":\"1.5\"}]}")
                [capK [PString "sender00", PDecimal 1.5]]
            ]

    , testCase "the 100 is charged before the proof is parsed" $
        -- Allow charges first, then decodes, so with 99 gas the charge is what
        -- fails and the malformed proof is never reported.
        expectExhausted (Gas 99) allowGas (Gas 99)
            [mkVerifier "allow" (PString "not json at all") []]

    , testCase "the exhaustion message renders exactly" $
        -- The assertion that matters most in this module. Verifier errors reach
        -- the command result, and command results are hashed into a block's
        -- payload outputs, so the rendering of these numbers is
        -- consensus-critical. Pact 4 wrapped `Gas` over a signed Int64; Pact 5
        -- wraps a saturating SatWord. A4 asserts in a source comment that the
        -- two render identically for non-negative values; this is where that
        -- claim is actually checked, against byte-literal text.
        expectError (Gas 99)
            "gas exhausted in verifier. attempted to charge 100 with only 99 remaining."
            [mkVerifier "allow" (PString "not json at all") []]

    , testCase "malformed JSON proof" $
        expectError budget
            "argument was not a JSON-encoded capability: not json at all"
            [mkVerifier "allow" (PString "not json at all") []]

    , testCase "non-string proof" $
        expectError budget
            "expected string literal in verifier arguments"
            [mkVerifier "allow" (PInteger 1) []]

    , testCase "proof does not match the granted capability" $
        expectError budget
            "granted capability is not the one in the proof"
            [mkVerifier "allow" (allowProofOf capG) [capK [PString "sender00"]]]

    , testCase "two capabilities granted for one proof" $
        -- The check is set equality against a singleton, so a second capability
        -- is a mismatch regardless of the new Ord instance on SigCapability.
        expectError budget
            "granted capability is not the one in the proof"
            [mkVerifier "allow" (allowProofOf capG) [capG, capK [PString "sender00"]]]
    ]

-- | The proof `allow` expects: the capability, JSON-encoded, as a string.
allowProofOf :: SigCapability -> PactValue
allowProofOf = PString . TE.decodeUtf8 . J.encodeStrict

-- -------------------------------------------------------------------------- --
-- signed_list
--
-- Stoa's own plugin. Before this module it had no gas assertions at all, and
-- its fixture suite does not assert error messages either: the template in
-- SignedListPluginTests reads `sltExpectSuccess` but only ever `P.succeed`s on
-- `sltExpectedErrMsg`, so the messages recorded there are unverified. The
-- expectations below are read from the plugin source instead, and where one
-- contradicts the fixture suite's recorded expectation that is called out.

signedListTests :: TestTree
signedListTests = testGroup "signed_list"
    [ testCase "valid proof, flat 650" $
        expectCharge signedListSigGas [slVerifier simpleProof simpleCaps]

    , testCase "nested parts (the FinP2P shape), still 650" $
        expectCharge signedListSigGas [slVerifier nestedProof nestedCaps]

    , testCase "nothing is charged for hex decoding or hashing" $
        -- `foldHashList` threads GasParams through and never reads it, so every
        -- hex decode and every SHA3-256 is free at any input size. The nested
        -- proof hashes strictly more than the simple one for the same price; a
        -- re-type that "tidied" the unused parameter into a real charge would
        -- break this.
        expectExhausted (Gas 649) signedListSigGas (Gas 649)
            [slVerifier nestedProof nestedCaps]

    , testCase "the 650 is charged only after the capability check" $
        -- A capability mismatch costs nothing, because the comparison happens
        -- before sigVerificationGas is charged. Run with zero gas: were anything
        -- charged earlier, this would report exhaustion instead.
        expectErrorAtZero "Capability arguments do not match proof data"
            [slVerifier simpleProof mismatchedCaps]

    , testCase "bad signature, capabilities matching" $
        -- Reaches the signature check, so the 650 is spent. Note the fixture
        -- suite records "Capability arguments do not match proof data" for its
        -- bad-signature case; that expectation is never asserted there, and the
        -- plugin source says this is what actually happens.
        expectError budget "Signature verification failed"
            [slVerifier badSigProof simpleCaps]

    , testCase "malformed proof shape" $
        expectErrorAtZero "Proof must be: [message parts, pubKey, sig]"
            [slVerifier (proofFromJson "[\"bad_data\"]") simpleCaps]

    , testCase "two capabilities granted" $
        expectErrorAtZero "Expected exactly one capability"
            [slVerifier simpleProof (simpleCaps <> mismatchedCaps)]

    , testCase "no capability granted" $
        expectErrorAtZero "Expected exactly one capability"
            [slVerifier simpleProof []]

    , decimalScaleTests
    , domainSeparationTests
    , hashNodeVisibilityTests
    , vectorProvenanceTests
    ]
  where
    slVerifier = mkVerifier "signed_list"

-- | H5 — Decimal scale must not reach the signed preimage.
--
-- The highest-consequence hazard in B-5, narrowed to its exact input form by
-- the Lane B-1 trace (@B1-pact6-arm-design.md@ §5.5), and since CLOSED in the
-- plugin by f454779f2: `foldHashList` folds @show (normalizeDecimal d)@, so a
-- Decimal part is canonicalised to minimal scale before it is hashed.
--
-- Why it mattered. Data.Decimal's Show honours decimalPlaces — @Decimal 0 1@
-- renders @\"1\"@, @Decimal 2 100@ renders @\"1.00\"@ — so the unnormalised
-- fold gave the same amount three preimages, three digests, and three
-- different required signatures. Pact's decoder canonicalises a /bare/ JSON
-- number via @fromRational . toRational@, so the Pact-5 → JSON → Pact-4 bridge
-- that A4 removed was idempotent for those; the delta was exactly the
-- @{"decimal":"<text>"}@ escape form, which decodes via @readMaybe@ and so
-- preserves the written scale. Pre-A4 the bridge re-encoded it to a bare
-- number (for a mantissa inside the safe range) and the scale was lost; between
-- A4 and f454779f2 it survived all the way to the hash.
--
-- A signed_list Decimal part is an asset amount, and padded amounts are the
-- normal case rather than an edge case: Pact's round\/floor\/ceiling with a
-- precision argument go through @roundTo'@, which pads to exactly the requested
-- scale. So a genuine signature over @1.500000000000@ failed as "Signature
-- verification failed", indistinguishable from a forgery.
--
-- What these cases now pin is the canonicalisation itself, from the gas side of
-- the plugin: every rendering of the same amount reaches the same digest and
-- therefore verifies against the one frozen signature, for the same flat 650.
-- The escape-form cases are the load-bearing ones — before f454779f2 they were
-- the only two failures in this module's signed_list coverage, and a
-- regression that dropped @normalizeDecimal@ would turn them back into
-- indistinguishable signature failures.
--
-- Forward-only either way: all 4,458 transactions in Stoa's history were
-- scanned and none carries a verifiers field at all, so no historical digest
-- changed and replay cannot exercise the line.
decimalScaleTests :: TestTree
decimalScaleTests = testGroup "H5 decimal scale"
    [ testCase "bare JSON number verifies (the canonical scale)" $
        expectCharge signedListSigGas [slv (nestedProofWithAmount "1")]

    , testCase "bare 1.0 canonicalises to the same value and still verifies" $
        expectCharge signedListSigGas [slv (nestedProofWithAmount "1.0")]

    , testCase "bare 1.00 likewise" $
        expectCharge signedListSigGas [slv (nestedProofWithAmount "1.00")]

    , testCase "escape form with no trailing zeros agrees with the bare form" $
        expectCharge signedListSigGas
            [slv (nestedProofWithAmount "{\"decimal\":\"1\"}")]

    , testCase "escape form with trailing zeros reaches the same digest" $
        -- {"decimal":"1.00"} decodes to Decimal 2 100, which the bare form
        -- never produces. normalizeDecimal takes it back to Decimal 0 1, so the
        -- preimage is "1" and the frozen signature verifies. Drop the
        -- normalisation and this fails as "Signature verification failed" —
        -- a client that emitted the escape form for a value it signed as "1"
        -- would break silently, with nothing but a failed transaction to show.
        expectCharge signedListSigGas
            [slv (nestedProofWithAmount "{\"decimal\":\"1.00\"}")]

    , testCase "more trailing zeros, same digest" $
        expectCharge signedListSigGas
            [slv (nestedProofWithAmount "{\"decimal\":\"1.0000\"}")]

    , testCase "a roundTo'-shaped padding verifies for the flat 650" $
        -- The shape `(round amount 12)` actually emits. Also pins the
        -- normalisation as unmetered: twelve digits of scale to strip costs the
        -- same as none, which is consistent with the rest of the fold being
        -- free but is now carrying per-node Rational work.
        expectCharge signedListSigGas
            [slv (nestedProofWithAmount "{\"decimal\":\"1.000000000000\"}")]

    , testCase "the capability check itself is scale-insensitive" $
        -- Data.Decimal's Eq compares values, not representations, so the
        -- capability comparison was always scale-blind — which is the argument
        -- that carried f454779f2: the plugin asserted both that 1.00 and 1 are
        -- the same list (here) and that they are different lists (the digest).
        -- Pinning both halves is what makes a future divergence attributable.
        mapM_
            (\d -> expectCharge signedListSigGas
                [mkVerifier "signed_list" nestedProof (nestedCapsWithAmount d)])
            [PDecimal 1, PDecimal 1.0, PDecimal 1.00]
    ]
  where
    slv p = mkVerifier "signed_list" p nestedCaps

-- | What makes the regenerated vectors worth anything.
--
-- Since @1742d19bb@ every success-path vector in this module is signed over
-- what @hashListPreimage@ reports. That pins the implementation but cannot
-- validate it: the corpus would agree with the plugin just as happily if the
-- plugin were wrong. Two independent checks stand against that.
vectorProvenanceTests :: TestTree
vectorProvenanceTests = testGroup "vector provenance"
    [ testCase "an independent implementation of the preimage agrees" $
        -- 'independentPreimageDigest' walks a PactValue and builds
        -- `tag || length || payload` from the format's written specification
        -- rather than from SignedList.hs. Agreement on every corpus vector is
        -- real evidence; a future change to the fold must be made twice or this
        -- fails. Deliberately covers all four node kinds and both nesting
        -- depths — the string, the decimal, a `0x` node and a nested list.
        mapM_
            (\(label, partsJson) -> do
                let pv = pactValueFromJson partsJson
                case (hashListPreimage pv, independentPreimageDigest pv) of
                    (Right (plugin, _), Right mine) ->
                        assertEqual label (encodeHex plugin) (encodeHex mine)
                    (p, m) -> assertFailure $
                        label <> ": " <> show (fmap (encodeHex . fst) p)
                        <> " vs " <> show (fmap encodeHex m))
            [ ("two 0x nodes", simplePartsJson)
            , ("the FinP2P shape", canonicalNestedParts)
            , ("a padded amount", nestedPartsOf nestedLeadingHash
                  (nestedPartsJson "{\"decimal\":\"1.000000000000\"}"))
            , ("a re-split string", nestedPartsOf nestedLeadingHash splitPartsJson)
            , ("a string where a 0x node was", "[\"" <> nestedLeadingHash <> "\"]")
            ]

    , testCase "the derived public key matches the published constant" $
        -- Cross-checks `SignedListPluginTests`' published key against a
        -- derivation from the published private key. If these disagree, one of
        -- the two constants in the tree is wrong.
        assertEqual "compressed pubkey"
            "03354fe80281b151fd400c4cda0ef89fef60d464610a64b493b15a80254624a680"
            slTestPubKey

    , testCase "the generated signature is deterministic" $
        -- RFC-6979 nonces, so vectors are stable across runs and machines. A
        -- generator that reached for randomness would make every test run a
        -- different corpus.
        assertEqual "two signings agree"
            (slSignatureFor canonicalNestedParts)
            (slSignatureFor canonicalNestedParts)
    ]

-- | H9 — the preimage has no domain separation.
--
-- `foldHashList` builds the preimage with @BS.concat chunks@: no delimiter
-- between parts, and no tag for a part's type or length. So the digest is a
-- function of the concatenated bytes only, and distinct message lists that
-- concatenate to the same bytes are the same message as far as the signature is
-- concerned.
--
-- Recorded by Lane A as a residual of f454779f2 (@08-pact4-removal-order.md@
-- §8.3) rather than introduced by it — it predates the Pact-6 work entirely and
-- is inherited from upstream's digest, which is why it is pinned here rather
-- than fixed: changing the preimage would invalidate the only vectors we have,
-- and there is no private key in the repo to regenerate them with.
--
-- Both cases below are demonstrations, not arguments: each feeds a /different/
-- message list, with a matching capability, and the frozen signature over the
-- original list still verifies. Each therefore costs the ordinary flat 650.
--
-- What this bounds. The capability comparison is the backstop — a caller still
-- has to grant a capability naming the colliding parts, so the collision
-- rewrites how a signed instruction is /read/ (@\"iss\" \"ue\"@ in place of
-- @\"issue\"@, a string in place of an amount) rather than letting an
-- unauthorised message through. The signer's intent is what is unprotected:
-- they signed bytes, not a structure. For a fix, the shape to want is a length
-- or type prefix per node; it is a hard fork of the digest and so belongs with
-- the Pact6Fork flip, not before it.
domainSeparationTests :: TestTree
domainSeparationTests = testGroup "H9 domain separation"
    [ testCase "re-splitting a string part no longer verifies" $
        -- Was a collision: "iss" <> "ue" == "issue", so with a bare
        -- concatenation the inner list's preimage was unchanged and a signature
        -- over ["issue", …] verified over ["iss","ue", …]. The 8-byte length
        -- prefix makes each chunk self-delimiting, so the two now differ.
        expectError budget "Signature verification failed"
            [ mkVerifier "signed_list"
                (nestedProofPresenting (nestedPartsOf nestedLeadingHash splitPartsJson))
                (nestedCapsWithParts splitParts)
            ]

    , testCase "a string no longer collides with the decimal of the same rendering" $
        -- Was a collision: a decimal folded as `show (normalizeDecimal d)` and a
        -- string as its own UTF-8, so the decimal 1 and the string "1" were the
        -- same bytes and a message part's type was outside the digest. Distinct
        -- tags (0x01 vs 0x02) separate them.
        expectError budget "Signature verification failed"
            [ mkVerifier "signed_list"
                (nestedProofWithAmount "\"1\"")
                (nestedCapsWithAmount (PString "1"))
            ]

    , testCase "a 32-byte string no longer collides with a 0x node of those bytes" $
        -- The third shape H9 closed. The leading part is the same 32 bytes
        -- either way; as a `0x` node it carries tagDigest, as a string
        -- tagString, so the preimages differ. (It also moves the part into the
        -- capability — see H10 — which is why the capability here names it.)
        expectError budget "Signature verification failed"
            [ mkVerifier "signed_list"
                (nestedProofPresenting
                    ("[[\"" <> nestedLeadingHash <> "\","
                     <> nestedPartsJson "1" <> "],\
                     \{\"0x\":\"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f\"}]"))
                (nestedCapsWithParts (PString nestedLeadingHash : canonicalParts))
            ]

    , testCase "the canonical list still verifies" $
        -- The negative control for the three above: they fail because the
        -- preimage changed, not because the plugin stopped accepting anything.
        expectCharge signedListSigGas [slVerifier nestedProof nestedCaps]

    , testCase "selective disclosure survives the tagging" $
        -- The load-bearing equivalence, and the reason `tagDigest` is shared by
        -- a `0x` node and a nested list rather than split into two tags.
        --
        -- A revealed inner list and a `0x` node carrying that list's digest
        -- produce the SAME top-level digest, so one signature serves both: the
        -- holder may reveal the parts or commit to them. A fourth tag would
        -- have closed no collision and deleted this — and, because every vector
        -- is regenerated, the suite would have gone green while the feature
        -- died. Hence a direct assertion.
        --
        -- The two remain distinguishable where it matters, by H10's mechanism:
        -- the revealed list appears in the capability's message parts and the
        -- `0x` node does not. That is why the two capabilities below differ
        -- while the signature does not.
        do
            let innerDigest = either (error . T.unpack) (hexOfDigest . fst)
                    (hashListPreimage (pactValueFromJson innerListJson))
                committed = "[{\"0x\":\"" <> innerDigest <> "\"},\
                            \{\"0x\":\"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f\"}]"
            -- revealed: the inner list is present, so it reaches the capability
            expectCharge signedListSigGas
                [ mkVerifier "signed_list"
                    (nestedProofPresenting canonicalNestedParts) nestedCaps ]
            -- committed: the same digest, reached via a 0x node, under the very
            -- same signature — and now the capability is empty of message parts
            expectCharge signedListSigGas
                [ mkVerifier "signed_list"
                    (nestedProofPresenting committed)
                    [capK [plist [], PString slPubKey]]
                ]
    ]
  where
    innerListJson = "[{\"0x\":\"" <> nestedLeadingHash <> "\"},"
        <> nestedPartsJson "1" <> "]"
    slVerifier = mkVerifier "signed_list"

-- | H10 — a @0x@ node is inside the signature but outside the capability.
--
-- Found by Lane A while checking H9's citations; pinned here because the gas
-- oracle decides it outright.
--
-- `foldNode (HLNHashHex …)` returns @(bs, Nothing)@ and `foldHashList` runs
-- `V.catMaybes` over the stripped nodes, so a @0x@ node contributes its decoded
-- bytes to the SHA3-256 preimage and contributes **nothing** to
-- `strippedMsgParts`. The capability comparison therefore cannot see it, and
-- neither can the consuming module, which only ever sees the capability.
--
-- The consequence is the useful part: **anything carried in a @0x@ node is
-- inside the signature but outside the contract's reach.** A signer can commit
-- to a nonce, a date or a chain context and the module still cannot enforce it,
-- so a @0x@ node cannot be used for replay protection or context binding at the
-- Pact level. The fixture's own leading node
-- (@16f56a39…0000000066d97261@ — note the trailing bytes, which look like a
-- timestamp) is exactly the shape that invites that mistake.
--
-- **Gas is what makes this decisive rather than inferred.** A capability
-- mismatch costs zero, because the comparison runs before `sigVerificationGas`
-- is charged; a signature failure costs the full 650. So the charge alone says
-- which check rejected a proof, and the first two cases below differ only in
-- whether the mutated byte sits in a @0x@ node or in a string part.
--
-- Guidance, for whichever module consumes this: a value that has to be
-- enforceable must be a plain string part. Carry it in a @0x@ node and it is
-- attested but unenforceable — the worst of both, because it looks bound.
--
-- The last case pins the limiting form of all this as **dead code**, which is
-- the one piece of good news in the group.
hashNodeVisibilityTests :: TestTree
hashNodeVisibilityTests = testGroup "H10 0x nodes are outside the capability"
    [ testCase "mutating a 0x node still clears the capability check" $
        -- Same capability as the unmutated proof, so the comparison passes and
        -- the 650 is spent; only the signature rejects it. Were the node's
        -- content in `strippedMsgParts`, this would fail for zero gas instead —
        -- which is the next case, and the two together are the whole finding.
        expectError budget "Signature verification failed"
            [ mkVerifier "signed_list"
                (nestedProofWith mutatedLeadingHash (nestedPartsJson "1"))
                nestedCaps
            ]

    , testCase "mutating a string part does not — zero gas, capability mismatch" $
        expectErrorAtZero "Capability arguments do not match proof data"
            [ mkVerifier "signed_list"
                (nestedProofWithParts
                    (T.replace "\"finId\"" "\"finid\"" (nestedPartsJson "1")))
                nestedCaps
            ]

    , testCase "an all-0x proof's capability carries no message content at all" $
        -- Every part of `simpleProof` is a `0x` node, so its stripped parts are
        -- the empty list and its capability is `[[], <pubkey>]` — content-free.
        -- Two proofs over entirely different messages present the identical
        -- capability, and a module enforcing it learns only the public key.
        expectError budget "Signature verification failed"
            [ mkVerifier "signed_list"
                (proofFromJson $ slProofJson
                    (twoHashPartsJson
                        "0000000000000000000000000000000000000000000000000000000000000001"
                        "0000000000000000000000000000000000000000000000000000000000000002")
                    (slSignatureFor simplePartsJson))
                simpleCaps
            ]

    , testCase "the top-level 0x form is unreachable, and must stay so" $
        -- `parseHashList`'s `PObject` branch builds `HLHashHex`, whose fold
        -- returns `(bs, PList V.empty)`: the digest is the decoded bytes
        -- **with no SHA3 at all**, so that form hands the caller direct control
        -- of the digest the signature is checked against, under a capability of
        -- `[[], <pubkey>]` that says nothing. It is the sharpest form of this
        -- group's hazard — and it is **dead**: the entry point destructures
        -- `[PList lst, PLiteral (LString pk), PLiteral (LString sig)]`
        -- (`SignedList.hs:223`) and then calls `parseHashList (PList msgParts)`
        -- (`:226`), so a `PObject` can never reach it and neither can
        -- `foldHashList`'s `HLHashHex` arm. (Only the exported
        -- `hashListPreimage` reaches them, and it is inspection-only.)
        --
        -- Pinned deliberately rather than left implicit: relaxing that pattern
        -- to accept a bare `{"0x":…}` would open an attacker-supplied-digest
        -- path, and this case fails the moment someone does.
        expectErrorAtZero "Proof must be: [message parts, pubKey, sig]"
            [ mkVerifier "signed_list"
                (proofFromJson $ slProofJson
                    ("{\"0x\":\"" <> nestedLeadingHash <> "\"}")
                    (slSignatureFor simplePartsJson))
                simpleCaps
            ]
    ]

-- | 'nestedProofWithAmount'\'s parts with @\"issue\"@ split in two.
splitPartsJson :: Text
splitPartsJson =
    "\"iss\",\"ue\",\"finp2p\",\
    \\"citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3\",\"finId\",\""
    <> slPubKey <> "\",1"

splitParts :: [PactValue]
splitParts =
    [ PString "iss"
    , PString "ue"
    , PString "finp2p"
    , PString "citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3"
    , PString "finId"
    , PString slPubKey
    , PDecimal 1
    ]

-- -------------------------------------------------------------------------- --
-- signed_list vectors
--
-- Copied from Chainweb.Test.Pact5.SignedListPluginTests. Duplicated rather than
-- shared because that module lives in the test-suite rather than test/lib;
-- folding both onto one set of vectors in test/lib is a follow-up.

-- | The verification key: derived from the published test private key.
--
-- Note this is /not/ the string that appears as @finId@ inside the FinP2P
-- message parts ('slFinId'). Upstream they were the same value, which meant an
-- implementation that confused the message's @finId@ with the key it verifies
-- against passed anyway. @1742d19bb@ rotated only the key, so they now differ
-- and that confusion fails here.
slPubKey :: Text
slPubKey = slTestPubKey

-- | The @finId@ carried inside the FinP2P message — message content, not a key.
-- Still the inherited value, deliberately.
slFinId :: Text
slFinId = "02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7"

-- | A signature over the given message parts, produced by signing what the
-- plugin itself reports as the preimage digest.
--
-- Every success-path vector below goes through this rather than carrying frozen
-- hex, so a future change to the preimage does not invalidate the corpus — it
-- only has to keep 'independentPreimageDigest' in step, which a test checks.
-- Phase 1 could not do this: there was no private key in the tree.
slSignatureFor :: Text -> Text
slSignatureFor partsJson =
    case hashListPreimage (pactValueFromJson partsJson) of
        Right (digestBytes, _) -> signSignedListDigest digestBytes
        Left e -> error $ "VerifierGas: cannot take a preimage of " <> T.unpack partsJson
            <> ": " <> T.unpack e

-- | A valid signature with its final nibble changed: still 64 valid hex bytes,
-- so it parses and then fails to verify.
slBadSignatureFor :: Text -> Text
slBadSignatureFor partsJson = T.init sig <> flipNibble (T.last sig)
  where
    sig = slSignatureFor partsJson
    flipNibble c = if c == '5' then "6" else "5"

simpleProof, badSigProof, nestedProof :: PactValue
simpleProof = slProofOf simplePartsJson

badSigProof = proofFromJson $
    slProofJson simplePartsJson (slBadSignatureFor simplePartsJson)

nestedProof = nestedProofWithAmount "1"

-- | A proof over the given message parts, carrying a freshly generated valid
-- signature.
slProofOf :: Text -> PactValue
slProofOf partsJson =
    proofFromJson $ slProofJson partsJson (slSignatureFor partsJson)

-- | Two top-level @0x@ nodes and nothing else.
simplePartsJson :: Text
simplePartsJson = twoHashPartsJson
    "faf3fd67e908cd840298a6f3523631716d4c8df06d69c9a32415f59eaa56825d"
    "e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"

twoHashPartsJson :: Text -> Text -> Text
twoHashPartsJson a b =
    "[{\"0x\":\"" <> a <> "\"},{\"0x\":\"" <> b <> "\"}]"

-- | @[<parts>, <pubkey>, <signature>]@ — the shape the plugin requires.
slProofJson :: Text -> Text -> Text
slProofJson partsJson sig =
    "[" <> partsJson <> ",\"" <> slPubKey <> "\",\"" <> sig <> "\"]"

-- | The nested (FinP2P-shaped) proof with its leading @0x@ node and its
-- non-hash parts both spliced in as raw JSON, so a case can differ in exactly
-- one token on either side.
nestedProofWith :: Text -> Text -> PactValue
nestedProofWith leadingHash partsJson =
    nestedProofPresenting (nestedPartsOf leadingHash partsJson)

-- | The nested proof's message-parts JSON, without the signature.
nestedPartsOf :: Text -> Text -> Text
nestedPartsOf leadingHash partsJson =
    "[[{\"0x\":\"" <> leadingHash <> "\"}," <> partsJson <> "],\
    \{\"0x\":\"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f\"}]"

-- | The canonical nested (FinP2P-shaped) message parts: amount @1@, unmutated.
canonicalNestedParts :: Text
canonicalNestedParts = nestedPartsOf nestedLeadingHash (nestedPartsJson "1")

-- | Presents the given message parts under a signature over
-- 'canonicalNestedParts'.
--
-- This is the shape almost every nested case wants, and the reason is the point
-- of the whole group: with one signature over one list, a case either reaches
-- the same digest as that list (and verifies) or it does not (and fails
-- indistinguishably from a forgery). Self-signing each variant would make the
-- scale cases vacuous — of course a part verifies against a signature over
-- itself. What H5 asserts is that @1.00@ reaches the digest of @1@.
nestedProofPresenting :: Text -> PactValue
nestedProofPresenting presented =
    proofFromJson $ slProofJson presented (slSignatureFor canonicalNestedParts)

-- | The leading @0x@ node of the fixture's inner list. Shaped like a nonce or a
-- context field — which is the point of H10.
nestedLeadingHash :: Text
nestedLeadingHash =
    "16f56a399856b1a6243f5b9afb3e523ea73294be4c95ef0a0000000066d97261"

-- | The same, one nibble changed: still 32 valid hex bytes.
mutatedLeadingHash :: Text
mutatedLeadingHash = T.init nestedLeadingHash <> "2"

nestedProofWithParts :: Text -> PactValue
nestedProofWithParts = nestedProofWith nestedLeadingHash

-- | The nested proof with its trailing amount spliced in as raw JSON.
nestedProofWithAmount :: Text -> PactValue
nestedProofWithAmount amountJson = nestedProofWithParts (nestedPartsJson amountJson)

nestedPartsJson :: Text -> Text
nestedPartsJson amountJson =
    "\"issue\",\"finp2p\",\
    \\"citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3\",\"finId\",\""
    <> slFinId <> "\"," <> amountJson

-- | The stripped message parts of 'canonicalNestedParts'\' inner list.
canonicalParts :: [PactValue]
canonicalParts =
    [ PString "issue"
    , PString "finp2p"
    , PString "citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3"
    , PString "finId"
    , PString slFinId
    , PDecimal 1
    ]

hexOfDigest :: B.ByteString -> Text
hexOfDigest = T.drop 2 . encodeHex

simpleCaps, nestedCaps, mismatchedCaps :: [SigCapability]
-- Both parts of the simple proof are @0x@ nodes, which are stripped, so the
-- capability's message parts are the empty list.
simpleCaps = [capK [plist [], PString slPubKey]]
nestedCaps = nestedCapsWithAmount (PDecimal 1)
mismatchedCaps = [capK [plist [PString "unexpected"], PString slPubKey]]

-- | The nested proof's stripped message parts: the @0x@ nodes drop out, leaving
-- the inner list.
nestedCapsWithParts :: [PactValue] -> [SigCapability]
nestedCapsWithParts parts =
    [ capK [ plist [ plist parts ], PString slPubKey ] ]

-- | The stripped parts of 'nestedProofWithAmount', with the amount last.
nestedCapsWithAmount :: PactValue -> [SigCapability]
nestedCapsWithAmount amount =
    nestedCapsWithParts (init canonicalParts <> [amount])

-- -------------------------------------------------------------------------- --
-- hyperlane_v3_message (After225 — the only arm reachable on Stoa)

hyperlaneTests :: TestTree
hyperlaneTests = testGroup "hyperlane_v3_message"
    [ testCase "the charge schedule" $ do
        assertEqual "merkle-root path, threshold 1" (Gas 16_278) (hlCost True 1)
        assertEqual "messageId path, threshold 1" (Gas 16_260) (hlCost False 1)
        assertEqual "merkle-root path, threshold 2" (Gas 32_528) (hlCost True 2)

    , testCase "merkle-root metadata, threshold 1" $
        expectCharge (hlCost True 1) [hlVerifier merkleMetadata [validSigner] 1]

    , testCase "messageId metadata, threshold 1 — 18 gas cheaper" $
        -- The messageId layout needs 68 bytes plus signatures, while the merkle
        -- reader demands a 1024-byte proof, so the merkle parse fails first and
        -- `catchError` falls through before the 18 is charged. The same
        -- signature serves both layouts because the signed digest tail is
        -- identical once the checkpoint root is the root the merkle proof
        -- computes.
        expectCharge (hlCost False 1) [hlVerifier messageIdMetadata [validSigner] 1]

    , testCase "first base64 decode is charged before anything is parsed" $
        expectExhausted (Gas 4) hlBase64Gas (Gas 4)
            [hlVerifier merkleMetadata [validSigner] 1]

    , testCase "second base64 decode" $
        -- 5 charged, the message validated, then the second 5.
        expectExhausted (Gas 9) hlBase64Gas (Gas 4)
            [hlVerifier merkleMetadata [validSigner] 1]

    , testCase "exhausting the branchRoot charge diverts to the messageId path" $
        -- Found by this test failing, and worth more than the assertion it
        -- replaces: the `catchError` guarding the merkle reader catches **gas
        -- exhaustion**, not merely a parse failure.
        --
        -- Starting with 27 (5 + 5 + 17), the merkle reader parses, then fails to
        -- charge its 18 — and that failure is swallowed, so control falls
        -- through to the messageId branch, which carries on to the recovery
        -- charge with 17 left. So the 18 cannot be probed by exhausting it:
        -- exhausting it changes which branch runs.
        --
        -- A4 must preserve this. A transaction sitting between the two paths'
        -- costs takes the cheaper path rather than failing, so any re-type that
        -- narrowed the `catchError` to parse errors alone would change which
        -- transactions succeed.
        --
        -- The 18 is still pinned, by "signature recovery charge" below:
        -- 16277 − 28 = 16249 can only hold if all three prefix charges were
        -- spent on the merkle path.
        expectExhausted (Gas 27) hlRecoverGas (Gas 17)
            [hlVerifier merkleMetadata [validSigner] 1]

    , testCase "signature recovery charge" $
        -- 5 + 5 + 18 = 28 spent before the first recovery.
        expectExhausted (Gas 16_277) hlRecoverGas (Gas 16_249)
            [hlVerifier merkleMetadata [validSigner] 1]

    , testCase "ambiguous metadata takes the merkle path" $
        -- The precedence claim holds, but it is observable through the
        -- signature count rather than through gas, which is how this test's
        -- first expectation was wrong.
        --
        -- `ambiguousMetadata` is a messageId-layout blob of 1108 bytes
        -- (68 + 65*16), so it also satisfies the merkle reader's 1096-byte
        -- minimum, and the merkle reader is tried first. It consumes 1096 bytes
        -- and finds 12 left — which `sliceSignatures` rounds down to **zero**
        -- signatures, since it drops any tail shorter than 65. So the threshold
        -- check fails before any recovery is charged.
        --
        -- That error is itself the branch identifier: had the messageId reader
        -- won, it would have found all 16 signatures and the threshold check
        -- would have passed. So the merkle reader demonstrably wins on a blob
        -- that satisfies both.
        expectError budget "The number of signatures can't be less than threshold"
            [hlVerifier ambiguousMetadata [validSigner] 1]

    , testCase "threshold 0" $
        expectError budget "Threshold should be greater than 0"
            [hlVerifier merkleMetadata [validSigner] 0]

    , testCase "fewer signatures than the threshold" $
        expectError budget "The number of signatures can't be less than threshold"
            [hlVerifier merkleMetadata [validSigner, "0xdeadbeef"] 2]

    , testCase "signer not among the declared validators" $
        expectError budget "Verification failed"
            [hlVerifier merkleMetadata ["0x0000000000000000000000000000000000000000"] 1]

    , generatedHyperlaneTests

    , testCase "two capabilities granted" $
        expectErrorAtZero "Expected one capability."
            [ mkVerifier "hyperlane_v3_message" (hlProof merkleMetadata)
                [hlCap [validSigner] 1, hlCap [validSigner] 2]
            ]

    , testCase "wrong number of capability arguments" $
        expectErrorAtZero
            "Incorrect number of capability arguments. Expected: messageId, message, signers, threshold."
            [ mkVerifier "hyperlane_v3_message" (hlProof merkleMetadata)
                [capK [PString hyperlaneMessageId]]
            ]

    , testCase "proof is not a two-element list" $
        expectErrorAtZero "Expected a proof data as a list"
            [ mkVerifier "hyperlane_v3_message" (PString hyperlaneMessageBase64)
                [hlCap [validSigner] 1]
            ]
    ]

-- | Phase 2 — the cases that need signatures the tree does not carry.
--
-- Vectors come from 'Chainweb.Test.Stoa.VerifierVectors'. Everything here was
-- listed in §6.3a of the B-5 design as unwritable from the inherited vectors:
-- with one signature there is no way to reach a threshold-2 success, and no
-- way to distinguish "signature does not recover" from "recovers into an
-- address that is not a validator".
--
-- Note what grounds the generator: there is no assertion anywhere that its
-- digest construction is correct. The threshold-1 case below is that
-- assertion. If the mirrored digest drifts from @After225.hs@, the recovered
-- address is not a declared validator and every success case here fails with
-- "Verification failed".
generatedHyperlaneTests :: TestTree
generatedHyperlaneTests = testGroup "generated multi-signature vectors"
    [ testCase "the generator round-trips through the plugin (threshold 1)" $
        -- The anchor. A generated signature recovers to the generated address,
        -- which means the mirrored digest, the recovery byte and the address
        -- derivation all agree with the plugin's. Costs the same as the
        -- inherited threshold-1 merkle case.
        expectCharge (hlCost True 1)
            [ hlVerifier (mkMerkleMetadata (take 1 generatedSignatures))
                (take 1 generatedSigners) 1
            ]

    , testCase "merkle metadata, threshold 2" $
        expectCharge (hlCost True 2)
            [ hlVerifier (mkMerkleMetadata (take 2 generatedSignatures))
                (take 2 generatedSigners) 2
            ]

    , testCase "merkle metadata, threshold 3" $
        expectCharge (hlCost True 3)
            [ hlVerifier (mkMerkleMetadata generatedSignatures)
                generatedSigners 3
            ]

    , testCase "messageId metadata, threshold 2 — still 18 gas cheaper" $
        -- The per-signature cost is the same on both paths; only the one-off
        -- branchRoot charge differs, so the 18-gas delta does not scale.
        expectCharge (hlCost False 2)
            [ hlVerifier (mkMessageIdMetadataOf (take 2 generatedSignatures))
                (take 2 generatedSigners) 2
            ]

    , testCase "signatures beyond the threshold are neither verified nor charged" $
        -- H4. Threshold 2, five signatures supplied — and the three extras are
        -- `unrecoverableSignature`, so this case does double duty: the cost is
        -- unchanged at the threshold-2 price, AND the extras provably are not
        -- touched. Were `verify` to look past `take capThreshold`, this would
        -- fail with "Failed to recover an address: incorrect signature"
        -- instead of passing.
        expectCharge (hlCost True 2)
            [ hlVerifier
                (mkMerkleMetadata
                    (take 2 generatedSignatures <> replicate 3 unrecoverableSignature))
                (take 2 generatedSigners) 2
            ]

    , testCase "a signature that cannot be recovered at all" $
        -- The branch phase 1 could not reach. `recoverAddress` returns Nothing
        -- rather than an arbitrary address, because r = 5 is not the
        -- x-coordinate of any secp256k1 point. Distinct from the next case,
        -- and the pair is the point: these two errors were indistinguishable
        -- in the corpus until now.
        expectError budget "Failed to recover an address: incorrect signature"
            [ hlVerifier (mkMerkleMetadata [unrecoverableSignature])
                (take 1 generatedSigners) 1
            ]

    , testCase "a signature that recovers into a non-validator" $
        -- Same shape, different branch: validator 1 signed, validator 0 is
        -- declared. Recovery succeeds and the address is simply not in the
        -- list.
        expectError budget "Verification failed"
            [ hlVerifier (mkMerkleMetadata [generatedSignatures !! 1])
                (take 1 generatedSigners) 1
            ]

    , testCase "signatures out of validator order are rejected" $
        -- `verify` walks the validator vector with elemIndex and then
        -- `drop (i + 1)`, so validator positions must strictly increase. Two
        -- genuine signatures from two declared validators, presented in the
        -- wrong order, fail — the second lookup runs against a vector the
        -- first already consumed past.
        expectError budget "Verification failed"
            [ hlVerifier
                (mkMerkleMetadata (reverse (take 2 generatedSignatures)))
                (take 2 generatedSigners) 2
            ]

    , testCase "one validator cannot satisfy a threshold of two" $
        -- The same signature twice, from a declared validator. The first
        -- lookup consumes the validator, so the second finds nothing.
        -- Charged for both recoveries before failing.
        expectError budget "Verification failed"
            [ hlVerifier
                (mkMerkleMetadata (replicate 2 (head generatedSignatures)))
                (take 2 generatedSigners) 2
            ]
    ]

-- -------------------------------------------------------------------------- --
-- hyperlane vectors
--
-- Copied from Chainweb.Test.Pact5.HyperlanePluginTests; see the note on the
-- signed_list vectors above.

hlVerifier :: Text -> [Text] -> Integer -> Verifier ParsedVerifierProof
hlVerifier metadata signers threshold =
    mkVerifier "hyperlane_v3_message" (hlProof metadata) [hlCap signers threshold]

hlProof :: Text -> PactValue
hlProof metadata = plist [PString hyperlaneMessageBase64, PString metadata]

hlCap :: [Text] -> Integer -> SigCapability
hlCap signers threshold = capK
    [ PString hyperlaneMessageId
    , PObject $ M.fromList
        [ ("version", PInteger 3)
        , ("nonce", PInteger 0)
        , ("originDomain", PInteger 31337)
        , ("destinationDomain", PInteger 626)
        , ("sender", PString "AAAAAAAAAAAAAAAAf6k4W-ECrD6sKXSD3WIz1is-FJY")
        , ("recipient", PString "AAAAAAAAAADpgrOqkM0BOY-FQnNzkDXuYlsVcf50GRU")
        , ("messageBody", PString hyperlaneTokenMessageBase64)
        ]
    , plist (PString <$> signers)
    , PInteger threshold
    ]

hyperlaneTokenMessageBase64 :: Text
hyperlaneTokenMessageBase64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHsABHsicHJlZCI6ICJrZXlzLWFsbCIsICJrZXlzIjpbImRhMWEzMzliZDgyZDJjMmU5MTgwNjI2YTAwZGMwNDMyNzVkZWIzYWJhYmIyN2I1NzM4YWJmNmI5ZGNlZThkYjYiXX0"

hyperlaneMessageBase64 :: Text
hyperlaneMessageBase64 = encodeB64UrlNoPaddingText $ runPutS $ putHyperlaneMessage HyperlaneMessage
    { hmVersion = 3
    , hmNonce = 0
    , hmOriginDomain = 31337
    , hmSender = b64 "AAAAAAAAAAAAAAAAf6k4W-ECrD6sKXSD3WIz1is-FJY"
    , hmDestinationDomain = 626
    , hmRecipient = b64 "AAAAAAAAAADpgrOqkM0BOY-FQnNzkDXuYlsVcf50GRU"
    , hmMessageBody = b64 hyperlaneTokenMessageBase64
    }

hyperlaneMessageIdBytes :: B.ByteString
hyperlaneMessageIdBytes = keccak256ByteString (b64 hyperlaneMessageBase64)

hyperlaneMessageId :: Text
hyperlaneMessageId = encodeB64UrlNoPaddingText hyperlaneMessageIdBytes

originMerkleTreeAddress :: B.ByteString
originMerkleTreeAddress = decodeHexUnsafe "0x2e234dae75c793f67a35089c9d99245e1c58470b"

validSigner :: Text
validSigner = "0x2bd2e3ba4861fae19d87cd77f8557bbad8e92d23"

validSignature :: B.ByteString
validSignature = decodeHexUnsafe "0xfabe80dd5bf4440e5e7fbc3cdf12325df9c00beb1281c5ddf12e77177046790c49f531ccebb29ba9c9664a581ed1870873850e0cf0c231b779e21f48a1d0dcea1b"

merkleProof :: B.ByteString
merkleProof = decodeHexUnsafe "0x0000000000000000000000000000000000000000000000000000000000000000ad3228b676f7d3cd4284a5443f17f1962b36e491b30a40b2405849e597ba5fb5b4c11951957c6f8f642c4af61cd6b24640fec6dc7fc607ee8206a99e92410d3021ddb9a356815c3fac1026b6dec5df3124afbadb485c9ba5a3e3398a04b7ba85e58769b32a1beaf1ea27375a44095a0d1fb664ce2dd358e7fcbfb78c26a193440eb01ebfc9ed27500cd4dfc979272d1f0913cc9f66540d7e8005811109e1cf2d887c22bd8750d34016ac3c66b5ff102dacdd73f6b014e710b51e8022af9a1968ffd70157e48063fc33c97a050f7f640233bf646cc98d9524c6b92bcf3ab56f839867cc5f7f196b93bae1e27e6320742445d290f2263827498b54fec539f756afcefad4e508c098b9a7e1d8feb19955fb02ba9675585078710969d3440f5054e0f9dc3e7fe016e050eff260334f18a5d4fe391d82092319f5964f2e2eb7c1c3a5f8b13a49e282f609c317a833fb8d976d11517c571d1221a265d25af778ecf8923490c6ceeb450aecdc82e28293031d10c7d73bf85e57bf041a97360aa2c5d99cc1df82d9c4b87413eae2ef048f94b4d3554cea73d92b0f7af96e0271c691e2bb5c67add7c6caf302256adedf7ab114da0acfe870d449a3a489f781d659e8beccda7bce9f4e8618b6bd2f4132ce798cdc7a60e7e1460a7299e3c6342a579626d22733e50f526ec2fa19a22b31e8ed50f23cd1fdf94c9154ed3a7609a2f1ff981fe1d3b5c807b281e4683cc6d6315cf95b9ade8641defcb32372f1c126e398ef7a5a2dce0a8a7f68bb74560f8f71837c2c2ebbcbf7fffb42ae1896f13f7c7479a0b46a28b6f55540f89444f63de0378e3d121be09e06cc9ded1c20e65876d36aa0c65e9645644786b620e2dd2ad648ddfcbf4a7e5b1a3a4ecfe7f64667a3f0b7e2f4418588ed35a2458cffeb39b93d26f18d2ab13bdce6aee58e7b99359ec2dfd95a9c16dc00d6ef18b7933a6f8dc65ccb55667138776f7dea101070dc8796e3774df84f40ae0c8229d0d6069e5c8f39a7c299677a09d367fc7b05e3bc380ee652cdc72595f74c7b1043d0e1ffbab734648c838dfb0527d971b602bc216c9619ef0abf5ac974a1ed57f4050aa510dd9c74f508277b39d7973bb2dfccc5eeb0618db8cd74046ff337f0a7bf2c8e03e10f642c1886798d71806ab1e888d9e5ee87d0838c5655cb21c6cb83313b5a631175dff4963772cce9108188b34ac87c81c41e662ee4dd2dd7b2bc707961b1e646c4047669dcb6584f0d8d770daf5d7e7deb2e388ab20e2573d171a88108e79d820e98f26c0b84aa8b2f4aa4968dbb818ea32293237c50ba75ee485f4c22adf2f741400bdf8d6a9cc7df7ecae576221665d7358448818bb4ae4562849e949e17ac16e0be16688e156b5cf15e098c627c0056a9"

-- | The root the proof above computes for this message id. Used as the
-- messageId layout's signed checkpoint root so the digest tail — and therefore
-- 'validSignature' — is identical across both metadata layouts.
merkleRootForMessage :: B.ByteString
merkleRootForMessage = branchRoot hyperlaneMessageIdBytes merkleProof 0

merkleMetadata :: Text
merkleMetadata = mkMerkleMetadata [validSignature]

mkMerkleMetadata :: [B.ByteString] -> Text
mkMerkleMetadata sigs = encodeB64UrlNoPaddingText $ runPutS
    $ putMerkleRootMultisigIsmMetadata MerkleRootMultisigIsmMetadata
        { mrmimOriginMerkleTreeAddress = originMerkleTreeAddress
        , mrmimMessageIdIndex = 0
        , mrmimSignedCheckpointMessageId = hyperlaneMessageIdBytes
        , mrmimMerkleProof = merkleProof
        , mrmimSignedCheckpointIndex = 0
        , mrmimSignatures = sigs
        }

messageIdMetadata :: Text
messageIdMetadata = mkMessageIdMetadata 1

-- | 68 + 65*16 = 1108 bytes, which also satisfies the merkle reader's 1096-byte
-- minimum, so the merkle branch wins. See "ambiguous metadata" above.
ambiguousMetadata :: Text
ambiguousMetadata = mkMessageIdMetadata 16

mkMessageIdMetadata :: Int -> Text
mkMessageIdMetadata sigCount =
    mkMessageIdMetadataOf (replicate sigCount validSignature)

mkMessageIdMetadataOf :: [B.ByteString] -> Text
mkMessageIdMetadataOf sigs = encodeB64UrlNoPaddingText $ runPutS
    $ putMessageIdMultisigIsmMetadata MessageIdMultisigIsmMetadata
        { mmimOriginMerkleTreeAddress = originMerkleTreeAddress
        , mmimSignedCheckpointRoot = merkleRootForMessage
        , mmimSignedCheckpointIndex = 0
        , mmimSignatures = sigs
        }

b64 :: Text -> B.ByteString
b64 = either (error . show) id . decodeB64UrlNoPaddingText

-- -------------------------------------------------------------------------- --
-- Generated hyperlane vectors (phase 2)

-- | The digest both metadata layouts put this message's signatures over.
--
-- Mirrors @After225.hs@; the plugin accepting the signatures below is the proof
-- that the mirror is faithful. Identical for the two layouts here because the
-- messageId layout's signed checkpoint root is 'merkleRootForMessage' — the
-- root the merkle proof computes — so both readers hand the same three fields
-- to the digest.
--
-- Note @padLeft@ on the merkle-tree address. Both metadata putters pad that
-- field to 32 bytes and both getters read 32, so the value the plugin folds
-- into @domainHash@ is the padded one, never the 20-byte address that was
-- written. Passing the unpadded address here produces a digest that differs
-- from the plugin's, a signature that recovers cleanly to the wrong address,
-- and a bare @\"Verification failed\"@ with nothing pointing at the cause.
generatedDigest :: B.ByteString
generatedDigest = hyperlaneSignedDigest
    31337
    (padLeft originMerkleTreeAddress)
    merkleRootForMessage
    0
    hyperlaneMessageIdBytes

-- | Signatures over 'generatedDigest', one per test validator, in validator
-- order.
generatedSignatures :: [B.ByteString]
generatedSignatures =
    [ signHyperlaneDigest tv generatedDigest | tv <- testValidators ]

generatedSigners :: [Text]
generatedSigners = tvAddress <$> testValidators

-- -------------------------------------------------------------------------- --
-- Cross-plugin

crossPluginTests :: TestTree
crossPluginTests = testGroup "cross-plugin"
    [ testCase "unknown verifier name" $
        expectErrorAtZero "verifier does not exist: not_a_verifier"
            [mkVerifier "not_a_verifier" (PString "x") []]

    , testCase "two plugins in one transaction share one gas budget" $
        -- Pins the gasRef threading in runVerifierPlugins: the charges add.
        expectCharge (Gas 750)
            [ mkVerifier "allow" (allowProofOf capG) [capG]
            , mkVerifier "signed_list" simpleProof simpleCaps
            ]

    , testCase "one failing plugin fails the whole set" $
        expectError budget "granted capability is not the one in the proof"
            [ mkVerifier "allow" (allowProofOf capG) [capK [PString "sender00"]]
            , mkVerifier "signed_list" simpleProof simpleCaps
            ]
    ]
