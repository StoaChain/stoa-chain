{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.SPV.EventProof
-- Copyright: Copyright © 2021 Kadena LLC.
-- License: MIT
-- Maintainer: Lars Kuhtz <lars@kadena.io>
-- Stability: experimental
--
-- TODO
--
module Chainweb.Test.SPV.EventProof
(
  tests

-- * Properties
, properties
, PactEventDecimal(..)
, PactEventModRef(..)

-- * Test Cases
, testCases
) where

import Control.Exception (evaluate)
import Control.Monad.Catch

import Data.Aeson
import Data.Aeson.QQ.Simple
import Data.Aeson.Types
import Data.Bifunctor
import qualified Data.ByteString as B
import Data.Decimal
import Data.MerkleLog
import qualified Data.Text as T
import qualified Data.Vector as V

import Pact.Core.Capabilities (PactEvent(..))
import Pact.Core.Literal (Literal(..))
import Pact.Core.ModRefs (ModRef(..))
import Pact.Core.Names (ModuleName(..), renderModuleName)
import Pact.Core.PactValue (PactValue(..))

import Test.QuickCheck
import Test.Tasty
import Test.Tasty.HUnit
import Test.Tasty.QuickCheck

-- internal modules

import Chainweb.Crypto.MerkleLog
import Chainweb.MerkleUniverse
import Chainweb.Payload
import Chainweb.SPV.EventProof
import Chainweb.SPV.OutputProof
import Chainweb.SPV.PayloadProof
import Chainweb.Test.Orphans.Internal
import Chainweb.Utils hiding ((==>))
import Chainweb.Utils.Serialization (runPutS)

-- -------------------------------------------------------------------------- --
-- Tests

tests :: TestTree
tests =  testGroup "Chainweb.Test.SPV.EventProof"
    [ properties
    , testCases
    ]

-- -------------------------------------------------------------------------- --
-- Properties

properties :: TestTree
properties = testGroup "Properties"
    [ testGroup "int256"
        [ testProperty "int256_maxBound" prop_int256_maxBound
        , testProperty "int256_minBound" prop_int256_minBound
        , testProperty "int256" prop_int256
        , testProperty "int256_outOfBounds_maxBound" prop_int256_outOfBounds_maxBound
        , testProperty "int256_outOfBounds_minBound" prop_int256_outOfBounds_minBound
        ]
    , testGroup "decimal"
        [ testProperty "supportedDecimal" prop_supportedDecimal
        , testProperty "decimal" prop_decimal
        ]
    , testGroup "modref"
        [ testProperty "modRef_unsupported" prop_modRef_unsupported
        ]
    , proof_properties
    ]

-- -------------------------------------------------------------------------- --
-- Supported Decimals

newtype PactEventDecimal = PactEventDecimal { _getPactEventDecimal :: Decimal }
    deriving (Show, Eq, Ord)

instance Arbitrary PactEventDecimal where
    arbitrary = fmap PactEventDecimal $ Decimal
        <$> choose (0, 18)
        <*> arbitrary

prop_supportedDecimal :: Decimal -> Property
prop_supportedDecimal d
    | isSupportedDecimal d = roundtripped === Right d
    | otherwise = roundtripped === Left (DecimalOutOfBoundsException d)
  where
    roundtripped = case try $ integerToDecimal <$> decimalToInteger d of
        Left e -> error (show e)
        Right x -> x

prop_decimal :: PactEventDecimal -> Property
prop_decimal (PactEventDecimal d)
    = (integerToDecimal <$> decimalToInteger d) === Just d

-- -------------------------------------------------------------------------- --
-- Pact Event ModRef

-- | A module reference as the events-proof format stores it: a module name,
-- without interfaces.
--
newtype PactEventModRef = PactEventModRef { _getPactEventModRef :: ModRef }
    deriving (Show, Eq, Ord)

instance Arbitrary PactEventModRef where
    arbitrary = fmap PactEventModRef $ ModRef
        <$> arbitrary
        <*> pure mempty

-- | A module reference cannot be encoded: every Pact 5 module reference
-- carries its interfaces, which the format cannot store, so the encoding
-- fails with the name of the module, as it did in 3.2.1.
--
prop_modRef_unsupported :: PactEventModRef -> Property
prop_modRef_unsupported (PactEventModRef r) = ioProperty $ do
    result <- try $ evaluate $ B.length $ runPutS $ encodeModRef r
    return $ (result :: Either PactEventEncodingException Int)
        === Left (UnsupportedModRefWithSpec (renderModuleName (_mrModule r)))

-- -------------------------------------------------------------------------- --
-- Int256

prop_int256_maxBound :: Property
prop_int256_maxBound = once
    $ unsafeInt256 (2^(255 :: Int) - 1) === maxBound

prop_int256_minBound :: Property
prop_int256_minBound = once
    $ unsafeInt256 (- (2^(255 :: Int))) === minBound

prop_int256 :: Int256 -> Property
prop_int256 i = first show (int256 (int256ToInteger i)) === Right i

prop_int256_outOfBounds_maxBound :: Property
prop_int256_outOfBounds_maxBound =
    first fromException (int256 x) === Left (Just (IntegerOutOfBoundsException x))
  where
    x = int256ToInteger maxBound + 1

prop_int256_outOfBounds_minBound :: Property
prop_int256_outOfBounds_minBound =
    first fromException (int256 x) === Left (Just (IntegerOutOfBoundsException x))
  where
    x = int256ToInteger minBound - 1

-- -------------------------------------------------------------------------- --
-- Proofs

proof_properties :: TestTree
proof_properties = testGroup "merkle proof properties"
    [ testGroup "ChainwebMerklehashAlgorithm"
        [ testProperty "prop_merkleProof_run" $ prop_merkleProof_run @ChainwebMerkleHashAlgorithm
        , testProperty "prop_eventsProof_run" $ prop_eventsProof_run @ChainwebMerkleHashAlgorithm
        , testProperty "prop_eventsProof_run2" $ prop_eventsProof_run2 @ChainwebMerkleHashAlgorithm
        , testProperty "fail_eventsProof_run2" $ fail_eventsProof_run2 @ChainwebMerkleHashAlgorithm
        , testProperty "prop_eventsProof_subject" $ prop_eventsProof_subject @ChainwebMerkleHashAlgorithm
        , testProperty "prop_eventsProof_valid" $ prop_eventsProof_valid @ChainwebMerkleHashAlgorithm
        ]
    ]

prop_merkleProof_run :: MerkleHashAlgorithm a => MerkleProof a -> Bool
prop_merkleProof_run p = case runMerkleProof p of !_ -> True

prop_eventsProof_run
    :: forall a
    . MerkleHashAlgorithm a
    => Property
prop_eventsProof_run = forAll (arbitraryEventsProof @a) $ \p ->
    case runMerkleProof (_payloadProofBlob p) of !_ -> True

prop_eventsProof_run2
    :: forall a
    . MerkleHashAlgorithm a
    => Property
prop_eventsProof_run2 = forAll (arbitraryEventsProof @a) $ \p ->
    case runEventsProof p of
        Left e -> counterexample ("failed to validate proof: " <> show e) False
        Right (!_, !_) -> property True

fail_eventsProof_run2
    :: forall a
    . MerkleHashAlgorithm a
    => Property
fail_eventsProof_run2 = once $ expectFailure $ forAll (arbitraryEventsProof @a) $ \p ->
    case runOutputProof p of
        Left e -> counterexample ("failed to validate proof: " <> show e) False
        Right (!_, !_) -> property True

prop_eventsProof_subject
    :: forall a
    . MerkleHashAlgorithm a
    => Property
prop_eventsProof_subject = forAll arbitraryPayloadWithStructuredOutputs go
  where
    go (ks, p) = s > 0 ==>
        forAll (choose (0, s-1)) $ \idx -> case run (ks V.! idx) of
            Left e -> counterexample ("failed to validate proof: " <> show e) False
            Right (subject, BlockEvents _eh outputEvents) ->
                subject === (outputEvents V.! idx)
      where
        s = V.length (_payloadWithOutputsTransactions p)
        run reqKey = do
            (!_, !subject) <- runEventsProof (mkTestEventsProof @a p reqKey)
            events <- getBlockEvents @_ @a p
            return (subject, events)

prop_eventsProof_valid
    :: forall a
    . MerkleHashAlgorithm a
    => Property
prop_eventsProof_valid = forAll arbitraryPayloadWithStructuredOutputs go
  where
    go (ks, p) = s > 0 ==>
        forAll (choose (0, s-1)) $ \idx -> case run (ks V.! idx) of
            Left e -> counterexample ("failed to validate proof: " <> show e) False
            Right (rootHash, subject, BlockEvents eh outputEvents) ->
                subject === (outputEvents V.! idx) .&. rootHash === eh
      where
        s = V.length (_payloadWithOutputsTransactions p)
        run reqKey = do
            (!rootHash, !subject) <- runEventsProof (mkTestEventsProof @a p reqKey)
            events <- getBlockEvents @_ @a p
            return (rootHash, subject, events)

-- -------------------------------------------------------------------------- --
-- Test Cases

testCases :: TestTree
testCases = testGroup "Test Cases"
    [ test0
    ]

-- | A real Stoa events proof, as @\/spv2@ serves it: the events of the genesis
-- transaction @OFC9J2Hh...@ on chain 0, which the coin contract emitted when
-- it was set up (GOV|STOA_MASTERS, TRANSFER and UR|TRANSFER). Its root was
-- checked independently, against the events of every transaction of chain 0's
-- genesis block.
--
test0 :: TestTree
test0 = testCase "eventProof_stoa_genesis" $ do
    proof <- fromValue @_ @(PayloadProof ChainwebMerkleHashAlgorithm) eventProof_0
    (root, events) <- runEventsProof proof

    -- Check proof properties
    assertEqual "proof root equals expected value" expectedRoot root
    assertEqual "proof subject has correct requestKey" expectedReqKey
        $ _outputEventsRequestKey events
    assertEqual "proof subject has the events of the transaction" expectedEvents
        $ V.toList (_outputEventsEvents events)
  where
    expectedRoot = fromJuste $ fromText "YccR3BQ0IX6YqALmjeJ2pkm5SHWFcIFEK8RpgQHd4wY"
    expectedReqKey = fromJuste $ decode "\"OFC9J2HhMuLfPiY6HxX3klOSM-7_eU4jJ9yXDkd4x7I\""
    coin = ModuleName "coin" Nothing
    coinHash = fromJuste $ decode "\"41jMwFqumQ1fxo5Uh30smWjRwunEb38C8ph_oiYoBlI\""
    str = PLiteral . LString
    dec = PLiteral . LDecimal
    expectedEvents =
        [ PactEvent "GOV|STOA_MASTERS" [] coin coinHash
        , PactEvent "TRANSFER" [str "", str "stoa-foundation", dec 16000000] coin coinHash
        , PactEvent "UR|TRANSFER" [str "", str "stoa-foundation", dec 999999] coin coinHash
        ]

fromValue :: MonadThrow m => FromJSON a => Value -> m a
fromValue v = case parseEither parseJSON v of
    Left e -> throwM $ JsonDecodeException (T.pack e)
    Right x -> return x

eventProof_0 :: Value
eventProof_0 = [aesonQQ|
    {
      "rootType": "blockEvents",
      "object": "AAAAAwAAAAAAAAADAObVHfmSWgcqID8HkwWL0eICDUu42B-8fAqwY9h_y_K9AJnLRQ8u40Cj_tj9r7HvsT0i83a6oyHHZMVXvrvV7GgjAeBy3986yIuqDK4vlc_PxT7zz6WkFIeo-588nzSuRw3-",
      "subject": {
        "input": "ADAgAAAAOFC9J2HhMuLfPiY6HxX3klOSM-7_eU4jJ9yXDkd4x7IDAAAAEAAAAEdPVnxTVE9BX01BU1RFUlMEAAAAY29pbiAAAADjWMzAWq6ZDV_GjlSHfSyZaNHC6cRvfwLymH-iJigGUgAAAAAIAAAAVFJBTlNGRVIEAAAAY29pbiAAAADjWMzAWq6ZDV_GjlSHfSyZaNHC6cRvfwLymH-iJigGUgMAAAAAAAAAAAAPAAAAc3RvYS1mb3VuZGF0aW9uAgAAABDazuy8ITwNAAAAAAAAAAAAAAAAAAAAAAAAAAAACwAAAFVSfFRSQU5TRkVSBAAAAGNvaW4gAAAA41jMwFqumQ1fxo5Uh30smWjRwunEb38C8ph_oiYoBlIDAAAAAAAAAAAADwAAAHN0b2EtZm91bmRhdGlvbgIAAJz5ORbuDcLTAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
      },
      "algorithm": "SHA512t_256"
    }
|]

