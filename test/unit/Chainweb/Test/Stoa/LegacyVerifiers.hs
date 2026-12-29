{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.LegacyVerifiers
-- License: MIT
-- Stability: experimental
--
-- The verifier pipeline below and at 'StoaAuditFix' on the real @stoa@
-- version, through 'runVerifiers', the entry point block validation, block
-- creation and @/local@ share.
--
-- Below the fork, transactions must get exactly the outcome v3.2.1-stoa.4 gave
-- them: the same success and gas, or the same on-chain error. The expected
-- values are not written by hand. They are what a v3.2.1-stoa.4 build produced
-- for the same payloads (the verifier differential, @vdiff@), recorded in
-- "Chainweb.Test.Stoa.LegacyVerifierGoldens" together with what the current
-- pipeline produces from the fork on. The cases are chosen where the two
-- pipelines differ: values Pact 4 cannot decode, values Pact 4 classifies or
-- renders differently, capability names Pact 4 parses differently, and the
-- two signed_list preimages; and some where they agree.
--
-- From the fork on, stoa enables only @signed_list@: a case that names
-- @allow@ or @hyperlane_v3_message@ is refused there as naming a verifier that
-- does not exist, before any plugin runs, and the goldens record that refusal
-- as measured. One test per plugin pins the rule itself on every chain: it is
-- the proof that the plugin is switched off at the fork height and stays
-- enabled below it.
--
-- The fork height is read from the version, so this holds for whatever height
-- @stoa@ is given.
--
module Chainweb.Test.Stoa.LegacyVerifiers
( tests
) where

import Control.Lens
import Control.Monad (forM_)
import Control.Monad.Except (runExceptT)
import Control.Monad.Reader (runReaderT)

import Data.ByteString qualified as B
import Data.ByteString.Short qualified as SB
import Data.IORef
import Data.Map.Strict qualified as M
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

import Test.Tasty
import Test.Tasty.HUnit

import Pact.Core.ChainData (pmGasLimit)
import Pact.Core.Command.Types (Command(..), cmdPayload, pMeta)
import Pact.Core.Errors (pactErrorToOnChainError)
import Pact.Core.Gas
import Pact.Core.Hash (Hash(..))
import Pact.Core.Names (VerifierName(..))
import Pact.JSON.Encode qualified as J

import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.ForkState (ForkNumber(..))
import Chainweb.Logger
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact5.Transaction (parseCommand, payloadObj)
import Chainweb.Pact5.TransactionExec (TransactionEnv(..), TransactionM(..), runVerifiers)
import Chainweb.Pact5.Types (TxContext(..))
import Chainweb.VerifierPlugin.Legacy qualified as Legacy
import Chainweb.VerifierPlugin.Legacy.Values qualified as Legacy
import Chainweb.Version
import Chainweb.Version.Guards (stoaAuditFix)
import Chainweb.Version.Stoa (stoa)
import Chainweb.Version.Utils qualified as Current

import Chainweb.Test.Stoa.LegacyVerifierGoldens

import System.LogLevel (LogLevel(..))

-- | The height at which 'StoaAuditFix' activates on a stoa chain.
forkHeightOn :: ChainId -> BlockHeight
forkHeightOn cid = case stoa ^? versionForks . at StoaAuditFix . _Just . atChain cid of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("LegacyVerifiers: StoaAuditFix is not at a block height on stoa: " <> show other)

-- | Run 'runVerifiers' for a payload in the block at height @h@ of a stoa
-- chain: the outcome, and the milligas the verifiers charged.
outcomeAt :: ChainId -> BlockHeight -> Text -> IO Outcome
outcomeAt cid h payloadText = do
    let cmd = Command
            { _cmdPayload = payloadText
            , _cmdSigs = []
            , _cmdHash = Hash (SB.toShort (B.replicate 32 0))
            }
    tx <- case parseCommand cmd of
        Left e -> assertFailure ("the payload does not decode: " <> show e)
        Right ptx -> return (view payloadObj <$> ptx)
    let gasLimit = tx ^. cmdPayload . pMeta . pmGasLimit
    gasEnv <- mkTableGasEnv (MilliGasLimit (gasToMilliGas (gasLimit ^. _GasLimit))) GasLogsDisabled
    let txCtx = TxContext
            { _tcParentHeader = ParentHeader (genesisBlockHeader stoa cid & blockHeight .~ (h - 1))
            , _tcMiner = noMiner
            }
        env = TransactionEnv
            { _txEnvLogger = genericLogger Error (\_ -> return ())
            , _txEnvGasEnv = gasEnv
            }
    r <- runExceptT (runReaderT (runTransactionM (runVerifiers txCtx tx)) env)
    MilliGas used <- readIORef (_geGasRef gasEnv)
    return $ case r of
        Right () -> Ok (toInteger used)
        Left err
            | used == 0 -> Err (J.encodeText (pactErrorToOnChainError err))
            | otherwise -> Err ("charged " <> T.pack (show used) <> " milligas and failed with "
                <> J.encodeText (pactErrorToOnChainError err))

chain0 :: ChainId
chain0 = unsafeChainId 0

goldenCase :: Text -> Golden
goldenCase i = case filter ((== i) . goldenId) goldens of
    [g] -> g
    _ -> error ("LegacyVerifiers: case missing from the goldens: " <> T.unpack i)

-- | A case the two pipelines decide differently, on the plugin stoa keeps
-- enabled from the fork on: a @signed_list@ signature over the current
-- (tagged) preimage, which the v3.2.1 pipeline rejects and the current one
-- accepts.
probe :: Golden
probe = goldenCase "SL-tagged-a"

-- | A valid @hyperlane_v3_message@ transaction: accepted below the fork, and
-- from the fork on rejected, because the plugin is no longer enabled there.
hyperlaneOk :: Golden
hyperlaneOk = goldenCase "HL-1"

-- | A valid @allow@ transaction: accepted below the fork, and from the fork on
-- rejected, because the plugin is no longer enabled there.
allowOk :: Golden
allowOk = goldenCase "AL-1"

-- | The on-chain error of a transaction that names a verifier its block does
-- not enable, whether the name was never registered or the plugin is switched
-- off.
notEnabled :: Text -> Outcome
notEnabled n = Err ("{\"callStack\":[],\"type\":\"EvalError\",\"message\":\"verifier does not exist: "
    <> n <> "\",\"info\":\"<toplevel>:0\"}")

enabledNames :: ChainId -> BlockHeight -> Set.Set Text
enabledNames cid h = Set.fromList [ n | VerifierName n <- M.keys (Current.verifiersAt stoa cid (ForkNumber 0) h) ]

tests :: TestTree
tests = testGroup "Stoa verifier pipeline below and at StoaAuditFix"
    [ testCase "below the fork every case has its v3.2.1-stoa.4 outcome" $ do
        let h = forkHeightOn chain0 - 1
        forM_ goldens $ \g -> do
            got <- outcomeAt chain0 h (goldenPayload g)
            assertEqual (T.unpack (goldenId g) <> " at " <> show h) (goldenLegacy g) got

    , testCase "at and after the fork every case has the current outcome" $
        forM_ [0, 1] $ \d -> do
            let h = forkHeightOn chain0 + d
            forM_ goldens $ \g -> do
                got <- outcomeAt chain0 h (goldenPayload g)
                assertEqual (T.unpack (goldenId g) <> " at " <> show h) (goldenCurrent g) got

    , testCase "the cases do tell the pipelines apart" $ do
        let differing = [ goldenId g | g <- goldens, goldenLegacy g /= goldenCurrent g ]
        assertBool "most of the cases differ between the pipelines" (length differing * 2 > length goldens)
        assertBool "the probe differs" (goldenLegacy probe /= goldenCurrent probe)

    , testCase "every stoa chain switches pipelines exactly at the fork height" $
        forM_ (chainIds stoa) $ \cid -> do
            let h = forkHeightOn cid
            assertBool (show cid <> ": guard below") (not (stoaAuditFix stoa cid (h - 1)))
            assertBool (show cid <> ": guard at") (stoaAuditFix stoa cid h)
            outcomeAt cid (h - 2) (goldenPayload probe) >>= assertEqual (show cid <> " at H-2") (goldenLegacy probe)
            outcomeAt cid (h - 1) (goldenPayload probe) >>= assertEqual (show cid <> " at H-1") (goldenLegacy probe)
            outcomeAt cid h (goldenPayload probe) >>= assertEqual (show cid <> " at H") (goldenCurrent probe)
            outcomeAt cid (h + 1) (goldenPayload probe) >>= assertEqual (show cid <> " at H+1") (goldenCurrent probe)

    , testCase "hyperlane_v3_message is enabled below the fork and not from it, on every chain" $ do
        forM_ (chainIds stoa) $ \cid -> do
            let h = forkHeightOn cid
            forM_ [1, h - 1] $ \b -> assertEqual (show (cid, b) <> ": enabled below the fork")
                (Set.fromList ["allow", "hyperlane_v3_message", "signed_list"]) (enabledNames cid b)
            forM_ [h, h + 1] $ \b -> assertEqual (show (cid, b) <> ": enabled from the fork on")
                (Set.fromList ["signed_list"]) (enabledNames cid b)
            outcomeAt cid (h - 1) (goldenPayload hyperlaneOk) >>= assertEqual (show cid <> " at H-1") (goldenLegacy hyperlaneOk)
            outcomeAt cid h (goldenPayload hyperlaneOk) >>= assertEqual (show cid <> " at H") (goldenCurrent hyperlaneOk)
        -- the expectation itself, so the goldens cannot drift into accepting it
        assertEqual "HL-1 from the fork on"
            (Err "{\"callStack\":[],\"type\":\"EvalError\",\"message\":\"verifier does not exist: hyperlane_v3_message\",\"info\":\"<toplevel>:0\"}")
            (goldenCurrent hyperlaneOk)

    , testCase "allow is enabled below the fork and not from it, on every chain" $ do
        forM_ (chainIds stoa) $ \cid -> do
            let h = forkHeightOn cid
            forM_ [1, h - 1] $ \b -> do
                assertEqual (show (cid, b) <> ": enabled below the fork, the v3.2.1 set")
                    (Set.fromList ["allow", "hyperlane_v3_message", "signed_list"]) (enabledNames cid b)
                assertBool (show (cid, b) <> ": the v3.2.1 pipeline has allow below the fork")
                    (Legacy.VerifierName "allow" `M.member` Legacy.verifiersAt stoa cid (ForkNumber 0) b)
            forM_ [h, h + 1] $ \b -> assertEqual (show (cid, b) <> ": enabled from the fork on")
                (Set.fromList ["signed_list"]) (enabledNames cid b)
            outcomeAt cid (h - 1) (goldenPayload allowOk) >>= assertEqual (show cid <> " at H-1") (goldenLegacy allowOk)
            forM_ [h, h + 1] $ \b ->
                outcomeAt cid b (goldenPayload allowOk) >>= assertEqual (show cid <> " at " <> show b) (notEnabled "allow")
        -- the expectations themselves, so the goldens cannot drift into
        -- refusing allow below the fork or into accepting it from the fork on
        assertEqual "AL-1 below the fork" (Ok 100000) (goldenLegacy allowOk)
        assertEqual "AL-1 from the fork on" (notEnabled "allow") (goldenCurrent allowOk)
        let namingAllow = [ g | g <- goldens, "\"name\":\"allow\"" `T.isInfixOf` goldenPayload g ]
        assertBool "the goldens hold allow cases" (not (null namingAllow))
        forM_ namingAllow $ \g ->
            assertEqual (T.unpack (goldenId g) <> " from the fork on") (notEnabled "allow") (goldenCurrent g)
        -- the refusal is exactly the one a name that was never registered gets
        let neverRegistered = T.replace "\"name\":\"allow\"" "\"name\":\"no_such_verifier\"" (goldenPayload allowOk)
        forM_ [forkHeightOn chain0 - 1, forkHeightOn chain0] $ \b ->
            outcomeAt chain0 b neverRegistered >>= assertEqual ("a name never registered, at " <> show b)
                (notEnabled "no_such_verifier")

    , testCase "the legacy plugins are registered and enabled under the same names" $ do
        assertEqual "registered names"
            (Set.fromList ["allow", "hyperlane_v3_announcement", "hyperlane_v3_message", "signed_list"])
            (Set.fromList [ n | Legacy.VerifierName n <- M.keys Legacy.allVerifierPlugins ])
        forM_ (chainIds stoa) $ \cid -> forM_ [1, forkHeightOn cid - 1] $ \h ->
            assertEqual (show (cid, h) <> ": enabled names")
                (enabledNames cid h)
                (Set.fromList [ n | Legacy.VerifierName n <- M.keys (Legacy.verifiersAt stoa cid (ForkNumber 0) h) ])
        assertEqual "stoa enables the three plugins below the fork"
            (Set.fromList ["allow", "hyperlane_v3_message", "signed_list"])
            (Set.fromList [ n | Legacy.VerifierName n <- M.keys (Legacy.verifiersAt stoa chain0 (ForkNumber 0) 1) ])
    ]
