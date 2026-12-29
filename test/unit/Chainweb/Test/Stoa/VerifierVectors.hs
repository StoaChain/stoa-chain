{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.VerifierVectors
-- Copyright: Copyright © 2026 Stoa
-- License: MIT
--
-- Phase 2 of the B-5 verifier corpus: the vector generator.
--
-- Phase 1 ('Chainweb.Test.Stoa.VerifierGas') covers everything reachable from
-- the signature vectors already frozen in the tree. A handful of cases are not
-- reachable that way, because they need /more than one/ valid signature over
-- one digest, from distinct keys, in validator order — notably the
-- @hyperlane_v3_message@ threshold-2 and threshold-3 __successes__, and the
-- "extra signatures beyond the threshold" case. With one inherited signature
-- those are unwritable; with a key they are three lines each.
--
-- == What this module is, and is not
--
-- It is a /test-vector/ generator. The keys below are fixed, synthetic and
-- published in this file: they exist so that a test can produce a signature a
-- plugin will accept. They are not secrets, they protect nothing, and nothing
-- outside this test suite should ever reference them.
--
-- It deliberately does __not__ reimplement any digest. The hyperlane digest
-- below is constructed to mirror @After225.hs@'s, and the proof that the mirror
-- is faithful is that the plugin accepts the result — if the construction
-- drifts, every generated success case fails with "Verification failed" rather
-- than silently agreeing with a wrong reimplementation.
--
-- == Determinism
--
-- Signatures are produced with RFC-6979-style deterministic nonces
-- ('deterministicNonce'), so a given (key, digest) always yields the same
-- bytes. Vectors are therefore stable across runs and across machines, and no
-- test needs a random seed. 'signExtendedDigestWith' also normalises to low-@s@
-- and reports the recovery parity of the normalised signature, which is exactly
-- what Ethereum's @v@ byte needs.
--
-- Design and case catalogue:
-- @docs/stoa/_private/pact6-planning/B5-verifier-corpus-and-predeploy-matrix.md@
-- (§6.3a lists what needed this module).
--
module Chainweb.Test.Stoa.VerifierVectors
( -- * Test keys
  TestValidator(..)
, mkTestValidator
, testValidators
  -- * hyperlane_v3_message
, hyperlaneSignedDigest
, signHyperlaneDigest
, unrecoverableSignature
  -- * signed_list
, slTestPrivateKey
, slTestPubKey
, signSignedListDigest
, independentPreimageDigest
, independentLegacyPreimageDigest
) where

-- Resolves to the `ram` package, which is this suite's declared provider.
-- Do NOT add `memory` to build-depends to "fix" this import: both packages
-- expose Data.ByteArray, and declaring both makes the module name ambiguous and
-- breaks the build. (Outside cabal — e.g. a standalone ghc invocation against
-- the .ghc.environment file, as docs/pact6/vector-gen does — both are exposed
-- regardless and `-hide-package` does not help; there the fix is
-- PackageImports with `import "ram" Data.ByteArray`. Inside the suite the
-- dependency list already disambiguates, so the plain import is correct here.)
import Data.ByteArray (convert)
import Data.ByteString qualified as B
import Data.ByteString.Base16 qualified as B16
import Data.Decimal (Decimal, DecimalRaw(..), normalizeDecimal)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Word (Word32, Word8)

import Crypto.Hash (SHA3_256(..), hashWith)
import Crypto.Hash qualified as Hash
import Crypto.Number.Serialize (i2ospOf_)
import Crypto.PubKey.ECC.ECDSA
    (ExtendedSignature(ExtendedSignature), PrivateKey(..), Signature(..),
     deterministicNonce, signDigestWith, signExtendedDigestWith)
import Crypto.PubKey.ECC.Generate (generateQ)
import Crypto.PubKey.ECC.Types
    (Curve, CurveName(SEC_p256k1), Point(..), getCurveByName)

import Chainweb.Utils.Serialization
    (putRawByteString, putWord32be, putWord64be, runPutS)
import Chainweb.VerifierPlugin.Hyperlane.Utils
    (encodeHex, ethereumHeader, keccak256ByteString)

import Pact.Core.Literal (Literal(..))
import Pact.Core.PactValue (PactValue(..))

-- -------------------------------------------------------------------------- --
-- Keys

secp256k1 :: Curve
secp256k1 = getCurveByName SEC_p256k1

-- | A signing key together with the Ethereum address that
-- 'Chainweb.VerifierPlugin.Hyperlane.Utils.recoverAddress' will recover from
-- its signatures, rendered the way the plugin compares it (@encodeHex@:
-- @\"0x\"@ followed by lowercase hex).
data TestValidator = TestValidator
    { tvPrivate :: !PrivateKey
    , tvAddress :: !Text
    }

mkTestValidator :: Integer -> TestValidator
mkTestValidator d = TestValidator
    { tvPrivate = PrivateKey secp256k1 d
    , tvAddress = encodeHex (addressOf d)
    }

-- | Three fixed test keys.
--
-- Order matters to every caller: @hyperlane_v3_message@ requires the signature
-- list and the validator list to agree, and walks the validator vector with
-- @elemIndex@ followed by @drop (i + 1)@, so signatures must appear in
-- strictly increasing validator position. Sign in this order and declare the
-- capability's signers in this order and that holds by construction.
--
-- The values are deliberately recognisable as synthetic — @0xb5@ for Lane B-5,
-- then an index. Any value in @[1, n)@ would do.
testValidators :: [TestValidator]
testValidators = mkTestValidator <$>
    [ 0xb50001
    , 0xb50002
    , 0xb50003
    ]

-- | The rightmost 20 bytes of the keccak-256 hash of the uncompressed public
-- key with its @0x04@ prefix dropped — i.e. exactly what
-- @Hyperlane.Utils.getAddress@ computes, reached from the private side.
addressOf :: Integer -> B.ByteString
addressOf d = case generateQ secp256k1 d of
    Point x y -> B.takeEnd 20 $ keccak256ByteString (i2ospOf_ 32 x <> i2ospOf_ 32 y)
    PointO -> error "VerifierVectors: degenerate test key (private key is 0 mod n)"

-- -------------------------------------------------------------------------- --
-- hyperlane_v3_message

-- | The 32 digest bytes @After225.hs@ signs over, mirrored from
-- @After225.hs:186-200@.
--
-- Both metadata layouts feed the same three-field tail — a 32-byte root, a
-- big-endian @uint32@ index, and a 32-byte message id — so one function serves
-- both, and a single signature can satisfy either layout whenever those three
-- fields agree. (Phase 1 relies on that already; it is why one inherited
-- signature covers both readers there.)
--
-- @
--   domainHash = keccak256(originDomain ‖ merkleTreeAddress ‖ "HYPERLANE")
--   digest     = keccak256(ethereumHeader ‖ keccak256(domainHash ‖ tail))
-- @
hyperlaneSignedDigest
    :: Word32
        -- ^ origin domain
    -> B.ByteString
        -- ^ origin merkle-tree address
    -> B.ByteString
        -- ^ signed checkpoint root (32 bytes)
    -> Word32
        -- ^ signed checkpoint index
    -> B.ByteString
        -- ^ message id (32 bytes)
    -> B.ByteString
hyperlaneSignedDigest originDomain merkleTreeAddress root index messageId =
    keccak256ByteString $ runPutS $ do
        putRawByteString ethereumHeader
        putRawByteString $ keccak256ByteString $ runPutS $ do
            putRawByteString domainHash
            putRawByteString root
            putWord32be index
            putRawByteString messageId
  where
    domainHash = keccak256ByteString $ runPutS $ do
        putWord32be originDomain
        putRawByteString merkleTreeAddress
        putRawByteString "HYPERLANE"

-- | A 65-byte @(r, s, v)@ signature over a 32-byte digest, in the layout
-- @recoverAddress@ expects.
--
-- @v@ is Ethereum's pre-EIP-155 recovery byte: 27, plus 1 when the @R@ point
-- has odd @y@, plus 2 in the (negligible) case where @R.x@ overflowed the
-- curve order. That is the inverse of @Crypto.Secp256k1.ecdsaV@'s table, which
-- maps @\"\\27\"@ through @\"\\30\"@ onto @EcdsaV isOddY isSecond@.
signHyperlaneDigest :: TestValidator -> B.ByteString -> B.ByteString
signHyperlaneDigest tv digestBytes =
    case Hash.digestFromByteString digestBytes :: Maybe (Hash.Digest Hash.Keccak_256) of
        Nothing -> error "VerifierVectors: hyperlane digest must be 32 bytes"
        Just d ->
            let key = tvPrivate tv
                ExtendedSignature xIndex yOdd sig =
                    deterministicNonce Hash.SHA256 key d $ \k ->
                        signExtendedDigestWith k key d
            in B.concat
                [ i2ospOf_ 32 (sign_r sig)
                , i2ospOf_ 32 (sign_s sig)
                , B.singleton (27 + boolByte yOdd + 2 * boolByte (xIndex /= 0))
                ]
  where
    boolByte b = if b then 1 else 0

-- | A well-formed 65-byte signature from which no public key can be recovered.
--
-- @recoverAddress@ returns @Nothing@ rather than an arbitrary address when the
-- claimed @R.x@ is not the x-coordinate of any curve point. Here @r = 5@, and
-- @5³ + 7 = 132@ is a quadratic non-residue modulo the secp256k1 prime, so no
-- @y@ exists and recovery fails. (Verified: 5 is the smallest such positive
-- integer; 7, 9 and 10 are the next three.)
--
-- This is the only way to reach @\"Failed to recover an address: incorrect
-- signature\"@. Every other malformed signature either fails the length check
-- or recovers into some arbitrary address, which the plugin then reports as
-- @\"Verification failed\"@ instead — a different branch, and the two were
-- previously indistinguishable in the corpus.
unrecoverableSignature :: B.ByteString
unrecoverableSignature = B.concat
    [ i2ospOf_ 32 5
    , i2ospOf_ 32 1
    , B.singleton 27
    ]

-- -------------------------------------------------------------------------- --
-- signed_list

-- | The @signed_list@ fixture signing key, published in
-- @Chainweb.Test.Pact5.SignedListPluginTests@ and used by
-- @docs/pact6/vector-gen@.
--
-- Deliberately the same key: one published test key for the whole corpus is
-- better than two, and a vector generated here therefore interoperates with the
-- fixtures in that suite.
--
-- Until @1742d19bb@ there was no private key anywhere in the tree, only an
-- inherited public key and signature. That absence shaped real decisions — it is
-- why the forced-trailing-zero variant of the scale fix was rejected, and why
-- phase 1 could pin collisions cheaply but could not write a single
-- multi-signature success. It is gone.
slTestPrivateKey :: Integer
slTestPrivateKey =
    0x5704c0d6e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c

-- | The compressed public key, in the bare lowercase hex the plugin's
-- @parsePubKey@ expects (no @0x@ prefix).
--
-- Derived from 'slTestPrivateKey' rather than copied, and a test asserts it
-- equals the value published in @SignedListPluginTests@ — so this is also a
-- cross-check of that constant against an independent derivation.
slTestPubKey :: Text
slTestPubKey = compressedPubKeyHex slTestPrivateKey

compressedPubKeyHex :: Integer -> Text
compressedPubKeyHex d = case generateQ secp256k1 d of
    Point x y -> hexOf (B.singleton (if even y then 0x02 else 0x03) <> i2ospOf_ 32 x)
    PointO -> error "VerifierVectors: degenerate test key"

-- | A 64-byte @r ‖ s@ signature over a SHA3-256 digest, hex-encoded — what
-- @signed_list@'s @parseSignature@ expects.
--
-- @verifyDigest@ places no constraint on @s@, so the low-@s@ normalisation
-- 'signExtendedDigestWith' performs is harmless here; 'signDigestWith' is used
-- because no recovery byte is needed.
signSignedListDigest :: B.ByteString -> Text
signSignedListDigest digestBytes =
    case Hash.digestFromByteString digestBytes :: Maybe (Hash.Digest SHA3_256) of
        Nothing -> error "VerifierVectors: signed_list digest must be 32 bytes"
        Just d ->
            let key = PrivateKey secp256k1 slTestPrivateKey
                sig = deterministicNonce Hash.SHA256 key d $ \k ->
                        signDigestWith k key d
            in hexOf (i2ospOf_ 32 (sign_r sig) <> i2ospOf_ 32 (sign_s sig))

hexOf :: B.ByteString -> Text
hexOf = TE.decodeUtf8 . B16.encode

-- -------------------------------------------------------------------------- --
-- The independent oracle

-- | A second, independent implementation of @signed_list@'s hash preimage.
--
-- __Why this exists.__ Every regenerated vector in the corpus is produced by
-- signing what @hashListPreimage@ reports. That pins the implementation but
-- cannot validate it: a regeneration done that way agrees with the plugin even
-- when the plugin is wrong, so "regenerated correctly" and "regenerated wrongly
-- but consistently" are indistinguishable. Lane A hit the same problem in
-- @docs/pact6/vector-gen@ and solved it for one point in time, by reimplementing
-- the /old, untagged/ fold and checking it still reproduced upstream's committed
-- @faf3fd67..825d@. That check validated the structure walk against the only
-- surviving upstream artefact — but it cannot be re-run against any future
-- change, because it is anchored to a preimage that no longer exists.
--
-- This is the standing version of that idea: the current format, implemented a
-- second time, from its written specification rather than from
-- @SignedList.hs@ — @tag ‖ length (8 bytes, big-endian) ‖ payload@, with
-- @0x01@ for a string, @0x02@ for a decimal rendered as
-- @show (normalizeDecimal d)@, and @0x03@ shared by a @0x@ node and a nested
-- list's digest. A test asserts the two agree on every corpus vector, so a
-- future change to the fold has to be made in both places or the corpus fails.
--
-- It deliberately does not reuse @parseHashList@: the walk is part of what is
-- being checked. The top-level @PObject@ form is rejected rather than
-- implemented, matching the plugin's reachable behaviour (see H10).
--
-- == DO NOT DELETE THIS AS REDUNDANT
--
-- Every success-path @signed_list@ vector in the corpus is signed over what
-- @hashListPreimage@ reports, at test time. That is circular on its own: those
-- vectors cannot detect a change in the very thing they are derived from, so
-- /by themselves/ they only exercise the end-to-end plumbing. The arrangement
-- is sound only because this function pins the preimage independently — the
-- division of labour is that the oracle holds the format and the derived
-- vectors hold the plumbing.
--
-- The failure mode that makes this worth shouting about: weakening or deleting
-- this function does not fail a test. It silently makes every success-path
-- vector vacuous, and the suite stays green. If the agreement test below ever
-- looks like duplicated effort, read this paragraph again.
-- (Raised by Lane A, who was right that the coupling is load-bearing and
-- otherwise invisible.)
independentPreimageDigest :: PactValue -> Either Text B.ByteString
independentPreimageDigest = \case
    PList nodes -> sha3 . B.concat <$> traverse chunkOf (V.toList nodes)
    _ -> Left "independent oracle: top level must be a list"
  where
    chunkOf :: PactValue -> Either Text B.ByteString
    chunkOf = \case
        PLiteral (LString t) -> Right $ tagged 0x01 (TE.encodeUtf8 t)
        PLiteral (LDecimal d) ->
            Right $ tagged 0x02 (TE.encodeUtf8 (T.pack (show (normalizeDecimal d))))
        PObject om -> case M.toList om of
            [(k, PLiteral (LString hexTxt))]
                | k == "0x" -> tagged 0x03 <$> unhex hexTxt
            _ -> Left "independent oracle: malformed binary object"
        PList ns ->
            tagged 0x03 . sha3 . B.concat <$> traverse chunkOf (V.toList ns)
        _ -> Left "independent oracle: unhashable part"

    tagged :: Word8 -> B.ByteString -> B.ByteString
    tagged tag payload = runPutS $ do
        putRawByteString (B.singleton tag)
        putWord64be (fromIntegral (B.length payload))
        putRawByteString payload

    unhex :: Text -> Either Text B.ByteString
    unhex t = case B16.decode (TE.encodeUtf8 t) of
        Right bs -> Right bs
        Left _ -> Left ("independent oracle: malformed hex: " <> t)

    sha3 :: B.ByteString -> B.ByteString
    sha3 = convert . hashWith SHA3_256

-- | The same independent check for the preimage of v3.2.1-stoa.4, which the
-- legacy pipeline keeps below 'StoaAuditFix'
-- ("Chainweb.VerifierPlugin.Legacy.SignedList").
--
-- Implemented from the written description of that fold, not from the plugin:
-- the parts are concatenated with no tag and no length; a string contributes
-- its UTF-8 bytes, a @0x@ node its decoded bytes, a nested list the SHA3-256 of
-- its own concatenation; a decimal contributes 'show' of the value the plugin
-- received. Below the fork the plugin receives a decimal through the Pact 5 to
-- Pact 4 JSON round trip, which normalises it exactly when its mantissa is a
-- safe JavaScript integer (Pact 5 then encodes it as a bare JSON number, which
-- Pact 4 reads back at minimal scale) and keeps its scale otherwise (it travels
-- as @{"decimal": "..."}@). The input is the value as Pact 5 decoded it from the
-- transaction.
independentLegacyPreimageDigest :: PactValue -> Either Text B.ByteString
independentLegacyPreimageDigest = \case
    PList nodes -> sha3 . B.concat <$> traverse chunkOf (V.toList nodes)
    _ -> Left "independent legacy oracle: top level must be a list"
  where
    chunkOf :: PactValue -> Either Text B.ByteString
    chunkOf = \case
        PLiteral (LString t) -> Right (TE.encodeUtf8 t)
        PLiteral (LDecimal d) -> Right (TE.encodeUtf8 (T.pack (show (roundTripped d))))
        PObject om -> case M.toList om of
            [(k, PLiteral (LString hexTxt))]
                | k == "0x" -> unhex hexTxt
            _ -> Left "independent legacy oracle: malformed binary object"
        PList ns -> sha3 . B.concat <$> traverse chunkOf (V.toList ns)
        _ -> Left "independent legacy oracle: unhashable part"

    roundTripped :: Decimal -> Decimal
    roundTripped d@(Decimal _ mantissa)
        | abs mantissa <= 9007199254740991 = normalizeDecimal d
        | otherwise = d

    unhex :: Text -> Either Text B.ByteString
    unhex t = case B16.decode (TE.encodeUtf8 t) of
        Right bs -> Right bs
        Left _ -> Left ("independent legacy oracle: malformed hex: " <> t)

    sha3 :: B.ByteString -> B.ByteString
    sha3 = convert . hashWith SHA3_256
