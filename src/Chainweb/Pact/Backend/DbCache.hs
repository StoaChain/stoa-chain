{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.Backend.DbCache
-- Copyright: Copyright © 2022 Kadena LLC.
-- License: See LICENSE file
--
-- The node's cache of decoded modules, shared by every block of every chain
-- ('Chainweb.Pact.PactService.Checkpointer.Internal.nodeModuleCache').
--
-- Decoding a module from its stored bytes is the expensive part of loading it
-- (tens of nanoseconds per byte, milliseconds for a large module), and without
-- a cache every transaction that touches a module decodes it again. This
-- cache keeps the decoded value of recently loaded modules, so a module that
-- many transactions use is decoded once.
--
-- The cache is keyed by the module name and a hash of the module's stored
-- bytes. A different version of a module (an upgrade, or the state after a
-- rewind to an older block) has different bytes, so it can never be served
-- from an entry made for another version, and nothing needs invalidating.
-- Equal bytes always decode to the same value. The cache changes only how
-- fast a module is loaded: the database is still read, and gas is charged
-- exactly as without it.
--
-- The cache is bounded: when the accounted size of its entries exceeds the
-- limit, the least recently used entries are dropped. An entry is accounted
-- at 'decodedBytesPerStoredByte' times the module's stored size, an estimate of
-- the decoded value's heap size. A limit of 0 disables the cache.
--
module Chainweb.Pact.Backend.DbCache
( DbCache
, newDbCache
, disabledDbCache
, dbCacheLimit
, lookupOrDecode
, decodedBytesPerStoredByte
, defaultModuleCacheLimit
, cacheStats
, updateCacheStats

  -- * Telemetry
, DbCacheStats(..)
) where

import Control.DeepSeq (NFData(..))

import Data.Aeson (ToJSON(..), (.=), object)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Short as SB
import qualified Data.HashMap.Strict as HM
import Data.IORef
import Data.List (sortOn)
import Data.Text (Text)
import Data.Word (Word64)

import Pact.Core.Hash (pactHash, unHash)

-- -------------------------------------------------------------------------- --
-- DbCache

data Entry a = Entry
  { _entryValue :: !a
  , _entrySize :: !Int
  , _entryLastUse :: !Word64
  }

data CacheState a = CacheState
  { _csEntries :: !(HM.HashMap (Text, SB.ShortByteString) (Entry a))
  , _csSize :: !Int
  , _csClock :: !Word64
  , _csHits :: !Int
  , _csMisses :: !Int
  }

-- | A cache of decoded values, bounded by 'dbCacheLimit' accounted bytes.
data DbCache a = DbCache
  { dbCacheLimit :: !Int
  , _dbCacheState :: !(IORef (CacheState a))
  }

emptyState :: CacheState a
emptyState = CacheState HM.empty 0 0 0 0

-- | A new, empty cache holding at most the given number of accounted bytes
-- (0 or less: a cache that never keeps anything).
newDbCache :: Int -> IO (DbCache a)
newDbCache limit = DbCache (max 0 limit) <$> newIORef emptyState

-- | A cache that never keeps anything.
disabledDbCache :: IO (DbCache a)
disabledDbCache = newDbCache 0

-- | The estimated heap size of a decoded module per byte of its stored
-- encoding. Measured on the Stoa module set: the 605 modules of chain 0 (12.6
-- MB stored) take about 97 MB decoded.
decodedBytesPerStoredByte :: Int
decodedBytesPerStoredByte = 8

-- | The default limit: 256 MB of accounted (estimated decoded) bytes.
defaultModuleCacheLimit :: Int
defaultModuleCacheLimit = 256 * 1024 * 1024

-- | The value stored as these bytes under this name: from the cache when an
-- entry for exactly these bytes exists, otherwise from the decoder (and then
-- cached, if it decoded). The result is the decoder's result either way.
lookupOrDecode
  :: DbCache a
  -> Text
  -- ^ the name the value is stored under
  -> ByteString
  -- ^ the stored bytes
  -> (ByteString -> Maybe a)
  -- ^ the decoder
  -> IO (Maybe a)
lookupOrDecode (DbCache limit ref) name bytes decode
  | limit <= 0 = return (decode bytes)
  | size > limit = return (decode bytes)
  | otherwise = do
    hit <- atomicModifyIORef' ref $ \st ->
      case HM.lookup key (_csEntries st) of
        Just e ->
          let !clock = _csClock st + 1
              !e' = e { _entryLastUse = clock }
          in (st { _csEntries = HM.insert key e' (_csEntries st), _csClock = clock, _csHits = _csHits st + 1 }, Just (_entryValue e))
        Nothing ->
          (st { _csMisses = _csMisses st + 1 }, Nothing)
    case hit of
      Just v -> return (Just v)
      Nothing -> do
        let decoded = decode bytes
        case decoded of
          Nothing -> return ()
          Just v -> atomicModifyIORef' ref $ \st -> (insertEntry v st, ())
        return decoded
  where
  !key = (name, unHash (pactHash bytes))
  !size = BS.length bytes * decodedBytesPerStoredByte

  insertEntry v st =
    let !clock = _csClock st + 1
        old = maybe 0 _entrySize (HM.lookup key (_csEntries st))
        !entries = HM.insert key (Entry v size clock) (_csEntries st)
        !total = _csSize st - old + size
    in evict st { _csEntries = entries, _csSize = total, _csClock = clock }

  -- drop the least recently used entries until the cache is within its limit
  evict st
    | _csSize st <= limit = st
    | otherwise =
      let victims = sortOn (_entryLastUse . snd) (HM.toList (_csEntries st))
          go !entries !total [] = (entries, total)
          go !entries !total ((k, e) : rest)
            | total <= limit = (entries, total)
            | otherwise = go (HM.delete k entries) (total - _entrySize e) rest
          (entries', total') = go (_csEntries st) (_csSize st) victims
      in st { _csEntries = entries', _csSize = total' }

-- | The cache's current statistics.
cacheStats :: DbCache a -> IO DbCacheStats
cacheStats (DbCache _ ref) = stats <$> readIORef ref

stats :: CacheState a -> DbCacheStats
stats st = DbCacheStats
  { _dbCacheStatsSize = _csSize st
  , _dbCacheStatsCount = HM.size (_csEntries st)
  , _dbCacheStatsHits = _csHits st
  , _dbCacheStatsMisses = _csMisses st
  }

-- | The cache's statistics, resetting its hit and miss counts.
updateCacheStats :: DbCache a -> IO DbCacheStats
updateCacheStats (DbCache _ ref) = atomicModifyIORef' ref $ \st ->
  (st { _csHits = 0, _csMisses = 0 }, stats st)

-- -------------------------------------------------------------------------- --
-- Telemetry

data DbCacheStats = DbCacheStats
  { _dbCacheStatsSize :: !Int
  , _dbCacheStatsCount :: !Int
  , _dbCacheStatsHits :: !Int
  , _dbCacheStatsMisses :: !Int
  }
  deriving stock (Eq, Show)

instance NFData DbCacheStats where
  rnf (DbCacheStats sz count hits misses)
    = rnf sz `seq` rnf count `seq` rnf hits `seq` rnf misses

instance ToJSON DbCacheStats where
  toJSON (DbCacheStats sz count hits misses) = object
    [ "size" .= sz
    , "count" .= count
    , "hits" .= hits
    , "misses" .= misses
    ]
