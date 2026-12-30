{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.SpvOutOfBounds
-- License: MIT
-- Stability: experimental
--
-- An SPV proof whose target header is not in the chain below the header it is
-- checked against is refused with the message stoa's blocks carry:
-- @spv verification failed: target header is not in the chain or is out of
-- bounds@. A transaction checks a proof in two ways, and both refuse it with
-- that message: the continuation of a cross-chain defpact, and @verify-spv@
-- with a @TXOUT@ proof. The message is part of the result of a failed
-- transaction, so it is on chain: it must not change.
--
-- Stoa has no proof root expiry ('_versionSpvProofRootValidWindow' is
-- 'Nothing'), so the lower bound of a check is genesis, and a proof is out of
-- bounds when its header is not an ancestor of the header the check runs
-- against. Here the real proof of a cross-chain transfer from chain 0 to chain
-- 9 is checked against the genesis header of chain 9, below its header, and,
-- as the control, against the tip of chain 9, where it is accepted:
--
--   1. by the SPV support of a block itself ('pactSPV');
--   2. through Pact, with @/local@ run on the tip and on the genesis header
--      (a rewind depth beyond genesis), which builds the same SPV support from
--      the header it runs on: the error a transaction gets.
--
module Chainweb.Test.Stoa.SpvOutOfBounds
( tests
) where

import Control.Lens
import Control.Monad (replicateM_, void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (runResourceT)

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text.Encoding qualified as T

import Servant.Client (runClientM)

import Chainweb.BlockHeader (genesisBlockHeader)
import Chainweb.Cut (cutMap)
import Chainweb.CutDB (cut, cutDbBlockHeaderDb)
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Pact.RestAPI.Client (pactSpvApiClient)
import Chainweb.Pact.RestAPI.Command qualified as Wire
import Chainweb.Pact.Types (RewindDepth(..), SpvRequest(..), TransactionOutputProofB64(..), _Pact5LocalResultLegacy)
import Chainweb.Pact5.SPV (pactSPV)
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest (Fixture(..), local, mkFixture, poll, send)
import Chainweb.Test.TestVersions (pact5InstantCpmTestVersion)
import Chainweb.Utils (decodeB64UrlNoPaddingText)
import Chainweb.Version

import Pact.Core.Capabilities
import Pact.Core.ChainData qualified as Pact (ChainId(..))
import Pact.Core.Command.RPC (ContMsg(..))
import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.DefPacts.Types
import Pact.Core.Errors (PactOnChainError(..), _boundedText)
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.Core.SPV (ContProof(..), SPVSupport(..))
import Pact.Core.StableEncoding (decodeStable)

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests baseRdb = testCaseSteps
    "Stoa: an SPV proof whose header is out of bounds is refused with the message stoa's blocks carry"
    (outOfBounds baseRdb)

-- | What a proof check says of a proof whose target header is not in the
-- chain below the header it is checked against.
outOfBoundsMessage :: Text
outOfBoundsMessage = "spv verification failed: target header is not in the chain or is out of bounds"

srcChain, trgChain :: ChainId
srcChain = unsafeChainId 0
trgChain = unsafeChainId 9

outOfBounds :: RocksDb -> (String -> IO ()) -> IO ()
outOfBounds baseRdb step = runResourceT $ do
    let v = pact5InstantCpmTestVersion petersenChainGraph
    fx <- mkFixture v baseRdb
    liftIO $ do
        step "a cross-chain transfer from chain 0 to chain 9"
        transfer <- buildTextCmd v
            $ set cbSigners
                [ mkEd25519Signer' sender00
                    [ CapToken (QualifiedName "GAS" coin) []
                    , CapToken (QualifiedName "TRANSFER_XCHAIN" coin)
                        [PString "sender00", PString "sender01", PDecimal 1.0, PString "9"]
                    ]
                ]
            $ set cbRPC (mkExec
                "(coin.transfer-crosschain \"sender00\" \"sender01\" (read-keyset \"ks\") \"9\" 1.0)"
                (mkKeySetData "ks" [sender01]))
            $ defaultCmd srcChain
        send fx v srcChain [transfer]
        -- the block of the transfer, then enough blocks for chain 9 to see it
        -- (the diameter of the Petersen graph is 2)
        replicateM_ 3 (CutFixture.advanceAllChains_ fx)
        sent <- poll fx v srcChain [cmdToRequestKey transfer] >>= \case
            [Just r] -> return r
            other -> assertFailure ("the transfer was not mined: " <> show other)
        pe <- maybe (assertFailure "the transfer left no defpact") return (_crContinuation sent)

        step "its proof for chain 9"
        let req = SpvRequest (Wire.fromPact5RequestKey (_crReqKey sent)) (Pact.ChainId "9")
        proofB64 <- runClientM (pactSpvApiClient v srcChain req) (_serviceClientEnv fx) >>= \case
            Left e -> assertFailure ("/spv: " <> show e)
            Right (TransactionOutputProofB64 p) -> return p
        let contProof = ContProof (T.encodeUtf8 proofB64)
        proofBytes <- decodeB64UrlNoPaddingText proofB64
        -- the proof as the Pact object @verify-spv@ takes, decoded as Pact
        -- decodes the data of a transaction
        proofObject <- maybe (assertFailure "the proof is not a Pact object") return
            (decodeStable @(Map.Map Field PactValue) proofBytes)

        let cutDb = _cutFixture fx ^. CutFixture.fixtureCutDb
            bdb = cutDb ^?! cutDbBlockHeaderDb trgChain
            genesis = genesisBlockHeader v trgChain
        tip <- (^?! cutMap . ix trgChain) <$> (cutDb ^. cut)

        step "the SPV support of a block on the tip of chain 9 accepts the proof"
        _spvVerifyContinuation (pactSPV bdb tip) contProof >>= \case
            Right proved -> assertEqual "the proved defpact" (_peDefPactId pe) (_peDefPactId proved)
            Left e -> assertFailure ("the continuation proof is refused on the tip: " <> show e)
        _spvSupport (pactSPV bdb tip) "TXOUT" (ObjectData proofObject) >>= \case
            Right _ -> return ()
            Left e -> assertFailure ("the TXOUT proof is refused on the tip: " <> show e)

        step "the SPV support of a block on the genesis header of chain 9 refuses it"
        cont <- _spvVerifyContinuation (pactSPV bdb genesis) contProof
        assertEqual "continuation" (Left outOfBoundsMessage) (_peDefPactId <$> cont)
        txout <- _spvSupport (pactSPV bdb genesis) "TXOUT" (ObjectData proofObject)
        assertEqual "verify-spv TXOUT" (Left outOfBoundsMessage) (void txout)

        step "through Pact: /local on the tip of chain 9 accepts the proof"
        contCmd <- buildTextCmd v
            $ set cbRPC (mkCont ContMsg
                { _cmPactId = _peDefPactId pe
                , _cmStep = succ (_peStep pe)
                , _cmRollback = False
                , _cmData = PUnit
                , _cmProof = Just contProof
                })
            $ defaultCmd trgChain
        verifyCmd <- buildTextCmd v
            $ set cbRPC (mkExec "(verify-spv \"TXOUT\" (read-msg \"proof\"))"
                (PObject (Map.singleton (Field "proof") (PObject proofObject))))
            $ defaultCmd trgChain
        let localResult depth cmd = do
                r <- local fx v trgChain Nothing Nothing depth cmd
                maybe (assertFailure ("/local: " <> show r)) (return . _crResult)
                    (r ^? _Pact5LocalResultLegacy)
            isOk = \case
                PactResultOk _ -> True
                PactResultErr _ -> False
            errorMessage = \case
                PactResultErr e -> Just (_boundedText (_peMsg e))
                PactResultOk _ -> Nothing
        localResult Nothing contCmd >>= \r ->
            assertBool ("the continuation on the tip: " <> show r) (isOk r)
        localResult Nothing verifyCmd >>= \r ->
            assertBool ("verify-spv on the tip: " <> show r) (isOk r)

        step "through Pact: /local on the genesis header of chain 9 refuses it"
        localResult (Just (RewindDepth 1000)) contCmd >>= \r ->
            assertEqual "the continuation on genesis"
                (Just ("Continuation error: " <> outOfBoundsMessage)) (errorMessage r)
        localResult (Just (RewindDepth 1000)) verifyCmd >>= \r ->
            assertEqual "verify-spv on genesis"
                (Just ("SPV verification failure: " <> outOfBoundsMessage)) (errorMessage r)
  where
    coin = ModuleName "coin" Nothing
