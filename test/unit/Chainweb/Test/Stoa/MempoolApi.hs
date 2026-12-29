{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.MempoolApi
--
-- What the Service API tells a client about the mempool of a chain.
--
-- * The mempool reports how many transactions it holds
--   ('Mempool.mempoolPendingCount') and how many it can hold
--   ('Mempool.mempoolMaxPending', 10000 on the node).
--
module Chainweb.Test.Stoa.MempoolApi
    ( tests
    ) where

import Control.Concurrent.MVar (newEmptyMVar)
import Data.Int (Int64)
import Data.Vector qualified as V
import Test.Tasty
import Test.Tasty.HUnit

import Chainweb.ChainId
import Chainweb.Chainweb (validatingMempoolConfig)
import Chainweb.Mempool.InMem qualified as InMem
import Chainweb.Mempool.InMemTypes (InMemConfig(..))
import Chainweb.Mempool.Mempool qualified as Mempool
import Chainweb.Pact.Gas (ParsedDecimal(..))
import Chainweb.Storage.Table.RocksDB
import Chainweb.Time (Micros(..), Time(..), TimeSpan(..), getCurrentTimeIntegral)
import Chainweb.Utils (Codec(..))
import Chainweb.Version.Stoa (stoa)

tests :: RocksDb -> TestTree
tests _rdb = testGroup "Chainweb.Test.Stoa.MempoolApi"
    [ mempoolSizeTests
    ]

-- -------------------------------------------------------------------------- --
-- The mempool's pending count and capacity

mempoolSizeTests :: TestTree
mempoolSizeTests = testGroup "the mempool reports how many transactions it holds, and how many it can hold"
    [ testCase "the pending count is the number of transactions in the pending set" $ do
        mp <- mockMempool 10
        now <- getCurrentTimeIntegral
        let tx n = mockTx n (secondsAfter 600 now)
            lapsed = mockTx 9 (secondsBefore 10 now)
        count mp >>= (@?= 0)
        insert mp [tx 1, tx 2, tx 3, lapsed]
        count mp >>= (@?= 4)
        -- a transaction that it holds already takes no second place
        insert mp [tx 2]
        count mp >>= (@?= 4)
        -- it drops a transaction whose time to live has run out
        Mempool.mempoolPrune mp
        count mp >>= (@?= 3)
        -- and one that is in a validated block
        Mempool.mempoolMarkValidated mp (V.singleton (tx 1))
        count mp >>= (@?= 2)
        -- and one that it puts on its badlist
        Mempool.mempoolAddToBadList mp (V.singleton (mockHash (tx 2)))
        count mp >>= (@?= 1)
        held mp [tx 1, tx 2, tx 3, lapsed] >>= (@?= [False, False, True, False])
    , testCase "the capacity is the configured one, and an insert leaves out what does not fit" $ do
        mp <- mockMempool 5
        now <- getCurrentTimeIntegral
        let tx n = mockTx n (secondsAfter 600 now)
        Mempool.mempoolMaxPending mp >>= (@?= 5)
        insert mp (tx <$> [1 .. 3])
        insert mp (tx <$> [4 .. 7])
        count mp >>= (@?= 5)
        held mp (tx <$> [1 .. 7]) >>= (@?= [True, True, True, True, True, False, False])
        Mempool.mempoolMaxPending mp >>= (@?= 5)
    , testCase "the node's mempool of a chain can hold 10000 transactions" $ do
        pex <- newEmptyMVar
        let cfg = validatingMempoolConfig (unsafeChainId 0) stoa 150_000 0.00001 pex
        _inmemMaxPending cfg @?= 10_000
        mp <- InMem.startInMemoryMempoolTest cfg
        Mempool.mempoolMaxPending mp >>= (@?= 10_000)
        count mp >>= (@?= 0)
    ]
  where
    count = Mempool.mempoolPendingCount
    insert mp txs = Mempool.mempoolInsert mp Mempool.UncheckedInsert (V.fromList txs)
    held mp txs = V.toList <$> Mempool.mempoolMember mp (V.fromList (mockHash <$> txs))

-- | An in-memory mempool of mock transactions that holds at most the given
-- number of them. Its insert checks pass every transaction.
--
mockMempool :: Int -> IO (Mempool.MempoolBackend Mempool.MockTx)
mockMempool capacity = InMem.startInMemoryMempoolTest InMemConfig
    { _inmemTxCfg = mockTxConfig
    , _inmemTxBlockSizeLimit = Mempool.mockBlockGasLimit
    , _inmemTxMinGasPrice = 0
    , _inmemMaxRecentItems = 2048
    , _inmemPreInsertPureChecks = Right
    , _inmemPreInsertBatchChecks = pure . V.map Right
    , _inmemCurrentTxsSize = 1024 * 10
    , _inmemMaxPending = capacity
    }

mockTxConfig :: Mempool.TransactionConfig Mempool.MockTx
mockTxConfig = Mempool.TransactionConfig
    Mempool.mockCodec
    (Mempool.chainwebTestHasher . codecEncode Mempool.mockCodec)
    Mempool.chainwebTestHashMeta
    Mempool.mockGasPrice
    Mempool.mockGasLimit
    Mempool.mockMeta

mockHash :: Mempool.MockTx -> Mempool.TransactionHash
mockHash = Mempool.txHasher mockTxConfig

-- | A transaction with the given nonce and expiry time.
--
mockTx :: Int64 -> Time Micros -> Mempool.MockTx
mockTx nonce expiry = Mempool.MockTx
    { Mempool.mockNonce = nonce
    , Mempool.mockGasPrice = Mempool.GasPrice (ParsedDecimal 0.001)
    , Mempool.mockGasLimit = Mempool.mockBlockGasLimit `div` 50_000
    , Mempool.mockMeta = Mempool.TransactionMetadata (secondsBefore 3600 expiry) expiry
    }

-- -------------------------------------------------------------------------- --
-- Utils

-- | Shift a time back, or forward, by a number of seconds.
--
secondsBefore, secondsAfter :: Int64 -> Time Micros -> Time Micros
secondsBefore s (Time (TimeSpan (Micros t))) = Time (TimeSpan (Micros (t - s * 1_000_000)))
secondsAfter s = secondsBefore (negate s)
