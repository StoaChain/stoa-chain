{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE RecordWildCards #-}

module Chainweb.Test.Pact5.SignedListPluginTests (tests) where

import Control.Lens
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource

import Data.Aeson qualified as Aeson
import Data.Vector qualified as V

import Data.Text (Text)

import Data.Aeson.QQ.Simple

import PropertyMatchers ((?))
import PropertyMatchers qualified as P
import Test.Tasty
import Test.Tasty.HUnit (testCaseSteps, assertFailure)

import Chainweb.Graph
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture (advanceAllChains_, advanceToForkHeight)
import Chainweb.Test.Pact5.RemotePactTest hiding (tests)
import Chainweb.Test.Pact5.Utils
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils

import Chainweb.Version
import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Gas
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.Core.Verifiers

-- | Test suite

chain0 :: ChainId
chain0 = unsafeChainId 0

-- | Record type describing each test case
data SignedListTest = SignedListTest
  { sltName           :: String
  , sltProof          :: Aeson.Value
  , sltCapArgsEnv     :: [PactValue]
  , sltCapArgsContract:: Text
  , sltExpectSuccess  :: Bool
  , sltExpectedErrMsg :: Maybe String
  }

-- | Where the suite runs: the version, and what to do before the first
-- transaction.
--
-- The plugin's preimage is part of the 'StoaAuditFix' fork: below it the
-- v3.2.1 pipeline runs (plain concatenation, "Chainweb.VerifierPlugin.Legacy"),
-- from it the current one (tag, length, payload). The same cases therefore run
-- twice, each regime with the vectors signed under its own preimage: on a
-- version where the fork never activates, and on the transition version once
-- its fork height is reached.
data Regime = Regime
  { regimeName :: String
  , regimeVersion :: ChainwebVersion
  , regimePrepare :: Fixture -> IO ()
  , regimeCases :: [SignedListTest]
  }

-- | Test suite definition
tests :: RocksDb -> TestTree
tests baseRdb = testGroup "Pact5 SignedList Plugin Tests"
  [ regimeTests baseRdb Regime
      { regimeName = "below StoaAuditFix (the v3.2.1 preimage)"
      , regimeVersion = pact5InstantCpmTestVersion petersenChainGraph
      , regimePrepare = \_ -> return ()
      , regimeCases = signedListCases legacyVectors
      }
  , regimeTests baseRdb Regime
      { regimeName = "from StoaAuditFix on (the current preimage)"
      , regimeVersion = auditFixTransitionCpmTestVersion petersenChainGraph
      , regimePrepare = \fx -> advanceToForkHeight fx StoaAuditFix
      , regimeCases = signedListCases currentVectors
      }
  ]

regimeTests :: RocksDb -> Regime -> TestTree
regimeTests baseRdb r = testGroup (regimeName r) $ map (signedListTestTemplate baseRdb r) (regimeCases r)

-- | The vectors of one preimage regime.
data Vectors = Vectors
  { vecPubKey :: Text
  , vecProof :: Aeson.Value
  , vecBadProof :: Aeson.Value
  , vecProof2 :: Aeson.Value
  }

signedListCases :: Vectors -> [SignedListTest]
signedListCases Vectors{..} =
  [ SignedListTest "signedListValidatorTest"
      vecProof
      [plist [], PString vecPubKey]
      ("[] \"" <> vecPubKey <> "\"")
      True
      Nothing

  , SignedListTest "signedListValidatorTestNested"
      vecProof2
      (nestedCapArgs vecPubKey)
      ("[[\"issue\",\"finp2p\",\"citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3\",\"finId\",\"02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7\",1.0]] \"" <> vecPubKey <> "\"")
      True
      Nothing
  , SignedListTest "signedListValidatorTestMalformedProof"
      malformedProof
      []
      "[]"
      False
      (Just "Malformed inputs for signature verification")

  , SignedListTest "signedListValidatorTestMismatchedCap"
      vecProof
      mismatchedCapArgs
      "[]"
      False
      (Just "Capability arguments do not match proof data")
  , SignedListTest "signedListValidatorTest - bad signature"
      vecBadProof
      [plist [], PString vecPubKey]
      ("[] \"" <> vecPubKey <> "\"")
      False
      (Just "Capability arguments do not match proof data")

  ]

plist :: [PactValue] -> PactValue
plist = PList . V.fromList

signedListTestTemplate :: RocksDb -> Regime -> SignedListTest -> TestTree
signedListTestTemplate baseRdb Regime{..} SignedListTest{..} = testCaseSteps sltName $ \step -> runResourceT $ do
  let v = regimeVersion
  fx <- mkFixture v baseRdb
  liftIO $ do
    regimePrepare fx
    deployContract v fx step
    step "use plugin"
    prf <- case Aeson.fromJSON sltProof of
      Aeson.Success p -> pure p
      _ -> assertFailure "Failed to decode proof JSON"

    let cap = CapToken (QualifiedName "K" (ModuleName "m" (Just (NamespaceName "free")))) sltCapArgsEnv
    usePlugin <- buildTextCmd v
      $ set cbRPC (mkExec' "(free.m.x)")
      $ set cbVerifiers [Verifier (VerifierName "signed_list") prf [SigCapability cap]]
      $ set cbGasLimit (GasLimit (Gas 100000))
      $ defaultCmd chain0
    send fx v chain0 [usePlugin]
    advanceAllChains_ fx
    poll fx v chain0 [cmdToRequestKey usePlugin] >>= \result -> do
      P.list [P.match _Just ? P.checkAll
              [ if sltExpectSuccess then successfulTx
                else case sltExpectedErrMsg of
                  Just _ -> P.succeed
                  Nothing -> P.fail "should have suceed..."
              ]] result
  where
    deployContract :: ChainwebVersion -> Fixture -> Step -> IO ()
    deployContract v fx step = do
      step "deploy contract"
      deploy <- buildTextCmd v
        $ set cbGasLimit (GasLimit (Gas 100000))
        $ set cbRPC (mkExec' $ mconcat
            [ "(namespace 'free)"
            , "(module m G"
            , "(defcap G () true)"
            , "(defcap K (asset-id:list dst-fin-id:string) (enforce-verifier 'signed_list))"
            , "(defun x () (with-capability (K ", sltCapArgsContract ,") 1)))"
            ])
        $ defaultCmd chain0
      send fx v chain0 [deploy]
      advanceAllChains_ fx
      poll fx v chain0 [cmdToRequestKey deploy] >>= P.list [P.match _Just successfulTx]


-- -- | Test data

-- | The v3.2.1 vectors, as they were committed upstream: signed over the plain
-- concatenation of the parts. They carry no private key, so they cannot be
-- regenerated; their first @0x@ node is the digest of the second proof's inner
-- list, which is why one signature serves both proofs.
legacyVectors :: Vectors
legacyVectors = Vectors
  { vecPubKey = "02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7"
  , vecProof = [aesonQQ|
[
  [{"0x":"faf3fd67e908cd840298a6f3523631716d4c8df06d69c9a32415f59eaa56825d"},
   {"0x":"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"}],
  "02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7",
  "db96110667579fd876c6b74d8fd848d29d0fb22f114c912202661010a27ef5087b3c9e33fc9af83e1f025e7d180612c7fc0c5f847a61e348dd35309855b29a44"
]
|]
  , vecBadProof = [aesonQQ|
[
  [{"0x":"faf3fd67e908cd840298a6f3523631716d4c8df06d69c9a32415f59eaa56825d"},
   {"0x":"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"}],
  "02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7",
  "db96110667579fd876c6b74d8fd848d29d0fb22f114c912202661010a27ef5087b3c9e33fc9af83e1f025e7d180612c7fc0c5f847a61e348dd35309855b29a45"
]
|]
  , vecProof2 = [aesonQQ|
[
  [[{"0x":"16f56a399856b1a6243f5b9afb3e523ea73294be4c95ef0a0000000066d97261"},"issue","finp2p","citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3","finId","02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7",1],
   {"0x":"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"}],
  "02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7",
  "db96110667579fd876c6b74d8fd848d29d0fb22f114c912202661010a27ef5087b3c9e33fc9af83e1f025e7d180612c7fc0c5f847a61e348dd35309855b29a44"
]
|]
  }

-- These vectors are signed with a FIXED, published test key, so they can be
-- regenerated. That matters: the upstream vectors these replaced carried no
-- private key, so they could only ever be thrown away rather than recomputed,
-- which constrained every change to the preimage. The key signs nothing but
-- these fixtures.
--
--   private key (secp256k1): 0x5704c0d6e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c
--   public key (compressed): 03354fe80281b151fd400c4cda0ef89fef60d464610a64b493b15a80254624a680
--
-- To regenerate after a preimage change, sign @fst <$> hashListPreimage parts@
-- with that key. Note that the digests below are produced by the plugin's own
-- fold, so they pin the implementation rather than restating it; the guard
-- against the fold itself being wrong is that the structure walk still
-- reproduces upstream's digest under the old untagged scheme.
--
-- The @finId@ inside the FinP2P message is deliberately NOT this public key.
-- It was the same string upstream, which would have let an implementation that
-- confused the message's finId with the verification key pass anyway.
currentVectors :: Vectors
currentVectors = Vectors
  { vecPubKey = "03354fe80281b151fd400c4cda0ef89fef60d464610a64b493b15a80254624a680"
  , vecProof = [aesonQQ|
[
  [{"0x":"0db9fdf42d788cd6d82e0fd23ea0e834916d1dad4686d0fced7f4c2bbb335e58"},
   {"0x":"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"}],
  "03354fe80281b151fd400c4cda0ef89fef60d464610a64b493b15a80254624a680",
  "681abd4e98563ee86799cea2320fc6b943bd0c227a14a497076044f0e42fba8656a1a6eab821d2617181416c7500268ebc83e1629d91530070e89f64ae9632a5"
]
|]
  , vecBadProof = [aesonQQ|
[
  [{"0x":"0db9fdf42d788cd6d82e0fd23ea0e834916d1dad4686d0fced7f4c2bbb335e58"},
   {"0x":"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"}],
  "03354fe80281b151fd400c4cda0ef89fef60d464610a64b493b15a80254624a680",
  "681abd4e98563ee86799cea2320fc6b943bd0c227a14a497076044f0e42fba8656a1a6eab821d2617181416c7500268ebc83e1629d91530070e89f64ae9632a4"
]
|]
  , vecProof2 = [aesonQQ|
[
  [[{"0x":"16f56a399856b1a6243f5b9afb3e523ea73294be4c95ef0a0000000066d97261"},"issue","finp2p","citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3","finId","02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7",1],
   {"0x":"e8a6bc590ed71a70e2507ad842a237cf55bbb751abb38fca61c0c83c4b07bd5f"}],
  "03354fe80281b151fd400c4cda0ef89fef60d464610a64b493b15a80254624a680",
  "681abd4e98563ee86799cea2320fc6b943bd0c227a14a497076044f0e42fba8656a1a6eab821d2617181416c7500268ebc83e1629d91530070e89f64ae9632a5"
]
|]
  }

malformedProof :: Aeson.Value
malformedProof = [aesonQQ| ["bad_data"] |]

nestedCapArgs :: Text -> [PactValue]
nestedCapArgs pk = [plist [plist ((PString <$> ["issue","finp2p","citi:102:d0c3eb56-0fff-4670-adfd-ad291a4314c3","finId","02fd7923740a775c95ce17e9bb7239ff9096689f70db9263a7efb9a9ad08e9fed7"]) ++ [ PDecimal 1 ])], PString pk]

mismatchedCapArgs :: [PactValue]
mismatchedCapArgs = [plist [PString "wrong"], PString "invalid"]
