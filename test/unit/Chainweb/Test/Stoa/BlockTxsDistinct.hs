{-# LANGUAGE DataKinds #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.BlockTxsDistinct
-- License: MIT
-- Stability: experimental
--
-- From 'StoaAuditFix' on, a block may carry a transaction (a request key) at
-- most once: 'Chainweb.Pact.PactService.ExecBlock.checkTxsDistinct', run by
-- the block validator ('execExistingBlock') before anything in the block runs.
--
--   1. 'repeatedTxHashes' finds exactly the values that repeat.
--   2. The check is off below the fork height and on at and after it, on every
--      chain of the real stoa version (height read from its fork table); it is
--      off on every version where 'StoaAuditFix' is 'ForkNever'.
--   3. Through real blocks on a version without the fork: a block that carries
--      the same transfer twice is accepted and both copies run. That is the
--      behaviour below the fork, which replaying history must keep.
--   4. Through real blocks across the fork height of
--      'auditFixTransitionCpmTestVersion' (20): such a block is accepted at
--      19, rejected at 20 without changing anything, and the transaction
--      itself, once, is accepted at 20.
--
-- The blocks are produced by the Pact service from the mempool; while
-- '_fxDuplicate' is set, the mempool access hands every batch over twice, as a
-- producer would that does not use the mempool's deduplication.
--
module Chainweb.Test.Stoa.BlockTxsDistinct
( tests
) where

import Control.Concurrent hiding (throwTo)
import Control.Exception (AsyncException(..))
import Control.Exception.Safe
import Control.Lens
import Control.Monad
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource
import Control.Monad.Trans.Resource qualified as Resource
import Data.ByteString.Lazy qualified as LBS
import Data.ByteString.Short qualified as SB
import Data.Decimal (Decimal)
import Data.Foldable (toList)
import Data.IORef
import Data.Text qualified as T
import Data.Text.IO qualified as Text
import Data.Vector (Vector)
import Data.Vector qualified as Vector

import Chainweb.BlockHeader
import Chainweb.BlockHeight
import Chainweb.Chainweb (validatingMempoolConfig)
import Chainweb.Graph (singletonChainGraph, petersenChainGraph)
import Chainweb.Logger
import Chainweb.Mempool.Consensus (mkMempoolConsensus)
import Chainweb.Mempool.InMem (startInMemoryMempoolTest)
import Chainweb.Mempool.Mempool (InsertType(..), MempoolBackend(..), TransactionHash(..), pact5RequestKeyToTransactionHash)
import Chainweb.Mempool.Mempool qualified as Mempool
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact.PactService (runPactService)
import Chainweb.Pact.PactService.ExecBlock (checkTxsDistinct, repeatedTxHashes)
import Chainweb.Pact.Service.BlockValidation (local, newBlock, pactSyncToBlock, validateBlock)
import Chainweb.Pact.Service.PactInProcApi (pactMemPoolAccess)
import Chainweb.Pact.Service.PactQueue (PactQueue, newPactQueue)
import Chainweb.Pact.Types
    ( BlockValidationFailureMsg(..), MemPoolAccess(..), NewBlockFill(..), PactException(..)
    , _Pact5LocalResultLegacy, finalizeBlock, throwIfNoHistory, testPactServiceConfig )
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Payload
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Cut.TestBlockDb
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.Utils (coinModuleName, getTestLogLevel, mempoolInsertPact5, successfulTx)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils (TestPact5CommandResult, withInMemSQLiteResource)
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Version
import Chainweb.Version.Stoa (stoa)
import Chainweb.WebBlockHeaderDB (getWebBlockHeaderDb)
import Chainweb.WebPactExecutionService (mkPactExecutionService)

import Pact.Core.Capabilities
import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Gas.Types
import Pact.Core.PactValue

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "Stoa: a block carries each transaction at most once (StoaAuditFix)"
    [ testGroup "repeatedTxHashes" repeatedTests
    , testCase "stoa: off below the fork height, on at and after it, on every chain" stoaActivation
    , testCase "versions without the fork (StoaAuditFix = ForkNever): never on" testVersionsOff
    , testCaseSteps "without the fork: a block with the same transfer twice is accepted and both copies run"
        (duplicateWithoutFork baseRdb)
    , testCaseSteps "across the fork height: accepted at 19, rejected at 20, the single copy accepted at 20"
        (duplicateAcrossFork baseRdb)
    ]

-- -------------------------------------------------------------------------- --
-- The decision

repeatedTests :: [TestTree]
repeatedTests =
    [ testCase "no values" $ repeatedTxHashes ([] :: [Int]) @?= []
    , testCase "distinct values" $ repeatedTxHashes [1, 2, 3 :: Int] @?= []
    , testCase "one value twice" $ repeatedTxHashes [7, 7 :: Int] @?= [7]
    , testCase "one value three times is listed once" $ repeatedTxHashes [7, 7, 7 :: Int] @?= [7]
    , testCase "repeats not next to each other" $ repeatedTxHashes [1, 2, 3, 2 :: Int] @?= [2]
    , testCase "several, in the order they first repeat" $
        repeatedTxHashes [3, 1, 2, 1, 3, 3, 2 :: Int] @?= [1, 3, 2]
    ]

-- | The 'StoaAuditFix' height of stoa, read from its fork table.
auditFixHeight :: BlockHeight
auditFixHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain (unsafeChainId 0 :: ChainId) of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

hashA, hashB :: TransactionHash
hashA = TransactionHash (SB.toShort "transaction-a-0123456789abcdef01")
hashB = TransactionHash (SB.toShort "transaction-b-0123456789abcdef01")

stoaActivation :: Assertion
stoaActivation = do
    assertBool "the fork is above genesis" (auditFixHeight > 1)
    forM_ (toList (chainIds stoa)) $ \c -> do
        forM_ [BlockHeight 1, BlockHeight 600_000, auditFixHeight - 1] $ \h ->
            assertEqual (show (c, h) <> ": below the fork a repeat is not checked")
                (Right ()) (checkTxsDistinct stoa c h [hashA, hashA])
        forM_ [auditFixHeight, auditFixHeight + 1, auditFixHeight + 1_000_000] $ \h -> do
            assertEqual (show (c, h) <> ": a repeat is rejected")
                (Left [hashA]) (checkTxsDistinct stoa c h [hashA, hashB, hashA])
            assertEqual (show (c, h) <> ": distinct transactions pass")
                (Right ()) (checkTxsDistinct stoa c h [hashA, hashB])
            assertEqual (show (c, h) <> ": an empty block passes")
                (Right ()) (checkTxsDistinct stoa c h [])

testVersionsOff :: Assertion
testVersionsOff =
    forM_ versions $ \ver -> forM_ (toList (chainIds ver)) $ \c ->
        forM_ [BlockHeight 1, BlockHeight 20, auditFixHeight, auditFixHeight + 1_000_000] $ \h ->
            assertEqual (show (_versionName ver, c, h))
                (Right ()) (checkTxsDistinct ver c h [hashA, hashA])
  where
    versions =
        [ mk g
        | mk <- [pact5InstantCpmTestVersion, pact5SlowCpmTestVersion, instantCpmTestVersion, yinTransitionCpmTestVersion]
        , g <- [singletonChainGraph, petersenChainGraph]
        ]

-- -------------------------------------------------------------------------- --
-- Through real blocks

cid :: ChainId
cid = unsafeChainId 0

-- | One chain with its Pact service, mempool and block store.
data Fixture = Fixture
    { _fxVersion :: ChainwebVersion
    , _fxBlockDb :: TestBlockDb
    , _fxMempool :: MempoolBackend Pact5.UnparsedTransaction
    , _fxPactQueue :: PactQueue
    , _fxDuplicate :: IORef Bool
    }

mkFixture :: ChainwebVersion -> RocksDb -> ResourceT IO Fixture
mkFixture ver baseRdb = do
    tdb <- mkTestBlockDb ver baseRdb
    sqlite <- withInMemSQLiteResource
    bhdb <- liftIO $ getWebBlockHeaderDb (_bdbWebBlockHeaderDb tdb) cid
    pactQueue <- liftIO $ newPactQueue 2_000
    pactExecutionServiceVar <- liftIO $ newMVar (mkPactExecutionService pactQueue)
    let mempoolCfg = validatingMempoolConfig cid ver (Mempool.GasLimit 150_000) (Mempool.GasPrice 1e-8) pactExecutionServiceVar
    logLevel <- liftIO getTestLogLevel
    let logger = genericLogger logLevel Text.putStrLn
    mempool <- liftIO $ startInMemoryMempoolTest mempoolCfg
    mempoolConsensus <- liftIO $ mkMempoolConsensus True mempool bhdb (Just (_bdbPayloadDb tdb))
    dupRef <- liftIO $ newIORef False
    let mempoolAccess = duplicating dupRef (pactMemPoolAccess mempoolConsensus logger)
    _ <- Resource.allocate
        (forkIO $ runPactService ver cid logger Nothing pactQueue mempoolAccess bhdb (_bdbPayloadDb tdb) sqlite testPactServiceConfig)
        (\tid -> throwTo tid ThreadKilled)
    let fx = Fixture ver tdb mempool pactQueue dupRef
    -- As in Chainweb.Test.Pact5.PactServiceTest: one empty block with the
    -- current time aligns the mempool's notion of time with block time.
    _ <- liftIO $ mineBlock fx []
    return fx

duplicating :: IORef Bool -> MemPoolAccess -> MemPoolAccess
duplicating dupRef mpa = MemPoolAccess
    { mpaGetBlock = \fill checkTx bh parentHash parentTime -> do
        txs <- mpaGetBlock mpa fill checkTx bh parentHash parentTime
        dup <- readIORef dupRef
        return (if dup then txs <> txs else txs)
    , mpaSetLastHeader = mpaSetLastHeader mpa
    , mpaProcessFork = mpaProcessFork mpa
    , mpaBadlistTx = mpaBadlistTx mpa
    }

withDuplicates :: Fixture -> IO a -> IO a
withDuplicates Fixture{..} = bracket_ (writeIORef _fxDuplicate True) (writeIORef _fxDuplicate False)

tipHeight :: Fixture -> IO BlockHeight
tipHeight Fixture{..} = view blockHeight <$> getParentTestBlockDb _fxBlockDb cid

-- | Have the Pact service produce the next block from the given transactions
-- (an empty block if there are none), and add it to the block store.
produceBlock :: Fixture -> [Pact5.Transaction] -> IO (BlockHeader, PayloadWithOutputs)
produceBlock Fixture{..} txs = do
    ph <- getParentTestBlockDb _fxBlockDb cid
    mempoolClear _fxMempool
    mempoolInsertPact5 _fxMempool CheckedInsert txs
    bip <- throwIfNotPact5 =<< throwIfNoHistory =<<
        newBlock noMiner NewBlockFill (ParentHeader ph) _fxPactQueue
    let payload = finalizeBlock bip
    creationTime <- getCurrentTimeIntegral
    added <- addTestBlockDb _fxBlockDb (succ $ view blockHeight ph) (Nonce 0) (\_ _ -> creationTime) cid payload
    unless added $ assertFailure "failed to add the block"
    (, payload) <$> getParentTestBlockDb _fxBlockDb cid

-- | Mine the next block from the given transactions, have the Pact service
-- validate it, and return its command results.
mineBlock :: Fixture -> [Pact5.Transaction] -> IO (Vector TestPact5CommandResult)
mineBlock fx txs = do
    (hdr, payload) <- produceBlock fx txs
    payload' <- validateBlock hdr (CheckablePayloadWithOutputs payload) (_fxPactQueue fx)
    assertEqual "payloads must not be altered by validateBlock" payload payload'
    forM (_payloadWithOutputsTransactions payload')
        (decodeOrThrow' . LBS.fromStrict . _transactionOutputBytes . snd)

-- | Produce the next block from the given transactions, expect its validation
-- to fail, and take the block back out of the block store: the chain stays
-- where it was. Returns the validation error.
mineRejected :: Fixture -> [Pact5.Transaction] -> IO PactException
mineRejected fx@Fixture{..} txs = do
    cutBefore <- getCutTestBlockDb _fxBlockDb
    parent <- getParentTestBlockDb _fxBlockDb cid
    (hdr, payload) <- produceBlock fx txs
    assertEqual "the produced block carries the transactions as handed over"
        (length txs * 2) (Vector.length (_payloadWithOutputsTransactions payload))
    r <- try @_ @PactException (validateBlock hdr (CheckablePayloadWithOutputs payload) _fxPactQueue)
    setCutTestBlockDb _fxBlockDb cutBefore
    pactSyncToBlock parent _fxPactQueue
    either return (\_ -> assertFailure "the block was accepted") r

mineEmptyTo :: Fixture -> BlockHeight -> IO ()
mineEmptyTo fx h = do
    cur <- tipHeight fx
    when (cur > h) $ assertFailure ("already at " <> show cur <> ", past " <> show h)
    replicateM_ (fromIntegral (h - cur)) (mineBlock fx [])

throwIfNotPact5 :: ForSomePactVersion f -> IO (f Pact5)
throwIfNotPact5 = \case
    ForSomePactVersion Pact5T a -> pure a
    ForSomePactVersion Pact6T _ -> assertFailure "expected a Pact 5 block"

-- | The coin balance of an account at the tip, read with @/local@ (nothing is
-- mined, so reading never changes a balance or the height).
balanceOf :: Fixture -> T.Text -> IO Decimal
balanceOf Fixture{..} account = do
    utx <- buildCwCmdNoParse _fxVersion (defaultCmd cid)
        { _cbRPC = mkExec' ("(coin.get-balance \"" <> account <> "\")") }
    r <- local Nothing Nothing Nothing utx _fxPactQueue
    case r ^? _Pact5LocalResultLegacy . to _crResult of
        Just (PactResultOk (PDecimal d)) -> return d
        _ -> assertFailure ("coin.get-balance: unexpected result " <> show r)

transferPrice :: Decimal
transferPrice = 0.0001

-- | sender00 pays 1.0 to sender01.
transferOne :: CmdBuilder
transferOne = (defaultCmd cid)
    { _cbRPC = mkExec' "(coin.transfer \"sender00\" \"sender01\" 1.0)"
    , _cbSigners =
        [ mkEd25519Signer' sender00
            [ CapToken (QualifiedName "GAS" coinModuleName) []
            , CapToken (QualifiedName "TRANSFER" coinModuleName) [PString "sender00", PString "sender01", PDecimal 1.0]
            ]
        ]
    , _cbGasPrice = GasPrice transferPrice
    , _cbGasLimit = GasLimit (Gas 1_000)
    }

-- | What sender00 pays for the given transfer results: 1.0 and the gas of each.
paid :: Vector TestPact5CommandResult -> Decimal
paid rs = sum [ 1 + fromIntegral (_gas (_crGas r)) * transferPrice | r <- toList rs ]

-- | Both copies ran, as the same transaction.
assertBothCopiesRan :: Pact5.Transaction -> Vector TestPact5CommandResult -> Assertion
assertBothCopiesRan tx rs = do
    assertEqual "the block carries the transfer twice" 2 (Vector.length rs)
    forM_ rs $ \r -> do
        assertEqual "both are the same transaction" (_cmdHash tx) (unRequestKey (_crReqKey r))
        r & successfulTx

duplicateWithoutFork :: RocksDb -> (String -> IO ()) -> Assertion
duplicateWithoutFork baseRdb step = runResourceT $ do
    let ver = pact5InstantCpmTestVersion singletonChainGraph
    fx <- mkFixture ver baseRdb
    liftIO $ do
        balanceBefore <- balanceOf fx "sender00"
        tx <- buildCwCmd ver transferOne
        rs <- withDuplicates fx $ mineBlock fx [tx]
        assertBothCopiesRan tx rs
        balanceAfter <- balanceOf fx "sender00"
        step $ "sender00: " <> show balanceBefore <> " -> " <> show balanceAfter
            <> "; gas of the two copies " <> show (_crGas <$> toList rs)
        assertEqual "sender00 paid the transfer and its gas twice" (balanceBefore - paid rs) balanceAfter

duplicateAcrossFork :: RocksDb -> (String -> IO ()) -> Assertion
duplicateAcrossFork baseRdb step = runResourceT $ do
    let ver = auditFixTransitionCpmTestVersion singletonChainGraph
        forkHeight = BlockHeight 20
    fx <- mkFixture ver baseRdb
    liftIO $ do
        assertEqual "the version has StoaAuditFix at 20"
            (Just (ForkAtBlockHeight forkHeight))
            (ver ^? versionForks . ix StoaAuditFix . atChain cid)
        mineEmptyTo fx (forkHeight - 2)

        step "the block at 19 (below the height): accepted, both copies run"
        b0 <- balanceOf fx "sender00"
        tx19 <- buildCwCmd ver transferOne
        rs19 <- withDuplicates fx $ mineBlock fx [tx19]
        assertBothCopiesRan tx19 rs19
        b1 <- balanceOf fx "sender00"
        assertEqual "sender00 paid twice" (b0 - paid rs19) b1
        tipHeight fx >>= assertEqual "tip" (forkHeight - 1)

        step "the block at 20 (the height): the same shape is rejected, and changes nothing"
        tx20 <- buildCwCmd ver transferOne
        err <- withDuplicates fx $ mineRejected fx [tx20]
        case err of
            BlockValidationFailure (BlockValidationFailureMsg msg) -> do
                step $ "rejected: " <> T.unpack msg
                assertBool "names the check" ("duplicate transaction hashes within block" `T.isInfixOf` msg)
                assertBool "names the height" ("at height 20" `T.isInfixOf` msg)
                assertBool "names the transaction"
                    (toText (pact5RequestKeyToTransactionHash (cmdToRequestKey tx20)) `T.isInfixOf` msg)
            other -> assertFailure ("expected a block validation failure, got " <> show other)
        tipHeight fx >>= assertEqual "still at 19" (forkHeight - 1)
        b2 <- balanceOf fx "sender00"
        assertEqual "the rejected block debited nothing" b1 b2

        step "the block at 20 with the transaction once: accepted, one debit"
        rs20 <- mineBlock fx [tx20]
        assertEqual "one transaction" 1 (Vector.length rs20)
        forM_ rs20 (& successfulTx)
        tipHeight fx >>= assertEqual "tip" forkHeight
        b3 <- balanceOf fx "sender00"
        assertEqual "sender00 paid once" (b2 - paid rs20) b3
        step $ "sender00: " <> show b0 <> " -> " <> show b1 <> " (two copies at 19) -> "
            <> show b2 <> " (rejected block at 20) -> " <> show b3 <> " (one copy at 20)"
