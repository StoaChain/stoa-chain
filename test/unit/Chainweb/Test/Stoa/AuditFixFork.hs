{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Test.Stoa.AuditFixFork
-- License: MIT
-- Stability: experimental
--
-- The 'StoaAuditFix' fork and its wiring.
--
--   1. The stoa fork table names every fork and has no wildcard. Making it so
--      must not move any existing fork: every fork other than 'StoaAuditFix'
--      keeps exactly the value the previous table gave it (three forks named,
--      every other one at genesis through a wildcard). That table is frozen
--      below as 'wildcardStoaForks'.
--
--   2. The guard is off below the activation height and on at and after it,
--      on every chain.
--
--   3. Below the height every evaluation site ('ExecSite') runs with both of
--      the engine's Stoa disable flags, and @/local@ and transactions with
--      'FlagDisablePact54Fix' too, so replaying history keeps the engine's
--      pre-fork behaviour; at and after the height none of them is set,
--      every site carries 'FlagDisableRetiredNatives' instead (the retired
--      natives no longer resolve), and nothing else about a site's flags
--      changes at the boundary.
--
--   4. Every test version has 'StoaAuditFix' at 'ForkNever', so the test
--      suite runs the pre-fork behaviour everywhere -- except the one
--      transition version ('auditFixTransitionCpmTestVersion'), exempted by
--      name, which puts the fork at block height 20 so that tests can mine
--      across it.
--
module Chainweb.Test.Stoa.AuditFixFork
( tests
) where

import Control.Lens
import Control.Monad (forM_, void)
import Data.Foldable (toList)
import Data.HashSet qualified as HS
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T

import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.Graph (singletonChainGraph, petersenChainGraph)
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact5.TransactionExec (ExecSite(..), execSiteFlags)
import Chainweb.Pact5.Types (TxContext(..), guardCtx')
import Chainweb.Test.TestVersions
import Chainweb.Version
import Chainweb.Version.Guards (chainweb32, stoaAuditFix)
import Chainweb.Version.Stoa (stoa)

import Pact.Core.Environment (ExecutionFlag(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa audit-fix fork (StoaAuditFix)"
    [ testGroup "fork table" forkTableTests
    , testGroup "guard" guardTests
    , testGroup "execution flags on stoa" stoaFlagTests
    , testGroup "test versions" testVersionTests
    ]

-- | The activation height on stoa. The same typed hole as in
-- "Chainweb.Version.Stoa": neither module compiles until the height is set,
-- and both must be set to the same value.
auditFixActivation :: BlockHeight
auditFixActivation = BlockHeight _H_AUDIT

-- -------------------------------------------------------------------------- --
-- Fork table

-- | The stoa fork table as it was before it became exhaustive, frozen: three
-- forks at explicit values and every other fork at genesis through a wildcard.
wildcardStoaForks :: Fork -> ChainMap ForkHeight
wildcardStoaForks = \case
    Chainweb32 -> AllChains (ForkAtBlockHeight (BlockHeight 516_500))
    StoaMinGasPrice -> AllChains (ForkAtBlockHeight (BlockHeight 600_000))
    Pact6Fork -> AllChains ForkNever
    _ -> AllChains ForkAtGenesis

-- | Every fork that existed before 'StoaAuditFix'.
preExistingForks :: [Fork]
preExistingForks = filter (/= StoaAuditFix) [minBound .. maxBound]

forkTableTests :: [TestTree]
forkTableTests =
    [ testCase "the table has an entry for every fork" $
        assertEqual "forks in the table"
            (HS.fromList [minBound .. maxBound])
            (HS.fromMap (void (stoa ^. versionForks)))

    , testCase "every pre-existing fork keeps exactly its old value" $
        forM_ preExistingForks $ \f ->
            assertEqual (show f)
                (Just (wildcardStoaForks f))
                (stoa ^. versionForks . at f)

    , testCase "StoaAuditFix is one block height on every chain, above every other stoa fork height" $ do
        assertEqual "StoaAuditFix"
            (Just (AllChains (ForkAtBlockHeight auditFixActivation)))
            (stoa ^. versionForks . at StoaAuditFix)
        let otherHeights =
                [ h
                | f <- preExistingForks
                , Just cm <- [stoa ^. versionForks . at f]
                , ForkAtBlockHeight h <- toList cm
                ]
        assertEqual "the other block-height forks" [BlockHeight 516_500, BlockHeight 600_000] otherHeights
        assertBool "above them" (all (< auditFixActivation) otherHeights)

    , testCase "latestBehaviorAt stoa (nodeLatestBehaviorHeight) becomes the activation height + 1" $
        assertEqual "latestBehaviorAt stoa" (auditFixActivation + 1) (latestBehaviorAt stoa)
    ]

-- -------------------------------------------------------------------------- --
-- Guard

-- | Heights below the activation height, including the existing stoa fork
-- boundaries.
preForkHeights :: [BlockHeight]
preForkHeights =
    [ BlockHeight 1, BlockHeight 2
    , BlockHeight 516_499, BlockHeight 516_500, BlockHeight 516_501
    , BlockHeight 599_999, BlockHeight 600_000, BlockHeight 600_001
    , auditFixActivation - 1
    ]

postForkHeights :: [BlockHeight]
postForkHeights = [auditFixActivation, auditFixActivation + 1, auditFixActivation + 1_000_000]

stoaChains :: [ChainId]
stoaChains = toList (chainIds stoa)

guardTests :: [TestTree]
guardTests =
    [ testCase "stoa has 10 chains" $
        assertEqual "chains" 10 (length stoaChains)

    , testCase "off at genesis and below the height, on at and after it, on every chain" $
        forM_ stoaChains $ \cid -> do
            assertBool (show cid <> ": genesis") (not (stoaAuditFix stoa cid (BlockHeight 0)))
            forM_ preForkHeights $ \h ->
                assertBool (show (cid, h) <> ": before the fork") (not (stoaAuditFix stoa cid h))
            forM_ postForkHeights $ \h ->
                assertBool (show (cid, h) <> ": at or after the fork") (stoaAuditFix stoa cid h)
    ]

-- -------------------------------------------------------------------------- --
-- Execution flags

-- | The context of a transaction in the block at height @h@ (at least 1) on
-- chain @cid@ of @v@: its parent header is at @h - 1@. The flag decisions read
-- nothing else of the parent header than its version, chain, height and fork
-- number.
ctxAt :: ChainwebVersion -> ChainId -> BlockHeight -> TxContext
ctxAt v cid h = TxContext
    { _tcParentHeader = ParentHeader (genesisBlockHeader v cid & blockHeight .~ h - 1)
    , _tcMiner = noMiner
    }

disableFlags :: Set ExecutionFlag
disableFlags = Set.fromList [FlagDisableStoaYieldFix, FlagDisableStoaRowGasFix, FlagDisableStoaWorkGasFix, FlagDisableStoaArgCheckFix, FlagDisableStoaTryEventsFix]

-- | The sites that carry 'FlagDisablePact54Fix' below the fork: @/local@ and
-- transactions.
pact54FixSites :: [ExecSite]
pact54FixSites = [ExecLocal, ExecCmd]

-- | Everything a site drops at the activation height: the engine's three Stoa
-- disable flags everywhere, and 'FlagDisablePact54Fix' on @/local@ and
-- transactions.
switchedFlags :: ExecSite -> Set ExecutionFlag
switchedFlags site
    | site `elem` pact54FixSites = Set.insert FlagDisablePact54Fix disableFlags
    | otherwise = disableFlags

-- | Everything a site gains at the activation height:
-- 'FlagDisableRetiredNatives', on every site.
addedFlags :: Set ExecutionFlag
addedFlags = Set.singleton FlagDisableRetiredNatives

allSites :: [ExecSite]
allSites = [minBound .. maxBound]

stoaFlagTests :: [TestTree]
stoaFlagTests =
    [ testCase "below the height every site carries every disable flag" $
        forM_ stoaChains $ \cid -> forM_ preForkHeights $ \h -> forM_ allSites $ \site ->
            assertBool (show (site, cid, h))
                (disableFlags `Set.isSubsetOf` execSiteFlags site (ctxAt stoa cid h))

    , testCase "at and after the height no site carries any of them" $
        forM_ stoaChains $ \cid -> forM_ postForkHeights $ \h -> forM_ allSites $ \site ->
            assertBool (show (site, cid, h))
                (Set.disjoint disableFlags (execSiteFlags site (ctxAt stoa cid h)))

    , testCase "FlagDisablePact54Fix: on /local and transactions at every height below the fork" $
        forM_ stoaChains $ \cid -> forM_ preForkHeights $ \h -> forM_ pact54FixSites $ \site ->
            assertBool (show (site, cid, h))
                (FlagDisablePact54Fix `Set.member` execSiteFlags site (ctxAt stoa cid h))

    , testCase "FlagDisablePact54Fix: on no site at and after the height" $
        forM_ stoaChains $ \cid -> forM_ postForkHeights $ \h -> forM_ allSites $ \site ->
            assertBool (show (site, cid, h))
                (not (FlagDisablePact54Fix `Set.member` execSiteFlags site (ctxAt stoa cid h)))

    , testCase "FlagDisablePact54Fix: never on any other site" $
        forM_ stoaChains $ \cid -> forM_ (preForkHeights <> postForkHeights) $ \h ->
            forM_ (filter (`notElem` pact54FixSites) allSites) $ \site ->
                assertBool (show (site, cid, h))
                    (not (FlagDisablePact54Fix `Set.member` execSiteFlags site (ctxAt stoa cid h)))

    , testCase "FlagDisableRetiredNatives: on no site below the height" $
        forM_ stoaChains $ \cid -> forM_ preForkHeights $ \h -> forM_ allSites $ \site ->
            assertBool (show (site, cid, h))
                (Set.disjoint addedFlags (execSiteFlags site (ctxAt stoa cid h)))

    , testCase "FlagDisableRetiredNatives: on every site at and after the height" $
        forM_ stoaChains $ \cid -> forM_ postForkHeights $ \h -> forM_ allSites $ \site ->
            assertBool (show (site, cid, h))
                (addedFlags `Set.isSubsetOf` execSiteFlags site (ctxAt stoa cid h))

    , testCase "crossing the height drops exactly the switched flags and adds FlagDisableRetiredNatives" $
        forM_ stoaChains $ \cid -> forM_ allSites $ \site -> do
            let flagsBelow = execSiteFlags site (ctxAt stoa cid (auditFixActivation - 1))
                flagsAt = execSiteFlags site (ctxAt stoa cid auditFixActivation)
            assertEqual (show (site, cid) <> ": below the height")
                flagsBelow ((flagsAt `Set.difference` addedFlags) `Set.union` switchedFlags site)
            assertEqual (show (site, cid) <> ": at the height")
                flagsAt ((flagsBelow `Set.difference` switchedFlags site) `Set.union` addedFlags)
    ]

-- -------------------------------------------------------------------------- --
-- Test versions

-- | A version from every test-version builder.
testVersionSample :: [ChainwebVersion]
testVersionSample =
    [ mk g | mk <- builders, g <- [singletonChainGraph, petersenChainGraph] ]
    <> [ timedConsensusVersion fn singletonChainGraph petersenChainGraph | fn <- [0, 1, 2] ]
  where
    builders =
        [ barebonesTestVersion
        , fastForkingCpmTestVersion
        , noBridgeCpmTestVersion
        , slowForkingCpmTestVersion
        , quirkedGasInstantCpmTestVersion
        , quirkedGasPact5InstantCpmTestVersion
        , instantCpmTestVersion
        , pact5InstantCpmTestVersion
        , yinTransitionCpmTestVersion
        , pact5CheckpointerTestVersion
        , pact5SlowCpmTestVersion
        , instantCpmTransitionTestVersion
        , auditFixTransitionCpmTestVersion
        ]

-- | The ONE test version that turns 'StoaAuditFix' on: the transition version
-- ('auditFixTransitionCpmTestVersion'), whose names start with this prefix.
-- It is exempted from the ForkNever rule BY NAME, so that any further
-- exemption has to be written down here.
transitionVersionPrefix :: T.Text
transitionVersionPrefix = T.pack "auditfix-transition-CPM-"

isTransitionVersion :: ChainwebVersion -> Bool
isTransitionVersion v =
    transitionVersionPrefix `T.isPrefixOf` getChainwebVersionName (_versionName v)

-- | The transition version's activation height.
transitionHeight :: BlockHeight
transitionHeight = BlockHeight 20

testVersionTests :: [TestTree]
testVersionTests =
    [ testCase "every test version except the transition version has StoaAuditFix at ForkNever" $
        forM_ (filter (not . isTransitionVersion) testVersionSample) $ \v ->
            assertEqual (show (_versionName v))
                (Just (AllChains ForkNever))
                (v ^. versionForks . at StoaAuditFix)

    , testCase "so every site of every other test version carries every disable flag" $
        forM_ (filter (not . isTransitionVersion) testVersionSample) $ \v -> forM_ (toList (chainIds v)) $ \cid ->
            forM_ [BlockHeight 1, BlockHeight 20, BlockHeight 1_000, BlockHeight 10_000_000] $ \h ->
                forM_ allSites $ \site ->
                    assertBool (show (_versionName v, cid, h, site))
                        (disableFlags `Set.isSubsetOf` execSiteFlags site (ctxAt v cid h))

    , testCase "and /local and transactions of every other test version carry FlagDisablePact54Fix" $
        forM_ (filter (not . isTransitionVersion) testVersionSample) $ \v -> forM_ (toList (chainIds v)) $ \cid ->
            forM_ [BlockHeight 1, BlockHeight 20, BlockHeight 1_000, BlockHeight 10_000_000] $ \h ->
                forM_ pact54FixSites $ \site ->
                    assertBool (show (_versionName v, cid, h, site))
                        (FlagDisablePact54Fix `Set.member` execSiteFlags site (ctxAt v cid h))

    , testCase "and no site of any other test version carries FlagDisableRetiredNatives" $
        forM_ (filter (not . isTransitionVersion) testVersionSample) $ \v -> forM_ (toList (chainIds v)) $ \cid ->
            forM_ [BlockHeight 1, BlockHeight 20, BlockHeight 1_000, BlockHeight 10_000_000] $ \h ->
                forM_ allSites $ \site ->
                    assertBool (show (_versionName v, cid, h, site))
                        (Set.disjoint addedFlags (execSiteFlags site (ctxAt v cid h)))

    , testCase "the name exemption covers exactly the transition version" $
        assertEqual "exempted versions"
            [ _versionName (auditFixTransitionCpmTestVersion g) | g <- [singletonChainGraph, petersenChainGraph] ]
            (_versionName <$> filter isTransitionVersion testVersionSample)

    , testCase "the transition version has StoaAuditFix at block height 20 on every chain" $
        forM_ (filter isTransitionVersion testVersionSample) $ \v ->
            assertEqual (show (_versionName v))
                (Just (AllChains (ForkAtBlockHeight transitionHeight)))
                (v ^. versionForks . at StoaAuditFix)

    , testCase "the transition version: the switched flags below the height and none at and after it" $
        forM_ (filter isTransitionVersion testVersionSample) $ \v -> forM_ (toList (chainIds v)) $ \cid ->
            forM_ allSites $ \site -> do
                forM_ [BlockHeight 1, BlockHeight 2, transitionHeight - 1] $ \h ->
                    assertBool (show (_versionName v, cid, h, site) <> ": below the height")
                        (switchedFlags site `Set.isSubsetOf` execSiteFlags site (ctxAt v cid h))
                forM_ [transitionHeight, transitionHeight + 1, BlockHeight 1_000, BlockHeight 10_000_000] $ \h ->
                    assertBool (show (_versionName v, cid, h, site) <> ": at or after the height")
                        (Set.disjoint (switchedFlags site) (execSiteFlags site (ctxAt v cid h)))

    , testCase "the transition version: FlagDisableRetiredNatives at and after the height and not below it" $
        forM_ (filter isTransitionVersion testVersionSample) $ \v -> forM_ (toList (chainIds v)) $ \cid ->
            forM_ allSites $ \site -> do
                forM_ [BlockHeight 1, BlockHeight 2, transitionHeight - 1] $ \h ->
                    assertBool (show (_versionName v, cid, h, site) <> ": below the height")
                        (Set.disjoint addedFlags (execSiteFlags site (ctxAt v cid h)))
                forM_ [transitionHeight, transitionHeight + 1, BlockHeight 1_000, BlockHeight 10_000_000] $ \h ->
                    assertBool (show (_versionName v, cid, h, site) <> ": at or after the height")
                        (addedFlags `Set.isSubsetOf` execSiteFlags site (ctxAt v cid h))

    -- What a fork-number guard on 'Chainweb32' gives on the test versions:
    -- every one of them except the transition version has 'Chainweb32' at
    -- genesis, where any fork number is at or after it. (On stoa it is a
    -- block height, and the same guard is False: see
    -- "Chainweb.Test.Stoa.ActivationProof".) The 'FlagDisablePact54Fix'
    -- producer used this guard before 'StoaAuditFix' decided it, so those
    -- versions used to run without the flag; they now run with it at every
    -- height, as stoa does below the fork (checked above).
    , testCase "record: the Chainweb32 fork-number clause is True on every test version except the transition version" $
        forM_ testVersionSample $ \v -> forM_ (toList (chainIds v)) $ \cid ->
            assertEqual (show (_versionName v, cid))
                (not (isTransitionVersion v))
                (guardCtx' chainweb32 (ctxAt v cid (BlockHeight 1)))
    ]
