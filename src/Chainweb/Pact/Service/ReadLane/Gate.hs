{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.Service.ReadLane.Gate
-- License: MIT
-- Stability: experimental
--
-- Admission control for the @/local@ read lane: a fixed pool of resources
-- (the lane's read-only readers), a bounded waiting room, and a bounded wait.
--
-- A request either gets a resource at once, or waits in the waiting room for
-- at most a given time, or is rejected at once when the waiting room is full.
-- A rejection is the signal the HTTP layer turns into @429@ with
-- @Retry-After@: the node gets louder under load instead of only slower.
--
-- The waiting room is first come, first served. Each waiting request waits on
-- a variable of its own, and the gate's dispatcher ('withNewGate') hands a
-- free resource to the first waiting request: freeing a resource wakes one
-- request, not all of them. (A waiting room in which every request watches
-- the pool wakes every waiting request at every change of the pool, and they
-- all compete for the one resource; with dozens of requests waiting under a
-- flood, that alone cost several CPU cores.)
--
-- The gate can also be paused ('pauseGate'): for a moment it gives out no
-- resource, so that none is in use. And it can be held by a condition
-- ('withNewGate'): while the condition holds it gives out no resource.
--
-- The gate knows nothing about Pact or SQLite, so that it can be tested on its
-- own.
--
module Chainweb.Pact.Service.ReadLane.Gate
( Gate
, withNewGate
, gateSize
, gateQueueDepth
, Rejection(..)
, withGate
, pauseGate
, GateCounters(..)
, readGateCounters
, resetGateCounters
, gateBusy
, gateWaiting
, gatePaused
) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM
import Control.DeepSeq (NFData)
import Control.Exception (bracket_, mask, onException)
import Control.Monad (forever, unless)

import Data.Aeson
import Data.Sequence (Seq, ViewL(..), (|>))
import qualified Data.Sequence as Seq

import GHC.Generics

-- -------------------------------------------------------------------------- --
-- Gate

-- | A pool of @n@ resources of type @r@ with a waiting room.
--
data Gate r = Gate
    { _gateFree :: !(TVar [r])
        -- ^ resources neither in use nor handed to a waiting request
    , _gateQueue :: !(TVar (Seq (TVar (Maybe r))))
        -- ^ the waiting room, in order of arrival: the variable of each
        -- waiting request, into which the dispatcher puts the resource it
        -- hands over. A request is in the queue exactly while it waits.
    , _gateSize :: !Int
        -- ^ number of resources
    , _gateQueueDepth :: !Int
        -- ^ maximum number of requests in the waiting room
    , _gateClosed :: !(TVar Bool)
        -- ^ while 'True' no request is given a resource ('pauseGate')
    , _gateHold :: !(STM Bool)
        -- ^ while 'True' no request is given a resource
    , _gateCounters :: !(TVar GateCounters)
    }

-- | Why a request was not admitted.
--
data Rejection
    = GateFull
        -- ^ every resource was busy and the waiting room was full
    | GateTimeout
        -- ^ the request waited the maximum time without getting a resource
    deriving stock (Eq, Show, Generic)
    deriving anyclass NFData

-- | Admission counters since the last reset.
--
data GateCounters = GateCounters
    { _gcAdmitted :: !Int
    , _gcRejectedFull :: !Int
    , _gcRejectedTimeout :: !Int
    , _gcPeakBusy :: !Int
    , _gcPeakWaiting :: !Int
    , _gcPauses :: !Int
        -- ^ pauses during which no resource was in use
    , _gcPausesSkipped :: !Int
        -- ^ pauses given up because resources stayed in use
    }
    deriving stock (Eq, Show, Generic)
    deriving anyclass NFData

instance ToJSON GateCounters where
    toJSON c = object
        [ "admitted" .= _gcAdmitted c
        , "rejectedQueueFull" .= _gcRejectedFull c
        , "rejectedWaitTimeout" .= _gcRejectedTimeout c
        , "peakBusy" .= _gcPeakBusy c
        , "peakWaiting" .= _gcPeakWaiting c
        , "pauses" .= _gcPauses c
        , "pausesSkipped" .= _gcPausesSkipped c
        ]

zeroCounters :: GateCounters
zeroCounters = GateCounters 0 0 0 0 0 0 0

-- | Run an action with a gate over the given resources, with a waiting room of
-- the given depth (a negative depth is treated as 0: no waiting room), and
-- its dispatcher. While the given condition holds, no request is given a
-- resource: requests wait in the waiting room as when every resource is busy,
-- and are served once it no longer holds. Resources already given out are
-- not taken back. The gate must not be used after the action returns.
--
withNewGate :: STM Bool -> [r] -> Int -> (Gate r -> IO a) -> IO a
withNewGate hold rs depth inner = do
    g <- Gate
        <$> newTVarIO rs
        <*> newTVarIO Seq.empty
        <*> pure (length rs)
        <*> pure (max 0 depth)
        <*> newTVarIO False
        <*> pure hold
        <*> newTVarIO zeroCounters
    withAsync (dispatch g) $ \_ -> inner g

-- | The dispatcher: while the gate is open, hand free resources to waiting
-- requests, first come first. It is the only one that watches the pool and
-- the waiting room; a waiting request watches its own variable only.
--
dispatch :: Gate r -> IO a
dispatch g = forever $ atomically $ do
    open <- gateOpen g
    unless open retry
    free <- readTVar (_gateFree g)
    queue <- readTVar (_gateQueue g)
    case (free, Seq.viewl queue) of
        (r : rest, w :< ws) -> do
            writeTVar (_gateFree g) rest
            writeTVar (_gateQueue g) ws
            writeTVar w (Just r)
            admitted g (length rest)
        _ -> retry

gateOpen :: Gate r -> STM Bool
gateOpen g = readTVar (_gateClosed g) >>= \case
    True -> return False
    False -> not <$> _gateHold g

admitted :: Gate r -> Int -> STM ()
admitted g freeLeft = modifyTVar' (_gateCounters g) $ \c -> c
    { _gcAdmitted = _gcAdmitted c + 1
    , _gcPeakBusy = max (_gateSize g - freeLeft) (_gcPeakBusy c)
    }

gateSize :: Gate r -> Int
gateSize = _gateSize

gateQueueDepth :: Gate r -> Int
gateQueueDepth = _gateQueueDepth

-- | Resources in use right now (including any handed to a request that has
-- not started yet).
--
gateBusy :: Gate r -> IO Int
gateBusy g = do
    free <- length <$> readTVarIO (_gateFree g)
    return $! _gateSize g - free

-- | Requests in the waiting room right now.
--
gateWaiting :: Gate r -> IO Int
gateWaiting g = Seq.length <$> readTVarIO (_gateQueue g)

-- | Whether the gate is paused right now ('pauseGate').
--
gatePaused :: Gate r -> IO Bool
gatePaused = readTVarIO . _gateClosed

readGateCounters :: Gate r -> IO GateCounters
readGateCounters = readTVarIO . _gateCounters

-- | Return the counters and set them back to zero.
--
resetGateCounters :: Gate r -> IO GateCounters
resetGateCounters g = atomically $ stateTVar (_gateCounters g) (\c -> (c, zeroCounters))

data Entry r = Admitted r | Queued (TVar (Maybe r)) | Full

-- | Run an action with a resource of the gate.
--
-- * If a resource is free (and nobody waits for one), the action runs at once.
-- * If none is free and the waiting room has space, the request waits up to
--   @maxWait@ microseconds for one; if none is handed to it in time the
--   result is @Left GateTimeout@.
-- * If none is free and the waiting room is full, the result is
--   @Left GateFull@ at once.
--
-- The resource is returned to the gate when the action finishes, also on an
-- exception (including an asynchronous one, for example when the client of
-- the request disconnects). A request that is interrupted while it waits
-- leaves the waiting room, and gives back a resource that was handed to it
-- meanwhile. Resources are never lost: the wait is the only interruptible
-- step.
--
withGate :: Gate r -> Int -> (r -> IO a) -> IO (Either Rejection a)
withGate g maxWait act = mask $ \restore -> do
    entry <- atomically enter
    case entry of
        Full -> return (Left GateFull)
        Admitted r -> Right <$> run restore r
        Queued var -> do
            deadline <- registerDelay (max 1 maxWait)
            -- 'atomically' blocked in 'retry' is interruptible even under
            -- 'mask'; it commits only when it gets a resource or gives up,
            -- and 'leave' cleans up after an exception that arrives meanwhile.
            got <- atomically (waitFor var deadline)
                `onException` atomically (leave var)
            case got of
                Nothing -> return (Left GateTimeout)
                Just r -> Right <$> run restore r
  where
    enter = do
        open <- gateOpen g
        queue <- readTVar (_gateQueue g)
        free <- readTVar (_gateFree g)
        case free of
            -- first come, first served: nobody overtakes a waiting request
            r : rest | open, Seq.null queue -> do
                writeTVar (_gateFree g) rest
                admitted g (length rest)
                return (Admitted r)
            _
                | Seq.length queue >= _gateQueueDepth g -> do
                    modifyTVar' (_gateCounters g) $ \c -> c { _gcRejectedFull = _gcRejectedFull c + 1 }
                    return Full
                | otherwise -> do
                    var <- newTVar Nothing
                    writeTVar (_gateQueue g) (queue |> var)
                    modifyTVar' (_gateCounters g) $ \c ->
                        c { _gcPeakWaiting = max (Seq.length queue + 1) (_gcPeakWaiting c) }
                    return (Queued var)

    -- a waiting request watches its own variable and its deadline, nothing
    -- else
    waitFor var deadline = readTVar var >>= \case
        Just r -> return (Just r)
        Nothing -> readTVar deadline >>= \case
            False -> retry
            True -> do
                modifyTVar' (_gateQueue g) (Seq.filter (/= var))
                modifyTVar' (_gateCounters g) $ \c -> c { _gcRejectedTimeout = _gcRejectedTimeout c + 1 }
                return Nothing

    -- interrupted while waiting: leave the waiting room, or give back the
    -- resource that was handed over meanwhile
    leave var = readTVar var >>= \case
        Just r -> modifyTVar' (_gateFree g) (r :)
        Nothing -> modifyTVar' (_gateQueue g) (Seq.filter (/= var))

    run restore r = do
        x <- restore (act r) `onException` release r
        release r
        return x

    -- the dispatcher hands the resource to the first waiting request, if any
    release r = atomically $ modifyTVar' (_gateFree g) (r :)

-- | Pause the gate: stop giving out resources, wait at most @drainMax@
-- microseconds until none is in use any more, keep it so for @gap@
-- microseconds, then open the gate again. Requests that arrive meanwhile wait
-- in the waiting room, as when every resource is busy. Returns whether no
-- resource was in use during the pause; if some stayed in use for @drainMax@,
-- the pause is given up and the gate opens at once.
--
pauseGate :: Gate r -> Int -> Int -> IO Bool
pauseGate g drainMax gap = bracket_
    (atomically $ writeTVar (_gateClosed g) True)
    (atomically $ writeTVar (_gateClosed g) False) $ do
        deadline <- registerDelay (max 1 drainMax)
        drained <- atomically $ do
            free <- length <$> readTVar (_gateFree g)
            if free == _gateSize g
            then return True
            else readTVar deadline >>= \case
                True -> return False
                False -> retry
        if drained
        then do
            threadDelay gap
            atomically $ modifyTVar' (_gateCounters g) $ \c -> c { _gcPauses = _gcPauses c + 1 }
        else
            atomically $ modifyTVar' (_gateCounters g) $ \c -> c { _gcPausesSkipped = _gcPausesSkipped c + 1 }
        return drained
