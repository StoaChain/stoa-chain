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
-- have left, in the proved step, either no yield or a cross-chain yield to the
-- chain it is continued on: 'Chainweb.Pact5.SPV.crossChainYieldTo', switched
-- on by 'Chainweb.Pact5.TransactionExec.continuationSpv'.
--
--   1. The decision, for every shape of yield a proved step can leave.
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

noTargetError, otherChainError, noSourceError :: Text
noTargetError = "verifyCont: the proved yield has no target chain"
otherChainError = "verifyCont: the proved yield is for another chain"
noSourceError = "verifyCont: the proved yield does not record its source chain"

decisionTests :: [TestTree]
decisionTests =
    [ testCase "a cross-chain yield to this chain is accepted" $ do
        let pe = provedStep (Just (crossChainYield "9" (Just "0")))
        crossChainYieldTo chain9 pe @?= Right pe

    , testCase "a step that left no yield is accepted" $ do
        let pe = provedStep Nothing
        crossChainYieldTo chain9 pe @?= Right pe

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
    ]

-- -------------------------------------------------------------------------- --
-- The switch

-- | The 'StoaAuditFix' height of stoa, read from its fork table.
stoaAuditFixHeight :: BlockHeight
stoaAuditFixHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain (unsafeChainId 0 :: ChainId) of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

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

-- | Check the switch at heights below and at/after the fork on the chains of a
-- version.
checkSwitch :: ChainwebVersion -> [BlockHeight] -> [BlockHeight] -> Assertion
checkSwitch ver belowFork fromFork = forM_ (toList (chainIds ver)) $ \cid -> do
    let here = Pact.ChainId (chainIdToText cid)
        withoutTarget = provedStep (Just yieldWithoutTarget)
        toHere = provedStep (Just (Yield resumeData (Just (Provenance here someModuleHash)) (Just (Pact.ChainId "x"))))
        failedProof = Left "verifyCont: Cannot decode transaction output proof"
        where_ h = show (_versionName ver, cid, h)
    forM_ belowFork $ \h -> do
        r <- continueIn (ctxAt ver cid h) (Right withoutTarget)
        assertEqual (where_ h <> ": below the fork a yield without a target chain passes") (Right withoutTarget) r
    forM_ fromFork $ \h -> do
        r <- continueIn (ctxAt ver cid h) (Right withoutTarget)
        assertEqual (where_ h <> ": at or after the fork it is refused") (Left noTargetError) r
    forM_ (belowFork <> fromFork) $ \h -> do
        r1 <- continueIn (ctxAt ver cid h) (Right toHere)
        assertEqual (where_ h <> ": a cross-chain yield to this chain passes") (Right toHere) r1
        r2 <- continueIn (ctxAt ver cid h) failedProof
        assertEqual (where_ h <> ": a proof the check rejects keeps its error") failedProof r2
        r3 <- _spvSupport (continuationSpv (ctxAt ver cid h) (answering (Right withoutTarget))) "TXOUT" (ObjectData mempty)
        assertEqual (where_ h <> ": verify-spv is not touched") (Left "not a continuation") r3

switchTests :: [TestTree]
switchTests =
    [ testCase "stoa: off below the fork height and on at and after it on every chain" $ do
        assertBool "the fork is above the other stoa forks" (stoaAuditFixHeight > BlockHeight 600_000)
        checkSwitch stoa
            [BlockHeight 1, BlockHeight 516_500, BlockHeight 600_000, stoaAuditFixHeight - 1]
            [stoaAuditFixHeight, stoaAuditFixHeight + 1, stoaAuditFixHeight + 1_000_000]

    , testCase "the transition version: off at 19 and on from 20" $
        forM_ [singletonChainGraph, petersenChainGraph] $ \g ->
            checkSwitch (auditFixTransitionCpmTestVersion g)
                [BlockHeight 1, BlockHeight 2, BlockHeight 19]
                [BlockHeight 20, BlockHeight 21, BlockHeight 1_000_000]

    , testCase "versions without the fork: never on" $
        forM_ [pact5InstantCpmTestVersion, pact5SlowCpmTestVersion, yinTransitionCpmTestVersion] $ \mk ->
            checkSwitch (mk petersenChainGraph)
                [BlockHeight 1, BlockHeight 20, BlockHeight 1_000_000]
                []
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

acrossTheFork :: RocksDb -> (String -> IO ()) -> IO ()
acrossTheFork baseRdb step = runResourceT $ do
    fx <- mkFixture v baseRdb
    liftIO $ do
        let latestCut :: IO Cut
            latestCut = do
                cf <- CutFixture.cutFixture fx
                cf ^. CutFixture.fixtureCutDb . cut

            -- Mine until the newest block on every chain is at h.
            mineTo :: BlockHeight -> IO ()
            mineTo h = do
                cur <- _cutMaxHeight <$> latestCut
                when (cur > h) $
                    assertFailure ("already at " <> show cur <> ", past " <> show h)
                replicateM_ (int (h - cur)) (CutFixture.advanceAllChains_ fx)

            -- Send each command to its chain, mine one block on every chain,
            -- and return the results in order.
            mineOne :: [(ChainId, Command Text)] -> IO [TestPact5CommandResult]
            mineOne cmds = do
                forM_ cmds $ \(c, cmd) -> send fx v c [cmd]
                CutFixture.advanceAllChains_ fx
                forM cmds $ \(c, cmd) -> poll fx v c [cmdToRequestKey cmd] >>= \case
                    [Just r] -> return r
                    other -> assertFailure ("no result on chain " <> show c <> ": " <> show other)

            localOn :: ChainId -> Text -> IO (PactResult PactOnChainError)
            localOn c code = do
                cmd <- buildTextCmd v $ set cbRPC (mkExec' code) $ defaultCmd c
                r <- local fx v c Nothing Nothing Nothing cmd
                maybe (assertFailure ("/local on " <> show c <> ": " <> show r)) (return . _crResult)
                    (r ^? _Pact5LocalResultLegacy)

            -- The coin balance of an account; Nothing if it has none.
            balanceOn :: ChainId -> Text -> IO (Maybe Decimal)
            balanceOn c acct = localOn c ("(coin.get-balance \"" <> acct <> "\")") >>= \case
                PactResultOk (PDecimal d) -> return (Just d)
                PactResultErr _ -> return Nothing
                other -> assertFailure ("balance of " <> show acct <> ": " <> show other)

            -- What the relay's second step recorded on a chain for n (0: it did not run).
            relayRanOn :: ChainId -> Integer -> IO Integer
            relayRanOn c n = localOn c ("(free.ccrelay.ran \"" <> T.pack (show n) <> "\")") >>= \case
                PactResultOk (PInteger x) -> return x
                other -> assertFailure ("free.ccrelay.ran on " <> show c <> ": " <> show other)

            -- The proof that the command with result @r@ on @src@ ran, for the chain @trg@.
            proofFor :: ChainId -> ChainId -> TestPact5CommandResult -> IO ContProof
            proofFor src trg r = do
                let req = SpvRequest (Wire.fromPact5RequestKey (_crReqKey r)) (Pact.ChainId (chainIdToText trg))
                runClientM (pactSpvApiClient v src req) (_serviceClientEnv fx) >>= \case
                    Left e -> assertFailure ("/spv " <> show (src, trg) <> ": " <> show e)
                    Right (TransactionOutputProofB64 p) -> return (ContProof (T.encodeUtf8 p))

            -- The defpact a result left to continue.
            pendingOf :: TestPact5CommandResult -> IO DefPactExec
            pendingOf r = maybe (assertFailure "the result has no continuation") return (_crContinuation r)

            -- Continue the defpact a result on @src@ left, on @trg@, with a
            -- proof for @proofChain@.
            continueOn :: ChainId -> ChainId -> ChainId -> TestPact5CommandResult -> IO (Command Text)
            continueOn src proofChain trg r = do
                pe <- pendingOf r
                proof <- proofFor src proofChain r
                buildTextCmd v
                    $ set cbRPC (mkCont ContMsg
                        { _cmPactId = _peDefPactId pe
                        , _cmStep = succ (_peStep pe)
                        , _cmRollback = False
                        , _cmData = PUnit
                        , _cmProof = Just proof
                        })
                    $ defaultCmd trg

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
