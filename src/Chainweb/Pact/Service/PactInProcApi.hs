{-# LANGUAGE DataKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Pact.Service.PactInProcApi
-- Copyright: Copyright © 2018 Kadena LLC.
-- License: See LICENSE file
-- Maintainer: Mark Nichols <mark@kadena.io>
-- Stability: experimental
--
-- Pact execution (in-process) API for Chainweb

module Chainweb.Pact.Service.PactInProcApi
    ( withPactService
    , withPactService'
    , pactMemPoolAccess
    ) where

import Control.Concurrent.Async
import Control.Monad (unless)

import Data.IORef
import Data.Vector (Vector)

import System.LogLevel

import Chainweb.BlockHash
import Chainweb.BlockHeader
import Chainweb.BlockHeaderDB
import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.Logger
import Chainweb.Mempool.Consensus
import Chainweb.Mempool.Mempool

import Chainweb.Pact.Backend.Utils
import Chainweb.Pact.Types
import qualified Chainweb.Pact.PactService as PS
import Chainweb.Pact.Service.PactQueue
import Chainweb.Payload.PayloadStore
import qualified Chainweb.Pact5.Transaction as Pact5
import Chainweb.Utils
import Chainweb.Version

import Data.LogMessage

import GHC.Stack (HasCallStack)
import Chainweb.Counter (Counter)
import Chainweb.BlockCreationTime
import Chainweb.Pact.Backend.Types

-- | Initialization for Pact (in process) Api
withPactService
    :: CanReadablePayloadCas tbl
    => Logger logger
    => ChainwebVersion
    -> ChainId
    -> logger
    -> Maybe (Counter "txFailures")
    -> MempoolConsensus
    -> BlockHeaderDb
    -> PayloadDb tbl
    -> FilePath
    -> PactServiceConfig
    -> (PactQueue -> IO a)
    -> IO a
withPactService ver cid logger txFailuresCounter mpc bhdb pdb pactDbDir config action =
    withSqliteDb cid logger pactDbDir (_pactResetDb config) $ \sqlenv ->
        withPactService' ver cid logger txFailuresCounter mpa bhdb pdb sqlenv config action
  where
    mpa = pactMemPoolAccess mpc $ addLabel ("sub-component", "MempoolAccess") logger

-- | Alternate Initialization for Pact (in process) Api, only used directly in
--   tests to provide memPool with test transactions
withPactService'
    :: CanReadablePayloadCas tbl
    => Logger logger
    => HasCallStack
    => ChainwebVersion
    -> ChainId
    -> logger
    -> Maybe (Counter "txFailures")
    -> MemPoolAccess
    -> BlockHeaderDb
    -> PayloadDb tbl
    -> SQLiteEnv
    -> PactServiceConfig
    -> (PactQueue -> IO a)
    -> IO a
withPactService' ver cid logger txFailuresCounter memPoolAccess bhDb pdb sqlenv config action = do
    reqQ <- newPactQueue (_pactQueueSize config)
    race (concurrently_ (monitor reqQ) (server reqQ)) (action reqQ) >>= \case
        Left () -> error "Chainweb.Pact.Service.PactInProcApi: pact service terminated unexpectedly"
        Right a -> return a
  where
    server reqQ = runForever logg "pact-service"
        $ PS.runPactService ver cid logger txFailuresCounter reqQ memPoolAccess bhDb pdb sqlenv config
    logg = logFunction logger
    monitor = runPactServiceQueueMonitor $ addLabel ("sub-component", "PactQueue") logger

runPactServiceQueueMonitor :: Logger logger => logger ->  PactQueue -> IO ()
runPactServiceQueueMonitor l pq = do
    let lf = logFunction l
    runForeverThrottled lf "Chainweb.Pact.Service.PactInProcApi.runPactServiceQueueMonitor" 10 (10 * mega) $ do
            queueStats <- getPactQueueStats pq
            logFunctionText l Debug "got latest set of stats from PactQueueMonitor"
            logFunctionJson l Info queueStats
            resetPactQueueStats pq
            approximateThreadDelay 60_000_000 {- 1 minute -}

pactMemPoolAccess
    :: Logger logger
    => MempoolConsensus
    -> logger
    -> MemPoolAccess
pactMemPoolAccess mpc logger = MemPoolAccess
    { mpaGetBlock = pactMemPoolGetBlock mpc logger
    , mpaSetLastHeader = pactMempoolSetLastHeader mpc logger
    , mpaProcessFork = pactProcessFork mpc logger
    , mpaBadlistTx = mempoolAddToBadList (mpcMempool mpc)
    }

pactMemPoolGetBlock
    :: Logger logger
    => MempoolConsensus
    -> logger
    -> BlockFill
    -> (MempoolPreBlockCheck Pact5.UnparsedTransaction to
            -> BlockHeight
            -> BlockHash
            -> BlockCreationTime
            -> IO (Vector to))
pactMemPoolGetBlock mpc theLogger bf validate height hash _btime = do
    logFn theLogger Debug $! "pactMemPoolAccess - getting new block of transactions for "
        <> "height = " <> sshow height <> ", hash = " <> sshow hash
    mempoolGetBlock (mpcMempool mpc) bf validate height hash
  where
   logFn :: Logger l => l -> LogFunctionText -- just for giving GHC some type hints
   logFn l = logFunction l


pactProcessFork
    :: Logger logger
    => MempoolConsensus
    -> logger
    -> (BlockHeader -> IO ())
pactProcessFork mpc theLogger bHeader = do
    let forkFunc = (mpcProcessFork mpc) (logFunction theLogger)
    (reintroTxs, validatedTxs) <- forkFunc bHeader
    -- The transactions of the blocks that left the best chain are in no block
    -- any more. Whether or not they are reintroduced, forget that they were,
    -- so that the mempool takes them again when they are sent again.
    mempoolUnmarkValidated (mpcMempool mpc) reintroTxs
    if mpcReintroTxs mpc
    then do
        logFn theLogger Debug $!
            "pactMemPoolAccess - " <> sshow (length reintroTxs) <> " transactions to reintroduce"
        -- The mempool's pure checks, but not the pre-insert batch check,
        -- which calls back into the pact service that is running this and
        -- would block.
        mempoolInsert (mpcMempool mpc) PureCheckedInsert reintroTxs
    else unless (null reintroTxs) $
        logFn theLogger Info $!
            "pactMemPoolAccess - transaction reintroduction is disabled: "
            <> sshow (length reintroTxs)
            <> " transactions of blocks that left the best chain are not reintroduced"
    mempoolMarkValidated (mpcMempool mpc) validatedTxs

  where
    logFn :: Logger l => l -> LogFunctionText
    logFn lg = logFunction lg

pactMempoolSetLastHeader
    :: Logger logger
    => MempoolConsensus
    -> logger
    -> (BlockHeader -> IO ())
pactMempoolSetLastHeader mpc _theLogger bHeader = do
    let headerRef = mpcLastNewBlockParent mpc
    atomicWriteIORef headerRef (Just bHeader)
