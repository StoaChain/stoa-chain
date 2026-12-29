{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.JsonNumbers
-- License: MIT
-- Stability: experimental
--
-- Tests for the bounds on the JSON numbers that a node reads from requests and
-- from the replies of other nodes ("Chainweb.Utils.JsonNumbers"): a number
-- beyond the bounds is refused at once, and every other value reads exactly as
-- aeson reads it.
--
module Chainweb.Test.Stoa.JsonNumbers
( tests
) where

import Control.Exception (evaluate)

import Data.Aeson qualified as Aeson
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.Either (isLeft, isRight)
import Data.Text (Text)
import Data.Word (Word16, Word64)

import GHC.Clock (getMonotonicTime)

import Test.Tasty
import Test.Tasty.HUnit

import Chainweb.BlockHeight
import Chainweb.HostAddress (Port)
import Chainweb.Mempool.RestAPI (PendingTransactions)
import Chainweb.Pact.RestAPI.SPV (Spv2Request)
import Chainweb.Utils.JsonNumbers
import Chainweb.Utils.Paging (Page)
import P2P.Peer (PeerInfo)

tests :: TestTree
tests = testGroup "Stoa JSON number reads"
    [ testGroup "beyond the bounds" refusalTests
    , testGroup "within the bounds" sameAsAesonTests
    , testCase "the bounds are the documented ones" $ do
        maxJsonNumberDigits @?= 20
        maxJsonNumberExponent @?= 20
    ]

-- | A number of @n@ digits: 1 and then zeros (aeson strips trailing zeros
-- one division at a time), or sevens (aeson prints it into its error text).
zeros, sevens :: Int -> ByteString
zeros n = "1" <> B8.replicate n '0'
sevens n = B8.replicate n '7'

-- | Refused, within a second, and with a text that does not print the number.
refusedFast :: String -> (ByteString -> Either String a) -> ByteString -> TestTree
refusedFast name dec bs = testCase name $ do
    t0 <- getMonotonicTime
    r <- evaluate (either (Left . length) (const (Right ())) (dec bs))
    t1 <- getMonotonicTime
    assertBool "expected the read to refuse the value" (isLeft r)
    assertBool ("refusal took " <> show (t1 - t0) <> " s") (t1 - t0 < 1)
    case dec bs of
        Left e -> assertBool ("the refusal text is " <> show (length e) <> " characters long") (length e < 1000)
        Right _ -> return ()

within :: ByteString -> ByteString -> ByteString -> ByteString
within pre post n = pre <> n <> post

height :: ByteString -> Either String BlockHeight
height = Aeson.eitherDecodeStrict'

refusalTests :: [TestTree]
refusalTests = concat
    [ [ refusedFast ("a block height of " <> show n <> " digits, " <> k) height (f n)
      | n <- [21, 100000], (k, f) <- [("mostly zeros", zeros), ("all sevens", sevens)]
      ]
    , [ refusedFast "a block height with an exponent beyond the bounds" height "1e21"
      , refusedFast "a block height with a negative exponent beyond the bounds" height (zeros 100000 <> "e-100000")
      , refusedFast "a cut height of 100,000 digits" (Aeson.eitherDecodeStrict' @CutHeight) (zeros 100000)
      , refusedFast "a port of 100,000 digits" (Aeson.eitherDecodeStrict' @Port) (zeros 100000)
      , refusedFast "the port of a peer" (Aeson.eitherDecodeStrict' @PeerInfo)
            (within "{\"id\":null,\"address\":{\"hostname\":\"localhost\",\"port\":" "}}" (zeros 100000))
      , refusedFast "the limit of a page" (Aeson.eitherDecodeStrict' @(Page Text Text))
            (within "{\"limit\":" ",\"items\":[],\"next\":null}" (zeros 100000))
      , refusedFast "the high-water mark of the pending transactions" (Aeson.eitherDecodeStrict' @PendingTransactions)
            (within "{\"hashes\":[],\"highwaterMark\":[1," "]}" (zeros 100000))
      , refusedFast "the chain of an spv2 request" (Aeson.eitherDecodeStrict' @Spv2Request)
            (within "{\"subjectIdentifier\":{\"type\":\"tx\",\"chain\":" ",\"requestKey\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"},\"algorithm\":\"SHA512t_256\"}" (zeros 100000))
      , refusedFast "the minimal proof depth of an spv2 request" (Aeson.eitherDecodeStrict' @Spv2Request)
            (within "{\"subjectIdentifier\":{\"type\":\"tx\",\"chain\":0,\"requestKey\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"},\"minimalProofDepth\":" ",\"algorithm\":\"SHA512t_256\"}" (zeros 100000))
      ]
    ]

-- | Every value within the bounds reads exactly as aeson's own reader reads it,
-- refusals and their texts included.
sameAsAesonTests :: [TestTree]
sameAsAesonTests =
    [ testCase "block heights" $ mapM_ (same (fmap getBlockHeight . height) (Aeson.eitherDecodeStrict' @Word64)) samples
    , testCase "cut heights" $ mapM_ (same (fmap getCutHeight . Aeson.eitherDecodeStrict') (Aeson.eitherDecodeStrict' @Word64)) samples
    , testCase "ports" $ mapM_ (same (fmap toWord16 . Aeson.eitherDecodeStrict' @Port) (Aeson.eitherDecodeStrict' @Word16)) samples
    , testCase "a peer" $ assertBool "the peer did not read" $ isRight $ Aeson.eitherDecodeStrict' @PeerInfo
        "{\"id\":null,\"address\":{\"hostname\":\"localhost\",\"port\":1789}}"
    , testCase "the pending transactions" $ assertBool "the pending transactions did not read" $ isRight $
        Aeson.eitherDecodeStrict' @PendingTransactions "{\"hashes\":[],\"highwaterMark\":[-9223372036854775808,9223372036854775807]}"
    ]
  where
    toWord16 :: Port -> Word16
    toWord16 = fromIntegral
    same :: (Eq a, Show a) => (ByteString -> Either String a) -> (ByteString -> Either String a) -> ByteString -> Assertion
    same ours aesons bs = assertEqual (B8.unpack bs) (aesons bs) (ours bs)
    samples =
        [ "0", "1", "65535", "65536", "1789", "18446744073709551615", "18446744073709551616"
        , "-1", "1e3", "1E3", "1.5", "1.0", "100e-2", "1e20", "1e-20", "12345678901234567890"
        , "\"1\"", "null", "true", "[]", "{}"
        ]
