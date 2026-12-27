-- Regenerate the signed_list signature vectors after the H9 domain-separation
-- change.
--
-- Two things make this trustworthy rather than merely convenient:
--
--  1. The new digests come from `hashListPreimage`, i.e. from the plugin's own
--     fold through the real library. A vector cannot drift from the
--     implementation it is supposed to pin.
--  2. Before emitting anything it reproduces the OLD, untagged digest of the
--     nested proof's inner list and checks it against the committed constant
--     faf3fd67...825d. That constant was produced by upstream's implementation,
--     so matching it proves this program walks the structure the same way
--     upstream's did -- which is the only evidence available that the new
--     vectors are right, now that the upstream signature can no longer verify.
--
-- The private key is FIXED and published here deliberately. The absence of a
-- signing key in the repo is what made the old vectors unregenerable and forced
-- several design choices; a documented test key removes that constraint for
-- good. It signs nothing but test fixtures.

{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE LambdaCase #-}

module Main (main) where

import Control.Monad (forM_, unless)
import Data.Bits (testBit)
import qualified Data.Aeson as Aeson
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import qualified "base16-bytestring" Data.ByteString.Base16 as B16
import qualified Data.Map.Strict as M
import qualified Data.Text as T
import qualified Data.Text.Encoding as T
import qualified Data.Vector as V

import Crypto.Hash (hashWith, SHA3_256(..))
import qualified Crypto.Hash as Hash
import "ram" Data.ByteArray (convert)
import Crypto.Number.Serialize (os2ip, i2ospOf_)
import Crypto.PubKey.ECC.ECDSA (PrivateKey(..), Signature(..), signDigestWith)
import Crypto.PubKey.ECC.Generate (generateQ)
import Crypto.PubKey.ECC.Types
    (Curve, CurveName(SEC_p256k1), getCurveByName, Point(..), common_curve, ecc_n)

import "pact-tng" Pact.Core.PactValue
import "pact-tng" Pact.Core.Literal (Literal(..))
import "pact-tng" Pact.Core.StableEncoding (StableEncoding(..))

import Chainweb.VerifierPlugin.SignedList (hashListPreimage)

-- -------------------------------------------------------------------------- --
-- The test key

-- | Test-only secp256k1 private key. Published on purpose; see the header.
testPrivKeyInt :: Integer
testPrivKeyInt = 0x5704c0d6e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c

curve :: Curve
curve = getCurveByName SEC_p256k1

curveN :: Integer
curveN = ecc_n (common_curve curve)

testPrivKey :: PrivateKey
testPrivKey = PrivateKey curve testPrivKeyInt

-- | Compressed SEC1 encoding, which is what the plugin's `parsePubKey` expects.
testPubKeyHex :: T.Text
testPubKeyHex = case generateQ curve testPrivKeyInt of
    Point x y -> T.decodeUtf8 $ B16.encode $ BS.cons prefix (i2ospOf_ 32 x)
      where prefix = if testBit y 0 then 0x03 else 0x02
    PointO -> error "point at infinity"

-- | Deterministic per-message nonce, so the vectors are reproducible. Distinct
-- per digest, because reusing one k across two messages leaks the key -- which
-- would not matter for a published test key, but is not a pattern to leave
-- lying around in a file others will copy.
nonceFor :: BS.ByteString -> Integer
nonceFor digest =
    1 + (os2ip (convert (hashWith SHA3_256 (digest <> "stoa-signed-list-test-nonce")) :: BS.ByteString)
         `mod` (curveN - 1))

signDigestBytes :: BS.ByteString -> T.Text
signDigestBytes digestBytes =
    case Hash.digestFromByteString digestBytes :: Maybe (Hash.Digest SHA3_256) of
        Nothing -> error "digest is not 32 bytes"
        Just d -> case signDigestWith (nonceFor digestBytes) testPrivKey d of
            Nothing -> error "signDigestWith failed"
            Just (Signature r s) ->
                T.decodeUtf8 $ B16.encode $ i2ospOf_ 32 r <> i2ospOf_ 32 s

-- -------------------------------------------------------------------------- --
-- The old, untagged fold -- reimplemented only to validate against the
-- committed upstream constant.

oldDigest :: PactValue -> BS.ByteString
oldDigest pv = convert (hashWith SHA3_256 (oldConcat pv))

oldConcat :: PactValue -> BS.ByteString
oldConcat (PList vec) = BS.concat (map oldChunk (V.toList vec))
oldConcat other = oldChunk other

oldChunk :: PactValue -> BS.ByteString
oldChunk = \case
    PLiteral (LString t) -> T.encodeUtf8 t
    PLiteral (LDecimal d) -> T.encodeUtf8 (T.pack (show d))
    PObject om -> case M.toList om of
        [("0x", PLiteral (LString hexStr))] -> decodeHexOrDie hexStr
        _ -> error "unexpected object"
    l@(PList _) -> oldDigest l
    _ -> error "unexpected pact value"

decodeHexOrDie :: T.Text -> BS.ByteString
decodeHexOrDie t = case B16.decode (T.encodeUtf8 t) of
    Right bs -> bs
    Left e -> error ("bad hex: " ++ e)

-- -------------------------------------------------------------------------- --
-- Fixtures

parts :: BS.ByteString -> PactValue
parts json = case Aeson.eitherDecodeStrict json of
    Right (StableEncoding pv) -> pv
    Left e -> error ("decode failed: " ++ e ++ " for " ++ BC.unpack json)

-- | The nested proof's inner list, whose digest is spliced in as the simple
-- proof's leading 0x node. This equivalence is what makes one signature cover
-- both fixtures.
innerListJson :: BS.ByteString
innerListJson =
    "[{\"0x\":\"16f56a399856b1a6243f5b9afb3e523ea73294be4c95ef0a0000000066d97261\"},\
    \\"issue\",\"finp2p\",\"citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3\",\"finId\",\
    \\"02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7\",1]"

-- | The committed constant, produced by upstream's implementation.
upstreamInnerDigest :: T.Text
upstreamInnerDigest = "faf3fd67e908cd840298a6f3523631716d4c8df06d69c9a32415f59eaa56825d"

trailing0x :: T.Text
trailing0x = "e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"

hex :: BS.ByteString -> T.Text
hex = T.decodeUtf8 . B16.encode

newDigestOf :: PactValue -> BS.ByteString
newDigestOf pv = case hashListPreimage pv of
    Right (d, _) -> d
    Left e -> error ("hashListPreimage failed: " ++ T.unpack e)

main :: IO ()
main = do
    -- (1) self-check against upstream's constant, under the OLD fold
    let oldInner = hex (oldDigest (parts innerListJson))
    putStrLn "== self-check: old untagged fold vs the committed upstream constant =="
    putStrLn ("  recomputed : " <> T.unpack oldInner)
    putStrLn ("  committed  : " <> T.unpack upstreamInnerDigest)
    unless (oldInner == upstreamInnerDigest) $
        error "SELF-CHECK FAILED -- this program does not walk the structure upstream's did"
    putStrLn "  MATCH -- the structure walk is faithful, so the new vectors below are trustworthy"
    putStrLn ""

    -- (2) the new inner digest, which becomes the simple proof's leading 0x node
    let newInner = newDigestOf (parts innerListJson)
    putStrLn "== new values =="
    putStrLn ("  inner-list digest (replaces faf3fd67..825d): " <> T.unpack (hex newInner))
    putStrLn ("  test pubkey (compressed)                   : " <> T.unpack testPubKeyHex)
    putStrLn ""

    -- (3) the two top-level proofs, which must still share one digest
    let simpleParts = PList (V.fromList
            [ obj0x (hex newInner), obj0x trailing0x ])
        nestedParts = PList (V.fromList
            [ parts innerListJson, obj0x trailing0x ])
        dSimple = newDigestOf simpleParts
        dNested = newDigestOf nestedParts
    putStrLn "== selective-disclosure equivalence (must hold, or the shared tag is wrong) =="
    putStrLn ("  simple proof digest: " <> T.unpack (hex dSimple))
    putStrLn ("  nested proof digest: " <> T.unpack (hex dNested))
    unless (dSimple == dNested) $
        error "EQUIVALENCE BROKEN -- a nested list no longer matches its precomputed digest"
    putStrLn "  EQUAL -- one signature still covers both fixtures"
    putStrLn ""

    putStrLn ("  signature: " <> T.unpack (signDigestBytes dSimple))
    putStrLn ""

    -- (4) collision checks: the three shapes H9 is meant to close
    putStrLn "== collisions closed =="
    forM_ collisionPairs $ \(label, a, b) -> do
        let da = newDigestOf (parts a)
            db = newDigestOf (parts b)
        putStrLn ("  " <> label <> ": " <> (if da == db then "STILL COLLIDES" else "distinct"))

collisionPairs :: [(String, BS.ByteString, BS.ByteString)]
collisionPairs =
    [ ("string \"1\" vs decimal 1    ", "[\"1\"]", "[1]")
    , ("[\"ab\",\"c\"] vs [\"a\",\"bc\"]", "[\"ab\",\"c\"]", "[\"a\",\"bc\"]")
    , ("32-byte string vs 0x node  "
      , "[\"\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\\u0001\"]"
      , "[{\"0x\":\"0101010101010101010101010101010101010101010101010101010101010101\"}]")
    ]

obj0x :: T.Text -> PactValue
obj0x h = PObject (M.fromList [("0x", PLiteral (LString h))])
