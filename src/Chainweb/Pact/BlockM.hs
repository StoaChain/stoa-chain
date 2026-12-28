{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeFamilies #-}

-- |
-- Module: Chainweb.Pact.BlockM
-- Copyright: Copyright © 2018 Kadena LLC.
-- License: See LICENSE file
--
-- The engine-neutral block sub-monad of PactService, hoisted out of
-- @Chainweb.Pact5.Types@ so that both Pact engine arms can share one copy.
--
-- 'PactBlockM' and its state 'PactBlockState' are parameterized on the Pact
-- engine version @pv@; they touch engine types only through the type families
-- that already exist in this codebase ('PactDbFor', 'BlockHandle',
-- 'PendingWrites') plus 'BuiltinFor'/'InfoFor' for the db-callback type. The
-- one genuinely engine-typed operation, running a transaction against the
-- arm's 'PactDbFor', is the single method of 'RunnablePactDb'; everything
-- else — the reader/state plumbing, the tracing and logging combinators — is
-- one shared copy so the arms cannot diverge on it.
--
-- This module is Pact-5-only today (one inhabitant of @PactVersion@); the
-- Pact 6 arm adds its 'RunnablePactDb' instance without touching anything
-- here. See @docs/stoa/_private/pact6-planning/B1-pact6-arm-design.md@ §5.2.
--
module Chainweb.Pact.BlockM
    ( TxContext(..)
    , guardCtx
    , guardCtx'
    , ctxCurrentBlockHeight
    , ctxParentForkNumber
    , PactBlockM(..)
    , PactBlockState(..)
    , pbBlockHandle
    , pbServiceState
    , runPactBlockM
    , tracePactBlockM
    , tracePactBlockM'
    , liftPactServiceM
    , RunnablePactDb(..)
    , localLabelBlock
    )
    where

import Chainweb.BlockHeader
import Chainweb.BlockHeight
import Chainweb.ForkState
import Chainweb.Logger
import Chainweb.Miner.Pact (Miner)
import Chainweb.Pact.Backend.Types
import Chainweb.Pact.Types
import Chainweb.Pact5.Backend.ChainwebPactDb (Pact5Db(..))
import Chainweb.Version
import qualified Chainweb.ChainId
import Control.Exception.Safe
import Control.Lens
import Control.Monad.IO.Class
import Control.Monad.Reader
import Control.Monad.State.Strict
import Data.Aeson (ToJSON)
import Data.Text (Text)
import Pact.Core.Command.Types (RequestKey)
import Pact.Core.Persistence (PactDb)
import Utils.Logging.Trace

-- | Pair parent header with transaction metadata.
-- In cases where there is no transaction/Command, 'PublicMeta'
-- default value is used.
data TxContext = TxContext
  { _tcParentHeader :: !ParentHeader
  , _tcMiner :: !Miner
  } deriving Show

instance HasChainId TxContext where
  _chainId = Chainweb.ChainId._chainId . _tcParentHeader
instance HasChainwebVersion TxContext where
  _chainwebVersion = _chainwebVersion . _tcParentHeader

-- | Retrieve parent header as 'BlockHeader'
ctxBlockHeader :: TxContext -> BlockHeader
ctxBlockHeader = _parentHeader . _tcParentHeader

-- | Get "current" block height, which means parent height + 1.
-- This reflects Pact environment focus on current block height,
-- which influenced legacy switch checks as well.
ctxCurrentBlockHeight :: TxContext -> BlockHeight
ctxCurrentBlockHeight = succ . view blockHeight . ctxBlockHeader

-- We use the parent fork number in Pact, so when the fork
-- number is incremented, only that block's descendents will
-- have the forking behavior active. We do this because computing
-- the "currently active fork number" requires information from adjacent
-- headers, which is not actually available yet when we execute a new Pact payload.
ctxParentForkNumber :: TxContext -> ForkNumber
ctxParentForkNumber = view blockForkNumber . ctxBlockHeader

ctxChainId :: TxContext -> Chainweb.ChainId.ChainId
ctxChainId = _chainId . ctxBlockHeader

ctxVersion :: TxContext -> ChainwebVersion
ctxVersion = _chainwebVersion . ctxBlockHeader

-- To be used when Forks guards are defined by height
guardCtx :: (ChainwebVersion -> Chainweb.ChainId.ChainId -> BlockHeight -> a) -> TxContext -> a
guardCtx g txCtx = g (ctxVersion txCtx) (ctxChainId txCtx) (ctxCurrentBlockHeight txCtx)

-- To be used when Forks guards are defined by ForkNumbers
guardCtx' :: (ChainwebVersion -> Chainweb.ChainId.ChainId -> ForkNumber -> a) -> TxContext -> a
guardCtx' g txCtx = g (ctxVersion txCtx) (ctxChainId txCtx) (ctxParentForkNumber txCtx)

data PactBlockState (pv :: PactVersion) = PactBlockState
  { _pbServiceState :: !PactServiceState
  , _pbBlockHandle :: !(BlockHandle pv)
  }

makeLenses ''PactBlockState

-- | A sub-monad of PactServiceM, for actions taking place at a particular block.
newtype PactBlockM (pv :: PactVersion) logger tbl a = PactBlockM
  { _unPactBlockM ::
    ReaderT (PactBlockEnv logger pv tbl) (StateT (PactBlockState pv) IO) a
  } deriving newtype
  ( Functor, Applicative, Monad
  , MonadReader (PactBlockEnv logger pv tbl)
  , MonadState (PactBlockState pv)
  , MonadThrow, MonadCatch, MonadMask
  , MonadIO
  )

-- | Run 'PactBlockM' by providing the block context, in the form of
-- a database snapshot at that block and information about the parent header.
-- It is unsafe to use this function in an argument to `liftPactServiceM`.
runPactBlockM
  :: ParentHeader -> Bool -> PactDbFor logger pv -> BlockHandle pv
  -> PactBlockM pv logger tbl a -> PactServiceM logger tbl (a, BlockHandle pv)
runPactBlockM pctx isGenesis dbEnv startBlockHandle (PactBlockM act) = PactServiceM $ ReaderT $ \e -> StateT $ \s -> do
  let blockEnv = PactBlockEnv
        { _psServiceEnv = e
        , _psParentHeader = pctx
        , _psIsGenesis = isGenesis
        , _psBlockDbEnv = dbEnv
        }
  (a, s') <- runStateT
    (runReaderT act blockEnv)
    (PactBlockState s startBlockHandle)
  return ((a, _pbBlockHandle s'), _pbServiceState s')

tracePactBlockM :: (Logger logger, ToJSON param) => Text -> param -> Int -> PactBlockM pv logger tbl a -> PactBlockM pv logger tbl a
tracePactBlockM label param weight a = tracePactBlockM' label (const param) (const weight) a

tracePactBlockM' :: (Logger logger, ToJSON param) => Text -> (a -> param) -> (a -> Int) -> PactBlockM pv logger tbl a -> PactBlockM pv logger tbl a
tracePactBlockM' label calcParam calcWeight a = do
  e <- ask
  s <- get
  (r, s') <- liftIO $ trace' (logJsonTrace_ (_psLogger $ _psServiceEnv e)) label (calcParam . fst) (calcWeight . fst)
    $ runStateT (runReaderT (_unPactBlockM a) e) s
  put s'
  return r

-- | Lifts PactServiceM to PactBlockM by forgetting about the current block.
-- It is unsafe to use `runPactBlockM` inside the argument to this function.
liftPactServiceM :: PactServiceM logger tbl a -> PactBlockM pv logger tbl a
liftPactServiceM (PactServiceM a) =
  PactBlockM $ ReaderT $ \e -> StateT $ \s -> do
    let sp = runReaderT a (_psServiceEnv e)
    (r, s') <- runStateT sp (_pbServiceState s)
    return (r, s { _pbServiceState = s' })

-- | Running a transaction against the per-engine-arm 'PactDbFor'. This is the
-- single genuinely engine-typed member of the block sub-monad: each arm's
-- @ChainwebPactDb@ exposes a record field doing exactly this against its own
-- @PactDb@, so the arm instance is a one-liner forwarding to that field. The
-- result type mentions @pv@, so @logger@ is never ambiguous.
class RunnablePactDb (pv :: PactVersion) where
  pactTransaction
    :: Maybe RequestKey
    -> (PactDb (BuiltinFor pv) (InfoFor pv) -> IO a)
    -> PactBlockM pv logger tbl a

instance RunnablePactDb Pact5 where
  pactTransaction rk k = do
    e <- view psBlockDbEnv
    h <- use pbBlockHandle
    (r, h') <- liftIO $ doPact5DbTransaction e h rk k
    pbBlockHandle .= h'
    return r

-- | Pact 6 arm (stubbed). The real instance forwards to the Pact 6
-- @ChainwebPactDb@'s @doPact6DbTransaction@ once that module is built
-- (step 5); until then the kind is widened and the arm compiles but must
-- never run — 'Pact6Fork' is 'ForkNever'.
instance RunnablePactDb Pact6 where
  pactTransaction _ _ = error "pact6 arm not wired"

localLabelBlock :: (Logger logger) => (Text, Text) -> PactBlockM pv logger tbl x -> PactBlockM pv logger tbl x
localLabelBlock lbl x = do
  locally (psServiceEnv . psLogger) (addLabel lbl) x
