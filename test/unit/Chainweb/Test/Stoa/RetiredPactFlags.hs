{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Test.Stoa.RetiredPactFlags
-- License: MIT
-- Stability: experimental
--
-- The fork guards behind the Pact 5.1-5.4 execution flags are constant on stoa.
--
-- 'chainweb228Pact', 'chainweb230Pact' and 'chainweb231Pact' decided whether a
-- transaction ran with the flags that turned the Pact 5.1, 5.2-5.3 and 5.4
-- behaviour off. On stoa all three forks are at genesis, so each guard holds
-- at every height of every chain, and no stoa block ever ran with one of those
-- flags (the engine no longer has them). 'chainweb228Pact' also chose the
-- Pact 5 serialiser, a choice that went away with the engine's Pact 4 format
-- decoders. The guards stay: 'chainweb230Pact' and 'chainweb231Pact' are
-- still read by other code.
--
module Chainweb.Test.Stoa.RetiredPactFlags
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
import Chainweb.Version.Guards (chainweb228Pact, chainweb230Pact, chainweb231Pact)
import Chainweb.Version.Stoa (stoa)

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa: the Pact 5.1-5.4 flag guards are constant"
    [ testCase "stoa has 10 chains" $
        assertEqual "chains" 10 (length stoaChains)

    , testCase "each guard holds at every height on every chain" $
        forM_ guards $ \(name, g) -> forM_ stoaChains $ \cid -> forM_ heights $ \h ->
            assertBool (name <> " " <> show (cid, h)) (g stoa cid h)

    , testCase "each guard holds through guardCtx, on a parent with fork number 0" $
        forM_ guards $ \(name, g) -> forM_ stoaChains $ \cid -> forM_ txHeights $ \h -> do
            let ctx = ctxAt stoa cid h
            assertEqual (show (cid, h) <> ": parent fork number") (ForkNumber 0) (ctxParentForkNumber ctx)
            assertBool (name <> " " <> show (cid, h)) (guardCtx g ctx)
    ]

guards :: [(String, ChainwebVersion -> ChainId -> BlockHeight -> Bool)]
guards =
    [ ("chainweb228Pact", chainweb228Pact)
    , ("chainweb230Pact", chainweb230Pact)
    , ("chainweb231Pact", chainweb231Pact)
    ]

heights :: [BlockHeight]
heights =
    [ BlockHeight 0, BlockHeight 1, BlockHeight 2
    , BlockHeight 516_499, BlockHeight 516_500
    , BlockHeight 599_999, BlockHeight 600_000
    , BlockHeight 872_000, BlockHeight 10_000_000, BlockHeight (2 ^ (40 :: Int))
    ]

-- | The heights a transaction context can have: a block at height @h@ (at
-- least 1) whose parent is at @h - 1@.
txHeights :: [BlockHeight]
txHeights = filter (>= BlockHeight 1) heights

stoaChains :: [ChainId]
stoaChains = toList (chainIds stoa)

-- | The context of a transaction in the block at height @h@ on chain @cid@ of
-- @v@, as in "Chainweb.Test.Stoa.AuditFixFork".
ctxAt :: ChainwebVersion -> ChainId -> BlockHeight -> TxContext
ctxAt v cid h = TxContext
    { _tcParentHeader = ParentHeader (genesisBlockHeader v cid & blockHeight .~ h - 1)
    , _tcMiner = noMiner
    }
