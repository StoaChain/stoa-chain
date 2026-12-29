{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Test.Stoa.RetiredPayloadGuards
-- License: MIT
-- Stability: experimental
--
-- The payload guards of five forks that stoa has at genesis are constant on
-- stoa.
--
-- Each chose between an old and a new rule for the transactions of a block:
--
-- * 'skipTxTimingValidation' ('SkipTxTimingValidation', true BELOW its
--   fork): no check of a transaction's creation time and time to live;
-- * 'doCheckTxHash' ('CheckTxHash'): a transaction whose hash does not match
--   its payload is refused;
-- * 'chainweb219Pact' ('Chainweb219Pact'): a failed SPV proof check is
--   reported as "spv verification failed: ...", not as the bare exception;
-- * 'chainweb224Pact' ('Chainweb224Pact'): gas is bought and redeemed with
--   @coin.buy-gas@ and @coin.redeem-gas@, not with the @coin.fund-tx@
--   defpact;
-- * 'pact5' ('Pact5Fork'): blocks run through Pact 5.
--
-- On stoa all five forks are at genesis, the least fork height, so the first
-- guard is False and the other four are True at every height of every chain:
-- no stoa block ever ran under one of the old rules.
--
module Chainweb.Test.Stoa.RetiredPayloadGuards
( tests
) where

import Control.Lens
import Control.Monad (forM_)
import Data.Foldable (toList)

import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.ForkState (ForkNumber(..))
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact5.Types (TxContext(..), ctxParentForkNumber, guardCtx)
import Chainweb.Version
import Chainweb.Version.Guards
    (chainweb219Pact, chainweb224Pact, doCheckTxHash, pact5, skipTxTimingValidation)
import Chainweb.Version.Stoa (stoa)

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa: the retired payload guards are constant"
    [ testCase "stoa has 10 chains" $
        assertEqual "chains" 10 (length stoaChains)

    , testCase "each guard has its stoa value at every height on every chain" $
        forM_ guards $ \(name, g, value) -> forM_ stoaChains $ \cid -> forM_ heights $ \h ->
            assertEqual (name <> " " <> show (cid, h)) value (g stoa cid h)

    , testCase "each guard has its stoa value through guardCtx, on a parent with fork number 0" $
        forM_ guards $ \(name, g, value) -> forM_ stoaChains $ \cid -> forM_ txHeights $ \h -> do
            let ctx = ctxAt stoa cid h
            assertEqual (show (cid, h) <> ": parent fork number") (ForkNumber 0) (ctxParentForkNumber ctx)
            assertEqual (name <> " " <> show (cid, h)) value (guardCtx g ctx)
    ]

-- | Each guard, with the value it has on stoa.
guards :: [(String, ChainwebVersion -> ChainId -> BlockHeight -> Bool, Bool)]
guards =
    [ ("skipTxTimingValidation", skipTxTimingValidation, False)
    , ("doCheckTxHash", doCheckTxHash, True)
    , ("chainweb219Pact", chainweb219Pact, True)
    , ("chainweb224Pact", chainweb224Pact, True)
    , ("pact5", pact5, True)
    ]

-- | Genesis, the first blocks, both sides of every stoa fork height (the
-- 'StoaAuditFix' height read from the fork table), the tip when this was
-- written, and far above.
heights :: [BlockHeight]
heights =
    [ BlockHeight 0, BlockHeight 1, BlockHeight 2
    , BlockHeight 516_499, BlockHeight 516_500
    , BlockHeight 599_999, BlockHeight 600_000
    , BlockHeight 875_000
    , auditFixHeight - 1, auditFixHeight
    , BlockHeight 10_000_000, BlockHeight (2 ^ (40 :: Int))
    ]

-- | The heights a transaction context can have: a block at height @h@ (at
-- least 1) whose parent is at @h - 1@.
txHeights :: [BlockHeight]
txHeights = filter (>= BlockHeight 1) heights

-- | The 'StoaAuditFix' height of stoa, read from its fork table.
auditFixHeight :: BlockHeight
auditFixHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain (unsafeChainId 0 :: ChainId) of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

stoaChains :: [ChainId]
stoaChains = toList (chainIds stoa)

-- | The context of a transaction in the block at height @h@ on chain @cid@ of
-- @v@, as in "Chainweb.Test.Stoa.AuditFixFork".
ctxAt :: ChainwebVersion -> ChainId -> BlockHeight -> TxContext
ctxAt v cid h = TxContext
    { _tcParentHeader = ParentHeader (genesisBlockHeader v cid & blockHeight .~ h - 1)
    , _tcMiner = noMiner
    }
