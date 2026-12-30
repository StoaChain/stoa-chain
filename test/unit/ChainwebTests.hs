{-# LANGUAGE DataKinds #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Main
-- Copyright: Copyright © 2018 Kadena LLC.
-- License: MIT
-- Maintainer: Lars Kuhtz <lars@kadena.io>
-- Stability: experimental
--
-- Chainweb Test Suite
--

module Main ( main, setTestLogLevel ) where

import Control.Monad.IO.Class
import Control.Monad.Trans.Resource

import System.Environment
import System.LogLevel

import Test.Tasty
import Test.Tasty.Ingredients.Basic (listingTests)
import Test.Tasty.JsonReporter
import Test.Tasty.QuickCheck

-- chainweb modules

import Chainweb.BlockHeader
import Chainweb.BlockHeaderDB
import Chainweb.Storage.Table.RocksDB

-- chainweb-test-tools modules

import Chainweb.Test.Utils
    (toyChainId, withToyDB)

-- internal modules

import qualified Chainweb.Test.BlockHeaderDB (tests)
import qualified Chainweb.Test.BlockHeaderDB.PruneForks (tests)
import qualified Chainweb.Test.Chainweb.Utils.Paging (properties)
import qualified Chainweb.Test.Cut (properties)
import qualified Chainweb.Test.CutDB (tests)
import qualified Chainweb.Test.Difficulty (properties)
import qualified Chainweb.Test.HostAddress (properties)
import qualified Chainweb.Test.Mempool.Consensus (tests)
import qualified Chainweb.Test.Mempool.InMem (tests)
import qualified Chainweb.Test.Mempool.RestAPI (tests)
import qualified Chainweb.Test.Mempool.Sync (tests)
import qualified Chainweb.Test.MinerReward (tests)
import qualified Chainweb.Test.Stoa.ActivationProof (tests)
import qualified Chainweb.Test.Stoa.AuditFixFork (tests)
import qualified Chainweb.Test.Stoa.AuditFixTransition (tests)
import qualified Chainweb.Test.Stoa.BlockTxsDistinct (tests)
import qualified Chainweb.Test.Stoa.CodeParseGas (tests)
import qualified Chainweb.Test.Stoa.CrossChainYield (tests)
import qualified Chainweb.Test.Stoa.GasFloor (tests)
import qualified Chainweb.Test.Stoa.MempoolAdmission (tests)
import qualified Chainweb.Test.Stoa.MempoolApi (tests)
import qualified Chainweb.Test.Stoa.LegacyVerifiers (tests)
import qualified Chainweb.Test.Stoa.ReadPathApi (tests)
import qualified Chainweb.Test.Stoa.RetiredHeaderGuards (tests)
import qualified Chainweb.Test.Stoa.RetiredPactFlags (tests)
import qualified Chainweb.Test.Stoa.RetiredPayloadGuards (tests)
import qualified Chainweb.Test.Stoa.ModuleCache (tests)
import qualified Chainweb.Test.Stoa.RowWriteGas (tests)
import qualified Chainweb.Test.Stoa.SpvOutOfBounds (tests)
import qualified Chainweb.Test.Stoa.VerifierGas (tests)
import qualified Chainweb.Test.Stoa.WriteGasOnStoa (tests)
import qualified Chainweb.Test.Stoa.VerifierTransition (tests)
import qualified Chainweb.Test.Stoa.YinTransition (tests)
import qualified Chainweb.Test.Mining (tests)
import qualified Chainweb.Test.Misc (tests)
import qualified Chainweb.Test.Pact4Reference.Gas (tests)
import qualified Chainweb.Test.Pact4Reference.Wire (tests)
import qualified Chainweb.Test.Pact5.CheckpointerTest
import qualified Chainweb.Test.Pact5.HyperlanePluginTests
import qualified Chainweb.Test.Pact5.SignedListPluginTests
import qualified Chainweb.Test.Pact5.PactServiceTest
import qualified Chainweb.Test.Pact5.ReadLaneTest
import qualified Chainweb.Test.Pact5.RemotePactTest
import qualified Chainweb.Test.Pact5.SPVTest
import qualified Chainweb.Test.Pact5.TransactionExecTest
import qualified Chainweb.Test.Pact5.TransactionTests
import qualified Chainweb.Test.ResponseSizeLimiter
import qualified Chainweb.Test.RestAPI (tests)
import qualified Chainweb.Test.Roundtrips (tests)
import qualified Chainweb.Test.SPV (tests)
import qualified Chainweb.Test.SPV.EventProof (tests)
import qualified Chainweb.Test.Sync.WebBlockHeaderStore (properties)
import qualified Chainweb.Test.TreeDB (properties)
import qualified Chainweb.Test.TreeDB.RemoteDB
import qualified Chainweb.Test.Version (tests)
import qualified Data.Test.PQueue (properties)
import qualified Data.Test.Word.Encoding (properties)
import qualified P2P.Test.Node (properties)
import qualified P2P.Test.TaskQueue (properties)

setTestLogLevel :: LogLevel -> IO ()
setTestLogLevel l = setEnv "CHAINWEB_TEST_LOG_LEVEL" (show l)

main :: IO ()
main = do
    withTempRocksDb "chainweb-tests" $ \rdb ->
        runResourceT $ do
            (h0, db) <- withToyDB rdb toyChainId
            -- tasty uses the first ingredient that applies, and the console
            -- and JSON reporter always applies. listingTests must come
            -- before it, or -l (--list-tests) runs the whole suite instead
            -- of printing the test names.
            liftIO
                $ defaultMainWithIngredients
                    (listingTests : consoleAndJsonReporter : defaultIngredients)
                $ adjustOption adj
                $ testGroup "Chainweb Tests"
                $ mempoolTestSuite db h0
                : suite rdb -- Coinbase Vuln Fix Tests are broken, waiting for Jose loadScript

  where
    adj NoTimeout = Timeout (1_000_000 * 60 * 10) "10m"
    adj x = x

mempoolTestSuite :: BlockHeaderDb -> BlockHeader -> TestTree
mempoolTestSuite db genesisBlock = testGroup "Mempool Consensus Tests"
    [Chainweb.Test.Mempool.Consensus.tests db genesisBlock]



suite :: RocksDb -> [TestTree]
suite rdb =
    [ testGroup "Chainweb Unit Tests"
        [ testProperties "Chainweb.Test.Cut" (Chainweb.Test.Cut.properties rdb)
        , testGroup "BlockHeaderDb"
            [ Chainweb.Test.BlockHeaderDB.tests rdb
            , Chainweb.Test.TreeDB.RemoteDB.tests
            , Chainweb.Test.BlockHeaderDB.PruneForks.tests
            , testProperties "Chainweb.Test.TreeDB" Chainweb.Test.TreeDB.properties
            ]
        , Chainweb.Test.CutDB.tests rdb
        , Chainweb.Test.Pact5.CheckpointerTest.tests
        , Chainweb.Test.Pact5.TransactionExecTest.tests rdb
        , Chainweb.Test.Pact5.PactServiceTest.tests rdb
        , Chainweb.Test.Pact5.ReadLaneTest.tests rdb
        , Chainweb.Test.Pact5.SPVTest.tests rdb
        , Chainweb.Test.Pact5.RemotePactTest.tests rdb
        , Chainweb.Test.Pact5.HyperlanePluginTests.tests rdb
        , Chainweb.Test.Pact5.SignedListPluginTests.tests rdb
        , Chainweb.Test.Stoa.YinTransition.tests rdb
        , Chainweb.Test.Stoa.AuditFixTransition.tests rdb
        , Chainweb.Test.Stoa.BlockTxsDistinct.tests rdb
        , Chainweb.Test.Stoa.CrossChainYield.tests rdb
        , Chainweb.Test.Stoa.ModuleCache.tests
        , Chainweb.Test.Stoa.RowWriteGas.tests rdb
        , Chainweb.Test.Stoa.WriteGasOnStoa.tests rdb
        , Chainweb.Test.Stoa.VerifierTransition.tests rdb
        , Chainweb.Test.Stoa.ReadPathApi.tests rdb
        , Chainweb.Test.Stoa.MempoolApi.tests rdb
        , Chainweb.Test.Stoa.SpvOutOfBounds.tests rdb
        , Chainweb.Test.Pact5.TransactionTests.tests
        , Chainweb.Test.Pact4Reference.Wire.tests
        , Chainweb.Test.Pact4Reference.Gas.tests
        , Chainweb.Test.Roundtrips.tests
        , Chainweb.Test.RestAPI.tests rdb
        , testGroup "SPV"
            [ Chainweb.Test.SPV.tests rdb
            , Chainweb.Test.SPV.EventProof.tests
            ]
        , Chainweb.Test.Mempool.InMem.tests
        , Chainweb.Test.Mempool.Sync.tests
        , Chainweb.Test.Mempool.RestAPI.tests
        , Chainweb.Test.Mining.tests rdb
        , Chainweb.Test.MinerReward.tests
        , Chainweb.Test.Stoa.ActivationProof.tests
        , Chainweb.Test.Stoa.AuditFixFork.tests
        , Chainweb.Test.Stoa.CodeParseGas.tests
        , Chainweb.Test.Stoa.GasFloor.tests
        , Chainweb.Test.Stoa.MempoolAdmission.tests rdb
        , Chainweb.Test.Stoa.RetiredHeaderGuards.tests
        , Chainweb.Test.Stoa.RetiredPactFlags.tests
        , Chainweb.Test.Stoa.RetiredPayloadGuards.tests
        , Chainweb.Test.Stoa.VerifierGas.tests
        , Chainweb.Test.Stoa.LegacyVerifiers.tests
        , Chainweb.Test.Misc.tests
        , Chainweb.Test.Version.tests
        , testProperties "Chainweb.Test.Chainweb.Utils.Paging" Chainweb.Test.Chainweb.Utils.Paging.properties
        , testProperties "Chainweb.Test.HostAddress" Chainweb.Test.HostAddress.properties
        , testProperties "Chainweb.Test.Sync.WebBlockHeaderStore" Chainweb.Test.Sync.WebBlockHeaderStore.properties
        , testProperties "P2P.Test.TaskQueue" P2P.Test.TaskQueue.properties
        , testProperties "P2P.Test.Node" P2P.Test.Node.properties
        , testProperties "Data.Test.PQueue" Data.Test.PQueue.properties
        , testProperties "Chainweb.Test.Difficulty" Chainweb.Test.Difficulty.properties
        , testProperties "Data.Test.Word.Encoding" Data.Test.Word.Encoding.properties
        , Chainweb.Test.ResponseSizeLimiter.tests
        ]
    ]
