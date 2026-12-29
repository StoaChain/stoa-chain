{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.VerifierTransition
-- License: MIT
-- Stability: experimental
--
-- The verifier pipeline across 'StoaAuditFix', on mined blocks.
--
-- Below the fork the three verifier plugins stoa enables run exactly as they
-- did on v3.2.1 ("Chainweb.VerifierPlugin.Legacy": the Pact 5 to Pact 4
-- conversion of every proof and capability argument, the Pact-4-typed
-- plugins); from the fork on they run on Pact 5 values
-- ("Chainweb.VerifierPlugin"). This mines an in-process network of
-- 'auditFixTransitionCpmTestVersion' (fork at block height 20) and puts the
-- same transactions into the blocks at 18 and 19 and at 20 and 21, one pair per
-- plugin whose result depends on the pipeline, and one transaction per plugin
-- whose result does not:
--
--   * @allow@ with a @null@ capability argument: 3.2.1 cannot decode it and
--     rejects the transaction; 3.3.0 grants the capability.
--
--   * @hyperlane_v3_message@: from the fork on it is no longer an enabled
--     verifier (stoa's rule, which the transition version copies), so a
--     transaction that names it fails as naming an unknown verifier. Below the
--     height it runs as on 3.2.1: a valid message is accepted, and a wrong
--     message id is rejected with the value rendered the 3.2.1 way (Pact 4's
--     record syntax).
--
--   * @signed_list@ over one message list, signed under each preimage: the
--     signature over the 3.2.1 preimage verifies only below the height, the
--     signature over the 3.3.0 preimage only from it.
--
-- and @/local@ follows the height of the block it executes in.
--
module Chainweb.Test.Stoa.VerifierTransition
( tests
) where

import Chainweb.BlockHeight
import Chainweb.Cut (Cut, _cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Pact.Types (_Pact5LocalResultLegacy)
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest hiding (tests)
import Chainweb.Test.Pact5.Utils (successfulTx)
import Chainweb.Test.Stoa.VerifierVectors
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion)
import Chainweb.Test.Utils (TestPact5CommandResult)
import Chainweb.Utils (encodeB64UrlNoPaddingText, int)
import Chainweb.Utils.Serialization (runPutS)
import Chainweb.VerifierPlugin.Hyperlane.Binary
import Chainweb.VerifierPlugin.Hyperlane.Utils (keccak256ByteString)
import Chainweb.Version

import Control.Lens
import Control.Monad (forM_, replicateM_, when)
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource (runResourceT)

import Data.Aeson.Lens qualified as A
import Data.ByteString qualified as B
import Data.Decimal (DecimalRaw(..))
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V

import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Errors
import Pact.Core.Gas.Types (Gas(..), GasLimit(..))
import Pact.Core.Literal (Literal(..))
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.Core.Verifiers

import PropertyMatchers ((?))
import PropertyMatchers qualified as P

import Test.Tasty
import Test.Tasty.HUnit

-- | 'StoaAuditFix' at block height 20 on every chain, stoa's verifier plugins.
v :: ChainwebVersion
v = auditFixTransitionCpmTestVersion petersenChainGraph

chain0 :: ChainId
chain0 = unsafeChainId 0

forkHeight :: BlockHeight
forkHeight = BlockHeight 20

-- -------------------------------------------------------------------------- --
-- The transactions

capC :: [PactValue] -> SigCapability
capC = SigCapability . CapToken (QualifiedName "C" (ModuleName "m" Nothing))

-- | A transaction that carries the given verifiers and does nothing else.
--
-- The gas limits are small enough that a whole batch fits the test block gas
-- limit (100,000), so every batch is mined into one block.
verifierTx :: Gas -> [Verifier ParsedVerifierProof] -> IO (Command Text)
verifierTx gas vs = buildTextCmd v
    $ set cbRPC (mkExec' "(+ 1 2)")
    $ set cbVerifiers vs
    $ set cbGasLimit (GasLimit gas)
    $ defaultCmd chain0

-- | @allow@: the proof is the JSON text of the capability it grants.
allowProofText :: [Text] -> Text
allowProofText args = "{\"name\":\"m.C\",\"args\":[" <> T.intercalate "," args <> "]}"

allowOk, allowNull :: Verifier ParsedVerifierProof
allowOk = Verifier (VerifierName "allow")
    (ParsedVerifierProof (PString (allowProofText ["\"x\""])))
    [capC [PString "x"]]
allowNull = Verifier (VerifierName "allow")
    (ParsedVerifierProof (PString (allowProofText ["null"])))
    [capC [PLiteral LUnit]]

-- | @hyperlane_v3_message@: a message, a messageId-layout metadata blob signed
-- by the first test validator, and the capability that describes them.
hlMessage :: HyperlaneMessage
hlMessage = HyperlaneMessage
    { hmVersion = 3
    , hmNonce = 7
    , hmOriginDomain = 31337
    , hmSender = B.replicate 12 0 <> B.replicate 20 0x11
    , hmDestinationDomain = 626
    , hmRecipient = B.replicate 12 0 <> B.replicate 20 0x22
    , hmMessageBody = "stoa verifier transition"
    }

hlMessageBytes :: B.ByteString
hlMessageBytes = runPutS (putHyperlaneMessage hlMessage)

hlMessageId :: B.ByteString
hlMessageId = keccak256ByteString hlMessageBytes

hlMerkleTreeAddress :: B.ByteString
hlMerkleTreeAddress = B.replicate 20 0x33

hlRoot :: B.ByteString
hlRoot = B.replicate 32 0x44

hlMetadata :: Text
hlMetadata = encodeB64UrlNoPaddingText $ runPutS $ putMessageIdMultisigIsmMetadata
    MessageIdMultisigIsmMetadata
        { mmimOriginMerkleTreeAddress = hlMerkleTreeAddress
        , mmimSignedCheckpointRoot = hlRoot
        , mmimSignedCheckpointIndex = 0
        , mmimSignatures =
            [ signHyperlaneDigest (head testValidators)
                (hyperlaneSignedDigest 31337 (padLeft hlMerkleTreeAddress) hlRoot 0 hlMessageId) ]
        }

hlVerifier :: PactValue -> Verifier ParsedVerifierProof
hlVerifier messageIdArg = Verifier (VerifierName "hyperlane_v3_message")
    (ParsedVerifierProof (PList (V.fromList
        [ PString (encodeB64UrlNoPaddingText hlMessageBytes), PString hlMetadata ])))
    [capC
        [ messageIdArg
        , PObject $ M.fromList
            [ ("version", PInteger 3)
            , ("nonce", PInteger 7)
            , ("originDomain", PInteger 31337)
            , ("destinationDomain", PInteger 626)
            , ("sender", PString (encodeB64UrlNoPaddingText (hmSender hlMessage)))
            , ("recipient", PString (encodeB64UrlNoPaddingText (hmRecipient hlMessage)))
            , ("messageBody", PString (encodeB64UrlNoPaddingText (hmMessageBody hlMessage)))
            ]
        , PList (V.fromList [PString (tvAddress (head testValidators))])
        , PInteger 1
        ]]

hlOk, hlWrongId :: Verifier ParsedVerifierProof
hlOk = hlVerifier (PString (encodeB64UrlNoPaddingText hlMessageId))
hlWrongId = hlVerifier (PString "wrong-id")

-- | The rejection of 'hlWrongId' below the fork, as the 3.2.1 pipeline renders
-- it.
hlWrongIdLegacy :: Text
hlWrongIdLegacy = "Invalid message id. Expected: PLiteral (LString {_lString = \""
    <> encodeB64UrlNoPaddingText hlMessageId <> "\"}) but got PLiteral (LString {_lString = \"wrong-id\"})"

-- | Any transaction that names @hyperlane_v3_message@, from the fork on.
hlNotEnabled :: Text
hlNotEnabled = "verifier does not exist: hyperlane_v3_message"

-- | @signed_list@: one message list, signed under the 3.2.1 preimage and under
-- the 3.3.0 one. The amount carries a trailing zero and a mantissa that is not
-- a safe JavaScript integer, so it travels as @{"decimal": ...}@ and keeps its
-- scale through the 3.2.1 round trip; the digests are taken by the two
-- independent oracles.
slParts :: PactValue
slParts = PList $ V.fromList
    [ PString "issue"
    , PString "finp2p"
    , PDecimal (Decimal 1 1_234_567_890_123_456_780)
    , PList (V.fromList [PString "nested", PDecimal 2.5])
    ]

slVerifier :: (PactValue -> Either Text B.ByteString) -> Verifier ParsedVerifierProof
slVerifier digestOf = Verifier (VerifierName "signed_list")
    (ParsedVerifierProof (PList (V.fromList [slParts, PString slTestPubKey, PString sig])))
    [capC [slParts, PString slTestPubKey]]
  where
    sig = either (error . T.unpack) signSignedListDigest (digestOf slParts)

slLegacySig, slCurrentSig :: Verifier ParsedVerifierProof
slLegacySig = slVerifier independentLegacyPreimageDigest
slCurrentSig = slVerifier independentPreimageDigest

-- -------------------------------------------------------------------------- --
-- Expectations

-- | Mined in the block at height @h@, as @/poll@ reports it.
minedAt :: BlockHeight -> P.Prop TestPact5CommandResult
minedAt h = P.fun _crMetaData
    ? P.match (_Just . A._Object . at "blockHeight" . _Just . A._Number)
    ? P.equals (fromIntegral h)

okAt :: BlockHeight -> P.Prop (Maybe TestPact5CommandResult)
okAt h = P.match _Just ? P.checkAll [successfulTx, minedAt h]

-- | Rejected by a verifier with exactly this message, in the block at @h@.
rejectedAt :: BlockHeight -> Text -> P.Prop (Maybe TestPact5CommandResult)
rejectedAt h msg = P.match _Just ? P.checkAll
    [ minedAt h
    , P.fun _crResult ? P.match _PactResultErr ? P.checkAll
        [ P.fun _peType ? P.equals (ErrorType "EvalError")
        , P.fun (_boundedText . _peMsg) ? P.equals msg
        ]
    ]

gasOf :: Maybe TestPact5CommandResult -> IO Gas
gasOf = maybe (assertFailure "no command result") (pure . _crGas)

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "verifier pipeline across StoaAuditFix (test version)"
    [ testCaseSteps "each live verifier runs as on 3.2.1 below the height and as on 3.3.0 from it" $ \step ->
        runResourceT $ do
            fx <- mkFixture v baseRdb
            liftIO $ do
                let latestCut :: IO Cut
                    latestCut = do
                        cf <- CutFixture.cutFixture fx
                        cf ^. CutFixture.fixtureCutDb . cut
                    mineTo :: BlockHeight -> IO ()
                    mineTo h = do
                        cur <- _cutMaxHeight <$> latestCut
                        when (cur > h) $
                            assertFailure ("already at " <> show cur <> ", past " <> show h)
                        replicateM_ (int (h - cur)) (CutFixture.advanceAllChains_ fx)
                    -- the same seven transactions (fresh nonces), mined into
                    -- the next block
                    mineBatch :: IO [Maybe TestPact5CommandResult]
                    mineBatch = do
                        txs <- mapM (uncurry verifierTx)
                            [ (Gas 5_000, [])
                            , (Gas 5_000, [allowOk])
                            , (Gas 5_000, [allowNull])
                            , (Gas 25_000, [hlOk])
                            , (Gas 25_000, [hlWrongId])
                            , (Gas 7_000, [slLegacySig])
                            , (Gas 7_000, [slCurrentSig])
                            ]
                        send fx v chain0 txs
                        CutFixture.advanceAllChains_ fx
                        poll fx v chain0 (cmdToRequestKey <$> txs)
                    legacyBlock h =
                        [ okAt h
                        , okAt h
                        , rejectedAt h ("argument was not a JSON-encoded capability: " <> allowProofText ["null"])
                        , okAt h
                        , rejectedAt h hlWrongIdLegacy
                        , okAt h
                        , rejectedAt h "Signature verification failed"
                        ]
                    currentBlock h =
                        [ okAt h
                        , okAt h
                        , okAt h
                        , rejectedAt h hlNotEnabled
                        , rejectedAt h hlNotEnabled
                        , rejectedAt h "Signature verification failed"
                        , okAt h
                        ]
                    localAllowNull :: IO TestPact5CommandResult
                    localAllowNull = do
                        tx <- verifierTx (Gas 5_000) [allowNull]
                        r <- local fx v chain0 Nothing Nothing Nothing tx
                        maybe (assertFailure "no /local command result") return
                            (r ^? _Pact5LocalResultLegacy)

                step "the version has StoaAuditFix at block height 20 on every chain"
                forM_ (chainIds v) $ \cid ->
                    assertEqual (show cid)
                        (Just (ForkAtBlockHeight forkHeight))
                        (v ^? versionForks . at StoaAuditFix . _Just . atChain cid)

                step "the vectors are what the test says they are"
                assertBool "the two signed_list preimages differ"
                    (independentLegacyPreimageDigest slParts /= independentPreimageDigest slParts)

                step "mine until the newest blocks are at 17"
                mineTo (forkHeight - 3)

                step "/local at the tip 17 executes at 18: the 3.2.1 pipeline"
                localAllowNull >>= P.checkAll
                    [ P.fun _crResult ? P.match _PactResultErr ? P.fun (_boundedText . _peMsg)
                        ? P.equals ("argument was not a JSON-encoded capability: " <> allowProofText ["null"])
                    ]

                step "blocks at 18 and 19 (below the height): the 3.2.1 behaviour"
                rs18 <- mineBatch
                rs18 & P.list (legacyBlock (forkHeight - 2))
                rs19 <- mineBatch
                rs19 & P.list (legacyBlock (forkHeight - 1))

                step "/local at the tip 19 executes at 20: the 3.3.0 pipeline"
                localAllowNull >>= P.checkAll [ P.fun _crResult ? P.match _PactResultOk ? P.succeed ]

                step "blocks at 20 and 21 (the height and after): the 3.3.0 behaviour, hyperlane_v3_message no longer enabled"
                rs20 <- mineBatch
                rs20 & P.list (currentBlock forkHeight)
                rs21 <- mineBatch
                rs21 & P.list (currentBlock (forkHeight + 1))

                -- Above the height the fork also switches on other fixes that
                -- change gas (the row-write charge), so gas is compared below the
                -- height only; the verifier charges themselves are pinned by
                -- "Chainweb.Test.Stoa.LegacyVerifiers" on both pipelines.
                step "below the height, the same transactions pay the same"
                g18 <- traverse gasOf rs18
                g19 <- traverse gasOf rs19
                assertEqual "gas at 18 and 19" g18 g19

                step "and the newest blocks are where the test says they are"
                c <- latestCut
                assertEqual "cut at 21" (forkHeight + 1) (_cutMaxHeight c)
    ]
