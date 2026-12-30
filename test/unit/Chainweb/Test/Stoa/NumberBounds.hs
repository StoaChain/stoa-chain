{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.NumberBounds
-- License: MIT
-- Stability: experimental
--
-- Tests for the work of building the numbers of a transaction
-- ("Chainweb.Pact.NumberBounds"): the work model on the shapes it prices, the
-- refusal of absurd work at every height before anything is built, the
-- admission of numbers in exponent notation only within the free allowance,
-- the work budget of a request, and, from the StoaAuditFix fork on, the gas
-- charge and the gas-limit rule.
--
module Chainweb.Test.Stoa.NumberBounds
( tests
) where

import Control.Exception (evaluate)
import Control.Lens ((^?!), at, _Just)
import Control.Monad (forM_)

import Data.Aeson qualified as Aeson
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft, isRight)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8, encodeUtf8)

import GHC.Clock (getMonotonicTime)

import Pact.Core.Command.Types qualified as Pact5
import Pact.Core.Gas qualified as Pact5

import Test.Tasty
import Test.Tasty.HUnit

import Chainweb.BlockHeight
import Chainweb.ChainId (ChainId, atChain, unsafeChainId)
import Chainweb.ForkState (ForkNumber(..))
import Chainweb.Pact.NumberBounds
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Pact5.TransactionExec (checkNumberRules, initialGasOf, numberGasOf)
import Chainweb.Utils (Codec(..), encodeB64UrlNoPaddingText)
import Chainweb.Version (Fork(..), ForkHeight(..), versionForks)
import Chainweb.Version.Stoa (stoa)

tests :: TestTree
tests = testGroup "Stoa number work"
    [ testGroup "the work model" modelTests
    , testGroup "absurd work, at every height" absurdTests
    , testGroup "exponent notation at admission" admissionTests
    , testGroup "the work of a request" requestTests
    , testGroup "from the StoaAuditFix fork on" forkTests
    , testGroup "the decoders" decoderTests
    , testGroup "size gas before the parse" sizeTests
    , testCase "the constants are the documented ones" $ do
        nsPerGas @?= 2500
        maxNumberWorkGas @?= 2_000_000
        numberGasAllowance @?= 1_000
    ]

-- -------------------------------------------------------------------------- --
-- Payloads

-- | A payload; the gas limit, the gas price, the data and the code are spliced
-- in as raw text.
payloadFull :: ByteString -> ByteString -> ByteString -> ByteString -> Text
payloadFull gl gp dat code = decodeUtf8 $ mconcat
    [ "{\"networkId\":\"stoa\",\"payload\":{\"exec\":{\"data\":", dat, ",\"code\":\"", code, "\"}},"
    , "\"signers\":[],\"meta\":{\"creationTime\":0,\"ttl\":600,\"gasLimit\":", gl, ","
    , "\"chainId\":\"0\",\"gasPrice\":", gp, ",\"sender\":\"sender00\"},\"nonce\":\"n\"}"
    ]

payloadWith :: ByteString -> ByteString -> ByteString -> Text
payloadWith gl = payloadFull gl "0.00000001"

payload :: ByteString -> Text
payload dat = payloadWith "1000" dat "(+ 1 2)"

-- | A payload whose verifier carries the proof string given (raw JSON text,
-- escaped as a JSON string).
verifierPayload :: ByteString -> Text
verifierPayload proof = decodeUtf8 $ mconcat
    [ "{\"networkId\":\"stoa\",\"payload\":{\"exec\":{\"data\":{},\"code\":\"(+ 1 2)\"}},\"signers\":[],"
    , "\"verifiers\":[{\"name\":\"allow\",\"proof\":", BL.toStrict (Aeson.encode (decodeUtf8 proof)), ",\"clist\":[]}],"
    , "\"meta\":{\"creationTime\":0,\"ttl\":600,\"gasLimit\":1000,\"chainId\":\"0\",\"gasPrice\":0.00000001,\"sender\":\"sender00\"},\"nonce\":\"n\"}"
    ]

-- | A continuation payload whose proof is the JSON text given, base64url.
contPayload :: ByteString -> Text
contPayload proofJson = decodeUtf8 $ mconcat
    [ "{\"networkId\":\"stoa\",\"payload\":{\"cont\":{\"pactId\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\",\"step\":1,\"rollback\":false,\"data\":{},\"proof\":\""
    , encodeUtf8 (encodeB64UrlNoPaddingText proofJson)
    , "\"}},\"signers\":[],\"meta\":{\"creationTime\":0,\"ttl\":600,\"gasLimit\":1000,\"chainId\":\"0\",\"gasPrice\":0.00000001,\"sender\":\"sender00\"},\"nonce\":\"n\"}"
    ]

-- | The transaction bytes of a command carrying the payload, as stored in a
-- block and as the mempool encodes it.
command :: Text -> ByteString
command p = BL.toStrict $ Aeson.encode $ Aeson.object
    [ "hash" Aeson..= ("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" :: Text)
    , "sigs" Aeson..= ([] :: [Aeson.Value])
    , "cmd" Aeson..= p
    ]

workGas :: Text -> Integer
workGas p = maybe (error "test payload is not JSON") numberWorkGas (payloadNumberWork (encodeUtf8 p))

admission :: Text -> Either String ()
admission = checkAdmissionNumbers . encodeUtf8

digits :: Int -> ByteString
digits n = B8.replicate n '7'

-- | A one followed by n zeros: the plain-digit form of 1eN.
power :: Int -> ByteString
power n = "1" <> B8.replicate n '0'

-- -------------------------------------------------------------------------- --
-- The model

modelTests :: [TestTree]
modelTests =
    [ testCase "plain integers and decimals cost almost nothing" $ do
        let p = payload "{\"a\":1000,\"b\":0.5,\"c\":108113.41565375672,\"d\":{\"decimal\":\"17092.055901655905000000000000\"},\"e\":{\"int\":\"10498586\"}}"
        assertBool ("work gas " <> show (workGas p)) (workGas p <= 20)
    , testCase "1e3 costs no more than 1000" $
        assertBool "work gas" (workGas (payload "{\"x\":1e3}") <= workGas (payload "{\"x\":1000}"))
    , testCase "an integer of 3000 digits is free, in data, as an int string and as a literal" $
        forM_ [ payload ("{\"x\":" <> digits 3000 <> "}")
              , payload ("{\"x\":{\"int\":\"" <> digits 3000 <> "\"}}")
              , payloadWith "1000" "{}" ("(+ 1 " <> digits 3000 <> ")")
              ] $ \p -> do
            assertBool ("work gas " <> show (workGas p)) (workGas p <= numberGasAllowance)
            checkAbsurdNumbers (encodeUtf8 p) @?= Right ()
            admission p @?= Right ()
    , testCase "a power is priced by the digits it describes" $
        assertBool "work gas" (workGas (payload "{\"x\":1e1000000}") >= 10_000)
    , testCase "plain strings are not priced, number strings are" $ do
        let plain = workGas (payload ("{\"x\":\"" <> digits 100000 <> "\"}"))
            asInt = workGas (payload ("{\"x\":{\"int\":\"" <> digits 100000 <> "\"}}"))
        assertBool ("plain string " <> show plain) (plain <= 10)
        assertBool ("int string " <> show asInt) (asInt >= 10_000)
    , testCase "the numbers of a continuation proof and of a verifier proof string count" $ do
        let cont = contPayload "{\"chain\":1e1000000,\"object\":\"AAAA\",\"subject\":{\"input\":\"AAAA\"},\"algorithm\":\"SHA512t_256\"}"
            verifier = verifierPayload "{\"name\":\"coin.GAS\",\"args\":[1e1000000]}"
        assertBool ("cont proof work gas " <> show (workGas cont)) (workGas cont >= 10_000)
        assertBool ("verifier proof work gas " <> show (workGas verifier)) (workGas verifier >= 10_000)
    ]

-- -------------------------------------------------------------------------- --
-- Absurd work

-- | Refused, and in less than a tenth of a second: nothing was built.
refusedFast :: String -> (i -> Either e a) -> i -> TestTree
refusedFast name dec bs = testCase name $ do
    t0 <- getMonotonicTime
    refused <- evaluate (isLeft (dec bs))
    t1 <- getMonotonicTime
    assertBool "expected a refusal" refused
    assertBool ("refusal took " <> show (t1 - t0) <> " s") (t1 - t0 < 0.1)

absurdTests :: [TestTree]
absurdTests =
    [ refusedFast "1e1000000000 in data" checkAbsurdNumbers (encodeUtf8 (payload "{\"x\":1e1000000000}"))
    , refusedFast "1e-1000000000 in data" checkAbsurdNumbers (encodeUtf8 (payload "{\"x\":1e-1000000000}"))
    , refusedFast "1e1000000000 as the gas limit" checkAbsurdNumbers (encodeUtf8 (payloadWith "1e1000000000" "{}" "(+ 1 2)"))
    , refusedFast "a decimal string of 300,000 digits" checkAbsurdNumbers (encodeUtf8 (payload ("{\"x\":{\"decimal\":\"" <> digits 300000 <> "\"}}")))
    , refusedFast "a gas price string of 300,000 digits" checkAbsurdNumbers (encodeUtf8 (payloadFull "1000" ("\"" <> digits 300000 <> "\"") "{}" "(+ 1 2)"))
    , testCase "a large but bounded power passes" $
        checkAbsurdNumbers (encodeUtf8 (payload "{\"x\":1e10000000}")) @?= Right ()
    , testCase "text that is not JSON passes, for the decoder to report" $ do
        checkAbsurdNumbers "{\"x\":" @?= Right ()
        checkAdmissionNumbers "{\"x\":" @?= Right ()
    ]

-- -------------------------------------------------------------------------- --
-- Exponent notation at admission

admissionTests :: [TestTree]
admissionTests =
    [ testCase "gas prices written as wallets write them are admitted" $
        forM_ ["1e-8", "1.1565e-8", "2.93707e-6", "1E-8"] $ \gp ->
            admission (payloadFull "1000" gp "{}" "(+ 1 2)") @?= Right ()
    , testCase "small numbers in exponent notation are admitted" $
        admission (payload "{\"a\":1e3,\"b\":12E5,\"c\":1.5e-7,\"d\":[1e10,2e+20]}") @?= Right ()
    , refusedFast "1e100000 is refused at admission" admission (payload "{\"x\":1e100000}")
    , refusedFast "an exponent of 20 digits is refused at admission" (codecDecode Pact5.rawCommandCodec) (command (payload "{\"x\":1e18446744073709551616}"))
    , testCase "its plain-digit form is admitted" $
        admission (payload ("{\"x\":" <> power 100000 <> "}")) @?= Right ()
    , refusedFast "many small powers that sum past the allowance are refused"
        admission (payload ("[" <> B8.intercalate "," (replicate 200 "1e10000") <> "]"))
    , refusedFast "an exponent in a verifier proof string is counted"
        admission (verifierPayload "{\"name\":\"coin.GAS\",\"args\":[1e100000]}")
    , refusedFast "an exponent in a continuation proof is counted"
        admission (contPayload "{\"chain\":1e100000,\"object\":\"AAAA\",\"subject\":{\"input\":\"AAAA\"},\"algorithm\":\"SHA512t_256\"}")
    , testCase "plain numbers carry no exponent work" $
        exponentNotationWork (encodeUtf8 (payload "{\"a\":1000,\"b\":0.5,\"c\":\"1e3\"}")) @?= mempty
    , testCase "exponent work is the work of those numbers alone" $
        assertBool "work" $ numberWorkGas (exponentNotationWork (encodeUtf8 (payload "{\"x\":1e100000}"))) >= 1_400
    ]

-- -------------------------------------------------------------------------- --
-- The work of a request

requestTests :: [TestTree]
requestTests =
    [ testCase "a request within the budget passes" $
        checkRequestNumbers (replicate 100 (NumberWork 1_000_000)) @?= Right ()
    , testCase "a request whose transactions sum past the budget is refused" $ do
        -- three transactions, each with a decimal string of 100,000 digits:
        -- each under the bound of a transaction, together over it
        let w = maybe (error "not JSON") id $ payloadNumberWork $ encodeUtf8 $
                payload ("{\"x\":{\"decimal\":\"" <> digits 100000 <> "\"}}")
        assertBool "one is within the bound" (numberWorkGas w <= maxNumberWorkGas)
        assertBool "three are refused" (isLeft (checkRequestNumbers [w, w, w]))
    , testCase "the work of an encoded command is that of its payload" $ do
        let p = payload ("{\"x\":" <> digits 3000 <> "}")
        commandNumberWork (command p) @?= payloadRequestWork (encodeUtf8 p)
    , testCase "anything else counts nothing" $ do
        commandNumberWork "not json" @?= mempty
        commandNumberWork "{\"cmd\":1}" @?= mempty
    ]

-- -------------------------------------------------------------------------- --
-- The fork

cid :: ChainId
cid = unsafeChainId 0

auditFixHeight :: BlockHeight
auditFixHeight = case stoa ^?! versionForks . at StoaAuditFix . _Just . atChain cid of
    ForkAtBlockHeight h -> h
    h -> error ("StoaAuditFix is not at a block height on stoa: " <> show h)

pact5Parse :: ByteString -> Either String Pact5.Transaction
pact5Parse bs = do
    cmd <- Aeson.eitherDecodeStrict' bs :: Either String (Pact5.Command Text)
    either (Left . show) Right (Pact5.parseCommand cmd)

tx :: Text -> Pact5.Transaction
tx p = either (\e -> error ("test transaction does not parse: " <> e)) id (pact5Parse (command p))

-- | Numbers of medium work: 60 powers of 1e100000, about 1,400 gas each.
manyPowers :: ByteString -> Text
manyPowers gl = payloadWith gl ("[" <> B8.intercalate "," (replicate 60 "1e100000") <> "]") "(+ 1 2)"

-- | A payload whose numbers are written with plain digits but cost about 10,000
-- gas to build: a decimal string of 10,000 digits.
longDecimal :: ByteString -> Text
longDecimal gl = payloadWith gl ("{\"x\":{\"decimal\":\"" <> digits 10000 <> "\"}}") "(+ 1 2)"

-- | The gas a transaction needs for its size and its numbers in the block at
-- the given height, as 'checkNumberRules' computes it.
needed :: BlockHeight -> Pact5.Transaction -> Integer
needed bh t = toInteger (Pact5._gas (initialGasOf stoa cid (bh - 1) (ForkNumber 0) t))
    + toInteger (Pact5._gas (numberGasOf stoa cid bh t))

-- | The gas limit at which a transaction needs exactly its gas limit (the
-- size gas depends on the digits of the gas limit itself).
exactLimit :: (ByteString -> Pact5.Transaction) -> Integer
exactLimit mk = go (5 :: Int) 1000
  where
    go 0 n = n
    go k n = let n' = needed auditFixHeight (mk (B8.pack (show n))) in if n' == n then n else go (k - 1) n'

forkTests :: [TestTree]
forkTests =
    [ testCase "no charge below the fork" $
        Pact5._gas (numberGasOf stoa cid (auditFixHeight - 1) (tx (manyPowers "1000000"))) @?= 0
    , testCase "the work beyond the allowance counts toward the gas limit from the fork" $ do
        let charged = toInteger (Pact5._gas (numberGasOf stoa cid auditFixHeight (tx (manyPowers "1000000"))))
        assertBool ("charged " <> show charged) (charged > 50_000)
    , testCase "numbers within the allowance count nothing at the fork" $ do
        Pact5._gas (numberGasOf stoa cid auditFixHeight (tx (payload ("{\"x\":" <> digits 3000 <> "}")))) @?= 0
        Pact5._gas (numberGasOf stoa cid auditFixHeight (tx (payload "{\"x\":1e3,\"y\":0.5}"))) @?= 0
    , testCase "numbers whose gas passes the gas limit are refused from the fork, not below it" $ do
        let t = tx (longDecimal "1000")
        checkNumberRules stoa cid (auditFixHeight - 1) (ForkNumber 0) t @?= Nothing
        assertBool "refused at the fork" (isJust (checkNumberRules stoa cid auditFixHeight (ForkNumber 0) t))
    , testCase "ordinary transactions pass on both sides of the fork" $ do
        let t = tx (payload "{\"a\":1000,\"b\":0.5,\"c\":1e3}")
        checkNumberRules stoa cid (auditFixHeight - 1) (ForkNumber 0) t @?= Nothing
        checkNumberRules stoa cid auditFixHeight (ForkNumber 0) t @?= Nothing
    , testCase "a transaction exactly at its gas limit is accepted, one gas below it refused" $ do
        let mk = tx . longDecimal
            n = exactLimit mk
            atLimit = mk (B8.pack (show n))
            below = mk (B8.pack (show (n - 1)))
        needed auditFixHeight atLimit @?= n
        isNothing (checkNumberRules stoa cid auditFixHeight (ForkNumber 0) atLimit) @? "at the limit"
        isJust (checkNumberRules stoa cid auditFixHeight (ForkNumber 0) below) @? "one below"
    ]

-- -------------------------------------------------------------------------- --
-- The decoders

decoderTests :: [TestTree]
decoderTests =
    [ testCase "the mempool codec decodes a normal payload" $
        assertBool "decode failed" $ isRight (codecDecode Pact5.rawCommandCodec (command (payload "{\"x\":1}")))
    , testCase "the mempool codec admits a gas price written as 1e-8" $
        assertBool "decode failed" $ isRight (codecDecode Pact5.rawCommandCodec (command (payloadFull "1000" "1e-8" "{}" "(+ 1 2)")))
    , testCase "the Pact 5 parser decodes a normal payload" $
        assertBool "parse failed" $ isRight (pact5Parse (command (payload "{\"x\":1}")))
    , testCase "the block payload codec decodes a normal payload" $
        assertBool "decode failed" $ isRight (codecDecode Pact5.payloadCodec (command (payload "{\"x\":1}")))
    , testCase "a payload with a 3000-digit integer decodes" $
        assertBool "decode failed" $ isRight (pact5Parse (command (payload ("{\"x\":" <> digits 3000 <> "}"))))
    , testCase "1e100000 is refused at admission but decodes in a block" $ do
        let bs = command (payload "{\"x\":1e100000}")
        assertBool "admitted" $ isLeft (codecDecode Pact5.rawCommandCodec bs)
        assertBool "refused in a block" $ isRight (codecDecode Pact5.payloadCodec bs)
    , refusedFast "the mempool codec refuses absurd work" (codecDecode Pact5.rawCommandCodec) (command (payload "{\"x\":1e1000000000}"))
    , refusedFast "the Pact 5 parser refuses absurd work" pact5Parse (command (payload "{\"x\":1e1000000000}"))
    , refusedFast "the block payload codec refuses absurd work" (codecDecode Pact5.payloadCodec) (command (payload "{\"x\":1e1000000000}"))
    , refusedFast "the mempool codec refuses an absurd gas limit" (codecDecode Pact5.rawCommandCodec) (command (payloadWith "1e1000000000" "{}" "(+ 1 2)"))
    ]

-- -------------------------------------------------------------------------- --
-- Size gas before the parse

-- | A payload of about n bytes of code (a comment), with the gas limit given.
sized :: ByteString -> Int -> Text
sized gl n = payloadWith gl "{}" ("(+ 1 2) ;" <> B8.replicate n 'x')

sizeTests :: [TestTree]
sizeTests =
    [ testCase "the size gas bound is 0.01 gas per byte plus the penalty" $ do
        sizeGasLowerBound 1000 @?= 10 + (10 / 512) ^ (7 :: Int)
        assertBool "a 400 KB payload is under a block" (sizeGasLowerBound 400_000 < 2_000_000)
        assertBool "a 450 KB payload is over a block" (sizeGasLowerBound 450_000 > 2_000_000)
    , refusedFast "a payload no block can pay for is refused before the parse"
        (codecDecode Pact5.payloadCodec) (command (sized "2000000" 500_000))
    , testCase "a large payload a block can pay for still decodes in a block" $
        assertBool "refused" $ isRight (codecDecode Pact5.payloadCodec (command (sized "100" 100_000)))
    , refusedFast "admission refuses a payload whose size gas passes its gas limit"
        (codecDecode Pact5.rawCommandCodec) (command (sized "100" 100_000))
    , testCase "admission admits it with a gas limit that pays" $
        assertBool "refused" $ isRight (codecDecode Pact5.rawCommandCodec (command (sized "2000" 100_000)))
    , testCase "the gas check of a command is that of its payload" $ do
        assertBool "refused" $ isLeft (checkCommandGas (command (sized "100" 100_000)))
        checkCommandGas (command (sized "2000" 100_000)) @?= Right ()
        checkCommandGas "not json" @?= Right ()
    , testCase "a request counts the parse of its payloads" $ do
        let bs = encodeUtf8 (sized "2000" 100_000)
        assertBool "parse work" (numberWorkGas (payloadRequestWork bs) >= 23)
    ]
