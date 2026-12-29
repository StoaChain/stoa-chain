{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.ReadPathApi
--
-- What the Service API's read path reports in addition to what Pact reports.
--
-- * @\/local@ reports @gasConsumed@: the gas the meter counted before the
--   command stopped. @gas@ stays what it was, the gas the command is charged,
--   which for a command that fails is its whole gas limit, as in a block.
--
module Chainweb.Test.Stoa.ReadPathApi
    ( tests
    ) where

import Control.Lens (set)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as A.KeyMap
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Lazy qualified as TL
import Data.Text.Lazy.Encoding qualified as TL
import Test.QuickCheck
import Test.Tasty
import Test.Tasty.HUnit
import Test.Tasty.QuickCheck (testProperty)

import Pact.Core.Capabilities (PactEvent(..))
import Pact.Core.Command.Types
import Pact.Core.DefPacts.Types (DefPactContinuation(..), DefPactExec(..))
import Pact.Core.Errors
import Pact.Core.Gas.Types
import Pact.Core.Info (LineInfo(..))
import Pact.Core.Literal (Literal(..))
import Pact.Core.Names
import Pact.Core.PactValue (PactValue(..))
import Pact.JSON.Encode qualified as J

import Chainweb.ChainId
import Chainweb.Graph (singletonChainGraph)
import Chainweb.Pact.Types
import Chainweb.Storage.Table.RocksDB
import Chainweb.Test.Orphans.Pact (arbitraryCommandResultWithEvents, arbitraryMaybe, arbitraryPactIdentifier)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.RemotePactTest (local, mkFixture)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils (withResourceT)

tests :: RocksDb -> TestTree
tests rdb = testGroup "Chainweb.Test.Stoa.ReadPathApi"
    [ localGasConsumedTests rdb
    ]

-- -------------------------------------------------------------------------- --
-- /local: gasConsumed

localGasConsumedTests :: RocksDb -> TestTree
localGasConsumedTests rdb = testGroup "/local reports gasConsumed"
    [ testProperty "the result is Pact's encoding of the command result, then gasConsumed"
        prop_localCommandResultEncoding
    , withResourceT (mkFixture v rdb) $ \fx -> testGroup "on the wire"
        [ testCase "without preflight, a command that fails while it runs" $ do
            o <- localObject fx Nothing failingCode defaultGasLimit
            resultStatus o @?= "failure"
            gasOf o @?= fromIntegral defaultGasLimit
            consumed <- gasConsumedOf o
            assertBool ("0 < gasConsumed < gas limit, got " <> show consumed)
                (consumed > 0 && consumed < fromIntegral defaultGasLimit)
        , testCase "without preflight, a command that succeeds" $ do
            o <- localObject fx Nothing "(+ 1 2)" defaultGasLimit
            resultStatus o @?= "success"
            assertBool "gas > 0" (gasOf o > 0)
            consumed <- gasConsumedOf o
            consumed @?= gasOf o
        , testCase "without preflight, a command that runs out of gas" $ do
            o <- localObject fx Nothing expensiveCode 10
            resultStatus o @?= "failure"
            gasOf o @?= 10
            -- the charge that ran past the limit is not counted beyond it
            consumed <- gasConsumedOf o
            consumed @?= 10
        , testCase "code that does not parse: nothing was metered" $ do
            o <- localObject fx Nothing "(+ 1" defaultGasLimit
            resultStatus o @?= "failure"
            gasOf o @?= fromIntegral defaultGasLimit
            consumed <- gasConsumedOf o
            consumed @?= 0
        , testCase "with preflight, a command that fails while it runs" $ do
            o <- localObject fx (Just PreflightSimulation) failingCode defaultGasLimit
            resultStatus o @?= "failure"
            gasOf o @?= fromIntegral defaultGasLimit
            consumed <- gasConsumedOf o
            assertBool ("0 < gasConsumed < gas limit, got " <> show consumed)
                (consumed > 0 && consumed < fromIntegral defaultGasLimit)
        , testCase "with preflight, a command that succeeds" $ do
            o <- localObject fx (Just PreflightSimulation) "(+ 1 2)" defaultGasLimit
            resultStatus o @?= "success"
            assertBool "gas > 0" (gasOf o > 0)
            consumed <- gasConsumedOf o
            consumed @?= gasOf o
        , testCase "with preflight, a command whose gas cannot be bought" $ do
            cmd <- buildTextCmd v
                $ set cbGasPrice (GasPrice 10_000_000_000)
                $ set cbGasLimit (GasLimit (Gas defaultGasLimit))
                $ defaultCmd cid
            o <- local fx v cid (Just PreflightSimulation) Nothing Nothing cmd >>= commandResultObject
            resultStatus o @?= "failure"
            gasOf o @?= fromIntegral defaultGasLimit
            consumed <- gasConsumedOf o
            assertBool ("gasConsumed < gas limit, got " <> show consumed)
                (consumed < fromIntegral defaultGasLimit)
        ]
    ]
  where
    v = pact5InstantCpmTestVersion singletonChainGraph
    cid = unsafeChainId 0

    defaultGasLimit :: SatWord
    defaultGasLimit = 10_000

    -- some work, then a failure
    failingCode = "(let ((x (fold (+) 0 (enumerate 1 50)))) (enforce (= x 0) \"not zero\"))"
    expensiveCode = "(fold (+) 0 (enumerate 1 1000))"

    localObject fx preflight code gasLimit = do
        cmd <- buildTextCmd v
            $ set cbRPC (mkExec' code)
            $ set cbGasLimit (GasLimit (Gas gasLimit))
            $ defaultCmd cid
        local fx v cid preflight Nothing Nothing cmd >>= commandResultObject

-- | Pact's own encoding of a command result, with @"gasConsumed":<n>@ added
-- before its closing brace: every other byte is what a client read before.
--
prop_localCommandResultEncoding :: Property
prop_localCommandResultEncoding =
    forAll genCommandResult $ \cr ->
    forAll (Gas . fromIntegral <$> arbitrary @Word) $ \consumed@(Gas g) ->
        let pact = J.encodeText cr
        in J.encodeText (LocalCommandResult consumed cr)
            === T.dropEnd 1 pact <> ",\"gasConsumed\":" <> T.pack (show (unSatWord g)) <> "}"

-- | Successes and failures, with and without events, logs, a transaction id,
-- metadata and a continuation.
--
genCommandResult :: Gen (CommandResult Hash PactOnChainError)
genCommandResult = do
    cr <- arbitraryCommandResultWithEvents genEvent
    result <- oneof [pure (_crResult cr), PactResultErr <$> genError]
    continuation <- arbitraryMaybe genDefPactExec
    return cr { _crResult = result, _crContinuation = continuation }
  where
    genEvent = PactEvent
        <$> arbitraryPactIdentifier
        <*> listOf (PLiteral . LString <$> arbitraryPactIdentifier)
        <*> arbitrary
        <*> arbitrary
    genError = PactOnChainError
        <$> (ErrorType <$> arbitraryPactIdentifier)
        <*> (mkBoundedText . T.pack <$> arbitrary)
        <*> pure (LocatedErrorInfo TopLevelErrorOrigin (LineInfo 0))
    genDefPactExec = do
        steps <- choose (1, 4)
        step <- choose (0, steps - 1)
        pactId <- DefPactId <$> arbitraryPactIdentifier
        return DefPactExec
            { _peStepCount = steps
            , _peYield = Nothing
            , _peStep = step
            , _peDefPactId = pactId
            , _peContinuation = DefPactContinuation
                (QualifiedName "p" (ModuleName "m" (Just (NamespaceName "free"))))
                [PLiteral (LInteger 1)]
            , _peStepHasRollback = False
            , _peNestedDefPactExec = mempty
            }

-- -------------------------------------------------------------------------- --
-- Utils

-- | The command result of a @\/local@ response as a JSON object, with every
-- key the node sent.
--
commandResultObject :: LocalResult -> IO A.Object
commandResultObject = \case
    LocalResultLegacy jt -> decodeObject jt
    LocalResultWithWarns jt _ -> decodeObject jt
    r -> assertFailure ("not a command result: " <> show r)
  where
    decodeObject jt = case A.decode (TL.encodeUtf8 (TL.fromStrict (J.getJsonText jt))) of
        Just (A.Object o) -> return o
        _ -> assertFailure ("not a JSON object: " <> T.unpack (J.getJsonText jt))

resultStatus :: A.Object -> Text
resultStatus o = case A.KeyMap.lookup "result" o of
    Just (A.Object r) | Just (A.String s) <- A.KeyMap.lookup "status" r -> s
    _ -> "<no status>"

gasOf :: A.Object -> Integer
gasOf o = case A.KeyMap.lookup "gas" o of
    Just (A.Number n) -> floor n
    _ -> -1

gasConsumedOf :: A.Object -> IO Integer
gasConsumedOf o = case A.KeyMap.lookup "gasConsumed" o of
    Just (A.Number n) | fromInteger (floor n) == n -> return (floor n)
    x -> assertFailure ("gasConsumed is not an integer: " <> show x)
