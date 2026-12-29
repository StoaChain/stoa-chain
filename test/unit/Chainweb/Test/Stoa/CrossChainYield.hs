{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- |
-- Module: Chainweb.Test.Stoa.CrossChainYield
-- License: MIT
-- Stability: experimental
--
-- From 'StoaAuditFix' on, a defpact that is continued with an SPV proof must
-- have chosen, in the proved step, the chain it is continued on:
-- 'Chainweb.Pact5.SPV.crossChainYieldTo', switched on by
-- 'Chainweb.Pact5.TransactionExec.continuationSpv'. The proved step chose the
-- chain if it left a cross-chain yield to it, or if it left no yield of its
-- own and nests defpacts; and every defpact it nests must have chosen the
-- chain too, in the same way: the next step of a nested defpact runs wherever
-- its parent's next step runs, and resumes the nested defpact's own yield.
--
--   1. The decision, for every shape of yield a proved step can leave, and for
--      the defpacts it can nest, under a step that left no yield of its own
--      and under one that left a cross-chain yield.
--
--   2. The switch, on synthetic contexts: off below the fork height and on at
--      and after it, on every chain of stoa (height read from its fork table)
--      and of 'auditFixTransitionCpmTestVersion'; never on a version where
--      'StoaAuditFix' is 'ForkNever'. Below the fork the answer of the proof
--      check passes through unchanged, and a proof the check rejects is
--      rejected with the same error on both sides of the fork.
--
--   3. Through real blocks across the fork height of the transition version
--      (20). Every defpact is started below the height, in the block at 11:
--
--        * a defpact whose first step yields without a target chain, continued
--          with a proof on another chain: accepted in the block at 19, refused
--          in the block at 20, and the refused step did nothing;
--        * coin cross-chain transfers redeemed in the blocks at 19 and at 20:
--          accepted, and the receiver gets exactly what the sender sent;
--        * a coin transfer's proof redeemed on a chain the transfer was not
--          sent to: refused at 19 by the engine when the step resumes the
--          yield, and at 20 by the new check, before the step runs;
--
--      and a coin transfer started and redeemed above the height: accepted.
--
--   4. Through real blocks across the same height, steps that left no yield
--      of their own (every defpact again started in the block at 11):
--
--        * a defpact that never yields, continued with a proof on another
--          chain: accepted at 19, refused at 20, and the refused step did
--          nothing;
--        * a defpact that never yields itself and whose step nests a coin
--          cross-chain transfer, and the same one level deeper (a wrapper in a
--          wrapper): the proved step leaves no yield of its own and the nested
--          transfer its cross-chain yield. Redeemed at 19 and at 20: accepted,
--          and the receiver gets exactly what the sender sent. Redeemed on a
--          chain the transfer was not sent to: refused at 19 by the engine
--          when the nested step resumes the transfer's yield, and at 20 by
--          the new check;
--        * a defpact that never yields itself and whose step nests a coin
--          cross-chain transfer and a defpact that never yields: accepted at
--          19, where both nested steps run on the transfer's target chain;
--          refused at 20, and nothing ran.
--
--   5. Through real blocks across the same height, defpacts nested in a step
--      that left a cross-chain yield (started in the block at 11):
--
--        * a step that yields to a chain and nests a coin cross-chain transfer
--          to the same chain, and one that nests a wrapper of such a transfer:
--          redeemed at 19 and at 20, accepted, and the receiver gets exactly
--          what the sender sent;
--        * a step that yields to a chain and nests a defpact that never
--          yields: accepted at 19, where the nested step runs on that chain;
--          refused at 20, and the nested step did not run.
--
module Chainweb.Test.Stoa.CrossChainYield
( tests
) where

import Control.Lens
import Control.Monad (forM, forM_, replicateM_, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (runResourceT)

import Data.Aeson.Lens qualified as A
import Data.Decimal (Decimal)
import Data.Foldable (toList)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Word (Word32)

import Servant.Client (runClientM)

import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.Cut (Cut, _cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (petersenChainGraph, singletonChainGraph)
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact.RestAPI.Client (pactSpvApiClient)
import Chainweb.Pact.RestAPI.Command qualified as Wire
import Chainweb.Pact.Types (SpvRequest(..), TransactionOutputProofB64(..), _Pact5LocalResultLegacy)
import Chainweb.Pact5.SPV (crossChainYieldTo)
import Chainweb.Pact5.TransactionExec (continuationSpv)
import Chainweb.Pact5.Types (TxContext(..))
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest (Fixture(..), local, mkFixture, poll, send, textContains)
import Chainweb.Test.Pact5.Utils (successfulTx)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils (TestPact5CommandResult)
import Chainweb.Utils (int)
import Chainweb.Version
import Chainweb.Version.Stoa (stoa)

import Pact.Core.Capabilities
import Pact.Core.ChainData qualified as Pact (ChainId(..))
import Pact.Core.Command.RPC (ContMsg(..))
import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.DefPacts.Types
import Pact.Core.Errors (PactOnChainError(..), _boundedText)
import Pact.Core.Gas.Types (Gas(..), GasLimit(..))
import Pact.Core.Hash (Hash(..), ModuleHash(..))
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.Core.SPV (ContProof(..), SPVSupport(..))

import PropertyMatchers ((?))
import PropertyMatchers qualified as P

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "Stoa: a defpact continued with a proof needs a cross-chain yield (StoaAuditFix)"
    [ testGroup "the decision" decisionTests
    , testGroup "the switch" switchTests
    , testCaseSteps "across the fork height of the transition version through real blocks"
        (acrossTheFork baseRdb)
    , testCaseSteps "steps that left no yield of their own across the fork height through real blocks"
        (noYieldAcrossTheFork baseRdb)
    , testCaseSteps "defpacts nested in a step with a cross-chain yield across the fork height through real blocks"
        (nestedUnderYieldAcrossTheFork baseRdb)
    ]

-- -------------------------------------------------------------------------- --
-- The decision

-- | A proved step: the first step of a two-step defpact, with the given yield.
provedStep :: Maybe Yield -> DefPactExec
provedStep y = DefPactExec
    { _peStepCount = 2
    , _peYield = y
    , _peStep = 0
    , _peDefPactId = DefPactId "8RHyKJ-IDDiaDMFJ0E7cSMXzuO23ILPMHYQx2ekBi4c"
    , _peContinuation = DefPactContinuation
        (QualifiedName "transfer-crosschain" (ModuleName "coin" Nothing)) []
    , _peStepHasRollback = False
    , _peNestedDefPactExec = mempty
    }

-- | A defpact nested in a proved step: the first step of the two-step
-- defpact @nest.<nm>@, with the given yield, nesting the given defpacts.
nestedStep :: Text -> Maybe Yield -> [NestedDefPactExec] -> NestedDefPactExec
nestedStep nm y sub = NestedDefPactExec
    { _npeStepCount = 2
    , _npeYield = y
    , _npeStep = 0
    , _npeDefPactId = DefPactId nm
    , _npeContinuation = DefPactContinuation (QualifiedName nm (ModuleName "nest" Nothing)) []
    , _npeNestedDefPactExec = nestedMap sub
    }

nestedMap :: [NestedDefPactExec] -> Map.Map DefPactId NestedDefPactExec
nestedMap ns = Map.fromList [ (_npeDefPactId n, n) | n <- ns ]

-- | A proved step of the two-step defpact @nest.wrapper@, with the given
-- yield, nesting the given defpacts.
provedNesting :: Maybe Yield -> [NestedDefPactExec] -> DefPactExec
provedNesting y ns = (provedStep y)
    { _peContinuation = DefPactContinuation (QualifiedName "wrapper" (ModuleName "nest" Nothing)) []
    , _peNestedDefPactExec = nestedMap ns
    }

-- | What a nested cross-chain transfer to the chain @target@, made on chain 0,
-- leaves, as the nested defpact @nest.<nm>@.
transferTo :: Text -> Text -> NestedDefPactExec
transferTo nm target = nestedStep nm (Just (crossChainYield target (Just "0"))) []

-- | A nested defpact @nest.<nm>@ that left no yield and nests nothing.
noYieldLeaf :: Text -> NestedDefPactExec
noYieldLeaf nm = nestedStep nm Nothing []

resumeData :: Map.Map Field PactValue
resumeData = Map.fromList [(Field "amount", PDecimal 1.5)]

someModuleHash :: ModuleHash
someModuleHash = ModuleHash (Hash "0123456789abcdef0123456789abcdef")

-- | What @(yield obj target)@ records on the chain @source@.
crossChainYield :: Text -> Maybe Text -> Yield
crossChainYield target source =
    Yield resumeData (Just (Provenance (Pact.ChainId target) someModuleHash)) (Pact.ChainId <$> source)

-- | What @(yield obj)@ records: no target chain, no source chain.
yieldWithoutTarget :: Yield
yieldWithoutTarget = Yield resumeData Nothing Nothing

chain9 :: ChainId
chain9 = unsafeChainId 9

noTargetError, otherChainError, noSourceError, noYieldError, nestedError :: Text
noTargetError = "verifyCont: the proved yield has no target chain"
otherChainError = "verifyCont: the proved yield is for another chain"
noSourceError = "verifyCont: the proved yield does not record its source chain"
noYieldError = "verifyCont: the proved step left no cross-chain yield for this chain"
nestedError = "verifyCont: a defpact nested in the proved step left no cross-chain yield for this chain"

decisionTests :: [TestTree]
decisionTests =
    [ testCase "a cross-chain yield to this chain is accepted" $ do
        let pe = provedStep (Just (crossChainYield "9" (Just "0")))
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "a step that left no yield and nests nothing is refused" $
        crossChainYieldTo chain9 (provedStep Nothing) @?= Left noYieldError

    , testCase "a yield without a target chain is refused" $
        crossChainYieldTo chain9 (provedStep (Just yieldWithoutTarget)) @?= Left noTargetError

    , testCase "a yield without a target chain is refused also with a source chain" $
        crossChainYieldTo chain9 (provedStep (Just (Yield resumeData Nothing (Just (Pact.ChainId "0")))))
            @?= Left noTargetError

    , testCase "a cross-chain yield to another chain is refused" $
        crossChainYieldTo chain9 (provedStep (Just (crossChainYield "8" (Just "0")))) @?= Left otherChainError

    , testCase "the target chain is compared as text as the engine compares it" $
        crossChainYieldTo chain9 (provedStep (Just (crossChainYield "09" (Just "0")))) @?= Left otherChainError

    , testCase "a target chain without a source chain is refused" $
        crossChainYieldTo chain9 (provedStep (Just (crossChainYield "9" Nothing))) @?= Left noSourceError

    , testCase "a step with no yield of its own that nests a defpact with a cross-chain yield is accepted" $ do
        let nested = NestedDefPactExec
                { _npeStepCount = 2
                , _npeYield = Just (crossChainYield "9" (Just "0"))
                , _npeStep = 0
                , _npeDefPactId = DefPactId "nested"
                , _npeContinuation = _peContinuation (provedStep Nothing)
                , _npeNestedDefPactExec = mempty
                }
            pe = (provedStep Nothing)
                { _peContinuation = DefPactContinuation (QualifiedName "relay" (ModuleName "wrapper" Nothing)) []
                , _peNestedDefPactExec = Map.singleton (DefPactId "nested") nested
                }
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "a yield without a target chain is refused whatever the step nests" $
        crossChainYieldTo chain9 (provedNesting (Just yieldWithoutTarget) [transferTo "transfer" "9"])
            @?= Left noTargetError

    , testCase "a cross-chain yield to another chain is refused whatever the step nests" $
        crossChainYieldTo chain9 (provedNesting (Just (crossChainYield "8" (Just "0"))) [transferTo "transfer" "9"])
            @?= Left otherChainError

    , testGroup "a step that left no yield of its own" noYieldTests
    , testGroup "a step whose own yield is a cross-chain yield to this chain" crossChainParentTests
    ]

-- | A proved step that left no yield of its own is accepted only if it nests
-- at least one defpact and every defpact it nests chose this chain: left a
-- cross-chain yield to it, or left no yield and nests, in turn, only
-- defpacts that chose it; and in either case, everything it nests in turn
-- chose it too.
noYieldTests :: [TestTree]
noYieldTests =
    [ testCase "nesting two cross-chain yields to this chain is accepted" $ do
        let pe = provedNesting Nothing [transferTo "transfer" "9", transferTo "transfer2" "9"]
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "nesting a wrapper of a cross-chain yield to this chain is accepted" $ do
        let pe = provedNesting Nothing [nestedStep "wrapper2" Nothing [transferTo "transfer" "9"]]
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "nesting a wrapper of a wrapper of a cross-chain yield to this chain is accepted" $ do
        let pe = provedNesting Nothing
                [nestedStep "wrapper2" Nothing [nestedStep "wrapper3" Nothing [transferTo "transfer" "9"]]]
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "nesting a cross-chain yield to another chain is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [transferTo "transfer" "8"]) @?= Left nestedError

    , testCase "nesting a yield without a target chain is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [nestedStep "helper" (Just yieldWithoutTarget) []])
            @?= Left nestedError

    , testCase "nesting a target chain without a source chain is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [nestedStep "transfer" (Just (crossChainYield "9" Nothing)) []])
            @?= Left nestedError

    , testCase "nesting a defpact that left no yield is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [noYieldLeaf "helper"]) @?= Left nestedError

    , testCase "nesting a wrapper of a defpact that left no yield is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [nestedStep "wrapper2" Nothing [noYieldLeaf "helper"]])
            @?= Left nestedError

    , testCase "nesting a cross-chain yield to this chain and a defpact that left no yield is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [transferTo "transfer" "9", noYieldLeaf "helper"])
            @?= Left nestedError

    , testCase "nesting cross-chain yields to this chain and to another chain is refused" $
        crossChainYieldTo chain9 (provedNesting Nothing [transferTo "transfer" "9", transferTo "transfer2" "8"])
            @?= Left nestedError

    , testCase "nesting a wrapper of a cross-chain yield to this chain and of a defpact that left no yield is refused" $
        crossChainYieldTo chain9
            (provedNesting Nothing [nestedStep "wrapper2" Nothing [transferTo "transfer" "9", noYieldLeaf "helper"]])
            @?= Left nestedError

    , testCase "nesting a cross-chain yield to this chain that itself nests a defpact that left no yield is refused" $
        crossChainYieldTo chain9
            (provedNesting Nothing [nestedStep "transfer" (Just (crossChainYield "9" (Just "0"))) [noYieldLeaf "helper"]])
            @?= Left nestedError
    ]

-- | A proved step that left a cross-chain yield to this chain chose it for
-- itself only: every defpact it nests must have chosen this chain too, by
-- the same rule as under a step that left no yield.
crossChainParentTests :: [TestTree]
crossChainParentTests =
    [ testCase "nesting a cross-chain yield to this chain is accepted" $ do
        let pe = provedNesting (Just toNine) [transferTo "transfer" "9"]
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "nesting a wrapper of a cross-chain yield to this chain is accepted" $ do
        let pe = provedNesting (Just toNine) [nestedStep "wrapper2" Nothing [transferTo "transfer" "9"]]
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "nesting a wrapper of a wrapper of a cross-chain yield to this chain is accepted" $ do
        let pe = provedNesting (Just toNine)
                [nestedStep "wrapper2" Nothing [nestedStep "wrapper3" Nothing [transferTo "transfer" "9"]]]
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "nesting a defpact that left no yield is refused" $
        crossChainYieldTo chain9 (provedNesting (Just toNine) [noYieldLeaf "helper"]) @?= Left nestedError

    , testCase "nesting a yield without a target chain is refused" $
        crossChainYieldTo chain9 (provedNesting (Just toNine) [nestedStep "helper" (Just yieldWithoutTarget) []])
            @?= Left nestedError

    , testCase "nesting a cross-chain yield to another chain is refused" $
        crossChainYieldTo chain9 (provedNesting (Just toNine) [transferTo "transfer" "8"]) @?= Left nestedError

    , testCase "nesting a target chain without a source chain is refused" $
        crossChainYieldTo chain9 (provedNesting (Just toNine) [nestedStep "transfer" (Just (crossChainYield "9" Nothing)) []])
            @?= Left nestedError

    , testCase "nesting a wrapper of a defpact that left no yield is refused" $
        crossChainYieldTo chain9 (provedNesting (Just toNine) [nestedStep "wrapper2" Nothing [noYieldLeaf "helper"]])
            @?= Left nestedError

    , testCase "nesting a cross-chain yield to this chain and a defpact that left no yield is refused" $
        crossChainYieldTo chain9 (provedNesting (Just toNine) [transferTo "transfer" "9", noYieldLeaf "helper"])
            @?= Left nestedError

    , testCase "nesting a cross-chain yield to this chain that itself nests a defpact that left no yield is refused" $
        crossChainYieldTo chain9
            (provedNesting (Just toNine) [nestedStep "transfer" (Just toNine) [noYieldLeaf "helper"]])
            @?= Left nestedError
    ]
  where
    toNine = crossChainYield "9" (Just "0")

-- -------------------------------------------------------------------------- --
-- The switch

-- | The 'StoaAuditFix' height of stoa, read from its fork table.
stoaAuditFixHeight :: BlockHeight
stoaAuditFixHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain (unsafeChainId 0 :: ChainId) of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

-- | Heights of stoa below its 'StoaAuditFix' height, including the other stoa
-- fork heights, and at and after it.
stoaLowHeights, stoaHighHeights :: [BlockHeight]
stoaLowHeights = [BlockHeight 1, BlockHeight 516_500, BlockHeight 600_000, stoaAuditFixHeight - 1]
stoaHighHeights = [stoaAuditFixHeight, stoaAuditFixHeight + 1, stoaAuditFixHeight + 1_000_000]

-- | The context of a transaction in the block at height @h@ (at least 1) on
-- chain @cid@ of @ver@: its parent header is at @h - 1@.
ctxAt :: ChainwebVersion -> ChainId -> BlockHeight -> TxContext
ctxAt ver cid h = TxContext
    { _tcParentHeader = ParentHeader (genesisBlockHeader ver cid & blockHeight .~ h - 1)
    , _tcMiner = noMiner
    }

-- | An SPV support whose proof check answers @answer@ for every proof.
answering :: Either Text DefPactExec -> SPVSupport
answering answer = SPVSupport
    { _spvSupport = \_ _ -> pure (Left "not a continuation")
    , _spvVerifyContinuation = \_ -> pure answer
    }

-- | Continue with a proof in the given context, the proof check answering
-- @answer@.
continueIn :: TxContext -> Either Text DefPactExec -> IO (Either Text DefPactExec)
continueIn ctx answer = _spvVerifyContinuation (continuationSpv ctx (answering answer)) (ContProof "proof")

-- | A proved step for the switch: what it is, how to build it for the chain it
-- is continued on, and the error the check refuses it with at and after the
-- fork height ('Nothing': accepted there too). Below the fork height every
-- proved step passes through unchanged.
data SwitchCase = SwitchCase String (Pact.ChainId -> DefPactExec) (Maybe Text)

-- | What @(yield obj target)@ records for the chain @here@, made on a chain
-- named @x@.
yieldToChain :: Pact.ChainId -> Yield
yieldToChain here = Yield resumeData (Just (Provenance here someModuleHash)) (Just (Pact.ChainId "x"))

-- | The shapes the check knew before it looked at steps that left no yield.
yieldCases :: [SwitchCase]
yieldCases =
    [ SwitchCase "a yield without a target chain"
        (const (provedStep (Just yieldWithoutTarget))) (Just noTargetError)
    , SwitchCase "a cross-chain yield to this chain"
        (provedStep . Just . yieldToChain) Nothing
    ]

-- | Steps that left no yield of their own.
noYieldCases :: [SwitchCase]
noYieldCases =
    [ SwitchCase "a step that left no yield and nests nothing"
        (const (provedStep Nothing)) (Just noYieldError)
    , SwitchCase "a step with no yield of its own nesting a cross-chain yield to this chain"
        (\here -> provedNesting Nothing [nestedStep "transfer" (Just (yieldToChain here)) []]) Nothing
    , SwitchCase "a step with no yield of its own nesting a wrapper of a cross-chain yield to this chain"
        (\here -> provedNesting Nothing [nestedStep "wrapper2" Nothing [nestedStep "transfer" (Just (yieldToChain here)) []]])
        Nothing
    , SwitchCase "a step with no yield of its own nesting a cross-chain yield to this chain and a defpact that left no yield"
        (\here -> provedNesting Nothing [nestedStep "transfer" (Just (yieldToChain here)) [], noYieldLeaf "helper"])
        (Just nestedError)
    ]

-- | Steps that left a cross-chain yield to this chain and nest defpacts.
crossChainParentCases :: [SwitchCase]
crossChainParentCases =
    [ SwitchCase "a cross-chain yield to this chain nesting a cross-chain yield to this chain"
        (\here -> provedNesting (Just (yieldToChain here)) [nestedStep "transfer" (Just (yieldToChain here)) []])
        Nothing
    , SwitchCase "a cross-chain yield to this chain nesting a wrapper of a cross-chain yield to this chain"
        (\here -> provedNesting (Just (yieldToChain here))
            [nestedStep "wrapper2" Nothing [nestedStep "transfer" (Just (yieldToChain here)) []]])
        Nothing
    , SwitchCase "a cross-chain yield to this chain nesting a defpact that left no yield"
        (\here -> provedNesting (Just (yieldToChain here)) [noYieldLeaf "helper"])
        (Just nestedError)
    , SwitchCase "a cross-chain yield to this chain nesting a cross-chain yield to this chain and a defpact that left no yield"
        (\here -> provedNesting (Just (yieldToChain here)) [nestedStep "transfer" (Just (yieldToChain here)) [], noYieldLeaf "helper"])
        (Just nestedError)
    ]

allCases :: [SwitchCase]
allCases = yieldCases <> noYieldCases <> crossChainParentCases

-- | Check the switch for the given proved steps on every chain of a version,
-- at heights below the fork and at heights at or after it.
checkCases :: [SwitchCase] -> ChainwebVersion -> [BlockHeight] -> [BlockHeight] -> Assertion
checkCases switchCases ver lows highs = forM_ (toList (chainIds ver)) $ \cid -> do
    let here = Pact.ChainId (chainIdToText cid)
        where_ h = show (_versionName ver, cid, h)
    forM_ switchCases $ \(SwitchCase what mk refusal) -> do
        let pe = mk here
        forM_ lows $ \h -> do
            r <- continueIn (ctxAt ver cid h) (Right pe)
            assertEqual (where_ h <> ": below the fork " <> what <> " passes") (Right pe) r
        forM_ highs $ \h -> do
            r <- continueIn (ctxAt ver cid h) (Right pe)
            assertEqual (where_ h <> ": at or after the fork " <> what) (maybe (Right pe) Left refusal) r

-- | On every chain of a version and at every given height, a proof the check
-- rejects keeps its error, and verify-spv is not touched.
checkUntouched :: ChainwebVersion -> [BlockHeight] -> Assertion
checkUntouched ver hs = forM_ (toList (chainIds ver)) $ \cid -> forM_ hs $ \h -> do
    let failedProof = Left "verifyCont: Cannot decode transaction output proof"
        where_ = show (_versionName ver, cid, h)
    r <- continueIn (ctxAt ver cid h) failedProof
    assertEqual (where_ <> ": a proof the check rejects keeps its error") failedProof r
    r' <- _spvSupport (continuationSpv (ctxAt ver cid h) (answering (Right (provedStep Nothing)))) "TXOUT" (ObjectData mempty)
    assertEqual (where_ <> ": verify-spv is not touched") (Left "not a continuation") r'

switchTests :: [TestTree]
switchTests =
    [ testCase "stoa: off below the fork height and on at and after it on every chain" $ do
        assertBool "the fork is above the other stoa forks" (stoaAuditFixHeight > BlockHeight 600_000)
        checkCases yieldCases stoa stoaLowHeights stoaHighHeights
        checkUntouched stoa (stoaLowHeights <> stoaHighHeights)

    , testCase "stoa activation: a step that left no yield is refused from the fork height on every chain unless all it nests chose the chain" $
        checkCases noYieldCases stoa stoaLowHeights stoaHighHeights

    , testCase "stoa activation: a step with a cross-chain yield is refused from the fork height on every chain unless all it nests chose the chain" $
        checkCases crossChainParentCases stoa stoaLowHeights stoaHighHeights

    , testCase "the transition version: off at 19 and on from 20" $
        forM_ [singletonChainGraph, petersenChainGraph] $ \g -> do
            let tv = auditFixTransitionCpmTestVersion g
                lows = [BlockHeight 1, BlockHeight 2, BlockHeight 19]
                highs = [BlockHeight 20, BlockHeight 21, BlockHeight 1_000_000]
            checkCases allCases tv lows highs
            checkUntouched tv (lows <> highs)

    , testCase "versions without the fork: never on" $
        forM_ [pact5InstantCpmTestVersion, pact5SlowCpmTestVersion, yinTransitionCpmTestVersion] $ \mk -> do
            let tv = mk petersenChainGraph
                hs = [BlockHeight 1, BlockHeight 20, BlockHeight 1_000_000]
            checkCases allCases tv hs []
            checkUntouched tv hs
    ]

-- -------------------------------------------------------------------------- --
-- Through real blocks

-- | 'StoaAuditFix' at block height 20 on every chain.
v :: ChainwebVersion
v = auditFixTransitionCpmTestVersion petersenChainGraph

forkHeight :: BlockHeight
forkHeight = BlockHeight 20

chain :: Word32 -> ChainId
chain = unsafeChainId

-- | A module with a two-step defpact whose first step yields without a target
-- chain; its second step resumes the yield and records that it ran.
relayModule :: Text
relayModule = T.unlines
    [ "(namespace 'free)"
    , "(module ccrelay G"
    , "  (defcap G () true)"
    , "  (defschema run value:integer)"
    , "  (deftable runs:{run})"
    , "  (defpact relay (n:integer)"
    , "    (step (yield {\"n\": n}))"
    , "    (step (resume {\"n\" := m} (write runs (int-to-str 10 m) {\"value\": m}) m)))"
    , "  (defun ran:integer (k:string)"
    , "    (with-default-read runs k {\"value\": 0} {\"value\" := x} x)))"
    , "(create-table runs)"
    ]

coin :: ModuleName
coin = ModuleName "coin" Nothing

-- | Pact decimal literal (always with a point).
decimalLit :: Decimal -> Text
decimalLit d = let s = T.pack (show d) in if T.any (== '.') s then s else s <> ".0"

-- | Mined in the block at height @h@, as @/poll@ reports it.
minedAt :: BlockHeight -> P.Prop TestPact5CommandResult
minedAt h = P.fun _crMetaData
    ? P.match (_Just . A._Object . at "blockHeight" . _Just . A._Number)
    ? P.equals (fromIntegral h)

-- | Mined in the block at height @h@, and succeeded.
okAt :: BlockHeight -> P.Prop TestPact5CommandResult
okAt h = P.checkAll [successfulTx, minedAt h]

-- | Mined in the block at height @h@, and failed with an error message that
-- satisfies @msg@.
failedAt :: BlockHeight -> P.Prop Text -> P.Prop TestPact5CommandResult
failedAt h msg = P.checkAll
    [ minedAt h
    , P.fun _crResult ? P.match _PactResultErr ? P.fun _peMsg ? P.fun _boundedText ? msg
    ]

-- | The coin event @TRANSFER debited credited amount@.
hasTransfer :: Text -> Text -> Decimal -> TestPact5CommandResult -> Bool
hasTransfer debited credited amount r = any isIt (_crEvents r)
  where
    isIt e = _peName e == "TRANSFER" && _peModule e == coin
        && _peArgs e == [PString debited, PString credited, PDecimal amount]

-- | The newest cut of a fixture.
latestCutOf :: Fixture -> IO Cut
latestCutOf fx = do
    cf <- CutFixture.cutFixture fx
    cf ^. CutFixture.fixtureCutDb . cut

-- | Mine until the newest block on every chain is at h.
mineToIn :: Fixture -> BlockHeight -> IO ()
mineToIn fx h = do
    cur <- _cutMaxHeight <$> latestCutOf fx
    when (cur > h) $
        assertFailure ("already at " <> show cur <> ", past " <> show h)
    replicateM_ (int (h - cur)) (CutFixture.advanceAllChains_ fx)

-- | Send each command to its chain, mine one block on every chain, and return
-- the results in order.
mineOneIn :: Fixture -> [(ChainId, Command Text)] -> IO [TestPact5CommandResult]
mineOneIn fx cmds = do
    forM_ cmds $ \(c, cmd) -> send fx v c [cmd]
    CutFixture.advanceAllChains_ fx
    forM cmds $ \(c, cmd) -> poll fx v c [cmdToRequestKey cmd] >>= \case
        [Just r] -> return r
        other -> assertFailure ("no result on chain " <> show c <> ": " <> show other)

localOnIn :: Fixture -> ChainId -> Text -> IO (PactResult PactOnChainError)
localOnIn fx c code = do
    cmd <- buildTextCmd v $ set cbRPC (mkExec' code) $ defaultCmd c
    r <- local fx v c Nothing Nothing Nothing cmd
    maybe (assertFailure ("/local on " <> show c <> ": " <> show r)) (return . _crResult)
        (r ^? _Pact5LocalResultLegacy)

-- | The coin balance of an account; Nothing if it has none.
balanceOnIn :: Fixture -> ChainId -> Text -> IO (Maybe Decimal)
balanceOnIn fx c acct = localOnIn fx c ("(coin.get-balance \"" <> acct <> "\")") >>= \case
    PactResultOk (PDecimal d) -> return (Just d)
    PactResultErr _ -> return Nothing
    other -> assertFailure ("balance of " <> show acct <> ": " <> show other)

-- | The proof that the command with result @r@ on @src@ ran, for the chain @trg@.
proofForIn :: Fixture -> ChainId -> ChainId -> TestPact5CommandResult -> IO ContProof
proofForIn fx src trg r = do
    let req = SpvRequest (Wire.fromPact5RequestKey (_crReqKey r)) (Pact.ChainId (chainIdToText trg))
    runClientM (pactSpvApiClient v src req) (_serviceClientEnv fx) >>= \case
        Left e -> assertFailure ("/spv " <> show (src, trg) <> ": " <> show e)
        Right (TransactionOutputProofB64 p) -> return (ContProof (T.encodeUtf8 p))

-- | The defpact a result left to continue.
pendingOf :: TestPact5CommandResult -> IO DefPactExec
pendingOf r = maybe (assertFailure "the result has no continuation") return (_crContinuation r)

-- | Continue the defpact a result on @src@ left, on @trg@, with a proof for
-- @proofChain@ and the gas limit @gl@.
continueOnIn :: Fixture -> GasLimit -> ChainId -> ChainId -> ChainId -> TestPact5CommandResult -> IO (Command Text)
continueOnIn fx gl src proofChain trg r = do
    pe <- pendingOf r
    proof <- proofForIn fx src proofChain r
    buildTextCmd v
        $ set cbRPC (mkCont ContMsg
            { _cmPactId = _peDefPactId pe
            , _cmStep = succ (_peStep pe)
            , _cmRollback = False
            , _cmData = PUnit
            , _cmProof = Just proof
            })
        $ set cbGasLimit gl
        $ defaultCmd trg

acrossTheFork :: RocksDb -> (String -> IO ()) -> IO ()
acrossTheFork baseRdb step = runResourceT $ do
    fx <- mkFixture v baseRdb
    liftIO $ do
        let mineTo = mineToIn fx
            mineOne = mineOneIn fx
            localOn = localOnIn fx
            balanceOn = balanceOnIn fx
            continueOn = continueOnIn fx (GasLimit (Gas 10_000))

            -- What the relay's second step recorded on a chain for n (0: it did not run).
            relayRanOn :: ChainId -> Integer -> IO Integer
            relayRanOn c n = localOn c ("(free.ccrelay.ran \"" <> T.pack (show n) <> "\")") >>= \case
                PactResultOk (PInteger x) -> return x
                other -> assertFailure ("free.ccrelay.ran on " <> show c <> ": " <> show other)

            startRelay :: ChainId -> Integer -> IO (Command Text)
            startRelay c n = buildTextCmd v
                $ set cbRPC (mkExec' ("(free.ccrelay.relay " <> T.pack (show n) <> ")"))
                $ defaultCmd c

            coinTransfer :: ChainId -> ChainId -> Text -> Decimal -> IO (Command Text)
            coinTransfer src trg receiver amount = buildTextCmd v
                $ set cbSigners
                    [ mkEd25519Signer' sender00
                        [ CapToken (QualifiedName "GAS" coin) []
                        , CapToken (QualifiedName "TRANSFER_XCHAIN" coin)
                            [PString "sender00", PString receiver, PDecimal amount, PString (chainIdToText trg)]
                        ]
                    ]
                $ set cbRPC (mkExec
                    ("(coin.transfer-crosschain \"sender00\" \"" <> receiver <> "\" (read-keyset \"ks\") \""
                        <> chainIdToText trg <> "\" " <> decimalLit amount <> ")")
                    (mkKeySetData "ks" [sender01]))
                $ defaultCmd src

            -- A coin transfer step left a cross-chain yield to trg, made on src.
            checkCoinYield :: ChainId -> ChainId -> TestPact5CommandResult -> IO ()
            checkCoinYield src trg r = do
                pe <- pendingOf r
                case _peYield pe of
                    Just (Yield _ (Just (Provenance t _)) (Just s)) -> do
                        assertEqual "target chain of the yield" (Pact.ChainId (chainIdToText trg)) t
                        assertEqual "source chain of the yield" (Pact.ChainId (chainIdToText src)) s
                    other -> assertFailure ("not a cross-chain yield: " <> show other)

            -- The relay's first step left a yield without a target chain.
            checkRelayYield :: TestPact5CommandResult -> IO ()
            checkRelayYield r = do
                pe <- pendingOf r
                case _peYield pe of
                    Just (Yield _ Nothing _) -> return ()
                    other -> assertFailure ("expected a yield without a target chain: " <> show other)

        let relayChains = [chain 1, chain 4, chain 7, chain 8]
            (relayBelowSrc, relayBelowTrg) = (chain 1, chain 4)
            (relayAcrossSrc, relayAcrossTrg) = (chain 7, chain 8)
            (coinBelowSrc, coinBelowTrg, coinBelowWrong) = (chain 5, chain 6, chain 7)
            (coinAcrossSrc, coinAcrossTrg, coinAcrossWrong) = (chain 3, chain 2, chain 1)
            (coinAboveSrc, coinAboveTrg) = (chain 0, chain 9)
            amountBelow, amountAcross, amountAbove :: Decimal
            amountBelow = 0.4
            amountAcross = 0.3
            amountAbove = 0.25

        step "the version has StoaAuditFix at block height 20 on every chain"
        forM_ (chainIds v) $ \cid ->
            assertEqual (show cid)
                (Just (ForkAtBlockHeight forkHeight))
                (v ^? versionForks . at StoaAuditFix . _Just . atChain cid)

        step "block 10: deploy the relay module on the chains it runs on"
        mineTo 9
        deploys <- forM relayChains $ \c -> fmap (c,) $ buildTextCmd v
            $ set cbRPC (mkExec' relayModule)
            $ set cbGasLimit (GasLimit (Gas 30_000))
            $ defaultCmd c
        mineOne deploys >>= P.list (okAt 10 <$ deploys)

        step "block 11 (below the height): start every defpact"
        started <- mineOne =<< sequence
            [ (relayBelowSrc,) <$> startRelay relayBelowSrc 19
            , (relayAcrossSrc,) <$> startRelay relayAcrossSrc 20
            , (coinBelowSrc,) <$> coinTransfer coinBelowSrc coinBelowTrg "f14b-below" amountBelow
            , (coinAcrossSrc,) <$> coinTransfer coinAcrossSrc coinAcrossTrg "f14b-across" amountAcross
            ]
        [relayBelow, relayAcross, coinBelow, coinAcross] <- return started
        started & P.list (okAt 11 <$ started)
        checkRelayYield relayBelow
        checkRelayYield relayAcross
        checkCoinYield coinBelowSrc coinBelowTrg coinBelow
        checkCoinYield coinAcrossSrc coinAcrossTrg coinAcross
        assertBool "the sender is debited the amount below" (hasTransfer "sender00" "" amountBelow coinBelow)
        assertBool "the sender is debited the amount across" (hasTransfer "sender00" "" amountAcross coinAcross)

        step "block 19 (below the height): continue with proofs"
        mineTo 18
        at19 <- mineOne =<< sequence
            [ (relayBelowTrg,) <$> continueOn relayBelowSrc relayBelowTrg relayBelowTrg relayBelow
            , (coinBelowTrg,) <$> continueOn coinBelowSrc coinBelowTrg coinBelowTrg coinBelow
            , (coinBelowWrong,) <$> continueOn coinBelowSrc coinBelowWrong coinBelowWrong coinBelow
            ]
        [relayBelowDone, coinBelowDone, coinBelowWrongDone] <- return at19
        relayBelowDone & okAt 19
        relayRanOn relayBelowTrg 19 >>= assertEqual "below the fork the relay's second step ran" 19
        coinBelowDone & okAt 19
        assertBool "the receiver is credited the amount below" (hasTransfer "" "f14b-below" amountBelow coinBelowDone)
        balanceOn coinBelowTrg "f14b-below" >>= assertEqual "the receiver below holds what was sent" (Just amountBelow)
        coinBelowWrongDone & failedAt 19 (textContains "Yield provenance does not match")
        balanceOn coinBelowWrong "f14b-below" >>= assertEqual "nothing arrived on the wrong chain below" Nothing

        step "block 20 (the height): continue with proofs"
        at20 <- mineOne =<< sequence
            [ (relayAcrossTrg,) <$> continueOn relayAcrossSrc relayAcrossTrg relayAcrossTrg relayAcross
            , (coinAcrossTrg,) <$> continueOn coinAcrossSrc coinAcrossTrg coinAcrossTrg coinAcross
            , (coinAcrossWrong,) <$> continueOn coinAcrossSrc coinAcrossWrong coinAcrossWrong coinAcross
            ]
        [relayAcrossDone, coinAcrossDone, coinAcrossWrongDone] <- return at20
        relayAcrossDone & failedAt 20 (P.equals ("Continuation error: " <> noTargetError))
        relayRanOn relayAcrossTrg 20 >>= assertEqual "the refused relay step did not run" 0
        coinAcrossDone & okAt 20
        assertBool "the receiver is credited the amount across" (hasTransfer "" "f14b-across" amountAcross coinAcrossDone)
        balanceOn coinAcrossTrg "f14b-across" >>= assertEqual "the receiver across holds what was sent" (Just amountAcross)
        coinAcrossWrongDone & failedAt 20 (P.equals ("Continuation error: " <> otherChainError))
        balanceOn coinAcrossWrong "f14b-across" >>= assertEqual "nothing arrived on the wrong chain across" Nothing

        step "blocks 21 and 24 (above the height): a coin transfer started and redeemed"
        [coinAbove] <- mineOne . pure . (coinAboveSrc,)
            =<< coinTransfer coinAboveSrc coinAboveTrg "f14b-above" amountAbove
        coinAbove & okAt 21
        checkCoinYield coinAboveSrc coinAboveTrg coinAbove
        assertBool "the sender is debited the amount above" (hasTransfer "sender00" "" amountAbove coinAbove)
        mineTo 23
        [coinAboveDone] <- mineOne . pure . (coinAboveTrg,)
            =<< continueOn coinAboveSrc coinAboveTrg coinAboveTrg coinAbove
        coinAboveDone & okAt 24
        assertBool "the receiver is credited the amount above" (hasTransfer "" "f14b-above" amountAbove coinAboveDone)
        balanceOn coinAboveTrg "f14b-above" >>= assertEqual "the receiver above holds what was sent" (Just amountAbove)

-- -------------------------------------------------------------------------- --
-- Through real blocks: steps that left no yield of their own

-- | A module for steps that leave no yield of their own:
--
-- * @plain@ never yields; its second step records that it ran ('mark');
-- * @wrapped@ never yields itself; its steps run a coin cross-chain transfer
--   as a nested defpact;
-- * @rewrapped@ runs @wrapped@ as a nested defpact: a wrapper in a wrapper;
-- * @wrapped-plain@ never yields itself; its steps run a coin cross-chain
--   transfer and @plain@ as nested defpacts.
--
-- The second step of each continues its nested defpacts, so they run where it
-- runs.
nestModule :: Text
nestModule = T.unlines
    [ "(namespace 'free)"
    , "(module ccnest G"
    , "  (defcap G () true)"
    , "  (defschema run value:integer)"
    , "  (deftable runs:{run})"
    , "  (defun mark:integer (n:integer)"
    , "    (write runs (int-to-str 10 n) {\"value\": n})"
    , "    n)"
    , "  (defun ran:integer (k:string)"
    , "    (with-default-read runs k {\"value\": 0} {\"value\" := x} x))"
    , "  (defpact plain (n:integer)"
    , "    (step n)"
    , "    (step (mark n)))"
    , "  (defpact wrapped (sender:string receiver:string receiver-guard:guard target-chain:string amount:decimal)"
    , "    (step (coin.transfer-crosschain sender receiver receiver-guard target-chain amount))"
    , "    (step (continue (coin.transfer-crosschain sender receiver receiver-guard target-chain amount))))"
    , "  (defpact rewrapped (sender:string receiver:string receiver-guard:guard target-chain:string amount:decimal)"
    , "    (step (wrapped sender receiver receiver-guard target-chain amount))"
    , "    (step (continue (wrapped sender receiver receiver-guard target-chain amount))))"
    , "  (defpact wrapped-plain (sender:string receiver:string receiver-guard:guard target-chain:string amount:decimal n:integer)"
    , "    (step"
    , "      (let ((r (coin.transfer-crosschain sender receiver receiver-guard target-chain amount)))"
    , "        (plain n)"
    , "        r))"
    , "    (step"
    , "      (let ((r (continue (coin.transfer-crosschain sender receiver receiver-guard target-chain amount))))"
    , "        (continue (plain n))"
    , "        r))))"
    , "(create-table runs)"
    ]

-- | A defpact a proved step nests, as the tests see it: its name, the shape of
-- its yield ('yieldShape') and what it nests in turn.
data Nest = Nest Text Text [Nest]
    deriving (Eq, Ord, Show)

-- | What a defpact record nests, each level sorted.
nests :: Map.Map DefPactId NestedDefPactExec -> [Nest]
nests m = sort
    [ Nest (renderQualName (_pcName (_npeContinuation n))) (yieldShape (_npeYield n)) (nests (_npeNestedDefPactExec n))
    | n <- Map.elems m
    ]

-- | Sorted on each level, as 'nests' gives it.
sortedNests :: [Nest] -> [Nest]
sortedNests ns = sort [ Nest nm y (sortedNests sub) | Nest nm y sub <- ns ]

-- | The shape of a yield: none, one without a target chain, or the target and
-- source chains of a cross-chain yield.
yieldShape :: Maybe Yield -> Text
yieldShape = \case
    Nothing -> "none"
    Just (Yield _ Nothing _) -> "without a target chain"
    Just (Yield _ (Just (Provenance (Pact.ChainId t) _)) s) ->
        "to " <> t <> " from " <> maybe "no chain" (\(Pact.ChainId c) -> c) s

-- | A nested coin cross-chain transfer from @src@ to @trg@.
transferNest :: ChainId -> ChainId -> Nest
transferNest src trg =
    Nest "coin.transfer-crosschain" ("to " <> chainIdToText trg <> " from " <> chainIdToText src) []

-- | What ccnest.mark recorded on a chain for n (0: nothing).
ranOnIn :: Fixture -> ChainId -> Integer -> IO Integer
ranOnIn fx c n = localOnIn fx c ("(free.ccnest.ran \"" <> T.pack (show n) <> "\")") >>= \case
    PactResultOk (PInteger x) -> return x
    other -> assertFailure ("free.ccnest.ran on " <> show c <> ": " <> show other)

-- | A command on @src@ in which sender00 sends @amount@ to @receiver@ on
-- @trg@ through the defpact @fn@, which takes the arguments of
-- coin.transfer-crosschain, then @extra@.
sendVia :: Text -> Text -> ChainId -> ChainId -> Text -> Decimal -> IO (Command Text)
sendVia fn extra src trg receiver amount = buildTextCmd v
    $ set cbSigners
        [ mkEd25519Signer' sender00
            [ CapToken (QualifiedName "GAS" coin) []
            , CapToken (QualifiedName "TRANSFER_XCHAIN" coin)
                [PString "sender00", PString receiver, PDecimal amount, PString (chainIdToText trg)]
            ]
        ]
    $ set cbRPC (mkExec
        ("(" <> fn <> " \"sender00\" \"" <> receiver <> "\" (read-keyset \"ks\") \""
            <> chainIdToText trg <> "\" " <> decimalLit amount <> extra <> ")")
        (mkKeySetData "ks" [sender01]))
    $ set cbGasLimit (GasLimit (Gas 30_000))
    $ defaultCmd src

-- | The proved step left the yield @ys@ of its own and nests @ns@.
checkShape :: TestPact5CommandResult -> Text -> [Nest] -> IO ()
checkShape r ys ns = do
    pe <- pendingOf r
    assertEqual "the yield of the proved step" ys (yieldShape (_peYield pe))
    assertEqual "what the proved step nests" (sortedNests ns) (nests (_peNestedDefPactExec pe))

-- | The sender was debited what it sends to @receiver@.
checkDebited :: Text -> Decimal -> TestPact5CommandResult -> IO ()
checkDebited receiver amount r =
    assertBool ("the sender is debited what it sends to " <> T.unpack receiver)
        (hasTransfer "sender00" "" amount r)

-- | A transfer redeemed: the receiver on @trg@ is credited exactly @amount@,
-- and holds it.
checkCreditedIn :: Fixture -> ChainId -> Text -> Decimal -> TestPact5CommandResult -> IO ()
checkCreditedIn fx trg receiver amount r = do
    assertBool ("the receiver " <> T.unpack receiver <> " is credited what was sent")
        (hasTransfer "" receiver amount r)
    balanceOnIn fx trg receiver
        >>= assertEqual ("the receiver " <> T.unpack receiver <> " holds what was sent") (Just amount)

-- | Nothing arrived for @receiver@ on chain @c@.
checkNothingArrivedIn :: Fixture -> ChainId -> Text -> IO ()
checkNothingArrivedIn fx c receiver =
    balanceOnIn fx c receiver >>= assertEqual ("nothing arrived for " <> T.unpack receiver <> " on " <> show c) Nothing

noYieldAcrossTheFork :: RocksDb -> (String -> IO ()) -> IO ()
noYieldAcrossTheFork baseRdb step = runResourceT $ do
    fx <- mkFixture v baseRdb
    liftIO $ do
        let mineTo = mineToIn fx
            mineOne = mineOneIn fx
            continueOn = continueOnIn fx (GasLimit (Gas 30_000))
            ranOn = ranOnIn fx
            checkCredited = checkCreditedIn fx
            checkNothingArrived = checkNothingArrivedIn fx

            startPlain :: ChainId -> Integer -> IO (Command Text)
            startPlain c n = buildTextCmd v
                $ set cbRPC (mkExec' ("(free.ccnest.plain " <> T.pack (show n) <> ")"))
                $ defaultCmd c

        step "the version has StoaAuditFix at block height 20 on every chain"
        forM_ (chainIds v) $ \cid ->
            assertEqual (show cid)
                (Just (ForkAtBlockHeight forkHeight))
                (v ^? versionForks . at StoaAuditFix . _Just . atChain cid)

        step "block 10: deploy the nest module on every chain"
        mineTo 9
        deploys <- forM (toList (chainIds v)) $ \c -> fmap (c,) $ buildTextCmd v
            $ set cbRPC (mkExec' nestModule)
            $ set cbGasLimit (GasLimit (Gas 90_000))
            $ defaultCmd c
        mineOne deploys >>= P.list (okAt 10 <$ deploys)

        step "block 11 (below the height): start every defpact"
        started <- mineOne =<< sequence
            [ (chain 2,) <$> startPlain (chain 2) 19
            , (chain 6,) <$> startPlain (chain 6) 20
            , (chain 8,) <$> sendVia "free.ccnest.wrapped" "" (chain 8) (chain 0) "f14c-wrapped-below" 0.21
            , (chain 4,) <$> sendVia "free.ccnest.wrapped" "" (chain 4) (chain 5) "f14c-wrapped-across" 0.22
            , (chain 9,) <$> sendVia "free.ccnest.rewrapped" "" (chain 9) (chain 3) "f14c-rewrapped-below" 0.23
            , (chain 0,) <$> sendVia "free.ccnest.rewrapped" "" (chain 0) (chain 7) "f14c-rewrapped-across" 0.24
            , (chain 1,) <$> sendVia "free.ccnest.wrapped-plain" " 219" (chain 1) (chain 9) "f14c-mixed-below" 0.26
            , (chain 5,) <$> sendVia "free.ccnest.wrapped-plain" " 220" (chain 5) (chain 4) "f14c-mixed-across" 0.27
            ]
        [plainBelow, plainAcross, wrapBelow, wrapAcross, rewrapBelow, rewrapAcross, mixedBelow, mixedAcross]
            <- return started
        started & P.list (okAt 11 <$ started)
        checkShape plainBelow "none" []
        checkShape plainAcross "none" []
        checkShape wrapBelow "none" [transferNest (chain 8) (chain 0)]
        checkShape wrapAcross "none" [transferNest (chain 4) (chain 5)]
        checkShape rewrapBelow "none" [Nest "free.ccnest.wrapped" "none" [transferNest (chain 9) (chain 3)]]
        checkShape rewrapAcross "none" [Nest "free.ccnest.wrapped" "none" [transferNest (chain 0) (chain 7)]]
        checkShape mixedBelow "none" [transferNest (chain 1) (chain 9), Nest "free.ccnest.plain" "none" []]
        checkShape mixedAcross "none" [transferNest (chain 5) (chain 4), Nest "free.ccnest.plain" "none" []]
        checkDebited "f14c-wrapped-below" 0.21 wrapBelow
        checkDebited "f14c-wrapped-across" 0.22 wrapAcross
        checkDebited "f14c-rewrapped-below" 0.23 rewrapBelow
        checkDebited "f14c-rewrapped-across" 0.24 rewrapAcross
        checkDebited "f14c-mixed-below" 0.26 mixedBelow
        checkDebited "f14c-mixed-across" 0.27 mixedAcross

        step "block 19 (below the height): continue with proofs"
        mineTo 18
        at19 <- mineOne =<< sequence
            [ (chain 3,) <$> continueOn (chain 2) (chain 3) (chain 3) plainBelow
            , (chain 0,) <$> continueOn (chain 8) (chain 0) (chain 0) wrapBelow
            , (chain 1,) <$> continueOn (chain 8) (chain 1) (chain 1) wrapBelow
            , (chain 3,) <$> continueOn (chain 9) (chain 3) (chain 3) rewrapBelow
            , (chain 9,) <$> continueOn (chain 1) (chain 9) (chain 9) mixedBelow
            ]
        [plainBelowDone, wrapBelowDone, wrapBelowWrong, rewrapBelowDone, mixedBelowDone] <- return at19
        plainBelowDone & okAt 19
        ranOn (chain 3) 19 >>= assertEqual "below the fork the second step of the defpact that never yields ran" 19
        wrapBelowDone & okAt 19
        checkCredited (chain 0) "f14c-wrapped-below" 0.21 wrapBelowDone
        wrapBelowWrong & failedAt 19 (textContains "Yield provenance does not match")
        checkNothingArrived (chain 1) "f14c-wrapped-below"
        rewrapBelowDone & okAt 19
        checkCredited (chain 3) "f14c-rewrapped-below" 0.23 rewrapBelowDone
        mixedBelowDone & okAt 19
        checkCredited (chain 9) "f14c-mixed-below" 0.26 mixedBelowDone
        ranOn (chain 9) 219 >>= assertEqual "below the fork the nested defpact that never yields ran on the target chain" 219

        step "block 20 (the height): continue with proofs"
        at20 <- mineOne =<< sequence
            [ (chain 9,) <$> continueOn (chain 6) (chain 9) (chain 9) plainAcross
            , (chain 5,) <$> continueOn (chain 4) (chain 5) (chain 5) wrapAcross
            , (chain 6,) <$> continueOn (chain 4) (chain 6) (chain 6) wrapAcross
            , (chain 7,) <$> continueOn (chain 0) (chain 7) (chain 7) rewrapAcross
            , (chain 4,) <$> continueOn (chain 5) (chain 4) (chain 4) mixedAcross
            ]
        [plainAcrossDone, wrapAcrossDone, wrapAcrossWrong, rewrapAcrossDone, mixedAcrossDone] <- return at20
        plainAcrossDone & failedAt 20 (P.equals ("Continuation error: " <> noYieldError))
        ranOn (chain 9) 20 >>= assertEqual "the refused step of the defpact that never yields did not run" 0
        wrapAcrossDone & okAt 20
        checkCredited (chain 5) "f14c-wrapped-across" 0.22 wrapAcrossDone
        wrapAcrossWrong & failedAt 20 (P.equals ("Continuation error: " <> nestedError))
        checkNothingArrived (chain 6) "f14c-wrapped-across"
        rewrapAcrossDone & okAt 20
        checkCredited (chain 7) "f14c-rewrapped-across" 0.24 rewrapAcrossDone
        mixedAcrossDone & failedAt 20 (P.equals ("Continuation error: " <> nestedError))
        checkNothingArrived (chain 4) "f14c-mixed-across"
        ranOn (chain 4) 220 >>= assertEqual "the refused nested defpact that never yields did not run" 0

-- -------------------------------------------------------------------------- --
-- Through real blocks: defpacts nested in a step with a cross-chain yield

-- | A module whose defpacts yield to a chain and nest defpacts there:
--
-- * @sent@ nests a coin cross-chain transfer to the chain it yields to;
-- * @sent-wrapped@ nests ccnest's @wrapped@, a wrapper of such a transfer;
-- * @sent-plain@ nests ccnest's @plain@, which never yields.
--
-- The second step of each resumes its own yield and continues what it nests.
sentModule :: Text
sentModule = T.unlines
    [ "(namespace 'free)"
    , "(module ccsent G"
    , "  (defcap G () true)"
    , "  (defpact sent (sender:string receiver:string receiver-guard:guard target-chain:string amount:decimal)"
    , "    (step"
    , "      (let ((r (coin.transfer-crosschain sender receiver receiver-guard target-chain amount)))"
    , "        (yield {\"amount\": amount} target-chain)"
    , "        r))"
    , "    (step"
    , "      (resume {\"amount\" := a}"
    , "        (continue (coin.transfer-crosschain sender receiver receiver-guard target-chain amount)))))"
    , "  (defpact sent-wrapped (sender:string receiver:string receiver-guard:guard target-chain:string amount:decimal)"
    , "    (step"
    , "      (let ((r (free.ccnest.wrapped sender receiver receiver-guard target-chain amount)))"
    , "        (yield {\"amount\": amount} target-chain)"
    , "        r))"
    , "    (step"
    , "      (resume {\"amount\" := a}"
    , "        (continue (free.ccnest.wrapped sender receiver receiver-guard target-chain amount)))))"
    , "  (defpact sent-plain (target-chain:string n:integer)"
    , "    (step"
    , "      (let ((r (free.ccnest.plain n)))"
    , "        (yield {\"n\": n} target-chain)"
    , "        r))"
    , "    (step"
    , "      (resume {\"n\" := m}"
    , "        (continue (free.ccnest.plain m))))))"
    ]

nestedUnderYieldAcrossTheFork :: RocksDb -> (String -> IO ()) -> IO ()
nestedUnderYieldAcrossTheFork baseRdb step = runResourceT $ do
    fx <- mkFixture v baseRdb
    liftIO $ do
        let mineTo = mineToIn fx
            mineOne = mineOneIn fx
            continueOn = continueOnIn fx (GasLimit (Gas 30_000))
            ranOn = ranOnIn fx
            checkCredited = checkCreditedIn fx

            startSentPlain :: ChainId -> ChainId -> Integer -> IO (Command Text)
            startSentPlain src trg n = buildTextCmd v
                $ set cbRPC (mkExec'
                    ("(free.ccsent.sent-plain \"" <> chainIdToText trg <> "\" " <> T.pack (show n) <> ")"))
                $ set cbGasLimit (GasLimit (Gas 30_000))
                $ defaultCmd src

        step "the version has StoaAuditFix at block height 20 on every chain"
        forM_ (chainIds v) $ \cid ->
            assertEqual (show cid)
                (Just (ForkAtBlockHeight forkHeight))
                (v ^? versionForks . at StoaAuditFix . _Just . atChain cid)

        step "blocks 9 and 10: deploy the nest module, then the sent module, on every chain"
        mineTo 8
        forM_ [(BlockHeight 9, nestModule), (BlockHeight 10, sentModule)] $ \(h, code) -> do
            deploys <- forM (toList (chainIds v)) $ \c -> fmap (c,) $ buildTextCmd v
                $ set cbRPC (mkExec' code)
                $ set cbGasLimit (GasLimit (Gas 90_000))
                $ defaultCmd c
            mineOne deploys >>= P.list (okAt h <$ deploys)

        step "block 11 (below the height): start every defpact"
        started <- mineOne =<< sequence
            [ (chain 6,) <$> sendVia "free.ccsent.sent" "" (chain 6) (chain 8) "f14c-sent-below" 0.31
            , (chain 2,) <$> sendVia "free.ccsent.sent" "" (chain 2) (chain 0) "f14c-sent-across" 0.32
            , (chain 1,) <$> sendVia "free.ccsent.sent-wrapped" "" (chain 1) (chain 3) "f14c-sent-wrapped-below" 0.33
            , (chain 4,) <$> sendVia "free.ccsent.sent-wrapped" "" (chain 4) (chain 9) "f14c-sent-wrapped-across" 0.34
            , (chain 3,) <$> startSentPlain (chain 3) (chain 5) 319
            , (chain 7,) <$> startSentPlain (chain 7) (chain 1) 320
            ]
        [sentBelow, sentAcross, sentWrappedBelow, sentWrappedAcross, sentPlainBelow, sentPlainAcross]
            <- return started
        started & P.list (okAt 11 <$ started)
        checkShape sentBelow "to 8 from 6" [transferNest (chain 6) (chain 8)]
        checkShape sentAcross "to 0 from 2" [transferNest (chain 2) (chain 0)]
        checkShape sentWrappedBelow "to 3 from 1" [Nest "free.ccnest.wrapped" "none" [transferNest (chain 1) (chain 3)]]
        checkShape sentWrappedAcross "to 9 from 4" [Nest "free.ccnest.wrapped" "none" [transferNest (chain 4) (chain 9)]]
        checkShape sentPlainBelow "to 5 from 3" [Nest "free.ccnest.plain" "none" []]
        checkShape sentPlainAcross "to 1 from 7" [Nest "free.ccnest.plain" "none" []]
        checkDebited "f14c-sent-below" 0.31 sentBelow
        checkDebited "f14c-sent-across" 0.32 sentAcross
        checkDebited "f14c-sent-wrapped-below" 0.33 sentWrappedBelow
        checkDebited "f14c-sent-wrapped-across" 0.34 sentWrappedAcross

        step "block 19 (below the height): continue with proofs"
        mineTo 18
        at19 <- mineOne =<< sequence
            [ (chain 8,) <$> continueOn (chain 6) (chain 8) (chain 8) sentBelow
            , (chain 3,) <$> continueOn (chain 1) (chain 3) (chain 3) sentWrappedBelow
            , (chain 5,) <$> continueOn (chain 3) (chain 5) (chain 5) sentPlainBelow
            ]
        [sentBelowDone, sentWrappedBelowDone, sentPlainBelowDone] <- return at19
        sentBelowDone & okAt 19
        checkCredited (chain 8) "f14c-sent-below" 0.31 sentBelowDone
        sentWrappedBelowDone & okAt 19
        checkCredited (chain 3) "f14c-sent-wrapped-below" 0.33 sentWrappedBelowDone
        sentPlainBelowDone & okAt 19
        ranOn (chain 5) 319
            >>= assertEqual "below the fork the nested defpact that never yields ran on the chain its parent yielded to" 319

        step "block 20 (the height): continue with proofs"
        at20 <- mineOne =<< sequence
            [ (chain 0,) <$> continueOn (chain 2) (chain 0) (chain 0) sentAcross
            , (chain 9,) <$> continueOn (chain 4) (chain 9) (chain 9) sentWrappedAcross
            , (chain 1,) <$> continueOn (chain 7) (chain 1) (chain 1) sentPlainAcross
            ]
        [sentAcrossDone, sentWrappedAcrossDone, sentPlainAcrossDone] <- return at20
        sentAcrossDone & okAt 20
        checkCredited (chain 0) "f14c-sent-across" 0.32 sentAcrossDone
        sentWrappedAcrossDone & okAt 20
        checkCredited (chain 9) "f14c-sent-wrapped-across" 0.34 sentWrappedAcrossDone
        sentPlainAcrossDone & failedAt 20 (P.equals ("Continuation error: " <> nestedError))
        ranOn (chain 1) 320 >>= assertEqual "the refused nested defpact that never yields did not run" 0
