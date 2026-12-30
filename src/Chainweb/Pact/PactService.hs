{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE ViewPatterns #-}
{-# LANGUAGE DataKinds #-}

-- |
-- Module: Chainweb.Pact.PactService
-- Copyright: Copyright © 2018,2019,2020 Kadena LLC.
-- License: See LICENSE file
-- Maintainers: Lars Kuhtz, Emily Pillmore, Stuart Popejoy
-- Stability: experimental
--
-- Pact service for Chainweb
--
module Chainweb.Pact.PactService
    ( initialPayloadState
    , execNewBlock
    , execContinueBlock
    , execValidateBlock
    , execLocal
    , execLookupPactTxs
    , execPreInsertCheckReq
    , execBlockTxHistory
    , execHistoricalLookup
    , execReadOnlyReplay
    , execSyncToBlock
    , runPactService
    , withPactService
    , mkPactServiceEnv
    , execNewGenesisBlock
    ) where

import Control.Concurrent hiding (throwTo)
import Control.Concurrent.Async
import Control.Concurrent.STM
import Control.Exception (AsyncException(ThreadKilled))
import Control.Exception.Safe
import Control.Lens hiding ((:>))
import Control.Monad
import Control.Monad.Reader

import Data.Either
import Data.Int (Int64)
import Data.IORef
import qualified Data.HashMap.Strict as HM
import Data.LogMessage
import Data.Maybe
import Data.Monoid
import Data.Text (Text)
import qualified Data.Text as Text
import Data.Vector (Vector)
import qualified Data.Vector as V
import qualified Data.UUID as UUID
import qualified Data.UUID.V4 as UUID

import System.IO
import System.LogLevel

import Prelude hiding (lookup)

import qualified Streaming as Stream
import qualified Streaming.Prelude as Stream

import qualified Pact.JSON.Encode as J

import qualified Pact.Core.Builtin as Pact5
import qualified Pact.Core.Persistence as Pact5
import qualified Pact.Core.Gas as Pact5
import qualified Pact.Core.Info as Pact5
import qualified Pact.Core.ChainData as Pact5
import qualified Pact.Core.Command.Types as Pact5
import qualified Pact.Core.Command.RPC as Pact5
import qualified Pact.Core.Hash as Pact5


import Chainweb.BlockHash
import Chainweb.BlockHeader
import Chainweb.BlockHeaderDB
import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.Logger
import Chainweb.Mempool.Mempool as Mempool
import Chainweb.Miner.Pact
import Chainweb.Pact.Gas (ParsedInteger(..))

import Chainweb.Pact.Service.PactQueue (PactQueue, getNextRequest)
import Chainweb.Pact.Types
import Chainweb.Pact5.SPV qualified as Pact5
import Chainweb.Payload
import Chainweb.Payload.PayloadStore
import Chainweb.Time
import Chainweb.TreeDB
import Chainweb.Utils hiding (check)
import Chainweb.Version
import Chainweb.Version.Guards (maxBlockGasLimit)
import Utils.Logging.Trace
import Chainweb.Counter
import Data.Time.Clock
import Text.Printf
import Data.Time.Format.ISO8601
import qualified Chainweb.Pact5.Backend.ChainwebPactDb as Pact5
import qualified Data.ByteString.Short as SB
import Data.Coerce (coerce)
import Data.Void
import qualified Chainweb.Pact5.Types as Pact5
import qualified Chainweb.Pact.PactService.Pact5.ExecBlock as Pact5
import qualified Pact.Core.Evaluate as Pact5
import qualified Pact.Core.Names as Pact5
import qualified Chainweb.Pact5.TransactionExec as Pact5
import qualified Chainweb.Pact5.Transaction as Pact5
import Control.Monad.Except
import qualified Chainweb.Pact5.NoCoinbase as Pact5
import qualified Control.Parallel.Strategies as Strategies
import qualified Chainweb.Pact5.Validations as Pact5
import qualified Pact.Core.Errors as Pact5
import Chainweb.Pact.Backend.Types
import qualified Chainweb.Pact.PactService.Checkpointer as Checkpointer
import Chainweb.Pact.PactService.Checkpointer (SomeBlockM(..))
import Control.Monad.Cont (evalContT)
import qualified Data.List.NonEmpty as NonEmpty


runPactService
    :: Logger logger
    => CanReadablePayloadCas tbl
    => ChainwebVersion
    -> ChainId
    -> logger
    -> Maybe (Counter "txFailures")
    -> PactQueue
    -> MemPoolAccess
    -> BlockHeaderDb
    -> PayloadDb tbl
    -> SQLiteEnv
    -> PactServiceConfig
    -> IO ()
runPactService ver cid chainwebLogger txFailuresCounter reqQ mempoolAccess bhDb pdb sqlenv config =
    void $ withPactService ver cid chainwebLogger txFailuresCounter bhDb pdb sqlenv config $ do
        initialPayloadState ver cid
        serviceRequests mempoolAccess reqQ

withPactService
    :: (Logger logger, CanReadablePayloadCas tbl)
    => ChainwebVersion
    -> ChainId
    -> logger
    -> Maybe (Counter "txFailures")
    -> BlockHeaderDb
    -> PayloadDb tbl
    -> SQLiteEnv
    -> PactServiceConfig
    -> PactServiceM logger tbl a
    -> IO (T2 a PactServiceState)
withPactService ver cid chainwebLogger txFailuresCounter bhDb pdb sqlenv config act = do
    Checkpointer.withCheckpointerResources checkpointerLogger sqlenv (_pactPersistIntraBlockWrites config) ver cid $ \checkpointer -> do
        let !pse = mkPactServiceEnv ver chainwebLogger txFailuresCounter bhDb pdb config checkpointer
            !pst = PactServiceState

        runPactServiceM pst pse $ do
            when (_pactFullHistoryRequired config) $ do
                mEarliestBlock <- Checkpointer.getEarliestBlock
                case mEarliestBlock of
                    Nothing -> do
                        pure ()
                    Just (earliestBlockHeight, _) -> do
                        let gHeight = genesisHeight ver cid
                        when (gHeight /= earliestBlockHeight) $ do
                            let msg = J.object
                                    [ "details" J..= J.object
                                        [ "earliest-block-height" J..= J.number (fromIntegral earliestBlockHeight)
                                        , "genesis-height" J..= J.number (fromIntegral gHeight)
                                        ]
                                    , "message" J..= J.text "Your node has been configured\
                                        \ to require the full Pact history; however, the full\
                                        \ history is not available. Perhaps you have compacted\
                                        \ your Pact state?"
                                    ]
                            logError_ chainwebLogger (J.encodeText msg)
                            throwM FullHistoryRequired
                                    { _earliestBlockHeight = earliestBlockHeight
                                    , _genesisHeight = gHeight
                                    }
            -- If the latest header that is stored in the checkpointer was on an
            -- orphaned fork, there is no way to recover it in the call of
            -- 'initalPayloadState.readContracts'. We therefore rewind to the latest
            -- avaliable header in the block header database.
            --
            Checkpointer.exitOnRewindLimitExceeded $ initializeLatestBlock (_pactUnlimitedInitialRewind config)
            act
  where
    pactServiceLogger = setComponent "pact" chainwebLogger
    checkpointerLogger = addLabel ("sub-component", "checkpointer") pactServiceLogger

-- | The environment of a Pact service, built from its configuration and its
-- checkpointer. The block path ('withPactService') and the @/local@ read lane
-- ("Chainweb.Pact.Service.ReadLane") both build it here, so that @/local@ runs
-- under the same settings on either.
--
mkPactServiceEnv
    :: Logger logger
    => ChainwebVersion
    -> logger
    -> Maybe (Counter "txFailures")
    -> BlockHeaderDb
    -> PayloadDb tbl
    -> PactServiceConfig
    -> Checkpointer logger
    -> PactServiceEnv logger tbl
mkPactServiceEnv ver chainwebLogger txFailuresCounter bhDb pdb config checkpointer = PactServiceEnv
    { _psMempoolAccess = Nothing
    , _psCheckpointer = checkpointer
    , _psPdb = pdb
    , _psBlockHeaderDb = bhDb
    , _psReorgLimit = _pactReorgLimit config
    , _psPreInsertCheckTimeout = _pactPreInsertCheckTimeout config
    , _psOnFatalError = defaultOnFatalError (logFunctionText chainwebLogger)
    , _psVersion = ver
    , _psAllowReadsInLocal = _pactAllowReadsInLocal config
    , _psLogger = pactServiceLogger
    , _psGasLogger = gasLogger <$ guard (_pactLogGas config)
    , _psBlockGasLimit = _pactNewBlockGasLimit config
    , _psEnableLocalTimeout = _pactEnableLocalTimeout config
    , _psTxFailuresCounter = txFailuresCounter
    , _psTxTimeLimit = _pactTxTimeLimit config
    }
  where
    pactServiceLogger = setComponent "pact" chainwebLogger
    gasLogger = addLabel ("transaction", "GasLogs") pactServiceLogger

initializeLatestBlock :: (Logger logger) => CanReadablePayloadCas tbl => Bool -> PactServiceM logger tbl ()
initializeLatestBlock unlimitedRewind = Checkpointer.findLatestValidBlockHeader' >>= \case
    Nothing -> return ()
    Just b -> Checkpointer.rewindToIncremental initialRewindLimit (ParentHeader b)
  where
    initialRewindLimit = RewindLimit 1000 <$ guard (not unlimitedRewind)

initialPayloadState
    :: Logger logger
    => CanReadablePayloadCas tbl
    => ChainwebVersion
    -> ChainId
    -> PactServiceM logger tbl ()
initialPayloadState v cid
    | v ^. versionCheats . disablePact = pure ()
    | otherwise = initializeCoinContract v cid $
        v ^?! versionGenesis . genesisBlockPayload . atChain cid

initializeCoinContract
    :: forall tbl logger. (CanReadablePayloadCas tbl, Logger logger)
    => ChainwebVersion
    -> ChainId
    -> PayloadWithOutputs
    -> PactServiceM logger tbl ()
initializeCoinContract v cid pwo = do
    latestBlock <- Checkpointer.getLatestBlock >>= \case
        Nothing -> return Nothing
        Just (_, latestHash) -> do
            latestHeader <- ParentHeader
                <$!> lookupBlockHeader latestHash "initializeCoinContract.findLatestValidBlockHeader"
            return $ Just latestHeader

    case latestBlock of
        Nothing -> do
            logWarnPact "initializeCoinContract: Checkpointer returned no latest block. Starting from genesis."
            validateGenesis
        Just currentBlockHeader ->
            if currentBlockHeader /= ParentHeader genesisHeader
            then
                -- Pact 5 primes no init-module cache; on a Pact-5-at-genesis chain
                -- this branch only ever guarded the (now removed) Pact-4 engine.
                return ()
            else do
                logWarnPact "initializeCoinContract: Starting from genesis."
                validateGenesis
  where
    validateGenesis = void $!
        execValidateBlock mempty genesisHeader (CheckablePayloadWithOutputs pwo)

    genesisHeader :: BlockHeader
    genesisHeader = genesisBlockHeader v cid

-- | Lookup a block header.
--
-- The block header is expected to be either in the block header database or to
-- be the the currently stored '_psParentHeader'. The latter addresses the case
-- when a block has already been validate with 'execValidateBlock' but isn't (yet)
-- available in the block header database. If that's the case two things can
-- happen:
--
-- 1. the header becomes available before the next 'execValidateBlock' call, or
-- 2. the header gets orphaned and the next 'execValidateBlock' call would cause
--    a rewind to an ancestor, which is available in the db.
--
lookupBlockHeader :: BlockHash -> Text -> PactServiceM logger tbl BlockHeader
lookupBlockHeader bhash ctx = do
    bhdb <- view psBlockHeaderDb
    liftIO $! lookupM bhdb bhash `catchAllSynchronous` \e ->
        throwM $ BlockHeaderLookupFailure $
            "failed lookup of parent header in " <> ctx <> ": " <> sshow e

-- | Loop forever, serving Pact execution requests and reponses from the queues
serviceRequests
    :: forall logger tbl. (Logger logger, CanReadablePayloadCas tbl)
    => MemPoolAccess
    -> PactQueue
    -> PactServiceM logger tbl ()
serviceRequests memPoolAccess reqQ = go
  where
    go :: PactServiceM logger tbl ()
    go = do
        PactServiceEnv{_psLogger} <- ask
        logDebugPact "serviceRequests: wait"
        SubmittedRequestMsg msg statusRef <- liftIO $ getNextRequest reqQ
        requestId <- liftIO $ UUID.toText <$> UUID.nextRandom
        let
          logFn :: LogFunction
          logFn = logFunction $ addLabel ("pact-request-id", requestId) _psLogger
        logDebugPact $ "serviceRequests: " <> sshow msg
        case msg of
            CloseMsg ->
                tryOne "execClose" statusRef $ return ()
            LocalMsg (LocalReq localRequest preflight sigVerify readAt) -> do
                trace logFn "Chainweb.Pact.PactService.execLocal" () 0 $
                    tryOne "execLocal" statusRef $
                        execLocal localRequest preflight sigVerify readAt
                go
            NewBlockMsg NewBlockReq {..} -> do
                trace logFn "Chainweb.Pact.PactService.execNewBlock"
                    () 1 $
                    tryOne "execNewBlock" statusRef $
                        execNewBlock memPoolAccess _newBlockMiner _newBlockFill _newBlockParent
                go
            ContinueBlockMsg (ContinueBlockReq bip) -> do
                trace logFn "Chainweb.Pact.PactService.execContinueBlock"
                    () 1 $
                    tryOne "execContinueBlock" statusRef $
                        execContinueBlock memPoolAccess bip
                go
            ValidateBlockMsg ValidateBlockReq {..} -> do
                tryOne "execValidateBlock" statusRef $
                    fmap fst $ trace' logFn "Chainweb.Pact.PactService.execValidateBlock"
                        (\_ -> _valBlockHeader)
                        (\(_, g) -> fromIntegral g)
                        (execValidateBlock memPoolAccess _valBlockHeader _valCheckablePayload)
                go
            LookupPactTxsMsg (LookupPactTxsReq confDepth txHashes) -> do
                trace logFn "Chainweb.Pact.PactService.execLookupPactTxs" ()
                    (length txHashes) $
                    tryOne "execLookupPactTxs" statusRef $
                        execLookupPactTxs confDepth txHashes
                go
            PreInsertCheckMsg (PreInsertCheckReq txs) -> do
                trace logFn "Chainweb.Pact.PactService.execPreInsertCheckReq" ()
                    (length txs) $
                    tryOne "execPreInsertCheckReq" statusRef $
                        execPreInsertCheckReq txs
                go
            BlockTxHistoryMsg (BlockTxHistoryReq bh d) -> do
                trace logFn "Chainweb.Pact.PactService.execBlockTxHistory" bh 1 $
                    tryOne "execBlockTxHistory" statusRef $
                        execBlockTxHistory bh d
                go
            HistoricalLookupMsg (HistoricalLookupReq bh d k) -> do
                trace logFn "Chainweb.Pact.PactService.execHistoricalLookup" bh 1 $
                    tryOne "execHistoricalLookup" statusRef $
                        execHistoricalLookup bh d k
                go
            SyncToBlockMsg SyncToBlockReq {..} -> do
                trace logFn "Chainweb.Pact.PactService.execSyncToBlock" _syncToBlockHeader 1 $
                    tryOne "syncToBlockBlock" statusRef $
                        execSyncToBlock _syncToBlockHeader
                go
            ReadOnlyReplayMsg ReadOnlyReplayReq {..} -> do
                trace logFn "Chainweb.Pact.PactService.execReadOnlyReplay" (_readOnlyReplayLowerBound, _readOnlyReplayUpperBound) 1 $
                    tryOne "readOnlyReplayBlock" statusRef $
                        execReadOnlyReplay _readOnlyReplayLowerBound _readOnlyReplayUpperBound
                go

    tryOne
        :: forall a. Text
        -> TVar (RequestStatus a)
        -> PactServiceM logger tbl a
        -> PactServiceM logger tbl ()
    tryOne which statusRef act =
        evalPactOnThread
        `catches`
            [ Handler $ \(e :: SomeException) -> do
                logErrorPact $ mconcat
                    [ "Received exception running pact service ("
                    , which
                    , "): "
                    , sshow e
                    ]
                liftIO $ throwIO e
            ]
        where
        -- here we start a thread to service the request
        evalPactOnThread :: PactServiceM logger tbl ()
        evalPactOnThread = do
            maybeException <- withPactState $ \run -> do
                goLock <- newEmptyMVar
                finishedLock <- newEmptyMVar
                -- fork a thread to service the request
                bracket
                    (mask_ $ forkIOWithUnmask $ \restore ->
                        -- We wrap this whole block in `tryAsync` because we
                        -- want to ignore `RequestCancelled` exceptions that
                        -- occur while we are waiting on `takeMVar goLock`.
                        --
                        -- Otherwise we get logs like `chainweb-node:
                        -- RequestCancelled`.
                        --
                        -- We don't actually care about whether or not
                        -- `RequestCancelled` was encountered, so we just `void`
                        -- it.
                        void $ tryAsync @_ @RequestCancelled $ flip finally (tryPutMVar finishedLock ()) $ do
                            -- wait until we've been told to start.
                            -- we don't want to start if the request was cancelled
                            -- already
                            takeMVar goLock

                            -- run and report the answer.
                            restore (tryAny (run act)) >>= \case
                                Left ex -> atomically $ writeTVar statusRef (RequestFailed ex)
                                Right r -> atomically $ writeTVar statusRef (RequestDone r)
                    )
                    -- if Pact itself is killed, kill the request thread too.
                    (\tid -> throwTo tid RequestCancelled >> takeMVar finishedLock)
                    (\_tid -> do
                        -- check first if the request has been cancelled before
                        -- starting work on it
                        beforeStarting <- atomically $ do
                            readTVar statusRef >>= \case
                                RequestInProgress -> internalError "request in progress before starting"
                                RequestDone _ -> internalError "request finished before starting"
                                RequestFailed e -> return (Left e)
                                RequestNotStarted -> do
                                    writeTVar statusRef RequestInProgress
                                    return (Right ())
                        case beforeStarting of
                            -- the request has already been cancelled, don't
                            -- start work on it.
                            Left ex -> return (Left ex)
                            Right () -> do
                                -- let the request thread start working
                                putMVar goLock ()
                                -- wait until the request thread has finished
                                atomically $ readTVar statusRef >>= \case
                                    RequestInProgress -> retry
                                    RequestDone _ -> return (Right ())
                                    RequestFailed e -> return (Left e)
                                    RequestNotStarted -> internalError "request not started after starting"
                    )
            case maybeException of
                Left (fromException -> Just AsyncCancelled) -> do
                    logDebugPact "Pact action was cancelled"
                Left (fromException -> Just ThreadKilled) -> do
                    logWarnPact "Pact action thread was killed"
                Left (exn :: SomeException) -> do
                    logErrorPact $ mconcat
                        [ "Received exception running pact service ("
                        , which
                        , "): "
                        , sshow exn
                        ]
                Right () -> return ()

execNewBlock
    :: forall logger tbl. (Logger logger, CanReadablePayloadCas tbl)
    => MemPoolAccess
    -> Miner
    -> NewBlockFill
    -> ParentHeader
    -> PactServiceM logger tbl (Historical (ForSomePactVersion BlockInProgress))
execNewBlock mpAccess miner fill newBlockParent = pactLabel "execNewBlock" $ do
    let pHeight = view blockHeight $ _parentHeader newBlockParent
    let pHash = view blockHash $ _parentHeader newBlockParent
    logInfoPact $ "(parent height = " <> sshow pHeight <> ")"
        <> " (parent hash = " <> sshow pHash <> ")"
    blockGasLimit <- view psBlockGasLimit
    v <- view chainwebVersion
    cid <- view chainId
    Checkpointer.readFrom (Just newBlockParent) $
        SomeBlockM $
            (do
                coinbaseOutput <- Pact5.runCoinbase miner >>= \case
                    Left coinbaseError -> internalError $ "Error during coinbase: " <> sshow coinbaseError
                    Right coinbaseOutput ->
                        -- pretend that coinbase can throw an error, when we know it can't.
                        -- perhaps we can make the Transactions express this, may not be worth it.
                        return $ coinbaseOutput & Pact5.crResult . Pact5._PactResultErr %~ absurd
                hndl <- use Pact5.pbBlockHandle
                let blockInProgress = BlockInProgress
                        { _blockInProgressModuleCache = Pact5NoModuleCache
                        , _blockInProgressHandle = hndl
                        , _blockInProgressParentHeader = Just newBlockParent
                        , _blockInProgressRemainingGasLimit = blockGasLimit
                        , _blockInProgressTransactions = Transactions
                            { _transactionCoinbase = coinbaseOutput
                            , _transactionPairs = mempty
                            }
                        , _blockInProgressMiner = miner
                        , _blockInProgressPactVersion = Pact5T
                        , _blockInProgressChainwebVersion = v
                        , _blockInProgressChainId = cid
                        }
                case fill of
                    NewBlockFill -> ForPact5 <$> Pact5.continueBlock mpAccess blockInProgress
                    NewBlockEmpty -> return (ForPact5 blockInProgress)
            )

execContinueBlock
    :: forall logger tbl pv. (Logger logger, CanReadablePayloadCas tbl)
    => MemPoolAccess
    -> BlockInProgress pv
    -> PactServiceM logger tbl (Historical (BlockInProgress pv))
execContinueBlock mpAccess blockInProgress = pactLabel "execNewBlock" $ do
    Checkpointer.readFrom newBlockParent $
        case _blockInProgressPactVersion blockInProgress of
            Pact5T -> SomeBlockM (Pact5.continueBlock mpAccess blockInProgress)
            -- Pact 6 arm (stubbed, step 4): no Pact6 BlockInProgress is ever
            -- built ('Pact6Fork' is 'ForkNever'), so this is unreachable.
            Pact6T -> error "pact6 arm not wired (execContinueBlock)"
    where
    newBlockParent = _blockInProgressParentHeader blockInProgress

-- | only for use in generating genesis blocks in tools.
--
execNewGenesisBlock
    :: (Logger logger, CanReadablePayloadCas tbl)
    => Miner
    -> Vector Pact5.UnparsedTransaction
    -> PactServiceM logger tbl PayloadWithOutputs
execNewGenesisBlock miner newTrans = pactLabel "execNewGenesisBlock" $ do
    historicalBlock <- Checkpointer.readFrom Nothing $ SomeBlockM $
        (do
            v <- view chainwebVersion
            cid <- view chainId
            let mempoolAccess = mempty
                    { mpaGetBlock = \bf pbc bh bhash _bheader -> do
                        if _bfCount bf == 0
                        then do
                            maybeInvalidTxs <- pbc bh bhash newTrans
                            validTxs <- case partitionEithers (V.toList maybeInvalidTxs) of
                                ([], validTxs) -> return validTxs
                                (errs, _) -> throwM $ Pact5GenesisCommandsInvalid errs
                            V.fromList validTxs `Strategies.usingIO` traverse Strategies.rseq
                        else do
                            return V.empty
                    }
            startHandle <- use Pact5.pbBlockHandle
            let bipStart = BlockInProgress
                    { _blockInProgressHandle = startHandle
                    , _blockInProgressMiner = miner
                    , _blockInProgressModuleCache = Pact5NoModuleCache
                    , _blockInProgressPactVersion = Pact5T
                    , _blockInProgressParentHeader = Nothing
                    , _blockInProgressChainwebVersion = v
                    , _blockInProgressChainId = cid
                    -- fake gas limit, gas is free for genesis
                    , _blockInProgressRemainingGasLimit = GasLimit (ParsedInteger 999_999_999)
                    , _blockInProgressTransactions = Transactions
                        { _transactionCoinbase = absurd <$> Pact5.noCoinbase
                        , _transactionPairs = mempty
                        }
                    }
            results <- Pact5.continueBlock mempoolAccess bipStart
            return $! finalizeBlock results
        )
    case historicalBlock of
        NoHistory -> internalError "PactService.execNewGenesisBlock: Impossible error, unable to rewind before genesis"
        Historical block -> return block

execReadOnlyReplay
    :: forall logger tbl
    . (Logger logger, CanReadablePayloadCas tbl)
    => BlockHeader
    -> Maybe BlockHeader
    -> PactServiceM logger tbl ()
execReadOnlyReplay lowerBound maybeUpperBound = pactLabel "execReadOnlyReplay" $ do
    ParentHeader cur <- Checkpointer.findLatestValidBlockHeader
    logger <- view psLogger
    bhdb <- view psBlockHeaderDb
    pdb <- view psPdb
    v <- view chainwebVersion
    cid <- view chainId
    -- lower bound must be an ancestor of upper.
    upperBound <- case maybeUpperBound of
        Just upperBound -> do
            liftIO (ancestorOf bhdb (view blockHash lowerBound) (view blockHash upperBound)) >>=
                flip unless (internalError "lower bound is not an ancestor of upper bound")

            -- upper bound must be an ancestor of latest header.
            liftIO (ancestorOf bhdb (view blockHash upperBound) (view blockHash cur)) >>=
                flip unless (internalError "upper bound is not an ancestor of latest header")

            return upperBound
        Nothing -> do
            liftIO (ancestorOf bhdb (view blockHash lowerBound) (view blockHash cur)) >>=
                flip unless (internalError "lower bound is not an ancestor of latest header")

            return cur
    liftIO $ logFunctionText logger Info $ "pact db replaying between blocks "
        <> sshow (view blockHeight lowerBound, view blockHash lowerBound) <> " and "
        <> sshow (view blockHeight upperBound, view blockHash upperBound)

    let genHeight = genesisHeight v cid
    -- we don't want to replay the genesis header in here.
    let lowerHeight = max (succ genHeight) (view blockHeight lowerBound)
    withPactState $ \runPact ->
        liftIO $ getBranchIncreasing bhdb upperBound (int lowerHeight) $ \blocks -> do
            heightRef <- newIORef lowerHeight
            withAsync (heightProgress lowerHeight (view blockHeight upperBound) heightRef (logInfo_ logger)) $ \_ -> do
                blocks
                    & Stream.hoist liftIO
                    & play bhdb pdb heightRef runPact
    where

    play
        :: CanReadablePayloadCas tbl
        => BlockHeaderDb
        -> PayloadDb tbl
        -> IORef BlockHeight
        -> (forall a. PactServiceM logger tbl a -> IO a)
        -> Stream.Stream (Stream.Of BlockHeader) IO r
        -> IO r
    play bhdb pdb heightRef runPact blocks = do
        logger <- runPact $ view psLogger
        validationFailedRef <- newIORef False
        r <- blocks & Stream.mapM_ (\bh -> do
            bhParent <- liftIO $ lookupParentM GenesisParentThrow bhdb bh
            let
                printValidationError (BlockValidationFailure (BlockValidationFailureMsg m)) = do
                    writeIORef validationFailedRef True
                    logFunctionText logger Error m
                printValidationError e = throwM e
                handleMissingBlock NoHistory = throwM $ BlockHeaderLookupFailure $
                    "execReadOnlyReplay: missing block: " <> sshow bh
                handleMissingBlock (Historical ()) = return ()
            payload <- liftIO $ fromJuste <$>
                lookupPayloadWithHeight pdb (Just $ view blockHeight bh) (view blockPayloadHash bh)
            let isPayloadEmpty = V.null (_payloadWithOutputsTransactions payload)
            let isUpgradeBlock = isJust $ _chainwebVersion bhdb ^? versionUpgrades . atChain (_chainId bhdb) . ix (view blockHeight bh)
            liftIO $ writeIORef heightRef (view blockHeight bh)
            unless (isPayloadEmpty && not isUpgradeBlock)
                $ handle printValidationError
                $ (handleMissingBlock =<<)
                $ runPact
                $ Checkpointer.readFrom (Just $ ParentHeader bhParent) $
                    SomeBlockM
                        (void $ Pact5.execExistingBlock bh (CheckablePayloadWithOutputs payload))
            )
        validationFailed <- readIORef validationFailedRef
        when validationFailed $
            throwM $ BlockValidationFailure $ BlockValidationFailureMsg "Prior block validation errors"
        return r

    heightProgress :: BlockHeight -> BlockHeight -> IORef BlockHeight -> (Text -> IO ()) -> IO ()
    heightProgress initialHeight endHeight ref logFun = do
        heightAndRateRef <- newIORef (initialHeight, 0.0 :: Double)
        let delayMicros = 20_000_000
        liftIO $ threadDelay (delayMicros `div` 2)
        forever $ do
            liftIO $ threadDelay delayMicros
            (lastHeight, oldRate) <- readIORef heightAndRateRef
            now' <- getCurrentTime
            currentHeight <- readIORef ref
            let blocksPerSecond
                    = 0.8
                        * oldRate
                    + 0.2
                        * fromIntegral (currentHeight - lastHeight)
                        / (fromIntegral delayMicros / 1_000_000)
            writeIORef heightAndRateRef (currentHeight, blocksPerSecond)
            let est =
                    flip addUTCTime now'
                        $ realToFrac @Double @NominalDiffTime
                        $ fromIntegral @BlockHeight @Double
                            (endHeight - initialHeight)
                        / blocksPerSecond
            logFun
                $ Text.pack $ printf "height: %d | rate: %.1f blocks/sec | est. %s"
                        (fromIntegral @BlockHeight @Int $ currentHeight - initialHeight)
                        blocksPerSecond
                        (formatShow iso8601Format est)

execLocal
    :: (Logger logger, CanReadablePayloadCas tbl)
    => Pact5.UnparsedTransaction
    -> Maybe LocalPreflightSimulation
    -- ^ preflight flag
    -> Maybe LocalSignatureVerification
    -- ^ turn off signature verification checks?
    -> LocalReadAt
    -- ^ where to read: rewind depth, height, batch anchor
    -> PactServiceM logger tbl LocalResult
execLocal cwtx preflight sigVerify readAt = pactLabel "execLocal" $ do

    e@PactServiceEnv{..} <- ask

    let !cmd = view Pact5.payloadObj <$> cwtx
        !v = _chainwebVersion e
        !cid = _chainId e

    bhdb <- view psBlockHeaderDb

    -- when no depth is defined, treat
    -- withCheckpointerRewind as readFrom
    -- (i.e. setting rewind to 0).
    let rewindDepth = maybe 0 _rewindDepth (_localReadDepth readAt)

    let timeoutLimit
            | _psEnableLocalTimeout = Just (2 * 1_000_000)
            | otherwise = Nothing

    -- The gas limit the command asked for, used as the reported gas on the
    -- error paths below exactly as before the carrier swap.
    let !requestedGas = case cmd ^. Pact5.cmdPayload . Pact5.pMeta . to Pact5._pmGasLimit of
            Pact5.GasLimit g -> g

    let localPact5 = do
            ph <- view psParentHeader
            let pact5RequestKey = Pact5.RequestKey (Pact5._cmdHash cwtx)
            evalContT $ withEarlyReturn $ \earlyReturn -> do
                -- The mempool carrier is now a Pact-5 command, so the old
                -- Pact-4 -> Pact-5 conversion arm (and the "parsing
                -- compatibility mismatch" result it could produce) is gone;
                -- only a genuine parse error remains.
                --
                -- From the StoaAuditFix fork on, the parse of the code is gas,
                -- within the gas limit, as in a block; checked on the code
                -- text, before the parse ('Pact5.parseGasRule').
                forM_ (Pact5.parseGasRule v cid (succ (view blockHeight (_parentHeader ph))) cwtx) $ \err ->
                    earlyReturn $ review _MetadataValidationFailure (pure err)
                pact5Cmd <- case Pact5.parseUnparsedTransaction cwtx of
                    -- nothing was metered: the code did not parse
                    Left (fmap Pact5.spanInfoToLineInfo -> parseError) ->
                        earlyReturn $ localResultLegacy (Pact5.Gas 0) Pact5.CommandResult
                            { _crReqKey = pact5RequestKey
                            , _crTxId = Nothing
                            , _crResult = Pact5.PactResultErr $
                                Pact5.pactErrorToOnChainError parseError
                            , _crGas = requestedGas
                            , _crLogs = Nothing
                            , _crContinuation = Nothing
                            , _crMetaData = Nothing
                            , _crEvents = []
                            }
                    Right pact5Cmd -> return pact5Cmd

                -- this is just one of our metadata validation passes.
                -- in preflight, we do another one, which replicates some of this work;
                -- TODO: unify preflight, newblock, and validateblock tx metadata validation
                case (preflight, sigVerify) of
                    (_, Just NoVerify) -> do
                        let payloadBS = SB.fromShort (Pact5._cmdPayload $ view Pact5.payloadBytes <$> cwtx)
                        let validated = Pact5.verifyHash (Pact5._cmdHash pact5Cmd) payloadBS
                        case validated of
                            Left err -> earlyReturn $
                                review _MetadataValidationFailure $ NonEmpty.singleton $ Text.pack err
                            Right _ -> return ()
                    _ -> do
                        let validated = Pact5.assertCommand pact5Cmd
                        case validated of
                            Left err -> earlyReturn $
                                review _MetadataValidationFailure (pure $ displayAssertCommandError err)
                            Right () -> return ()

                let txCtx = Pact5.TxContext ph noMiner
                let spvSupport = Pact5.pactSPV bhdb (_parentHeader ph)
                -- Without preflight, /local runs with at most the gas that a
                -- block may use (the version's maximum block gas limit), and
                -- answers more as preflight answers it. (Preflight checks the
                -- node's own block gas limit, which is at most that.)
                when (preflight /= Just PreflightSimulation) $
                    forM_ (maxBlockGasLimit v (Pact5.ctxParentForkNumber txCtx) (Pact5.ctxCurrentBlockHeight txCtx)) $ \maxGas ->
                        when (toInteger (Pact5._gas requestedGas) > toInteger maxGas) $
                            earlyReturn $ review _MetadataValidationFailure
                                (pure "Transaction Gas limit exceeds block gas limit")
                case preflight of
                    Just PreflightSimulation -> do
                        -- preflight needs to do additional checks on the metadata
                        -- to match on-chain tx validation
                        lift (Pact5.liftPactServiceM (Pact5.assertPreflightMetadata (view Pact5.payloadObj <$> pact5Cmd) txCtx sigVerify)) >>= \case
                            Left err -> earlyReturn $ review _MetadataValidationFailure err
                            Right () -> return ()
                        let initialGas = Pact5.initialGasOf v cid (Pact5.ctxCurrentBlockHeight txCtx) (Pact5.ctxParentForkNumber txCtx) pact5Cmd
                        let cmd5 = view Pact5.payloadObj <$> pact5Cmd
                        gasEnv <- liftIO $ Pact5.cmdGasEnv _psGasLogger cmd5
                        applyCmdResult <- lift $ Pact5.pactTransaction Nothing (\dbEnv ->
                            Pact5.applyCmdWithGasEnv gasEnv
                                _psLogger _psGasLogger dbEnv
                                txCtx (TxBlockIdx 0) spvSupport initialGas cmd5
                                )
                        gasConsumed <- liftIO $ Pact5.readGasConsumed cmd5 gasEnv
                        commandResult <- case applyCmdResult of
                            Left err ->
                                earlyReturn $ localResultWithWarns gasConsumed Pact5.CommandResult
                                    { _crReqKey = pact5RequestKey
                                    , _crTxId = Nothing
                                    , _crResult = Pact5.PactResultErr $
                                        Pact5.PactOnChainError
                                            -- the only legal error type, once chainweaver is really gone, we
                                            -- can use a real error type
                                            (Pact5.ErrorType "EvalError")
                                            (Pact5.mkBoundedText $ prettyPact5GasPurchaseFailure err)
                                            (Pact5.LocatedErrorInfo Pact5.TopLevelErrorOrigin Pact5.noInfo)
                                    , _crGas = requestedGas
                                    , _crLogs = Nothing
                                    , _crContinuation = Nothing
                                    , _crMetaData = Nothing
                                    , _crEvents = []
                                    }
                                    []
                            Right commandResult -> return commandResult
                        let pact5Pm = pact5Cmd ^. Pact5.cmdPayload . Pact5.payloadObj . Pact5.pMeta
                        let metadata = J.toJsonViaEncode $ Pact5.StableEncoding $ Pact5.ctxToPublicData pact5Pm txCtx
                        let commandResult' = hashPact5TxLogs $ set Pact5.crMetaData (Just metadata) commandResult
                        -- TODO: once Pact 5 has warnings, include them here.
                        pure $ localResultWithWarns gasConsumed
                            (Pact5.pactErrorToOnChainError <$> commandResult')
                            []
                    _ -> lift $ do
                        -- default is legacy mode: use applyLocal, don't buy gas, don't do any
                        -- metadata checks beyond signature and hash checking
                        let cmd5 = view Pact5.payloadObj <$> pact5Cmd
                        gasEnv <- liftIO $ Pact5.cmdGasEnv _psGasLogger cmd5
                        cr <- Pact5.pactTransaction Nothing $ \dbEnv -> do
                            fmap Pact5.pactErrorToOnChainError <$> Pact5.applyLocalWithGasEnv gasEnv _psLogger dbEnv txCtx spvSupport cmd5
                        gasConsumed <- liftIO $ Pact5.readGasConsumed cmd5 gasEnv
                        pure $ localResultLegacy gasConsumed (hashPact5TxLogs cr)

    -- the call notes the block it reads at in its batch's anchor, if it has
    -- one, before it runs its command
    let readLocal = SomeBlockM $ do
            forM_ (_localReadAnchor readAt) $ \anchor -> do
                ph <- view psParentHeader
                liftIO $ setLocalAnchorBlock anchor ph
            localPact5

    anchored <- liftIO $ join <$> traverse localAnchorBlock (_localReadAnchor readAt)

    let doLocal = case (anchored, _localReadHeight readAt) of
            -- a later call of a batch: the block that its first call read at
            (Just ph, _) -> Checkpointer.readFrom (Just ph) readLocal <&> \case
                Historical r -> r
                NoHistory -> review _MetadataValidationFailure $ pure $
                    "the block that this batch reads at, at height "
                    <> sshow (view blockHeight (_parentHeader ph))
                    <> ", is no longer on the chain; run the batch again"
            (Nothing, Just height) -> Checkpointer.readFromHeight height readLocal <&> \case
                Right r -> r
                Left (lowest, latest)
                    | height > latest -> review _MetadataValidationFailure $ pure $
                        "this chain has no block at height " <> sshow height
                        <> " yet: its latest block is at height " <> sshow latest
                    | otherwise -> review _MetadataValidationFailure $ pure $
                        "this chain has no block at height " <> sshow height
                        <> ": its first block is at height " <> sshow lowest
            (Nothing, Nothing) -> Checkpointer.readFromNthParent (fromIntegral rewindDepth) readLocal

    case timeoutLimit of
        Nothing -> doLocal
        Just limit -> withPactState $ \run -> timeoutYield limit (run doLocal) >>= \case
            Just r -> pure r
            Nothing -> do
                logError_ _psLogger $ "Local action timed out for cwtx:\n" <> sshow cwtx
                pure $ review _LocalTimeout ()

execSyncToBlock
    :: (CanReadablePayloadCas tbl, Logger logger)
    => BlockHeader
    -> PactServiceM logger tbl ()
execSyncToBlock targetHeader = pactLabel "execSyncToBlock" $ do
    latestHeader <- Checkpointer.findLatestValidBlockHeader' >>= maybe failNonGenesisOnEmptyDb return
    if latestHeader == targetHeader
    then do
        logInfoPact $ "checkpointer at checkpointer target"
            <> ". target height: " <> sshow (view blockHeight latestHeader)
            <> "; target hash: " <> blockHashToText (view blockHash latestHeader)
    else do
        logInfoPact $ "rewind to checkpointer target"
                <> ". current height: " <> sshow (view blockHeight latestHeader)
                <> "; current hash: " <> blockHashToText (view blockHash latestHeader)
                <> "; target height: " <> sshow targetHeight
                <> "; target hash: " <> blockHashToText targetHash
        Checkpointer.rewindToIncremental Nothing (ParentHeader targetHeader)
    where
    targetHeight = view blockHeight targetHeader
    targetHash = view blockHash targetHeader
    failNonGenesisOnEmptyDb = error "impossible: playing non-genesis block to empty DB"

-- | Validate a mined block `(headerToValidate, payloadToValidate).
-- Note: The BlockHeader here is the header of the block being validated.
-- To do this, we atomically:
-- - determine if the block is on a different fork from the checkpointer's
--   current latest block, and execute all of the blocks on that fork if so,
--   all the way to the parent of the block we're validating.
-- - run the Pact transactions in the block.
-- - commit the result to the database.
--
execValidateBlock
    :: (CanReadablePayloadCas tbl, Logger logger)
    => MemPoolAccess
    -> BlockHeader
    -> CheckablePayload
    -> PactServiceM logger tbl (PayloadWithOutputs, Int64)
        -- ^ the payload and the total gas used by the block
execValidateBlock memPoolAccess headerToValidate payloadToValidate = pactLabel "execValidateBlock" $ do
    bhdb <- view psBlockHeaderDb
    payloadDb <- view psPdb
    v <- view chainwebVersion
    cid <- view chainId
    RewindLimit reorgLimit <- view psReorgLimit

    -- The parent block header must be available in the block header database.
    parentOfHeaderToValidate <- getTarget

    -- Add block-hash to the logs if presented
    let logBlockHash =
            localLabelPact ("block-hash", blockHashToText (view blockParent headerToValidate))

    logBlockHash $ do
        currHeader <- Checkpointer.findLatestValidBlockHeader'
        -- find the common ancestor of the new block and our current block
        commonAncestor <- liftIO $ case (currHeader, parentOfHeaderToValidate) of
            (Just currHeader', Just ph) ->
                Just <$> forkEntry bhdb currHeader' (_parentHeader ph)
            _ ->
                return Nothing
        -- check that we don't exceed the rewind limit. for the purpose
        -- of this check, the genesis block and the genesis parent
        -- have the same height.
        let !currHeight = maybe (genesisHeight v cid) (view blockHeight) currHeader
        let !ancestorHeight = maybe (genesisHeight v cid) (view blockHeight) commonAncestor
        let !rewindLimitSatisfied = ancestorHeight + fromIntegral reorgLimit >= currHeight
        unless rewindLimitSatisfied $
            throwM $ RewindLimitExceeded
                (RewindLimit reorgLimit)
                currHeader
                commonAncestor
        -- get all blocks on the fork we're going to play, up to the parent
        -- of the block we're validating
        let withForkBlockStream kont = case parentOfHeaderToValidate of
                Nothing ->
                    -- we're validating a genesis block, so there are no fork blocks to speak of.
                    kont (pure ())
                Just (ParentHeader parentHeaderOfHeaderToValidate) ->
                    let forkStartHeight = maybe (genesisHeight v cid) (succ . view blockHeight) commonAncestor
                    in getBranchIncreasing bhdb parentHeaderOfHeaderToValidate (fromIntegral forkStartHeight) kont

        ((), results) <-
            withPactState $ \runPact ->
                withForkBlockStream $ \forkBlockHeaders -> do

                    -- given a header for a block in the fork, fetch its payload
                    -- and run its transactions, validating its hashes
                    let runForkBlockHeaders = forkBlockHeaders & Stream.map (\forkBh -> do
                            payload <- liftIO $ lookupPayloadWithHeight payloadDb (Just $ view blockHeight forkBh) (view blockPayloadHash forkBh) >>= \case
                                Nothing -> internalError
                                    $ "execValidateBlock: lookup of payload failed"
                                    <> ". BlockPayloadHash: " <> encodeToText (view blockPayloadHash forkBh)
                                    <> ". Block: " <> encodeToText (ObjectEncoded forkBh)
                                Just x -> return $ payloadWithOutputsToPayloadData x
                            SomeBlockM
                                (void $ Pact5.execExistingBlock forkBh (CheckablePayload payload))
                            return ([], forkBh)
                            )

                    -- run the new block, the one we're validating, and
                    -- validate its hashes
                    let runThisBlock = Stream.yield $ SomeBlockM
                            (do
                                !(gas, pwo) <- Pact5.execExistingBlock headerToValidate payloadToValidate
                                return ([(fromIntegral (Pact5._gas gas), pwo)], headerToValidate)
                            )

                    -- here we rewind to the common ancestor block, run the
                    -- transactions in all of its child blocks until the parent
                    -- of the block we're validating, then run the block we're
                    -- validating.
                    runPact $ Checkpointer.restoreAndSave
                        (ParentHeader <$> commonAncestor)
                        (runForkBlockHeaders >> runThisBlock)
        let logRewind =
                -- we consider a fork of height more than 3 to be notable.
                if ancestorHeight + 3 < currHeight
                then logWarnPact
                else logDebugPact
        logRewind $
            "execValidateBlock: rewound " <> sshow (currHeight - ancestorHeight) <> " blocks"
        (totalGasUsed, result) <- case results of
            [r] -> return r
            _ -> internalError "execValidateBlock: wrong number of block results returned from _cpRestoreAndSave."

        -- update mempool
        --
        -- Using the parent isn't optimal, since it doesn't delete the txs of
        -- `currHeader` from the set of pending tx. The reason for this is that the
        -- implementation 'mpaProcessFork' uses the chain database and at this point
        -- 'currHeader' is generally not yet available in the database. It would be
        -- possible to extract the txs from the result and remove them from the set
        -- of pending txs. However, that would add extra complexity and at little
        -- gain.
        --
        case parentOfHeaderToValidate of
            Nothing -> return ()
            Just (ParentHeader p) -> liftIO $ do
                mpaProcessFork memPoolAccess p
                mpaSetLastHeader memPoolAccess p

        return (result, totalGasUsed)

    where
    getTarget
        | isGenesisBlockHeader headerToValidate = return Nothing
        | otherwise = Just . ParentHeader
            <$> lookupBlockHeader (view blockParent headerToValidate) "execValidateBlock"
                -- It is up to the user of pact service to guaranteed that this
                -- succeeds. If this fails it usually means that the block
                -- header database is corrupted.

execBlockTxHistory
    :: Logger logger
    => BlockHeader
    -> Pact5.Domain Pact5.RowKey Pact5.RowData Pact5.CoreBuiltin Pact5.Info
    -> PactServiceM logger tbl (Historical BlockTxHistory)
execBlockTxHistory bh d =
    pactLabel "execBlockTxHistory" $ Checkpointer.getBlockHistory bh d

execHistoricalLookup
    :: Logger logger
    => BlockHeader
    -> Pact5.Domain Pact5.RowKey Pact5.RowData Pact5.CoreBuiltin Pact5.Info
    -> Pact5.RowKey
    -> PactServiceM logger tbl (Historical (Maybe (Pact5.TxLog Pact5.RowData)))
execHistoricalLookup bh d k =
    pactLabel "execHistoricalLookup" $ Checkpointer.lookupHistorical bh d k

execPreInsertCheckReq
    :: (CanReadablePayloadCas tbl, Logger logger)
    => Vector Pact5.UnparsedTransaction
    -> PactServiceM logger tbl (Vector (Maybe Mempool.InsertError))
execPreInsertCheckReq txs = pactLabel "execPreInsertCheckReq" $ do
    let requestKeys = V.map Pact5.cmdToRequestKey txs
    logInfoPact $ "(request keys = " <> sshow requestKeys <> ")"
    psEnv <- ask
    logger <- view psLogger
    let timeoutLimit = fromIntegral $ (\(Micros n) -> n) $ _psPreInsertCheckTimeout psEnv
    let act = Checkpointer.readFromLatest $ SomeBlockM $
            (do
                db <- view psBlockDbEnv
                ph <- view psParentHeader
                v <- view chainwebVersion
                cid <- view chainId
                initialBlockHandle <- use Pact5.pbBlockHandle
                let
                    parentTime = ParentCreationTime (view blockCreationTime $ _parentHeader ph)
                    currHeight = succ $ view blockHeight $ _parentHeader ph
                    isGenesis = False
                forM txs $ \tx ->
                    fmap (either Just (\_ -> Nothing)) $ runExceptT $ do
                        -- it's safe to use initialBlockHandle here because it's
                        -- only used to check for duplicate pending txs in a block
                        pact5Tx <- mapExceptT liftIO $ Pact5.validateRawChainwebTx
                            logger v cid db initialBlockHandle parentTime currHeight isGenesis tx
                        let logger' = addLabel ("transaction", "attemptBuyGas") logger
                        ExceptT $ Pact5.pactTransaction Nothing $ \pactDb -> runExceptT $ do
                            let txCtx = Pact5.TxContext ph noMiner
                            -- Note: `mempty` is fine here for the milligas limit. `buyGas` sets its own limit
                            -- by necessity
                            gasEnv <- liftIO $ Pact5.mkTableGasEnv (Pact5.MilliGasLimit mempty) Pact5.GasLogsDisabled
                            liftIO (Pact5.buyGas logger' gasEnv pactDb txCtx (view Pact5.payloadObj <$> pact5Tx)) >>= \case
                                Left err -> do
                                    throwError $ InsertErrorBuyGas $ prettyPact5GasPurchaseFailure $ BuyGasError (Pact5.cmdToRequestKey pact5Tx) err
                                Right (_ :: Pact5.EvalResult) -> return ()

                            -- check if the continuation is continuing a defpact that has already finished
                            case pact5Tx ^? Pact5.cmdPayload . Pact5.payloadObj . Pact5.pPayload . Pact5._Continuation of
                                Just contMsg -> do
                                    let pactId = Pact5._cmPactId contMsg
                                    defPactState <- liftIO $ Pact5.ignoreGas (Pact5.LineInfo 0) $ Pact5._pdbRead pactDb Pact5.DDefPacts pactId
                                    let isComplete = defPactState == Just Nothing
                                    when isComplete $
                                        throwError (InsertErrorDefPactComplete (sshow pactId))
                                Nothing -> return ()
            )
    withPactState $ \run ->
        timeoutYield timeoutLimit (run act) >>= \case
            Just r -> do
                logDebug_ logger $ "Mempool pre-insert check result: " <> sshow r
                pure r
            Nothing -> do
                logError_ logger $ "Mempool pre-insert check timed out for txs:\n" <> sshow txs
                let result = V.map (const $ Just Mempool.InsertErrorTimedOut) txs
                logDebug_ logger $ "Mempool pre-insert check result: " <> sshow result
                pure result

execLookupPactTxs
    :: (CanReadablePayloadCas tbl, Logger logger)
    => Maybe ConfirmationDepth
    -> Vector SB.ShortByteString
    -> PactServiceM logger tbl (HM.HashMap SB.ShortByteString (T2 BlockHeight BlockHash))
execLookupPactTxs confDepth txs = pactLabel "execLookupPactTxs" $ do
    if V.null txs then return mempty else go
    where
    go = Checkpointer.readFromNthParent (maybe 0 (fromIntegral . _confirmationDepth) confDepth) $
        SomeBlockM
        (do
            dbenv <- view psBlockDbEnv
            fmap (HM.mapKeys coerce) $ liftIO $ Pact5.lookupPactTransactions dbenv (coerce txs)
        )

pactLabel :: (Logger logger) => Text -> PactServiceM logger tbl x -> PactServiceM logger tbl x
pactLabel lbl x = localLabelPact ("pact-request", lbl) x
