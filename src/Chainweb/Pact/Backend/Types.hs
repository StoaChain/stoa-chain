{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveFoldable #-}
{-# LANGUAGE DeriveFunctor #-}
{-# LANGUAGE DeriveTraversable #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE PolyKinds #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE TypeFamilyDependencies #-}

module Chainweb.Pact.Backend.Types
    ( Checkpointer(..)
    , SQLiteEnv
    , IntraBlockPersistence(..)
    , BlockHandle(..)
    , blockHandleTxId
    , blockHandlePending
    , emptyPact5BlockHandle
    , SQLitePendingData(..)
    , emptySQLitePendingData
    , pendingWrites
    , pendingSuccessfulTxs
    , pendingTableCreation
    , Historical(..)
    , _Historical
    , _NoHistory
    , PactDbFor
    , PendingWrites
    ) where

import Control.Lens
import Chainweb.Pact.Backend.DbCache
import Chainweb.Version
import Database.SQLite3.Direct (Database)
import Control.Concurrent.MVar
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.HashSet (HashSet)
import Control.DeepSeq (NFData)
import GHC.Generics

import qualified Chainweb.Pact.Backend.InMemDb as InMemDb

import qualified Pact.Core.Builtin as Pact5
import qualified Pact.Core.Evaluate as Pact5
import qualified Pact.Core.Persistence as Pact5

-- | Whether we write rows to the database that were already overwritten
-- in the same block.
data IntraBlockPersistence = PersistIntraBlockWrites | DoNotPersistIntraBlockWrites
    deriving (Eq, Ord, Show)

data Checkpointer logger
    = Checkpointer
    { cpLogger :: logger
    , cpCwVersion :: ChainwebVersion
    , cpChainId :: ChainId
    , cpSql :: SQLiteEnv
    , cpIntraBlockPersistence :: IntraBlockPersistence
    , cpModuleCacheVar :: MVar (DbCache (Pact5.ModuleData Pact5.CoreBuiltin Pact5.Info))
      -- ^ Retained as the checkpointer's concurrency lock (and for module-cache
      -- telemetry). The Pact 5 path never populates this cache, so its element
      -- type is phantom in practice; it is typed at the Pact 5 'ModuleData'
      -- purely to avoid a dependency on the Pact 4 package.
    }

type SQLiteEnv = Database

-- | Between a @restore..save@ bracket, we also need to record which tables
-- were created during this block (so the necessary @CREATE TABLE@ statements
-- can be performed upon block save).
type SQLitePendingTableCreations = HashSet Text

-- | Pact transaction hashes resolved during this block.
type SQLitePendingSuccessfulTxs = HashSet ByteString

-- | A collection of pending mutations to the pact db. We maintain two of
-- these; one for the block as a whole, and one for any pending pact
-- transaction. Upon pact transaction commit, the two 'SQLitePendingData'
-- values are merged together.
--
-- The Pact-4 engine also staged per-transaction 'TxLog's here. Pact 5 never
-- did, so that field went with the Pact-4 engine; it was in-RAM staging
-- state only and has no on-disk representation.
data SQLitePendingData w = SQLitePendingData
    { _pendingTableCreation :: !SQLitePendingTableCreations
    , _pendingWrites :: !w
    , _pendingSuccessfulTxs :: !SQLitePendingSuccessfulTxs
    }
    deriving (Eq, Show)

makeLenses ''SQLitePendingData

-- | The pending-writes representation, indexed by Pact engine version. Pact 4
-- used a map of row deltas; Pact 5 uses an in-memory store.
type family PendingWrites (pv :: PactVersion) = w | w -> pv where
    PendingWrites Pact5 = InMemDb.Store

emptySQLitePendingData :: w -> SQLitePendingData w
emptySQLitePendingData w = SQLitePendingData mempty w mempty

data BlockHandle (pv :: PactVersion) = BlockHandle
    { _blockHandleTxId :: !Pact5.TxId
    , _blockHandlePending :: !(SQLitePendingData (PendingWrites pv))
    }
deriving instance Eq (BlockHandle Pact5)
deriving instance Show (BlockHandle Pact5)
makeLenses ''BlockHandle

emptyPact5BlockHandle :: Pact5.TxId -> BlockHandle Pact5
emptyPact5BlockHandle txid = BlockHandle txid (emptySQLitePendingData InMemDb.empty)

-- | The result of a historical lookup which might fail to even find the
-- header the history is being queried for.
data Historical a
    = Historical a
    | NoHistory
    deriving stock (Eq, Foldable, Functor, Generic, Traversable, Show)
    deriving anyclass NFData

makePrisms ''Historical

type family PactDbFor logger (pv :: PactVersion)
