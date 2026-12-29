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
-- The gate knows nothing about Pact or SQLite, so that it can be tested on its
-- own.
--
module Chainweb.Pact.Service.ReadLane.Gate
( Gate
, newGate
, gateSize
, gateQueueDepth
, Rejection(..)
, withGate
, GateCounters(..)
, readGateCounters
, resetGateCounters
, gateBusy
, gateWaiting
) where

import Control.Concurrent.STM
import Control.DeepSeq (NFData)
import Control.Exception (mask, onException)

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
        ]

zeroCounters :: GateCounters
zeroCounters = GateCounters 0 0 0 0 0

-- | A gate over the given resources with a waiting room of the given depth.
-- A negative depth is treated as 0 (no waiting room).
--
newGate :: [r] -> Int -> IO (Gate r)
newGate rs depth = Gate
    <$> newTVarIO rs
    <*> pure (length rs)
    <*> pure (max 0 depth)
    <*> newTVarIO 0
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
    enter = readTVar (_gateFree g) >>= \case
        r : rest -> do
            writeTVar (_gateFree g) rest
            admitted (length rest)
            return (Admitted r)
        [] -> do
            w <- readTVar (_gateWaiting g)
            if w >= _gateQueueDepth g
            then do
                modifyTVar' (_gateCounters g) $ \c -> c { _gcRejectedFull = _gcRejectedFull c + 1 }
                return Full
            else do
                writeTVar (_gateWaiting g) (w + 1)
                modifyTVar' (_gateCounters g) $ \c -> c { _gcPeakWaiting = max (w + 1) (_gcPeakWaiting c) }
                return Queued

    waitFor deadline = readTVar (_gateFree g) >>= \case
        r : rest -> do
            writeTVar (_gateFree g) rest
            modifyTVar' (_gateWaiting g) (subtract 1)
            admitted (length rest)
            return (Just r)
        [] -> readTVar deadline >>= \case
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
