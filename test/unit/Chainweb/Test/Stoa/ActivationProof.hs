{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Test.Stoa.ActivationProof
-- License: MIT
-- Stability: experimental
--
-- A fix that a fork switches on is not done until it is shown to BE on. This
-- checks it on the real @stoa@ version, through the one function that decides
-- the engine's execution flags for every place chainweb hands it an
-- evaluation ('execSiteFlags').
--
--   1. Above every stoa fork height, every evaluation site carries exactly its
--      deliberate, permanent flags ('permanentFlags') and the one flag the
--      fork adds ('forkAddedFlags'), and nothing else -- in particular no
--      flag that switches an engine fix off. A fix that is still off above
--      every fork fails here, on the site that runs it. The added flag is no
--      such flag: it switches no fix off, it takes a feature away.
--
--   2. No site's flags depend on the parent header's fork NUMBER. A stoa
--      header always carries fork number 0 (its '_versionForkNumber' is 0, and
--      header validation rejects anything higher), so a guard keyed on the
--      fork number cannot change on stoa, whatever height its fork names.
--      Checked two ways: the flags are the same for every fork number, and the
--      code that builds them uses no fork-number guard.
--
--   3. A record for the one fork-number guard the flags have used, the
--      'Chainweb32' clause of the Pact 5.4.1 fix flag: on stoa it is False on
--      every chain at every height, because a stoa header can only carry fork
--      number 0. So it never switched anything on stoa, and taking it out
--      leaves the flags of every block below the activation height as they
--      were.
--
module Chainweb.Test.Stoa.ActivationProof
( tests
) where

import Control.Lens
import Control.Monad (forM_)
import Data.Foldable (toList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as T

import Chainweb.BlockHeader (BlockHeader, ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockForkNumber, blockHeight)
import Chainweb.BlockHeader.Validation (prop_block_forkKnown)
import Chainweb.BlockHeight
import Chainweb.ForkState (ForkNumber)
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact5.TransactionExec (ExecSite(..), execSiteFlags)
import Chainweb.Pact5.Types (TxContext(..), guardCtx')
import Chainweb.Version
import Chainweb.Version.Guards (chainweb32, skipFeatureFlagValidationGuard)
import Chainweb.Version.Stoa (stoa)

import Pact.Core.Environment (ExecutionFlag(..))

import Test.Tasty
import Test.Tasty.HUnit

-- | The deliberate, permanent execution flags of each evaluation site: the
-- ones it keeps above every fork. Read off 'execSiteFlags' (each site's own
-- default flags); none of them switches an engine fix off:
--
-- * 'FlagDisableRuntimeRTC': no runtime return-type check, on every site, as
--   chainweb has always run Pact 5;
-- * 'FlagEnforceKeyFormats', 'FlagRequireKeysetNs': turn checks ON;
-- * 'FlagAllowReadInLocal': @/local@ may read tables;
-- * 'FlagDisableHistoryInTransactionalMode': no history queries inside a
--   transaction.
--
-- The case is exhaustive, so a new site has to be given its set here.
permanentFlags :: ExecSite -> Set ExecutionFlag
permanentFlags = \case
    ExecLocal -> Set.fromList
        [FlagDisableRuntimeRTC, FlagEnforceKeyFormats, FlagAllowReadInLocal, FlagRequireKeysetNs]
    ExecCmd -> Set.fromList
        [FlagDisableRuntimeRTC, FlagDisableHistoryInTransactionalMode, FlagEnforceKeyFormats, FlagRequireKeysetNs]
    ExecCoinbase -> Set.singleton FlagDisableRuntimeRTC
    ExecGenesis -> Set.singleton FlagDisableRuntimeRTC
    ExecUpgrade -> Set.singleton FlagDisableRuntimeRTC
    ExecBuyGas -> Set.singleton FlagDisableRuntimeRTC
    ExecRedeemGas -> Set.singleton FlagDisableRuntimeRTC

-- | What 'StoaAuditFix' adds on every site from its height on:
-- 'FlagDisableRetiredNatives', so that the natives StoaChain retires
-- (Kadena's Hyperlane token-bridge natives) no longer resolve. It switches no
-- engine fix off -- it takes a feature away -- so it is the one flag a site
-- carries above every fork besides its permanent ones.
forkAddedFlags :: Set ExecutionFlag
forkAddedFlags = Set.singleton FlagDisableRetiredNatives

allSites :: [ExecSite]
allSites = [minBound .. maxBound]

stoaChains :: [ChainId]
stoaChains = toList (chainIds stoa)

-- | Every block height a stoa fork is at, on any chain.
stoaForkHeights :: [BlockHeight]
stoaForkHeights =
    [ h
    | cm <- toList (stoa ^. versionForks)
    , ForkAtBlockHeight h <- toList cm
    ]

-- | The 'StoaAuditFix' height on stoa, as its fork table states it.
auditFixHeight :: BlockHeight
auditFixHeight = case stoa ^? versionForks . at StoaAuditFix . _Just . atChain (unsafeChainId 0) of
    Just (ForkAtBlockHeight h) -> h
    fh -> error ("StoaAuditFix on stoa is not at a block height: " <> show fh)

-- | Heights above every stoa fork height: just above the highest one, and two
-- far above it.
aboveEveryFork :: [BlockHeight]
aboveEveryFork =
    [ maximum stoaForkHeights + 1
    , BlockHeight 10_000_000
    , BlockHeight (2 ^ (40 :: Int))
    ]

-- | The live tip when this was written (2026-12-29), as one more sample.
liveTipAtWriting :: BlockHeight
liveTipAtWriting = BlockHeight 873_000

-- | Heights on both sides of every stoa fork height, the tip and far above.
allHeights :: [BlockHeight]
allHeights =
    [BlockHeight 1, BlockHeight 2, liveTipAtWriting]
    <> concat [ [h - 1, h, h + 1] | h <- stoaForkHeights ]
    <> aboveEveryFork

-- | A stoa header at height @h@ carrying fork number @fn@. The checks below
-- read nothing of a header but its version, chain, height and fork number.
headerAt :: ChainId -> ForkNumber -> BlockHeight -> BlockHeader
headerAt cid fn h = genesisBlockHeader stoa cid
    & blockHeight .~ h
    & blockForkNumber .~ fn

-- | The context of a transaction in the block at height @h@ (at least 1),
-- whose parent carries fork number @fn@.
ctxAt :: ChainId -> ForkNumber -> BlockHeight -> TxContext
ctxAt cid fn h = TxContext
    { _tcParentHeader = ParentHeader (headerAt cid fn (h - 1))
    , _tcMiner = noMiner
    }

tests :: TestTree
tests = testGroup "Stoa activation proof (every fork-switched fix is ON above every fork)"
    [ testGroup "above every fork height, each site carries only its permanent flags and the retired-natives flag" $
        testCase "the heights are above every stoa fork height" (do
            assertBool "StoaAuditFix is one of the fork heights" (auditFixHeight `elem` stoaForkHeights)
            assertBool "above every fork" (all (\h -> all (< h) stoaForkHeights) aboveEveryFork))
        : [ testCase (show site) $
                forM_ stoaChains $ \cid -> forM_ aboveEveryFork $ \h -> do
                    let flags = execSiteFlags site (ctxAt cid 0 h)
                        expected = permanentFlags site `Set.union` forkAddedFlags
                        unexpected = flags `Set.difference` expected
                    assertBool
                        (show (site, cid, h) <> ": flags that switch something off: "
                            <> show (Set.toList unexpected))
                        (Set.null unexpected)
                    assertEqual (show (site, cid, h)) expected flags
          | site <- allSites
          ]

    , testGroup "no site's flags depend on the parent's fork number"
        [ testCase (show site) $
            forM_ stoaChains $ \cid -> forM_ allHeights $ \h ->
                forM_ [1, 2, 1_000] $ \fn ->
                    assertEqual (show (site, cid, h) <> ": fork number 0 vs " <> show fn)
                        (execSiteFlags site (ctxAt cid 0 h))
                        (execSiteFlags site (ctxAt cid fn h))
        | site <- allSites
        ]

    , testCase "the code that builds the flags uses no fork-number guard" $ do
        src <- T.readFile "src/Chainweb/Pact5/TransactionExec.hs"
        let guardLines =
                [ (n, T.strip l)
                | (n, l) <- zip [1 :: Int ..] (T.lines src)
                , not (T.pack "--" `T.isPrefixOf` T.stripStart l)
                , any (`T.isInfixOf` l) [T.pack "guardCtx'", T.pack "checkFork'"]
                ]
        assertEqual "lines of src/Chainweb/Pact5/TransactionExec.hs that use a fork-number guard" [] guardLines

    , testGroup "record: the Chainweb32 fork-number clause is False on stoa at every height"
        [ testCase "a stoa header can only carry fork number 0" $ do
            assertEqual "_versionForkNumber stoa" 0 (_versionForkNumber stoa)
            forM_ stoaChains $ \cid -> forM_ (BlockHeight 0 : allHeights) $ \h -> do
                assertBool (show (cid, h) <> ": fork-number validation is not skipped")
                    (not (skipFeatureFlagValidationGuard stoa cid h))
                assertBool (show (cid, h) <> ": fork number 0 is valid")
                    (prop_block_forkKnown (headerAt cid 0 h))
                forM_ [1, 2] $ \fn ->
                    assertBool (show (cid, h, fn) <> ": a higher fork number is invalid")
                        (not (prop_block_forkKnown (headerAt cid fn h)))
        , testCase "chainweb32 is False for fork number 0 on every chain" $
            forM_ stoaChains $ \cid ->
                assertBool (show cid) (not (chainweb32 stoa cid 0))
        , testCase "the fork-number clause on Chainweb32 is False for every block on every chain" $
            forM_ stoaChains $ \cid -> forM_ allHeights $ \h ->
                assertBool (show (cid, h)) (not (guardCtx' chainweb32 (ctxAt cid 0 h)))
        ]
    ]
