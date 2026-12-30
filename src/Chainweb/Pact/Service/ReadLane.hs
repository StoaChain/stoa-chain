{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module: Chainweb.Pact.Service.ReadLane
-- License: MIT
-- Stability: experimental
--
-- The @/local@ read lane.
--
-- Without it, every @/local@ of a chain is a message in the chain's Pact
-- service queue, served one at a time by the single Pact service worker that
-- also validates and produces the chain's blocks. A running @/local@ holds
-- that worker until it returns, so a slow or flooded @/local@ delays block
-- validation and block production, and all @/local@ calls of a chain run one
-- after the other.
--
-- With the read lane, @/local@ never goes through the Pact service queue. Each
-- chain gets a small pool of readers. A reader is a read-only SQLite
-- connection of its own to the chain's Pact database (see
-- "Chainweb.Pact.Service.ReadLane.Connection") with the same Pact service
-- environment as the block path ('Chainweb.Pact.PactService.mkPactServiceEnv')
-- around it, and it runs the unchanged 'Chainweb.Pact.PactService.execLocal'.
-- So:
--
-- * @/local@ calls of one chain run concurrently, up to the number of readers;
-- * block validation and block production keep the Pact service worker to
--   themselves: their queue, their order and their SQLite connection are
--   untouched (the block path's connection keeps 'chainwebPragmas');
-- * blocks first: while the chain's Pact service has block work submitted or
--   running (validation, production, sync), the lane starts no new read.
--   Block work never waits for @/local@; it shares the machine at most with
--   the reads that were already running when it was submitted (in 3.2.1
--   @/local@ queued behind block work in the same way, but block work also
--   waited for a @/local@ that was running);
-- * the lane cannot write: its connections are opened read-only with
--   @query_only@ on, and @/local@ only ever reads (its effects stay in memory
--   and are rolled back, as before);
-- * each read sees one committed snapshot of the database (SQLite WAL mode),
--   the state as of a block the block path has committed;
-- * the lane does not touch the database file before its first @/local@, so
--   the block path's connection is always the first to access it (see
--   'withReadLane').
--
-- Flood control: a call that finds every reader busy waits in a bounded queue
-- for a bounded time ("Chainweb.Pact.Service.ReadLane.Gate"). A call that
-- finds the queue full, or waits too long, fails with 'ReadLaneBusy', which
-- the Service API answers with HTTP 429 and a @Retry-After@ header
-- ("Chainweb.RestAPI.Backpressure"), instead of the node only getting slower.
-- A call that found the queue full is held for the @Retry-After@ time (at most
-- 'readLaneMaxWait') before it fails: a client that ignores @Retry-After@ and
-- calls again at once then gets at most one such answer per hold and
-- connection. Without the hold such clients make the node answer thousands of
-- 429s a second, and parsing their requests costs more than serving the calls
-- that it admits.
-- Every 'readLanePauseEvery' the lane pauses for a moment with no read
-- running, so that constant @/local@ load cannot keep the block path's WAL
-- checkpoints from completing (see 'withReadLane').
--
-- The lanes of all chains share one budget of reads ('readLaneNodeReaders'):
-- with the two readers of each of the ten chains, a flood on every chain
-- would otherwise run twenty reads at once next to the block work of all
-- chains.
--
-- With 'readLaneWorkers' 0 there is no lane and @/local@ is served by the Pact
-- service worker, as in Chainweb 3.2.1.
--
module Chainweb.Pact.Service.ReadLane
( -- * Configuration
  ReadLaneConfig(..)
, defaultReadLaneConfig
, defaultReadLaneMaxRunTime
, disabledReadLaneConfig
, readLaneEnabled

  -- * The read lane
, ReadLane
, withReadLane
, Budget
, newReadBudget
, unlimitedBudget
, readLaneLocal
, readLaneService
, readLaneChainId
, readLaneConfig

  -- * Saturation
, ReadLaneBusy(..)
, Rejection(..)

  -- * Telemetry
, ReadLaneStats(..)
, readLaneStats

  -- * Internals (tests)
, readLaneWithConnection
, readLaneConnections
) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (STM)
import Control.DeepSeq (NFData)
import Control.Exception.Safe
import Control.Monad (forever, unless, void, when)

import Data.Aeson (ToJSON(..), object, (.=))
import Data.IORef
import Data.LogMessage (LogFunction)
import qualified Data.Text as T
import qualified Data.UUID as UUID
import qualified Data.UUID.V4 as UUID

import GHC.Generics

import System.LogLevel
import System.Timeout (timeout)

-- internal modules

import Chainweb.BlockHeaderDB
import Chainweb.ChainId
import Chainweb.Logger
import Chainweb.Pact.Backend.DbCache (disabledDbCache)
import Chainweb.Pact.Backend.Types (Checkpointer(..), SQLiteEnv)
import Chainweb.Pact.PactService (execLocal, mkPactServiceEnv)
import Chainweb.Pact.Service.ReadLane.Config
import Chainweb.Pact.Service.ReadLane.Connection
import Chainweb.Pact.Service.ReadLane.Gate
import Chainweb.Pact.Types
import qualified Chainweb.Pact5.Transaction as Pact5
import Chainweb.Payload.PayloadStore
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Version
import Chainweb.WebPactExecutionService (PactExecutionService(..))

import Utils.Logging.Trace (trace)

-- -------------------------------------------------------------------------- --
-- Saturation

-- | A @/local@ call that the read lane did not admit: every reader was busy and
-- the queue was full, or the call waited 'readLaneMaxWait' without getting a
-- reader. The Service API answers it with HTTP 429 and @Retry-After@.
--
data ReadLaneBusy = ReadLaneBusy
    { _readLaneBusyChain :: !ChainId
    , _readLaneBusyReason :: !Rejection
    , _readLaneBusyRetryAfter :: !Seconds
    }
    deriving stock (Eq, Show, Generic)

instance Exception ReadLaneBusy

-- -------------------------------------------------------------------------- --
-- Read lane

data Reader logger tbl = Reader
    { _readerIndex :: !Int
    , _readerConn :: !SQLiteEnv
    , _readerEnv :: !(PactServiceEnv logger tbl)
    }

type LocalFn
    = Maybe LocalPreflightSimulation
    -> Maybe LocalSignatureVerification
    -> LocalReadAt
    -> Pact5.UnparsedTransaction
    -> IO LocalResult

-- | The read lane of one chain.
--
data ReadLane = ReadLane
    { _readLaneChainId :: !ChainId
    , _readLaneConfig :: !ReadLaneConfig
    , _readLaneLocalFn :: !(LocalFn -> LocalFn)
    , _readLaneWithConn :: !(forall a. (SQLiteEnv -> IO a) -> IO (Either Rejection a))
    , _readLaneStatsFn :: !(IO ReadLaneStats)
    , _readLaneConns :: ![SQLiteEnv]
    }

readLaneChainId :: ReadLane -> ChainId
readLaneChainId = _readLaneChainId

readLaneConfig :: ReadLane -> ReadLaneConfig
readLaneConfig = _readLaneConfig

-- | Run @/local@ on the read lane. Same arguments and same result as
-- '_pactLocal'; throws 'ReadLaneBusy' when the lane does not admit the call.
--
-- The first argument serves @/local@ if the lane finds, at its first call,
-- that the database is not in WAL mode: then the lane stays off for good.
--
readLaneLocal :: ReadLane -> LocalFn -> LocalFn
readLaneLocal = _readLaneLocalFn

-- | The node's budget of lane reads, which the lanes of all chains share
-- ('withReadLane'): 'readLaneNodeReaders' units, or no limit if that is 0 or
-- the lane is off.
--
newReadBudget :: ReadLaneConfig -> IO Budget
newReadBudget rlc
    | readLaneEnabled rlc = newBudget (int (_readLaneNodeReaders rlc))
    | otherwise = return unlimitedBudget

-- | Serve @/local@ of a 'PactExecutionService' from the read lane, if there is
-- one. Everything else is left as it is.
--
readLaneService :: Maybe ReadLane -> PactExecutionService -> PactExecutionService
readLaneService Nothing pes = pes
readLaneService (Just rl) pes = pes { _pactLocal = readLaneLocal rl (_pactLocal pes) }

-- | Run an action on the connection of one of the lane's readers, admitted
-- like a @/local@ call. For tests.
--
readLaneWithConnection :: ReadLane -> (SQLiteEnv -> IO a) -> IO (Either Rejection a)
readLaneWithConnection = _readLaneWithConn

-- | The read-only connections of the lane's readers. For tests.
--
readLaneConnections :: ReadLane -> [SQLiteEnv]
readLaneConnections = _readLaneConns

-- | Open the read lane of a chain, if 'readLaneWorkers' is not 0.
--
-- The block path must already have the chain's Pact database open (it creates
-- the file and puts it into WAL mode). The lane's connections are opened here
-- and closed when the inner action returns, before the block path closes its
-- own.
--
-- Opening does not touch the database file: the lane reads nothing before its
-- first @/local@. That matters: the first connection that accesses a WAL
-- database builds the WAL index under an exclusive lock, and a block path
-- access at that moment would fail with SQLITE_BUSY (the block path's
-- connection has no busy timeout). The first access must be the block path's
-- own, which it is: the node serves the Service API, and with it @/local@,
-- only after the Pact databases have been initialized and synchronized.
--
-- At its first @/local@ the lane checks that the database is in WAL mode. If
-- it is not, the lane stays off and serves @/local@ with the given fallback
-- (the Pact service worker): in any other journal mode a reader's lock would
-- hold up the block path's commits.
--
withReadLane
    :: forall logger tbl a
    . (Logger logger, CanReadablePayloadCas tbl)
    => logger
    -> ChainwebVersion
    -> ChainId
    -> BlockHeaderDb
    -> PayloadDb tbl
    -> FilePath
        -- ^ the chain's Pact SQLite database file
    -> PactServiceConfig
    -> STM Bool
        -- ^ whether the chain's Pact service has block work submitted or
        -- running ('Chainweb.Pact.Service.PactQueue.pactQueueBlockWork'):
        -- while it has, the lane starts no new read
    -> Budget
        -- ^ the node's budget of lane reads, shared by the lanes of all
        -- chains ('readLaneNodeReaders'): a read runs only while it has a
        -- unit free
    -> (Maybe ReadLane -> IO a)
    -> IO a
withReadLane logger v cid bhdb pdb dbFile config blockWork budget inner
    | not (readLaneEnabled rlc) = do
        logg Info "read lane off: /local is served by the Pact service worker"
        inner Nothing
    | otherwise = withReaders (int (_readLaneWorkers rlc)) [] $ \case
        [] -> inner Nothing
        readers -> withNewGate budget blockWork readers (int (_readLaneQueueDepth rlc)) $ \gate -> do
            walRef <- newIORef Nothing
            walLock <- newMVar ()
            stopped <- newIORef 0
            logg Info $ "read lane on: " <> sshow (length readers) <> " read-only readers"
                <> ", queue depth " <> sshow (gateQueueDepth gate)
                <> ", max wait " <> sshow (_readLaneMaxWait rlc) <> "us"
                <> ", pause every " <> sshow (_readLanePauseEvery rlc) <> "us"
                <> ", max run time " <> sshow (_readLaneMaxRunTime rlc) <> "us"
            withAsync (runReadLaneMonitor laneLogger gate stopped) $ \_ ->
                withAsync (runPauses gate) $ \_ ->
                inner $ Just ReadLane
                    { _readLaneChainId = cid
                    , _readLaneConfig = rlc
                    , _readLaneLocalFn = laneLocal gate (walReady walRef walLock) stopped
                    , _readLaneWithConn = \act -> withGate gate maxWait (act . _readerConn)
                    , _readLaneStatsFn = gateStatsOf gate stopped
                    , _readLaneConns = _readerConn <$> readers
                    }
  where
    rlc = _pactReadLane config
    -- the lane's own messages; 'mkPactServiceEnv' puts the readers' Pact
    -- service loggers into the "pact" component itself
    envLogger = addLabel ("sub-component", "read-lane") logger
    laneLogger = setComponent "pact" envLogger
    logg = logFunctionText laneLogger
    maxWait = int $ max 1_000 (_readLaneMaxWait rlc)
    -- the longest a call runs on a reader; 0: no limit
    maxRunTime = int (_readLaneMaxRunTime rlc) :: Int
    -- how long a call that found the queue full is held before it fails:
    -- Retry-After, but at most the maximum wait
    fullHold = let Seconds ra = _readLaneRetryAfter rlc in min maxWait (int ra * 1_000_000)

    withReaders :: Int -> [Reader logger tbl] -> ([Reader logger tbl] -> IO b) -> IO b
    withReaders n acc k
        | n <= 0 = k (reverse acc)
        | otherwise = bracket (openReader (length acc)) closeReader $ \r ->
            withReaders (n - 1) (r : acc) k

    openReader :: Int -> IO (Reader logger tbl)
    openReader i = do
        conn <- openReadOnlySQLiteConnection dbFile
        -- the readers keep no module cache of their own
        lock <- newMVar =<< disabledDbCache
            `onException` closeReadOnlySQLiteConnection conn
        let readerLogger = addLabel ("read-lane-reader", sshow i) envLogger
            cp = Checkpointer
                { cpLogger = addLabel ("sub-component", "checkpointer") (setComponent "pact" readerLogger)
                , cpCwVersion = v
                , cpChainId = cid
                , cpSql = conn
                , cpIntraBlockPersistence = _pactPersistIntraBlockWrites config
                , cpModuleCacheVar = lock
                }
            -- the block path's environment, on the read-only checkpointer;
            -- the tx failure counter belongs to block execution only.
            !env = mkPactServiceEnv v readerLogger Nothing bhdb pdb config cp
        return $! Reader i conn env

    closeReader :: Reader logger tbl -> IO ()
    closeReader = closeReadOnlySQLiteConnection . _readerConn

    -- The block path's connection checkpoints the WAL right after each commit.
    -- The checkpoint cannot copy a commit's pages into the database while a
    -- read that began before that commit is still running, and the WAL can
    -- start over only once every page was copied. A lane that is busy all the
    -- time would thus keep the WAL file growing by one commit per block for as
    -- long as the load lasts. A regular pause, in which no read runs, lets a
    -- commit that falls into it be checkpointed completely; the WAL then
    -- starts over at the following commit.
    runPauses :: Gate (Reader logger tbl) -> IO ()
    runPauses gate
        | every <= 0 = return ()
        | otherwise = forever $
            (approximateThreadDelay every >> void (pauseGate gate pauseDrainMax pauseLength))
                `catchAllSynchronous` \e -> logg Error $ "read lane pause failed: " <> sshow e
      where
        every = int (_readLanePauseEvery rlc)

    laneLocal :: Gate (Reader logger tbl) -> (Reader logger tbl -> IO Bool) -> IORef Int -> LocalFn -> LocalFn
    laneLocal gate ready stopped fallback preflight sigVerify readAt tx =
        withGate gate maxWait onReader >>= \case
            Right (Just result) -> return result
            Right Nothing -> fallback preflight sigVerify readAt tx
            Left reason -> do
                -- a call that timed out has waited already
                when (reason == GateFull) $ threadDelay fullHold
                throwIO $ ReadLaneBusy cid reason (_readLaneRetryAfter rlc)
      where
        onReader r = ready r >>= \case
            True -> Just <$> runOnReader r stopped preflight sigVerify readAt tx
            False -> return Nothing

    -- whether the database is in WAL mode, checked once, at the first /local
    walReady :: IORef (Maybe Bool) -> MVar () -> Reader logger tbl -> IO Bool
    walReady ref lock r = readIORef ref >>= \case
        Just ok -> return ok
        Nothing -> withMVar lock $ \_ -> readIORef ref >>= \case
            Just ok -> return ok
            Nothing -> do
                mode <- connectionJournalMode (_readerConn r)
                let ok = mode == "wal"
                unless ok $ logg Warn $ "read lane off: the Pact database " <> T.pack dbFile
                    <> " is in journal mode " <> mode <> ", not wal, so a reader would hold up block commits;"
                    <> " /local is served by the Pact service worker"
                writeIORef ref (Just ok)
                return ok

    -- the Pact service worker's handling of a 'LocalMsg', on a reader, for at
    -- most 'readLaneMaxRunTime'
    runOnReader :: Reader logger tbl -> IORef Int -> LocalFn
    runOnReader r stopped preflight sigVerify readAt tx = flip finally (closeOpenTransaction r) $ do
        requestId <- UUID.toText <$> UUID.nextRandom
        let env = _readerEnv r
            logFn :: LogFunction
            logFn = logFunction $ addLabel ("pact-request-id", requestId) (_psLogger env)
            exec = trace logFn "Chainweb.Pact.PactService.execLocal" () 0 $
                evalPactServiceM PactServiceState env (execLocal tx preflight sigVerify readAt)
            -- as the Pact service worker does for a failed request
            failed e = do
                logFunctionText (_psLogger env) Error
                    $ "Received exception running pact service (execLocal): " <> sshow e
                throwIO e
        if maxRunTime <= 0
        then exec `catchAny` failed
        else do
            -- At the limit the evaluation is stopped (an asynchronous
            -- exception), and the SQLite statement the reader runs, if any, is
            -- interrupted: an exception cannot stop a call into SQLite, so
            -- without the interrupt a long query would run to its end.
            cut <- newIORef False
            res <- withAsync (threadDelay maxRunTime >> writeIORef cut True >> interruptConnection (_readerConn r)) $ \_ ->
                timeout maxRunTime (try exec)
            readIORef cut >>= \isCut -> case res of
                Just (Right result) -> return result
                -- an error from the interrupted statement is the stop
                Just (Left (e :: SomeException)) | not isCut -> failed e
                _ -> do
                    atomicModifyIORef' stopped (\n -> (n + 1, ()))
                    logFunctionText laneLogger Warn
                        $ "read lane: a /local ran longer than " <> sshow maxRunTime
                        <> "us and was stopped (request " <> requestId <> ")"
                    return LocalTimeout

    -- every read opens and closes its own transaction; if one was left open
    -- the reader would keep an old snapshot (and the WAL from being reset)
    closeOpenTransaction :: Reader logger tbl -> IO ()
    closeOpenTransaction r = try (rollbackOpenTransaction (_readerConn r)) >>= \case
        Right False -> return ()
        Right True -> logFunctionText laneLogger Warn
            $ "read lane reader " <> sshow (_readerIndex r) <> " had a transaction open after /local; rolled back"
        Left (e :: SomeException) -> logFunctionText laneLogger Error
            $ "read lane reader " <> sshow (_readerIndex r) <> " could not close its transaction: " <> sshow e

    gateStatsOf :: Gate (Reader logger tbl) -> IORef Int -> IO ReadLaneStats
    gateStatsOf gate stopped = ReadLaneStats (gateSize gate) (gateQueueDepth gate)
        <$> gateBusy gate
        <*> gateWaiting gate
        <*> readGateCounters gate
        <*> readIORef stopped

-- | How long a pause of the lane keeps it idle, and how long it waits at most
-- for the running reads to finish before it gives the pause up (microseconds).
--
pauseLength, pauseDrainMax :: Int
pauseLength = 10_000
pauseDrainMax = 10_000

-- -------------------------------------------------------------------------- --
-- Telemetry

data ReadLaneStats = ReadLaneStats
    { _readLaneStatsWorkers :: !Int
    , _readLaneStatsQueueDepth :: !Int
    , _readLaneStatsBusy :: !Int
    , _readLaneStatsWaiting :: !Int
    , _readLaneStatsCounters :: !GateCounters
    , _readLaneStatsStopped :: !Int
        -- ^ calls stopped at 'readLaneMaxRunTime' since the last report
    }
    deriving stock (Eq, Show, Generic)
    deriving anyclass NFData

instance ToJSON ReadLaneStats where
    toJSON s = object
        [ "workers" .= _readLaneStatsWorkers s
        , "queueDepth" .= _readLaneStatsQueueDepth s
        , "busy" .= _readLaneStatsBusy s
        , "waiting" .= _readLaneStatsWaiting s
        , "counters" .= _readLaneStatsCounters s
        , "stoppedAtMaxRunTime" .= _readLaneStatsStopped s
        ]

readLaneStats :: ReadLane -> IO ReadLaneStats
readLaneStats = _readLaneStatsFn

-- | Once a minute: log what the lane admitted, rejected and stopped, then reset
-- the counters. Info when there was traffic, Warn when calls were rejected or
-- stopped, nothing when the lane was idle.
--
runReadLaneMonitor :: Logger logger => logger -> Gate r -> IORef Int -> IO ()
runReadLaneMonitor logger gate stopped =
    runForeverThrottled (logFunction logger) "Chainweb.Pact.Service.ReadLane.monitor" 10 (10 * mega) $ do
        approximateThreadDelay 60_000_000
        c <- resetGateCounters gate
        n <- atomicModifyIORef' stopped (\k -> (0, k))
        busy <- gateBusy gate
        waiting <- gateWaiting gate
        let s = ReadLaneStats (gateSize gate) (gateQueueDepth gate) busy waiting c n
            rejected = _gcRejectedFull c + _gcRejectedTimeout c
        if
            | rejected > 0 || n > 0 -> logFunctionJson logger Warn s
            | _gcAdmitted c > 0 -> logFunctionJson logger Info s
            | otherwise -> return ()
