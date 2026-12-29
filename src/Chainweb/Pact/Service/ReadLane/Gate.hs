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
-- The gate can also be paused ('pauseGate'): for a moment it gives out no
-- resource, so that none is in use. And it can be held by a condition
-- ('newGateHeldBy'): while the condition holds it gives out no resource.
--
-- The gate knows nothing about Pact or SQLite, so that it can be tested on its
-- own.
--
module Chainweb.Pact.Service.ReadLane.Gate
( Gate
, newGate
, newGateHeldBy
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
import Control.Concurrent.STM
import Control.DeepSeq (NFData)
import Control.Exception (bracket_, mask, onException)

import Data.Aeson

import GHC.Generics

-- -------------------------------------------------------------------------- --
-- Gate

-- | A pool of @n@ resources of type @r@ with a waiting room.
--
data Gate r = Gate
    { _gateFree :: !(TVar [r])
        -- ^ resources not in use
    , _gateSize :: !Int
        -- ^ number of resources
    , _gateQueueDepth :: !Int
        -- ^ maximum number of requests in the waiting room
    , _gateWaiting :: !(TVar Int)
        -- ^ number of requests in the waiting room
    , _gateClosed :: !(TVar Bool)
        -- ^ while 'True' no request is given a resource ('pauseGate')
    , _gateHold :: !(STM Bool)
        -- ^ while 'True' no request is given a resource ('newGateHeldBy')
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

-- | A gate over the given resources with a waiting room of the given depth.
-- A negative depth is treated as 0 (no waiting room).
--
newGate :: [r] -> Int -> IO (Gate r)
newGate = newGateHeldBy (return False)

-- | Like 'newGate', but while the given condition holds no request is given a
-- resource: requests wait in the waiting room as when every resource is busy,
-- and are served once it no longer holds. Resources already given out are not
-- taken back.
--
newGateHeldBy :: STM Bool -> [r] -> Int -> IO (Gate r)
newGateHeldBy hold rs depth = Gate
    <$> newTVarIO rs
    <*> pure (length rs)
    <*> pure (max 0 depth)
    <*> newTVarIO 0
    <*> newTVarIO False
    <*> pure hold
    <*> newTVarIO zeroCounters

gateSize :: Gate r -> Int
gateSize = _gateSize

gateQueueDepth :: Gate r -> Int
gateQueueDepth = _gateQueueDepth

-- | Resources in use right now.
--
gateBusy :: Gate r -> IO Int
gateBusy g = do
    free <- length <$> readTVarIO (_gateFree g)
    return $! _gateSize g - free

-- | Requests in the waiting room right now.
--
gateWaiting :: Gate r -> IO Int
gateWaiting = readTVarIO . _gateWaiting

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

data Entry r = Admitted r | Queued | Full

-- | Run an action with a resource of the gate.
--
-- * If a resource is free, the action runs at once.
-- * If none is free and the waiting room has space, the request waits up to
--   @maxWait@ microseconds for one; if none becomes free in time the result is
--   @Left GateTimeout@.
-- * If none is free and the waiting room is full, the result is
--   @Left GateFull@ at once.
--
-- The resource is returned to the gate when the action finishes, also on an
-- exception (including an asynchronous one, for example when the client of
-- the request disconnects). A request that is interrupted while it waits
-- leaves the waiting room. Resources are never lost: the wait is the only
-- interruptible step, and it commits nothing until it takes a resource.
--
withGate :: Gate r -> Int -> (r -> IO a) -> IO (Either Rejection a)
withGate g maxWait act = mask $ \restore -> do
    entry <- atomically enter
    case entry of
        Full -> return (Left GateFull)
        Admitted r -> Right <$> run restore r
        Queued -> do
            deadline <- registerDelay (max 1 maxWait)
            -- 'atomically' blocked in 'retry' is interruptible even under
            -- 'mask'; it commits only when it takes a resource or gives up,
            -- so an exception can only arrive while nothing was committed.
            got <- atomically (waitFor deadline)
                `onException` atomically (modifyTVar' (_gateWaiting g) (subtract 1))
            case got of
                Nothing -> return (Left GateTimeout)
                Just r -> Right <$> run restore r
  where
    -- a free resource, unless the gate is paused or held
    takeFree = ((||) <$> readTVar (_gateClosed g) <*> _gateHold g) >>= \case
        True -> return Nothing
        False -> readTVar (_gateFree g) >>= \case
            r : rest -> do
                writeTVar (_gateFree g) rest
                admitted (length rest)
                return (Just r)
            [] -> return Nothing

    enter = takeFree >>= \case
        Just r -> return (Admitted r)
        Nothing -> do
            w <- readTVar (_gateWaiting g)
            if w >= _gateQueueDepth g
            then do
                modifyTVar' (_gateCounters g) $ \c -> c { _gcRejectedFull = _gcRejectedFull c + 1 }
                return Full
            else do
                writeTVar (_gateWaiting g) (w + 1)
                modifyTVar' (_gateCounters g) $ \c -> c { _gcPeakWaiting = max (w + 1) (_gcPeakWaiting c) }
                return Queued

    waitFor deadline = takeFree >>= \case
        Just r -> do
            modifyTVar' (_gateWaiting g) (subtract 1)
            return (Just r)
        Nothing -> readTVar deadline >>= \case
            True -> do
                modifyTVar' (_gateWaiting g) (subtract 1)
                modifyTVar' (_gateCounters g) $ \c -> c { _gcRejectedTimeout = _gcRejectedTimeout c + 1 }
                return Nothing
            False -> retry

    admitted freeLeft = modifyTVar' (_gateCounters g) $ \c -> c
        { _gcAdmitted = _gcAdmitted c + 1
        , _gcPeakBusy = max (_gateSize g - freeLeft) (_gcPeakBusy c)
        }

    run restore r = do
        x <- restore (act r) `onException` release r
        release r
        return x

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
