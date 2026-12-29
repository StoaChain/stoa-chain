{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Pact4Reference.Wire
-- License: MIT
-- Stability: experimental
--
-- The request side of the Pact REST command surface against Pact 4.
--
-- "Chainweb.Pact.RestAPI.Command" vendors Pact 4's command envelope, hash,
-- request key and @\/send@ batch; the @\/spv@ and @\/spv2@ requests
-- ("Chainweb.Pact.Types", "Chainweb.Pact.RestAPI.SPV") are built on them.
-- Clients depend on what these types accept, on the error texts of what they
-- reject, and on the bytes the server derives from them, so all of that has
-- to stay what Pact 4 did. This test replays the Pact 4 reference file
-- @test/golden/pact4-reference/wire.jsonl@ (format: see
-- "Chainweb.Test.Pact4Reference.Render") against them: every input must give
-- exactly the outcome Pact 4 gave.
--
-- The success response of @\/send@ is Pact 5's 'P5.RequestKeys'; its records
-- check that it encodes request keys of any length as Pact 4 did.
--
module Chainweb.Test.Pact4Reference.Wire
( tests
) where

import Control.Monad

import qualified Data.Aeson as A
import qualified Data.Aeson.Types as A
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Short as SB
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as M
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T

import qualified Pact.JSON.Encode as J

import qualified Pact.Core.ChainData as P5 (ChainId(..))
import qualified Pact.Core.Command.Types as P5
import qualified Pact.Core.Hash as P5

import Test.Tasty
import Test.Tasty.HUnit

import qualified Chainweb.Pact.RestAPI.Command as W
import Chainweb.Pact.RestAPI.SPV (Spv2Request(..), SpvSubjectIdentifier(..))
import Chainweb.Pact.Types (SpvRequest(..))

import Chainweb.Test.Pact4Reference.Render

-- -------------------------------------------------------------------------- --

referenceFile :: FilePath
referenceFile = "test/golden/pact4-reference/wire.jsonl"

tests :: TestTree
tests = withResource (readReferenceFile referenceFile) (\_ -> return ()) $ \ref ->
    testGroup "Pact 4 reference: REST command wire format"
        [ testCase "the reference file is complete" $ ref >>= checkHeader
        , testCase "/send bodies" $ ref >>= checkKind "send" (byteInput sendOut)
        , testCase "/local bodies" $ ref >>= checkKind "local" (byteInput localOut)
        , testCase "/spv bodies" $ ref >>= checkKind "spv" (byteInput spvOut)
        , testCase "/spv2 bodies" $ ref >>= checkKind "spv2" (byteInput spv2Out)
        , testCase "hashes" $ ref >>= checkKind "hash" (textInput hashOut)
        , testCase "request keys" $ ref >>= checkKind "rk" (textInput rkOut)
        , testCase "/send success responses" $ ref >>= checkKind "rks" keysInput
        ]

-- -------------------------------------------------------------------------- --
-- The vendored side: the same facts as the Pact 4 side recorded, derived the
-- way the server derives them.

hashFactsW :: W.Hash -> HashFacts
hashFactsW h = HashFacts (show h) (W.hashToText h) (SB.length (W.unHash h)) (J.encode h)

rkFactsW :: W.RequestKey -> HashFacts
rkFactsW rk@(W.RequestKey h) = HashFacts (show rk) (W.hashToText h) (SB.length (W.unHash h)) (J.encode rk)

cmdFactsW :: W.Command Text -> CmdFacts
cmdFactsW c = CmdFacts
    { cfEncoding = J.encode c
    , cfHash = hashFactsW (W._cmdHash c)
    , cfRequestKey = J.encode (W.toPact5RequestKey (W.cmdToRequestKey c))
    , cfPayload = W._cmdPayload c
    , cfVerify = void (P5.verifyHash (W.toPact5Hash (W._cmdHash c)) (T.encodeUtf8 (W._cmdPayload c)))
    , cfCarrier = show . (() <$) <$> A.eitherDecode @(P5.Command Text) (J.encode c)
    , cfShow = show c
    }

sendOut :: BL.ByteString -> A.Value
sendOut bs = outcome $ do
    b <- A.eitherDecode @W.SubmitBatch bs
    return $ sendFactsV
        (J.encode b)
        (J.encode (P5.RequestKeys (fmap (W.toPact5RequestKey . W.cmdToRequestKey) (W._sbCmds b))))
        (map cmdFactsW (NE.toList (W._sbCmds b)))

localOut :: BL.ByteString -> A.Value
localOut bs = outcome $ cmdFactsV . cmdFactsW <$> A.eitherDecode @(W.Command Text) bs

spvOut :: BL.ByteString -> A.Value
spvOut bs = outcome $ do
    r <- A.eitherDecode @SpvRequest bs
    return $ spvFactsV
        (J.encode r)
        (rkFactsW (_spvRequestKey r))
        (show (W.unRequestKey (_spvRequestKey r)))
        (P5._chainId (_spvTargetChainId r))

spv2Out :: BL.ByteString -> A.Value
spv2Out bs = outcome $ do
    r <- A.eitherDecode @Spv2Request bs
    return $ spv2FactsV (show r) (A.encode r) (rkFactsW (_spvSubjectIdReqKey (_spv2ReqSubjectIdentifier r)))

hashOut :: Text -> A.Value
hashOut t = outcome $ hashFactsV . hashFactsW <$> A.parseEither (A.parseJSON @W.Hash) (A.String t)

rkOut :: Text -> A.Value
rkOut t = outcome $ hashFactsV . rkFactsW <$> A.parseEither (A.parseJSON @W.RequestKey) (A.String t)

-- -------------------------------------------------------------------------- --
-- Checks

byteInput :: (BL.ByteString -> A.Value) -> Record -> Either String A.Value
byteInput f r = f <$> recordBytes r

textInput :: (Text -> A.Value) -> Record -> Either String A.Value
textInput f r = case recordInput r of
    A.String t -> Right (f t)
    _ -> Left "the input is not a string"

keysInput :: Record -> Either String A.Value
keysInput r = do
    hexes <- A.parseEither (A.parseJSON @[Text]) (recordInput r)
    keys <- mapM (fromHex . T.encodeUtf8) hexes
    case keys of
        [] -> Left "no request keys"
        k : ks -> Right $ requestKeysV $ J.encode $ P5.RequestKeys $
            fmap (P5.RequestKey . P5.Hash . SB.toShort) (k :| ks)

-- | Every record of a kind must reproduce the recorded outcome.
--
checkKind :: Text -> (Record -> Either String A.Value) -> (Record, [Record]) -> Assertion
checkKind kind f (_, rs) = do
    let mine = filter ((== kind) . recordKind) rs
        bad = [ (r, v) | r <- mine, let v = f r, v /= Right (recordOut r) ]
    assertBool ("no " <> T.unpack kind <> " records") (not (null mine))
    unless (null bad) $ assertFailure $
        show (length bad) <> " of " <> show (length mine) <> " " <> T.unpack kind
        <> " records differ from Pact 4, for example:\n"
        <> unlines (map describe (take 3 bad))
  where
    describe (r, v) = unlines
        [ "  input:    " <> cut (show (either (const (A.encode (recordInput r))) id (recordBytes r)))
        , "  pact 4:   " <> cut (show (A.encode (recordOut r)))
        , "  vendored: " <> cut (either id (show . A.encode) v)
        ]
    cut s = if length s > 700 then take 700 s <> "..." else s

-- | The header's counts must be the file's, every kind must be there, and
-- the decoded kinds must have both accepted and rejected inputs, so that
-- neither half of a check can pass vacuously.
--
checkHeader :: (Record, [Record]) -> Assertion
checkHeader (h, rs) = do
    counts <- either (assertFailure . ("header counts: " <>)) return $
        A.parseEither (A.withObject "header" (A..: "counts")) (recordValue h)
    let actual = M.fromListWith (+) [ (recordKind r, 1 :: Int) | r <- rs ]
    assertEqual "record counts" counts actual
    forM_ ["send", "local", "spv", "spv2", "hash", "rk", "rks"] $ \k ->
        assertBool ("no " <> T.unpack k <> " records") (M.member k actual)
    forM_ ["send", "local", "spv", "spv2", "hash", "rk"] $ \k -> do
        let outs = [ okOrErr (recordOut r) | r <- rs, recordKind r == k ]
        assertBool (T.unpack k <> ": no accepted input") (Just True `elem` outs)
        assertBool (T.unpack k <> ": no rejected input") (Just False `elem` outs)
