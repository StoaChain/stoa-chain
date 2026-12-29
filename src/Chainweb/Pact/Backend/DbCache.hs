{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.Backend.DbCache
-- Copyright: Copyright © 2022 Kadena LLC.
-- License: See LICENSE file
--
-- What is left of the checkpointer's module cache. Nothing reads from it or
-- writes to it, so it is always empty. The checkpointer keeps one in an 'MVar'
-- ('Chainweb.Pact.Backend.Types.cpModuleCacheVar') that serialises its
-- database access, and logs its 'DbCacheStats' once a minute
-- ("ModuleCacheStats"); every count in them is zero.
--
module Chainweb.Pact.Backend.DbCache
( DbCache
, emptyDbCache
, cacheStats
, updateCacheStats

  -- * Telemetry
, DbCacheStats(..)
) where

import Control.DeepSeq (NFData(..))

import Data.Aeson (ToJSON(..), (.=), object)

-- -------------------------------------------------------------------------- --
-- DbCache

-- | An empty module cache. The type parameter is the type of the values the
-- cache used to hold.
--
data DbCache a = DbCache

emptyDbCache :: DbCache a
emptyDbCache = DbCache

cacheStats :: DbCache a -> DbCacheStats
cacheStats DbCache = DbCacheStats
  { _dbCacheStatsSize = 0
  , _dbCacheStatsCount = 0
  , _dbCacheStatsHits = 0
  , _dbCacheStatsMisses = 0
  }

-- | Return stats about the current cache, and the cache. The hit and miss
-- counts that this used to reset are always zero.
updateCacheStats :: DbCache a -> (DbCacheStats, DbCache a)
updateCacheStats mc = (cacheStats mc, mc)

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
