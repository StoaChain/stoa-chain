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
-- * @\/poll@ reports, for a transaction found in a block, the height of the
--   chain's newest block (@currentBlockHeight@) and how many blocks are on top
--   of the one it is in (@confirmationDepth@).
--
-- * @\/poll@ reports a transaction that can no longer be mined, because its
--   time to live ran out while this node's mempool held it, as a @TxExpired@
--   failure. For a transaction the node never held it says nothing.
--
module Chainweb.Test.Stoa.ReadPathApi
    ( tests
    ) where

import Control.Concurrent (threadDelay)
import Control.Lens (set, view, (^.))
import Control.Monad (replicateM_, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (runResourceT)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as A.KeyMap
import Data.HashMap.Strict qualified as HM
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Lazy qualified as TL
import Data.Text.Lazy.Encoding qualified as TL
import Data.Vector qualified as V
import Test.QuickCheck
import Test.Tasty
import Test.Tasty.HUnit
import Test.Tasty.QuickCheck (testProperty)

import Pact.Core.Capabilities (PactEvent(..))
import Pact.Core.ChainData (TTLSeconds(..), TxCreationTime(..))
import Pact.Core.Command.Types
import Pact.Core.DefPacts.Types (DefPactContinuation(..), DefPactExec(..))
import Pact.Core.Errors
import Pact.Core.Gas.Types
import Pact.Core.Info (LineInfo(..))
import Pact.Core.Literal (Literal(..))
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.JSON.Encode qualified as J

import Chainweb.BlockHeader (blockHeight)
import Chainweb.BlockHeight (BlockHeight)
import Chainweb.ChainId
import Chainweb.Cut (_cutMap)
import Chainweb.CutDB (cut)
import Chainweb.Graph (singletonChainGraph)
import Chainweb.Mempool.InMem qualified as InMem
import Chainweb.Mempool.InMemTypes (InMemConfig(..), defaultMaxPending)
import Chainweb.Mempool.Mempool qualified as Mempool
import Chainweb.Pact.Gas (ParsedDecimal(..))
import Chainweb.Pact.Types
import Chainweb.Storage.Table.RocksDB
import Chainweb.Test.Orphans.Pact (arbitraryCommandResultWithEvents, arbitraryMaybe, arbitraryPactIdentifier)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest (Fixture, local, mkFixture, poll, pollWithDepth, send)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils (withResourceT)
import Chainweb.Time (Micros(..), Time(..), TimeSpan(..), getCurrentTimeIntegral)
import Chainweb.Utils (Codec(..))

tests :: RocksDb -> TestTree
tests rdb = testGroup "Chainweb.Test.Stoa.ReadPathApi"
    [ localGasConsumedTests rdb
    , pollDepthTests rdb
    , mempoolExpiredTests
    , pollExpiredTests rdb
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
-- /poll: currentBlockHeight and confirmationDepth

pollDepthTests :: RocksDb -> TestTree
pollDepthTests rdb = testCase "/poll reports the chain's height and the depth of the block" $ runResourceT $ do
    fx <- mkFixture v rdb
    liftIO $ do
        cmd <- buildTextCmd v (defaultCmd cid)
        let rk = cmdToRequestKey cmd
        send fx v cid [cmd]
        CutFixture.advanceAllChains_ fx
        mined <- tipHeight fx
        pollMetaData fx rk Nothing >>= depthIs mined mined 0

        replicateM_ 2 (CutFixture.advanceAllChains_ fx)
        tip <- tipHeight fx
        tip @?= mined + 2
        pollMetaData fx rk Nothing >>= depthIs mined tip 2

        -- it is the depth that ?confirmationDepth= asks for
        pollMetaData fx rk (Just (ConfirmationDepth 2)) >>= depthIs mined tip 2
        pollWithDepth fx v cid [rk] (Just (ConfirmationDepth 3)) >>= (@?= [Nothing])
  where
    v = pact5InstantCpmTestVersion singletonChainGraph
    cid = unsafeChainId 0

    tipHeight :: Fixture -> IO BlockHeight
    tipHeight fx = do
        cf <- CutFixture.cutFixture fx
        c <- cf ^. CutFixture.fixtureCutDb . cut
        maybe (assertFailure "no block on the chain") (return . view blockHeight) (HM.lookup cid (_cutMap c))

    pollMetaData :: Fixture -> RequestKey -> Maybe ConfirmationDepth -> IO A.Object
    pollMetaData fx rk depth = pollWithDepth fx v cid [rk] depth >>= \case
        [Just cr] | Just (A.Object o) <- _crMetaData cr -> return o
        r -> assertFailure ("no result with metadata: " <> show r)

    depthIs :: BlockHeight -> BlockHeight -> Integer -> A.Object -> IO ()
    depthIs mined current depth o = do
        number "blockHeight" o @?= Just (fromIntegral mined)
        number "currentBlockHeight" o @?= Just (fromIntegral current)
        number "confirmationDepth" o @?= Just depth

-- -------------------------------------------------------------------------- --
-- The mempool's record of transactions whose time to live ran out

mempoolExpiredTests :: TestTree
mempoolExpiredTests = testGroup "the mempool remembers transactions whose time to live ran out"
    [ testCase "while it holds them, and after it drops them" $ do
        mp <- mockMempool
        now <- getCurrentTimeIntegral
        let lapsed = mockTx 1 (secondsBefore 10 now)
            fresh = mockTx 2 (secondsAfter 600 now)
            neverHeld = mockTx 3 (secondsBefore 10 now)
            check deadline = checkExpired mp deadline [lapsed, fresh, neverHeld]
        insertTxs mp [lapsed, fresh]
        check now >>= (@?= [True, False, False])
        -- not before its expiry time
        check (secondsBefore 11 now) >>= (@?= [False, False, False])
        Mempool.mempoolPrune mp
        isPending mp [lapsed, fresh] >>= (@?= [False, True])
        check now >>= (@?= [True, False, False])
        check (secondsBefore 11 now) >>= (@?= [False, False, False])
    , testCase "it forgets them two hours after their expiry" $ do
        mp <- mockMempool
        now <- getCurrentTimeIntegral
        let old = mockTx 1 (secondsBefore (2 * 3600 + 60) now)
            recent = mockTx 2 (secondsBefore (2 * 3600 - 60) now)
        insertTxs mp [old, recent]
        Mempool.mempoolPrune mp
        checkExpired mp now [old, recent] >>= (@?= [False, True])
    , testCase "it remembers at most 10000, those that expired last" $ do
        mp <- mockMempool
        now <- getCurrentTimeIntegral
        -- they expired 60 to 70 seconds ago, the highest nonce first
        let earlier n = mockTx n (millisBefore (60_000 + n) now)
            latest = mockTx 10_001 (secondsBefore 1 now)
        insertTxs mp (earlier <$> [1 .. 10_000])
        Mempool.mempoolPrune mp
        insertTxs mp [latest]
        Mempool.mempoolPrune mp
        checkExpired mp now [earlier 10_000, earlier 9_999, earlier 1, latest]
            >>= (@?= [False, True, True, True])
    ]
  where
    mockMempool = InMem.startInMemoryMempoolTest $ InMemConfig
        mockTxConfig Mempool.mockBlockGasLimit 0 2048 Right (pure . V.map Right) (1024 * 10) defaultMaxPending

    -- without the insert checks, which refuse a transaction that has expired
    insertTxs mp txs = Mempool.mempoolInsert mp Mempool.UncheckedInsert (V.fromList txs)

    checkExpired mp deadline txs =
        V.toList <$> Mempool.mempoolCheckExpired mp deadline (V.fromList (mockHash <$> txs))

    isPending mp txs = fmap pending . V.toList <$> Mempool.mempoolLookup mp (V.fromList (mockHash <$> txs))
      where
        pending (Mempool.Pending _) = True
        pending Mempool.Missing = False

mockTxConfig :: Mempool.TransactionConfig Mempool.MockTx
mockTxConfig = Mempool.TransactionConfig
    Mempool.mockCodec
    (Mempool.chainwebTestHasher . codecEncode Mempool.mockCodec)
    Mempool.chainwebTestHashMeta
    Mempool.mockGasPrice
    Mempool.mockGasLimit
    Mempool.mockMeta

mockHash :: Mempool.MockTx -> Mempool.TransactionHash
mockHash = Mempool.txHasher mockTxConfig

-- | A transaction with the given nonce and expiry time.
--
mockTx :: Int64 -> Time Micros -> Mempool.MockTx
mockTx nonce expiry = Mempool.MockTx
    { Mempool.mockNonce = nonce
    , Mempool.mockGasPrice = Mempool.GasPrice (ParsedDecimal 0.001)
    , Mempool.mockGasLimit = Mempool.mockBlockGasLimit `div` 50_000
    , Mempool.mockMeta = Mempool.TransactionMetadata (secondsBefore 3600 expiry) expiry
    }

-- -------------------------------------------------------------------------- --
-- /poll: TxExpired

pollExpiredTests :: RocksDb -> TestTree
pollExpiredTests rdb = testCase "/poll reports a transaction whose time to live ran out" $ runResourceT $ do
    fx <- mkFixture v rdb
    liftIO $ do
        Time (TimeSpan (Micros nowMicros)) <- getCurrentTimeIntegral
        let nowSecs = nowMicros `div` 1_000_000
            -- created 10 seconds ago with a time to live of 14 seconds: it
            -- expires 3 to 4 seconds from now
            expiry = Time (TimeSpan (Micros ((nowSecs + 4) * 1_000_000)))
            shortLived code = buildTextCmd v
                $ set cbCreationTime (Just (TxCreationTime (fromIntegral nowSecs - 10)))
                $ set cbTTL (TTLSeconds 14)
                $ set cbRPC (mkExec' code)
                $ defaultCmd cid
        mined <- shortLived "(+ 1 1)"
        send fx v cid [mined]
        CutFixture.advanceAllChains_ fx
        lapsed <- shortLived "(+ 2 2)"
        neverSent <- shortLived "(+ 3 3)"
        send fx v cid [lapsed]

        -- pending, and its time to live has not run out: nothing to report
        poll fx v cid [cmdToRequestKey lapsed] >>= (@?= [Nothing])

        waitUntilAfter expiry
        -- The first block after the expiry; the mempool drops the transaction.
        -- That block's parent was created before the expiry, so /poll still
        -- reports nothing (the deadline in internalPoll).
        CutFixture.advanceAllChains_ fx
        poll fx v cid [cmdToRequestKey lapsed] >>= (@?= [Nothing])

        CutFixture.advanceAllChains_ fx
        poll fx v cid (cmdToRequestKey <$> [lapsed, mined, neverSent]) >>= \case
            [Just e, Just m, Nothing] -> do
                isExpired (cmdToRequestKey lapsed) e
                -- a transaction mined before its time to live ran out
                _crResult m @?= PactResultOk (PInteger 2)
            r -> assertFailure ("unexpected poll results: " <> show r)

        -- at ?confirmationDepth=1, one block later
        pollWithDepth fx v cid [cmdToRequestKey lapsed] (Just (ConfirmationDepth 1))
            >>= (@?= [Nothing])
        CutFixture.advanceAllChains_ fx
        pollWithDepth fx v cid [cmdToRequestKey lapsed] (Just (ConfirmationDepth 1)) >>= \case
            [Just e] -> isExpired (cmdToRequestKey lapsed) e
            r -> assertFailure ("unexpected poll results: " <> show r)
  where
    v = pact5InstantCpmTestVersion singletonChainGraph
    cid = unsafeChainId 0

    waitUntilAfter t = do
        now <- getCurrentTimeIntegral
        when (now <= t) $ threadDelay 100_000 >> waitUntilAfter t

    isExpired rk cr = do
        _crReqKey cr @?= rk
        _crTxId cr @?= Nothing
        _crGas cr @?= Gas 0
        _crLogs cr @?= Nothing
        _crContinuation cr @?= Nothing
        _crMetaData cr @?= Nothing
        _crEvents cr @?= []
        case _crResult cr of
            PactResultErr e -> do
                _peType e @?= ErrorType "TxExpired"
                _boundedText (_peMsg e) @?= "Transaction time-to-live has elapsed; it can no longer be mined."
            r -> assertFailure ("not a failure: " <> show r)

-- -------------------------------------------------------------------------- --
-- Utils

-- | Shift a time back by a number of microseconds, seconds or milliseconds.
--
microsBefore, secondsBefore, secondsAfter, millisBefore :: Int64 -> Time Micros -> Time Micros
microsBefore d (Time (TimeSpan (Micros t))) = Time (TimeSpan (Micros (t - d)))
secondsBefore s = microsBefore (s * 1_000_000)
secondsAfter s = microsBefore (negate (s * 1_000_000))
millisBefore ms = microsBefore (ms * 1_000)

-- | An integer value of an object.
--
number :: A.Key -> A.Object -> Maybe Integer
number k o = case A.KeyMap.lookup k o of
    Just (A.Number n) -> Just (floor n)
    _ -> Nothing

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
