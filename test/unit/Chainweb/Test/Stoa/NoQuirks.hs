{-# LANGUAGE ImportQualifiedPost #-}

-- |
-- Module: Chainweb.Test.Stoa.NoQuirks
-- License: MIT
-- Stability: experimental
--
-- Stoa has no version quirks.
--
-- A version quirk replaced the gas charged for one transaction, named by its
-- block height and its index in the block, on one chain. Stoa's quirk table is
-- 'noQuirks': empty on every chain, so no stoa transaction was ever charged a
-- quirked gas fee. Written before the quirk mechanism is removed.
--
module Chainweb.Test.Stoa.NoQuirks
( tests
) where

import Control.Lens
import Control.Monad (forM_)
import Data.Foldable (toList)
import Data.HashMap.Strict qualified as HM

import Chainweb.Version
import Chainweb.Version.Stoa (stoa)

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa: no version quirks"
    [ testCase "stoa's quirks are noQuirks" $
        assertEqual "quirks" noQuirks (_versionQuirks stoa)

    , testCase "stoa's quirked gas fees are empty on every chain" $
        forM_ (toList (chainIds stoa)) $ \cid ->
            assertBool (show cid)
                (HM.null (stoa ^?! versionQuirks . quirkGasFees . atChain cid))
    ]
