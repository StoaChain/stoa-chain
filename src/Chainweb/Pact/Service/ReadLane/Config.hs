{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module: Chainweb.Pact.Service.ReadLane.Config
-- License: MIT
-- Stability: experimental
--
-- Configuration of the @/local@ read lane (see "Chainweb.Pact.Service.ReadLane").
--
-- The read lane runs @/local@ on read-only SQLite connections of its own, so
-- that @/local@ never waits for, and never holds up, block validation or block
-- production, which keep the single Pact service worker of the chain to
-- themselves. With 'readLaneWorkers' set to 0 the lane is off and @/local@ is
-- served by the Pact service worker, as in Chainweb 3.2.1.
--
-- This module has no chainweb dependencies beyond "Chainweb.Time" and
-- "Chainweb.Utils", so that "Chainweb.Pact.Types" can carry the configuration
-- in 'Chainweb.Pact.Types.PactServiceConfig'.
--
module Chainweb.Pact.Service.ReadLane.Config
( ReadLaneConfig(..)
, readLaneWorkers
, readLaneQueueDepth
, readLaneMaxWait
, readLaneRetryAfter
, readLanePauseEvery
, readLaneBatchGasLimit
, readLaneMaxRunTime
, defaultReadLaneMaxRunTime
, readLaneNodeReaders
, defaultReadLaneConfig
, disabledReadLaneConfig
, readLaneEnabled
, pReadLaneConfig
) where

import Configuration.Utils

import Control.Lens.TH

import GHC.Generics

import Numeric.Natural

-- internal modules

import Chainweb.Time
import Chainweb.Utils

-- -------------------------------------------------------------------------- --
-- Read lane configuration

data ReadLaneConfig = ReadLaneConfig
    { _readLaneWorkers :: !Natural
        -- ^ Read-only readers per chain, i.e. how many @/local@ calls of one
        -- chain run at the same time. Each reader is one read-only SQLite
        -- connection. 0 turns the read lane off: @/local@ is then served by
        -- the chain's Pact service worker, as in Chainweb 3.2.1.
    , _readLaneQueueDepth :: !Natural
        -- ^ How many @/local@ calls of one chain may wait for a free reader.
        -- A call that finds every reader busy and the queue full is held for
        -- the @Retry-After@ time (at most the maximum wait), then answered
        -- with HTTP 429 and a @Retry-After@ header.
    , _readLaneMaxWait :: !Micros
        -- ^ The longest a queued @/local@ call waits for a free reader before
        -- it is answered with HTTP 429 and a @Retry-After@ header.
    , _readLaneRetryAfter :: !Seconds
        -- ^ The value of the @Retry-After@ header of a 429 from the read lane,
        -- and how long a call that finds the queue full is held before that
        -- answer (at most the maximum wait): a client that ignores
        -- @Retry-After@ then gets at most one such answer per hold and
        -- connection.
    , _readLanePauseEvery :: !Micros
        -- ^ How often the lane pauses: for a moment (10 ms) it starts no read
        -- and lets the running ones finish. Without such moments a lane that
        -- is busy all the time keeps every block commit's WAL checkpoint from
        -- completing, and the chain's WAL file grows for as long as the load
        -- lasts. 0: never pause.
    , _readLaneBatchGasLimit :: !Natural
        -- ^ The most gas one @/local/batch@ request may ask for: the sum of
        -- the gas limits that its commands declare. A batch that asks for
        -- more is answered with HTTP 413, which names this limit, and none of
        -- its commands runs. It applies also with 'readLaneWorkers' 0.
    , _readLaneMaxRunTime :: !Micros
        -- ^ The longest a @/local@ call may run on the lane. A call still
        -- running then is stopped, its reader is freed, and it is answered
        -- @"Transaction timed out"@, the answer of @--enable-local-timeout@.
        -- Without a limit, one read that never ends holds one of its chain's
        -- readers, and its snapshot keeps the chain's WAL file from being
        -- reset for as long as it runs. 0: no limit. Default:
        -- 'defaultReadLaneMaxRunTime', 0: an operator who wants a limit sets one.
    , _readLaneNodeReaders :: !Natural
        -- ^ The most @/local@ reads that run at once on the node, across all
        -- chains. A chain's lane starts a read only while the node has fewer
        -- running; otherwise the call waits in its chain's queue as when the
        -- chain's readers are busy. 0: no node-wide limit (every chain up to
        -- its 'readLaneWorkers').
    }
    deriving (Show, Eq, Ord, Generic)

makeLenses ''ReadLaneConfig

-- | The read lane as it ships: two readers per chain, up to 64 calls waiting
-- per chain for at most two seconds, @Retry-After: 1@ (and a call beyond the
-- queue held one second before its 429), a pause every 250 ms, at most
-- 20,000,000 gas per @/local/batch@ request (ten times the most gas a Stoa
-- block may use), at most 8 reads at once on the node, and no run limit.
--
-- The 8 is measured: a @/local@ flood on all ten chains while each produced
-- and validated a block every 300 ms (16 capabilities). Without a node-wide
-- limit (up to 20 reads at once) block production was slower than in 3.2.1
-- (median 9.1 ms against 7.2 ms) and fewer calls were answered (2,398/s
-- against 3,523/s); with 8, both block production and validation were faster
-- than in 3.2.1 (medians 5.2 and 5.1 ms against 7.2 and 7.4 ms) at 3,114
-- calls/s. With 4, blocks were faster still, but only 2,041 calls/s.
--
-- These are node-policy values, not part of the wire contract.
--
defaultReadLaneConfig :: ReadLaneConfig
defaultReadLaneConfig = ReadLaneConfig
    { _readLaneWorkers = 2
    , _readLaneQueueDepth = 64
    , _readLaneMaxWait = 2_000_000
    , _readLaneRetryAfter = 1
    , _readLanePauseEvery = 250_000
    , _readLaneBatchGasLimit = 20_000_000
    , _readLaneMaxRunTime = defaultReadLaneMaxRunTime
    , _readLaneNodeReaders = 8
    }

-- | The longest a @/local@ call may run on the read lane by default
-- ('readLaneMaxRunTime'): 0, no limit. As in Chainweb 3.2.1, a @/local@ runs
-- until it is done or out of gas, also with a large gas limit (owner
-- decision, gate G-LOCALCAP). An operator who wants a limit sets one with
-- @--read-lane-max-run-time@ or @readLane.maxRunTime@.
--
defaultReadLaneMaxRunTime :: Micros
defaultReadLaneMaxRunTime = 0

-- | The read lane switched off: @/local@ is served by the Pact service worker
-- of the chain, exactly as in Chainweb 3.2.1.
--
disabledReadLaneConfig :: ReadLaneConfig
disabledReadLaneConfig = defaultReadLaneConfig { _readLaneWorkers = 0 }

readLaneEnabled :: ReadLaneConfig -> Bool
readLaneEnabled = (> 0) . _readLaneWorkers

instance ToJSON ReadLaneConfig where
    toJSON o = object
        [ "workers" .= _readLaneWorkers o
        , "queueDepth" .= _readLaneQueueDepth o
        , "maxWait" .= _readLaneMaxWait o
        , "retryAfter" .= _readLaneRetryAfter o
        , "pauseEvery" .= _readLanePauseEvery o
        , "batchGasLimit" .= _readLaneBatchGasLimit o
        , "maxRunTime" .= _readLaneMaxRunTime o
        , "nodeReaders" .= _readLaneNodeReaders o
        ]

instance FromJSON (ReadLaneConfig -> ReadLaneConfig) where
    parseJSON = withObject "ReadLaneConfig" $ \o -> id
        <$< readLaneWorkers ..: "workers" % o
        <*< readLaneQueueDepth ..: "queueDepth" % o
        <*< readLaneMaxWait ..: "maxWait" % o
        <*< readLaneRetryAfter ..: "retryAfter" % o
        <*< readLanePauseEvery ..: "pauseEvery" % o
        <*< readLaneBatchGasLimit ..: "batchGasLimit" % o
        <*< readLaneMaxRunTime ..: "maxRunTime" % o
        <*< readLaneNodeReaders ..: "nodeReaders" % o

pReadLaneConfig :: MParser ReadLaneConfig
pReadLaneConfig = id
    <$< readLaneWorkers .:: option auto
        % long "read-lane-workers"
        <> help "read-only readers per chain for /local (0: serve /local on the Pact service worker, as in 3.2.1)"
        <> metavar "INT"
    <*< readLaneQueueDepth .:: option auto
        % long "read-lane-queue-depth"
        <> help "how many /local calls per chain may wait for a free reader before the node answers 429"
        <> metavar "INT"
    <*< readLaneMaxWait .:: textOption
        % long "read-lane-max-wait"
        <> help "longest time in microseconds a /local call waits for a free reader before the node answers 429"
        <> metavar "MICROSECONDS"
    <*< readLaneRetryAfter .:: textOption
        % long "read-lane-retry-after"
        <> help "Retry-After value in seconds of a 429 from the /local read lane; a call that finds the queue full is held this long (at most the maximum wait) before that answer"
        <> metavar "SECONDS"
    <*< readLanePauseEvery .:: textOption
        % long "read-lane-pause-every"
        <> help "how often, in microseconds, the read lane pauses for 10 ms so that the block path's WAL checkpoints can complete under constant /local load (0: never)"
        <> metavar "MICROSECONDS"
    <*< readLaneBatchGasLimit .:: option auto
        % long "read-lane-batch-gas-limit"
        <> help "the most gas one /local/batch request may ask for, summed over its commands; a batch that asks for more gets 413"
        <> metavar "GAS"
    <*< readLaneMaxRunTime .:: textOption
        % long "read-lane-max-run-time"
        <> help "longest time in microseconds a /local call may run on the read lane; then it is stopped and answered \"Transaction timed out\" (0: no limit)"
        <> metavar "MICROSECONDS"
    <*< readLaneNodeReaders .:: option auto
        % long "read-lane-node-readers"
        <> help "the most /local reads that run at once on the node, across all chains (0: no node-wide limit)"
        <> metavar "INT"
