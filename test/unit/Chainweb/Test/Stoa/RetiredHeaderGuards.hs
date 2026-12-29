{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Test.Stoa.RetiredHeaderGuards
-- License: MIT
-- Stability: experimental
--
-- The header guards behind the legacy difficulty adjustment and header
-- validation rules are constant on stoa.
--
-- Each of these guards switched an old rule on BELOW its fork:
--
-- * 'slowEpochGuard': the emergency difficulty adjustment after a slow epoch;
-- * 'oldTargetGuard': the epoch start and target taken from the creation time
--   of the new block itself, instead of its parent;
-- * 'oldDaGuard': the legacy difficulty adjustment ('legacyAdjust') and the
--   weaker creation time and epoch start checks that went with it;
-- * 'skipFeatureFlagValidationGuard': no fork vote and fork number checks.
--
-- On stoa all four forks are at genesis, so each guard is False at every
-- height of every chain: no stoa header was ever produced or validated under
-- one of these rules.
--
module Chainweb.Test.Stoa.RetiredHeaderGuards
( tests
) where

import Control.Monad (forM_)
import Data.Foldable (toList)

import Chainweb.BlockHeight
import Chainweb.Version
import Chainweb.Version.Guards
    (oldDaGuard, oldTargetGuard, skipFeatureFlagValidationGuard, slowEpochGuard)
import Chainweb.Version.Stoa (stoa)

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa: the legacy header guards are constant"
    [ testCase "stoa has 10 chains" $
        assertEqual "chains" 10 (length stoaChains)

    , testCase "each guard is False at every height on every chain" $
        forM_ guards $ \(name, g) -> forM_ stoaChains $ \cid -> forM_ heights $ \h ->
            assertBool (name <> " " <> show (cid, h)) (not (g stoa cid h))
    ]

guards :: [(String, ChainwebVersion -> ChainId -> BlockHeight -> Bool)]
guards =
    [ ("slowEpochGuard", slowEpochGuard)
    , ("oldTargetGuard", oldTargetGuard)
    , ("oldDaGuard", oldDaGuard)
    , ("skipFeatureFlagValidationGuard", skipFeatureFlagValidationGuard)
    ]

-- | Genesis, the first blocks, both sides of every stoa fork height, the tip
-- when this was written, and far above. The header code calls 'oldDaGuard'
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
