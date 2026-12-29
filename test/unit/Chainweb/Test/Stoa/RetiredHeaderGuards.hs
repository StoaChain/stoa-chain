{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Test.Stoa.RetiredHeaderGuards
-- License: MIT
-- Stability: experimental
--
-- The retired header guards were constant on stoa.
--
-- Four guards switched an old difficulty adjustment or header validation rule
-- on BELOW their fork:
--
-- * @slowEpochGuard@ ('SlowEpoch'): the emergency difficulty adjustment after
--   a slow epoch;
-- * @oldTargetGuard@ ('OldTargetGuard'): the epoch start and target taken from
--   the creation time of the new block itself, instead of its parent;
-- * @oldDaGuard@ ('OldDAGuard'): the legacy difficulty adjustment
--   (@legacyAdjust@) and the weaker creation time and epoch start checks that
--   went with it;
-- * @skipFeatureFlagValidationGuard@ ('SkipFeatureFlagValidation'): no fork
--   vote and fork number checks.
--
-- Each was @checkFork before@ its fork: @ForkAtBlockHeight h < forkHeight@.
-- On stoa all four forks are at genesis, the least fork height, so each guard
-- was False at every height of every chain, and no stoa header was ever
-- produced or validated under one of these rules. The guards and the rules
-- are gone; this keeps the fact their removal rests on. (Before the removal
-- the same test called the guards themselves.)
--
module Chainweb.Test.Stoa.RetiredHeaderGuards
( tests
) where

import Control.Lens
import Control.Monad (forM_)
import Data.Foldable (toList)

import Chainweb.BlockHeight
import Chainweb.Version
import Chainweb.Version.Stoa (stoa)

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa: the legacy header guards are constant"
    [ testCase "stoa has 10 chains" $
        assertEqual "chains" 10 (length stoaChains)

    , testCase "each guard is False at every height on every chain" $
        forM_ retiredForks $ \f -> forM_ stoaChains $ \cid -> forM_ heights $ \h ->
            assertBool (show (f, cid, h)) (not (ForkAtBlockHeight h < forkHeight f cid))

    , testCase "each fork is at genesis on every chain" $
        forM_ retiredForks $ \f -> forM_ stoaChains $ \cid ->
            assertEqual (show (f, cid)) ForkAtGenesis (forkHeight f cid)
    ]

-- | The forks of the retired guards.
retiredForks :: [Fork]
retiredForks = [SlowEpoch, OldTargetGuard, OldDAGuard, SkipFeatureFlagValidation]

forkHeight :: Fork -> ChainId -> ForkHeight
forkHeight f cid = stoa ^?! versionForks . at f . _Just . atChain cid

-- | Genesis, the first blocks, both sides of every stoa fork height, the tip
-- when this was written, and far above. The header code called @oldDaGuard@
-- with the height of the new block, one above its parent; the list covers
-- both.
heights :: [BlockHeight]
heights =
    [ BlockHeight 0, BlockHeight 1, BlockHeight 2
    , BlockHeight 516_499, BlockHeight 516_500
    , BlockHeight 599_999, BlockHeight 600_000
    , BlockHeight 872_000, BlockHeight 10_000_000, BlockHeight (2 ^ (40 :: Int))
    ]

stoaChains :: [ChainId]
stoaChains = toList (chainIds stoa)
