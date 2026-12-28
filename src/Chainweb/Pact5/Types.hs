{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

module Chainweb.Pact5.Types
    ( TxContext(..)
    , guardCtx
    , guardCtx'
    , ctxCurrentBlockHeight
    , ctxParentForkNumber
    , GasSupply(..)
    , PactBlockM(..)
    , PactBlockState(..)
    , pbBlockHandle
    , pbServiceState
    , runPactBlockM
    , tracePactBlockM
    , tracePactBlockM'
    , liftPactServiceM
    , pactTransaction
    , localLabelBlock
    -- * default values
    , noInfo
    , noPublicMeta
    , noSpanInfo
    , emptyCapState
    )
    where

-- The engine-neutral block sub-monad ('PactBlockM', 'PactBlockState',
-- 'TxContext', the ctx/guard helpers and 'pactTransaction') now lives in the
-- shared hub 'Chainweb.Pact.BlockM', parameterized on the Pact engine version.
-- It is re-exported here so existing Pact-5 call sites are unchanged. What
-- remains below is genuinely Pact-5-specific: 'GasSupply' (its 'J.Encode' goes
-- through Pact 5's 'StableEncoding') and the default Pact-5 value helpers.
import Chainweb.Pact.BlockM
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
    , pactTransaction
    , localLabelBlock
    )

import Data.Decimal
import qualified Pact.JSON.Encode as J
import qualified Pact.Core.Capabilities as Pact5
import qualified Pact.Core.ChainData as Pact5
import qualified Pact.Core.Evaluate as Pact5
import qualified Pact.Core.Gas.Types as Pact5
import qualified Pact.Core.Info as Pact5
import qualified Pact.Core.Literal as Pact5
import qualified Pact.Core.StableEncoding as Pact5

-- | Indicates a computed gas charge (gas amount * gas price)
newtype GasSupply = GasSupply { _pact5GasSupply :: Decimal }
  deriving (Eq,Ord)
  deriving newtype (Num,Real,Fractional)

instance J.Encode GasSupply where
  build = J.build . Pact5.StableEncoding . Pact5.LDecimal . _pact5GasSupply
instance Show GasSupply where show (GasSupply g) = show g

-- -------------------------------------------------------------------------- --
-- Default Values
--
-- TODO: move to Pact5

noInfo :: Pact5.Info
noInfo = Pact5.LineInfo 0

emptyCapState :: Ord name => Ord v => Pact5.CapState name v
emptyCapState = Pact5.CapState mempty mempty mempty mempty mempty

noSpanInfo :: Pact5.SpanInfo
noSpanInfo = Pact5.SpanInfo 0 0 0 0

noPublicMeta :: Pact5.PublicMeta
noPublicMeta = Pact5.PublicMeta
    { Pact5._pmChainId = Pact5.ChainId ""
    , Pact5._pmSender = ""
    , Pact5._pmGasLimit = Pact5.GasLimit (Pact5.Gas 0)
    , Pact5._pmGasPrice = Pact5.GasPrice 0
    , Pact5._pmTTL = Pact5.TTLSeconds 0
    , Pact5._pmCreationTime = Pact5.TxCreationTime 0
    }
