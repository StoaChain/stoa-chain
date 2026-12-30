{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.MempoolApi
--
-- What the Service API tells a client about the mempool of a chain.
--
-- * The mempool reports how many transactions it holds
--   ('Mempool.mempoolPendingCount') and how many it can hold
--   ('Mempool.mempoolMaxPending', 10000 on the node).
--
-- * @POST .../pact/api/v1/mempool/member@ answers, for each request key,
--   whether the mempool of the chain holds the transaction (@"pending"@), has
--   put it on its badlist (@"badlisted"@), or neither (@"unknown"@).
--
-- * @GET .../pact/api/v1/mempool/status@ answers how many transactions the
--   mempool of the chain holds (@"pending"@), and how many it can hold
--   (@"capacity"@).
--
-- * @/send@ takes all of a batch, or refuses all of it with HTTP 503 and
--   @Retry-After@ when the mempool has no room for it; it no longer returns
--   the request keys of transactions that it left out.
--
module Chainweb.Test.Stoa.MempoolApi
    ( tests
    ) where

import Control.Concurrent.Async (async, cancel, mapConcurrently)
import Control.Concurrent.MVar (newEmptyMVar, newMVar)
import Control.Exception (try)
import Control.Lens (set, (^.), (^?!))
import Control.Monad (forM_)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (ResourceT, allocate, runResourceT)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as A.KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isRight)
import Data.Foldable (toList)
import Data.HashMap.Strict qualified as HM
import Data.Int (Int64)
import Data.List qualified as L
import Data.List.NonEmpty (NonEmpty(..))
import Data.List.NonEmpty qualified as NE
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Vector qualified as V
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (HeaderName, Method, Status, methodGet, methodPost, status200, status400, status405, statusCode)
import Network.Socket qualified as Network
import Network.Wai.Handler.Warp qualified as W
import Servant.Client (BaseUrl(..), ClientEnv(..), ClientError(..), ResponseF(..), Scheme(..), mkClientEnv, runClientM, showBaseUrl)
import Test.QuickCheck
import Test.Tasty
import Test.Tasty.HUnit
import Test.Tasty.QuickCheck (testProperty)

import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Errors
import Pact.Core.Gas.Types
import Pact.Core.Names (ModuleName(..))
import Pact.Core.PactValue
import Pact.JSON.Encode qualified as J

import Chainweb.ChainId
import Chainweb.Chainweb (validatingMempoolConfig)
import Chainweb.Graph (petersenChainGraph, singletonChainGraph)
import Chainweb.Mempool.InMem qualified as InMem
import Chainweb.Mempool.InMemTypes (InMemConfig(..))
import Chainweb.Mempool.Mempool qualified as Mempool
import Chainweb.Pact.Gas (ParsedDecimal(..))
import Chainweb.Pact.RestAPI.Client (pactMempoolMemberApiClient, pactMempoolStatusApiClient, pactSendApiClient)
import Chainweb.Pact.RestAPI.Command qualified as Wire
import Chainweb.Pact.RestAPI.Mempool
import Chainweb.Pact.RestAPI.Server (PactServerData(..), somePactServers)
import Chainweb.Pact.Types (testPactServiceConfig)
import Chainweb.RestAPI.Utils (someServerApplication)
import Chainweb.Storage.Table.RocksDB
import Chainweb.Test.Orphans.Pact ()
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest (Fixture(..), mkFixture, poll, send)
import Chainweb.Test.Pact5.Utils (getTestLogger)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils (withResourceT)
import Chainweb.Time (Micros(..), Time(..), TimeSpan(..), getCurrentTimeIntegral)
import Chainweb.Utils (Codec(..))
import Chainweb.Version
import Chainweb.Version.Stoa (stoa)
import Chainweb.WebPactExecutionService (mkPactExecutionService)

tests :: RocksDb -> TestTree
tests rdb = testGroup "Chainweb.Test.Stoa.MempoolApi"
    [ mempoolSizeTests
    , memberEncodingTests
    , memberTests rdb
    , statusTests rdb
    , allOrNoneTests
    , sendCapacityTests rdb
    ]

-- -------------------------------------------------------------------------- --
-- The mempool's pending count and capacity

mempoolSizeTests :: TestTree
mempoolSizeTests = testGroup "the mempool reports how many transactions it holds, and how many it can hold"
    [ testCase "the pending count is the number of transactions in the pending set" $ do
        mp <- mockMempool 10
        now <- getCurrentTimeIntegral
        let tx n = mockTx n (secondsAfter 600 now)
            lapsed = mockTx 9 (secondsBefore 10 now)
        count mp >>= (@?= 0)
        insert mp [tx 1, tx 2, tx 3, lapsed]
        count mp >>= (@?= 4)
        -- a transaction that it holds already takes no second place
        insert mp [tx 2]
        count mp >>= (@?= 4)
        -- it drops a transaction whose time to live has run out
        Mempool.mempoolPrune mp
        count mp >>= (@?= 3)
        -- and one that is in a validated block
        Mempool.mempoolMarkValidated mp (V.singleton (tx 1))
        count mp >>= (@?= 2)
        -- and one that it puts on its badlist
        Mempool.mempoolAddToBadList mp (V.singleton (mockHash (tx 2)))
        count mp >>= (@?= 1)
        held mp [tx 1, tx 2, tx 3, lapsed] >>= (@?= [False, False, True, False])
    , testCase "the capacity is the configured one, and an insert leaves out what does not fit" $ do
        mp <- mockMempool 5
        now <- getCurrentTimeIntegral
        let tx n = mockTx n (secondsAfter 600 now)
        Mempool.mempoolMaxPending mp >>= (@?= 5)
        insert mp (tx <$> [1 .. 3])
        insert mp (tx <$> [4 .. 7])
        count mp >>= (@?= 5)
        held mp (tx <$> [1 .. 7]) >>= (@?= [True, True, True, True, True, False, False])
        Mempool.mempoolMaxPending mp >>= (@?= 5)
    , testCase "the node's mempool of a chain can hold 10000 transactions" $ do
        pex <- newEmptyMVar
        let cfg = validatingMempoolConfig (unsafeChainId 0) stoa 150_000 0.00001 pex
        _inmemMaxPending cfg @?= 10_000
        mp <- InMem.startInMemoryMempoolTest cfg
        Mempool.mempoolMaxPending mp >>= (@?= 10_000)
        count mp >>= (@?= 0)
    ]
  where
    count = Mempool.mempoolPendingCount
    insert mp txs = Mempool.mempoolInsert mp Mempool.UncheckedInsert (V.fromList txs)
    held mp txs = V.toList <$> Mempool.mempoolMember mp (V.fromList (mockHash <$> txs))

-- | An in-memory mempool of mock transactions that holds at most the given
-- number of them. Its insert checks pass every transaction.
--
mockMempool :: Int -> IO (Mempool.MempoolBackend Mempool.MockTx)
mockMempool capacity = InMem.startInMemoryMempoolTest InMemConfig
    { _inmemTxCfg = mockTxConfig
    , _inmemTxBlockSizeLimit = Mempool.mockBlockGasLimit
    , _inmemTxMinGasPrice = 0
    , _inmemMaxRecentItems = 2048
    , _inmemPreInsertPureChecks = Right
    , _inmemPreInsertBatchChecks = pure . V.map Right
    , _inmemCurrentTxsSize = 1024 * 10
    , _inmemMaxPending = capacity
    }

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
-- /mempool/member: the JSON

memberEncodingTests :: TestTree
memberEncodingTests = testGroup "/mempool/member: the JSON"
    [ testCase "the response: one property per request key, in the order given" $ do
        [k1, k2, k3] <- generate (vectorOf 3 arbitrary)
        J.encodeText (MempoolMemberResponse [(k1, MempoolPending), (k2, MempoolBadlisted), (k3, MempoolUnknown)])
            @?= "{\"" <> keyText k1 <> "\":\"pending\",\""
                <> keyText k2 <> "\":\"badlisted\",\""
                <> keyText k3 <> "\":\"unknown\"}"
    , testCase "the request: the request keys, as for /poll" $ do
        [k1, k2] <- generate (vectorOf 2 arbitrary)
        let text = "{\"requestKeys\":[\"" <> keyText k1 <> "\",\"" <> keyText k2 <> "\"]}"
        J.encodeText (MempoolMemberRequest (k1 :| [k2])) @?= text
        A.eitherDecodeStrict (T.encodeUtf8 text) @?= Right (MempoolMemberRequest (k1 :| [k2]))
    , testProperty "the response decodes to what was encoded" $
        forAll (distinctKeys <$> listOf ((,) <$> arbitrary <*> arbitraryMembership)) $ \rs ->
            (fmap (\(MempoolMemberResponse r) -> HM.fromList r) . A.eitherDecode . J.encode)
                (MempoolMemberResponse rs)
            === Right (HM.fromList rs)
    ]
  where
    arbitraryMembership = elements [minBound .. maxBound]
    distinctKeys = L.nubBy (\a b -> fst a == fst b)

-- -------------------------------------------------------------------------- --
-- /mempool/member: on the wire

memberTests :: RocksDb -> TestTree
memberTests rdb = testGroup "/mempool/member"
    [ testCase "pending while the mempool of its chain holds a transaction, then unknown" $ runResourceT $ do
        let v = pact5InstantCpmTestVersion petersenChainGraph
        fx <- mkFixture v rdb
        liftIO $ do
            tx <- buildTextCmd v (defaultCmd cid0)
            let rk = cmdToRequestKey tx
            send fx v cid0 [tx]
            askMember fx v cid0 [rk] >>= (@?= HM.fromList [(rk, MempoolPending)])
            -- the mempool of another chain does not hold it
            askMember fx v cid1 [rk] >>= (@?= HM.fromList [(rk, MempoolUnknown)])

            -- It is in a block now (/poll finds it), and still pending: the
            -- node drops the transactions of a block from the mempool when it
            -- processes the next block.
            CutFixture.advanceAllChains_ fx
            poll fx v cid0 [rk] >>= isSuccessIn rk
            askMember fx v cid0 [rk] >>= (@?= HM.fromList [(rk, MempoolPending)])

            CutFixture.advanceAllChains_ fx
            poll fx v cid0 [rk] >>= isSuccessIn rk
            askMember fx v cid0 [rk] >>= (@?= HM.fromList [(rk, MempoolUnknown)])

    , testCase "badlisted: a transaction whose gas could not be bought when the node built a block" $ runResourceT $ do
        let v = pact5InstantCpmTestVersion singletonChainGraph
        fx <- mkFixture v rdb
        liftIO $ do
            -- sender00 sends all but 1.0 of its coins to sender01 and is left
            -- with that and the gas it did not use, at most 100.0 (it bought
            -- 10000 gas at 0.01). The next transaction costs it 400.0 (80000
            -- gas at 0.005), more than it is left with, so in a block after the
            -- first its gas cannot be bought. /send accepts both: it checks
            -- each against the balance that sender00 has before either runs.
            drain <- buildTextCmd v
                $ set cbRPC (mkExec' "(coin.transfer \"sender00\" \"sender01\" (- (coin.get-balance \"sender00\") 1.0))")
                $ set cbSigners
                    [ mkEd25519Signer' sender00
                        [ CapToken (QualifiedName "GAS" (ModuleName "coin" Nothing)) []
                        , CapToken (QualifiedName "TRANSFER" (ModuleName "coin" Nothing))
                            [PString "sender00", PString "sender01", PDecimal 1_000_000_000_000]
                        ]
                    ]
                $ set cbGasPrice (GasPrice 0.01)
                $ set cbGasLimit (GasLimit (Gas 10_000))
                $ defaultCmd cid0
            broke <- buildTextCmd v
                $ set cbGasPrice (GasPrice 0.005)
                $ set cbGasLimit (GasLimit (Gas 80_000))
                $ defaultCmd cid0
            let drainKey = cmdToRequestKey drain
                brokeKey = cmdToRequestKey broke
            send fx v cid0 [drain]
            send fx v cid0 [broke]
            askMember fx v cid0 [drainKey, brokeKey]
                >>= (@?= HM.fromList [(drainKey, MempoolPending), (brokeKey, MempoolPending)])

            -- the block runs the higher gas price first
            CutFixture.advanceAllChains_ fx
            poll fx v cid0 [drainKey] >>= isSuccessIn drainKey
            askMember fx v cid0 [drainKey, brokeKey]
                >>= (@?= HM.fromList [(drainKey, MempoolPending), (brokeKey, MempoolBadlisted)])
            -- /poll says the same of it
            poll fx v cid0 [brokeKey] >>= \case
                [Just cr] -> do
                    _crMetaData cr @?= Nothing
                    case _crResult cr of
                        PactResultErr e -> _peType e @?= ErrorType "TxFailure"
                        r -> assertFailure ("not a failure: " <> show r)
                r -> assertFailure ("unexpected poll results: " <> show r)

    , withResourceT (mkFixture vSingle rdb) $ \fxIO -> testGroup "the request and the response"
        [ testCase "each key once, in the order of the request" $ do
            fx <- fxIO
            tx <- buildTextCmd vSingle (defaultCmd cid0)
            neverSent <- buildTextCmd vSingle (set cbRPC (mkExec' "(+ 3 3)") (defaultCmd cid0))
            let rk = cmdToRequestKey tx
                other = cmdToRequestKey neverSent
            send fx vSingle cid0 [tx]
            (status, body) <- rawRequest fx vSingle cid0 methodPost "member"
                ("{\"requestKeys\":[\"" <> keyText rk <> "\",\"" <> keyText other <> "\",\"" <> keyText rk <> "\"]}")
            status @?= status200
            body @?= "{\"" <> keyText rk <> "\":\"pending\",\"" <> keyText other <> "\":\"unknown\"}"
        , testCase "a request without request keys, or with a key that is not one, is refused" $ do
            fx <- fxIO
            let refused b = do
                    (status, _) <- rawRequest fx vSingle cid0 methodPost "member" b
                    assertEqual ("status of " <> T.unpack b) status400 status
            refused "{\"requestKeys\":[]}"
            refused "{\"requestKeys\":[\"abc\"]}"
            refused "{\"requestKeys\":\"abc\"}"
            refused "{}"
            refused "[]"
            -- a key of 31 bytes
            refused "{\"requestKeys\":[\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"]}"
        , testCase "it answers POST only" $ do
            fx <- fxIO
            (status, _) <- rawRequest fx vSingle cid0 methodGet "member" ""
            status @?= status405
        ]
    ]
  where
    vSingle = pact5InstantCpmTestVersion singletonChainGraph
    cid0 = unsafeChainId 0
    cid1 = unsafeChainId 1

    isSuccessIn rk = \case
        [Just cr] -> do
            _crReqKey cr @?= rk
            assertBool "in a block" (_crMetaData cr /= Nothing)
            case _crResult cr of
                PactResultOk _ -> return ()
                r -> assertFailure ("not a success: " <> show r)
        r -> assertFailure ("unexpected poll results: " <> show r)

-- -------------------------------------------------------------------------- --
-- /mempool/status

statusTests :: RocksDb -> TestTree
statusTests rdb = testGroup "/mempool/status"
    [ testCase "the JSON" $ do
        J.encodeText (MempoolStatus 4213 10_000) @?= "{\"pending\":4213,\"capacity\":10000}"
        A.eitherDecodeStrict "{\"pending\":4213,\"capacity\":10000}" @?= Right (MempoolStatus 4213 10_000)
    , testCase "pending counts what the mempool of the chain holds; the capacity is 10000" $ runResourceT $ do
        let v = pact5InstantCpmTestVersion petersenChainGraph
        fx <- mkFixture v rdb
        liftIO $ do
            askStatus fx v cid0 >>= (@?= MempoolStatus 0 10_000)
            txs <- mapM (\code -> buildTextCmd v (set cbRPC (mkExec' code) (defaultCmd cid0))) ["(+ 1 1)", "(+ 2 2)"]
            send fx v cid0 txs
            askStatus fx v cid0 >>= (@?= MempoolStatus 2 10_000)
            -- the mempool of another chain
            askStatus fx v cid1 >>= (@?= MempoolStatus 0 10_000)
            -- the exact answer
            rawRequest fx v cid0 methodGet "status" "" >>= (@?= (status200, "{\"pending\":2,\"capacity\":10000}"))

            -- In the newest block, the transactions are still pending; the
            -- node drops them from the mempool when it processes the next block
            -- (as for /mempool/member).
            CutFixture.advanceAllChains_ fx
            askStatus fx v cid0 >>= (@?= MempoolStatus 2 10_000)
            CutFixture.advanceAllChains_ fx
            askStatus fx v cid0 >>= (@?= MempoolStatus 0 10_000)
            (status, _) <- rawRequest fx v cid0 methodPost "status" ""
            status @?= status405
    ]
  where
    cid0 = unsafeChainId 0
    cid1 = unsafeChainId 1

-- | Ask @\/mempool\/status@ of a chain.
--
askStatus :: Fixture -> ChainwebVersion -> ChainId -> IO MempoolStatus
askStatus fx v cid =
    runClientM (pactMempoolStatusApiClient v cid) (_serviceClientEnv fx) >>= \case
        Left e -> assertFailure ("/mempool/status failed: " <> show e)
        Right s -> return s

-- | Ask @\/mempool\/member@ of a chain about some request keys.
--
askMember :: Fixture -> ChainwebVersion -> ChainId -> [RequestKey] -> IO (HM.HashMap RequestKey MempoolMembership)
askMember fx v cid rks = do
    r <- runClientM (pactMempoolMemberApiClient v cid (MempoolMemberRequest (NE.fromList rks))) (_serviceClientEnv fx)
    case r of
        Left e -> assertFailure ("/mempool/member failed: " <> show e)
        Right (MempoolMemberResponse rs) -> return (HM.fromList rs)

-- | Send a request with the given method and body to
-- @.../chain/\<chain\>/pact/api/v1/mempool/\<route\>@ of the fixture's Service
-- API, and return the status and the body of the response.
--
rawRequest :: Fixture -> ChainwebVersion -> ChainId -> Method -> String -> Text -> IO (Status, Text)
rawRequest fx v cid method route body = do
    let env = _serviceClientEnv fx
    req <- HTTP.parseRequest $ showBaseUrl (baseUrl env)
        <> "/chainweb/0.0/" <> T.unpack (getChainwebVersionName (_versionName v))
        <> "/chain/" <> T.unpack (chainIdToText cid) <> "/pact/api/v1/mempool/" <> route
    resp <- flip HTTP.httpLbs (manager env) req
        { HTTP.method = method
        , HTTP.requestHeaders = [("Content-Type", "application/json")]
        , HTTP.requestBody = HTTP.RequestBodyBS (T.encodeUtf8 body)
        }
    return (HTTP.responseStatus resp, T.decodeUtf8 (BL.toStrict (HTTP.responseBody resp)))

keyText :: RequestKey -> Text
keyText = requestKeyToB64Text

-- -------------------------------------------------------------------------- --
-- /send: all of a batch or none of it, in the mempool

allOrNoneTests :: TestTree
allOrNoneTests = testGroup "the insert for /send takes all of a batch or none of it"
    [ testCase "a batch that does not fit is refused whole; one that fits is taken whole" $ do
        mp <- mockMempool 5
        [t1, t2, t3, t4, t5, t6, t7] <- freshTxs 7
        insert Mempool.UncheckedInsert mp [t1, t2, t3]
        allOrNone mp [t4, t5, t6, t7] >>= (@?= Left (Mempool.MempoolFull 3 5 4))
        count mp >>= (@?= 3)
        held mp [t4, t5, t6, t7] >>= (@?= [False, False, False, False])
        -- exactly what is left
        allOrNone mp [t4, t5] >>= (@?= Right ())
        count mp >>= (@?= 5)
        held mp [t1, t2, t3, t4, t5, t6, t7] >>= (@?= [True, True, True, True, True, False, False])
    , testCase "a transaction it holds takes no room, and one given twice takes room once" $ do
        mp <- mockMempool 3
        [t1, t2, t3, t4] <- freshTxs 4
        insert Mempool.UncheckedInsert mp [t1, t2]
        allOrNone mp [t3, t3] >>= (@?= Right ())
        count mp >>= (@?= 3)
        -- full: sending again what it holds is taken
        allOrNone mp [t2, t3] >>= (@?= Right ())
        count mp >>= (@?= 3)
        -- one new transaction does not fit
        allOrNone mp [t3, t4] >>= (@?= Left (Mempool.MempoolFull 3 3 1))
        held mp [t1, t2, t3, t4] >>= (@?= [True, True, True, False])
    , testCase "gossiped and reintroduced transactions: it still takes what fits and leaves out the rest" $ do
        mp <- mockMempool 3
        [t1, t2, t3, t4, t5, t6, t7] <- freshTxs 7
        insert Mempool.UncheckedInsert mp [t1, t2]
        insert Mempool.CheckedInsert mp [t3, t4, t5]
        count mp >>= (@?= 3)
        held mp [t3, t4, t5] >>= (@?= [True, False, False])
        Mempool.mempoolMarkValidated mp (V.singleton t1)
        insert Mempool.PureCheckedInsert mp [t6, t7]
        count mp >>= (@?= 3)
        held mp [t6, t7] >>= (@?= [True, False])
    , testCase "batches inserted at the same time: each is taken whole or refused whole" $ do
        -- room for 9: four batches of two fit, the ninth place stays free
        mp <- mockMempool 9
        batches <- pairs <$> freshTxs 20
        results <- mapConcurrently (allOrNone mp) batches
        length (filter isRight results) @?= 4
        count mp >>= (@?= 8)
        forM_ (zip batches results) $ \(batch, r) ->
            held mp batch >>= (@?= (isRight r <$ batch))
    ]
  where
    count = Mempool.mempoolPendingCount
    insert insertType mp txs = Mempool.mempoolInsert mp insertType (V.fromList txs)
    held mp txs = V.toList <$> Mempool.mempoolMember mp (V.fromList (mockHash <$> txs))

    allOrNone :: Mempool.MempoolBackend Mempool.MockTx -> [Mempool.MockTx] -> IO (Either Mempool.MempoolFull ())
    allOrNone mp txs = try (Mempool.mempoolInsert mp Mempool.UncheckedInsertAllOrNone (V.fromList txs))

    -- distinct transactions that expire in ten minutes
    freshTxs n = do
        now <- getCurrentTimeIntegral
        return [ mockTx i (secondsAfter 600 now) | i <- [1 .. n] ]

    pairs (a : b : rest) = [a, b] : pairs rest
    pairs _ = []

-- -------------------------------------------------------------------------- --
-- /send: all of a batch or none of it, on the wire

sendCapacityTests :: RocksDb -> TestTree
sendCapacityTests rdb = testCase "/send refuses a batch that the mempool has no room for, with 503 and Retry-After" $ runResourceT $ do
    fx <- smallMempoolFixture v rdb 3
    liftIO $ do
        [a, b, c, d, e] <- mapM (\n -> buildTextCmd v (set cbRPC (mkExec' ("(+ " <> T.pack (show n) <> " 1)")) (defaultCmd cid0))) [1 .. 5 :: Int]
        let rk = cmdToRequestKey

        sendBatch fx [a, b] >>= (@?= Right [rk a, rk b])
        sendBatch fx [c, d] >>= isRefused 2 3 2
        -- nothing of the refused batch is held
        askMember fx v cid0 [rk c, rk d] >>= (@?= HM.fromList [(rk c, MempoolUnknown), (rk d, MempoolUnknown)])
        askStatus fx v cid0 >>= (@?= MempoolStatus 2 3)

        -- a batch that fills the mempool exactly
        sendBatch fx [c] >>= (@?= Right [rk c])
        askStatus fx v cid0 >>= (@?= MempoolStatus 3 3)
        -- full: sending again what it holds is taken
        sendBatch fx [a] >>= (@?= Right [rk a])
        -- a batch with one transaction that it does not hold
        sendBatch fx [a, e] >>= isRefused 3 3 2

        -- validation comes first: an invalid transaction gets its 400, also
        -- when the mempool is full
        cheap <- buildTextCmd v (set cbGasPrice (GasPrice 0.000_000_001) (defaultCmd cid0))
        sendBatch fx [cheap] >>= isStatus 400
        sendBatch fx [e, cheap] >>= isStatus 400
        askStatus fx v cid0 >>= (@?= MempoolStatus 3 3)
  where
    v = pact5InstantCpmTestVersion singletonChainGraph
    cid0 = unsafeChainId 0

    isStatus :: Int -> Either (Int, [(HeaderName, ByteString)], A.Value) [RequestKey] -> IO ()
    isStatus s = \case
        Left (status, _, _) -> status @?= s
        Right rks -> assertFailure ("admitted: " <> show rks)

    -- 503, Retry-After and the body of the Service API's 429s, with how full
    -- the mempool is
    isRefused :: Int -> Int -> Int -> Either (Int, [(HeaderName, ByteString)], A.Value) [RequestKey] -> IO ()
    isRefused p cap subm = \case
        Left (status, headers, A.Object o) -> do
            status @?= 503
            lookup "Retry-After" headers @?= Just "30"
            assertBool "a JSON body" $ maybe False ("application/json" `T.isPrefixOf`)
                (T.decodeUtf8 <$> lookup "Content-Type" headers)
            A.KeyMap.lookup "error" o @?= Just (A.String "mempool at capacity")
            A.KeyMap.lookup "retryAfterSeconds" o @?= Just (A.Number 30)
            A.KeyMap.lookup "pending" o @?= Just (A.Number (fromIntegral p))
            A.KeyMap.lookup "capacity" o @?= Just (A.Number (fromIntegral cap))
            A.KeyMap.lookup "submitted" o @?= Just (A.Number (fromIntegral subm))
            case A.KeyMap.lookup "reason" o of
                Just (A.String _) -> return ()
                r -> assertFailure ("no reason: " <> show r)
        r -> assertFailure ("not refused for lack of room: " <> show r)

    -- the request keys of an admitted batch, or the status, the headers and
    -- the JSON body of the answer that refused it
    sendBatch :: Fixture -> [Command Text] -> IO (Either (Int, [(HeaderName, ByteString)], A.Value) [RequestKey])
    sendBatch fx cmds = do
        let batch = Wire.SubmitBatch (Wire.fromPact5Command <$> NE.fromList cmds)
        runClientM (pactSendApiClient v cid0 batch) (_serviceClientEnv fx) >>= \case
            Right (RequestKeys rks) -> return (Right (toList rks))
            Left (FailureResponse _ resp) -> return $ Left
                ( statusCode (responseStatusCode resp)
                , toList (responseHeaders resp)
                , maybe A.Null id (A.decode (responseBody resp))
                )
            Left err -> assertFailure ("/send failed: " <> show err)

-- | A Service API for chain 0 of the version, on plain HTTP, whose mempool
-- holds at most the given number of transactions. Its insert checks run on
-- the chain's Pact service, as on the node; its transactions are never mined.
--
smallMempoolFixture :: ChainwebVersion -> RocksDb -> Int -> ResourceT IO Fixture
smallMempoolFixture v rdb capacity = do
    cfx <- CutFixture.mkFixture v testPactServiceConfig rdb
    logger <- liftIO getTestLogger
    let cid0 = unsafeChainId 0
        queue = cfx ^?! CutFixture.fixturePactQueues . atChain cid0
    pex <- liftIO $ newMVar (mkPactExecutionService queue)
    mempool <- liftIO $ InMem.startInMemoryMempoolTest
        (validatingMempoolConfig cid0 v (Mempool.GasLimit 150_000) (Mempool.GasPrice 1e-8) pex)
            { _inmemMaxPending = capacity }
    let serverData = PactServerData
            { _pactServerDataCutDb = cfx ^. CutFixture.fixtureCutDb
            , _pactServerDataMempool = mempool
            , _pactServerDataLogger = logger
            , _pactServerDataPact = mkPactExecutionService queue
            , _pactServerDataLocalBatchGasLimit = 20_000_000
            , _pactServerDataPollOutputLimit = 16_777_216
            }
        app = someServerApplication (somePactServers v [(cid0, serverData)])
    (port, sock) <- snd <$> allocate W.openFreePort (Network.close . snd)
    _ <- allocate (async $ W.runSettingsSocket W.defaultSettings sock app) cancel
    mgr <- liftIO $ HTTP.newManager HTTP.defaultManagerSettings
    return Fixture
        { _cutFixture = cfx
        , _serviceClientEnv = mkClientEnv mgr (BaseUrl Http "127.0.0.1" port "")
        }

-- -------------------------------------------------------------------------- --
-- Utils

-- | Shift a time back, or forward, by a number of seconds.
--
secondsBefore, secondsAfter :: Int64 -> Time Micros -> Time Micros
secondsBefore s (Time (TimeSpan (Micros t))) = Time (TimeSpan (Micros (t - s * 1_000_000)))
secondsAfter s = secondsBefore (negate s)
