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
module Chainweb.Test.Stoa.MempoolApi
    ( tests
    ) where

import Control.Concurrent.MVar (newEmptyMVar)
import Control.Lens (set)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (runResourceT)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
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
import Network.HTTP.Types (Method, Status, methodGet, methodPost, status200, status400, status405)
import Servant.Client (ClientEnv(..), runClientM, showBaseUrl)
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
import Chainweb.Pact.RestAPI.Client (pactMempoolMemberApiClient, pactMempoolStatusApiClient)
import Chainweb.Pact.RestAPI.Mempool
import Chainweb.Storage.Table.RocksDB
import Chainweb.Test.Orphans.Pact ()
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest (Fixture(..), mkFixture, poll, send)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils (withResourceT)
import Chainweb.Time (Micros(..), Time(..), TimeSpan(..), getCurrentTimeIntegral)
import Chainweb.Utils (Codec(..))
import Chainweb.Version
import Chainweb.Version.Stoa (stoa)

tests :: RocksDb -> TestTree
tests rdb = testGroup "Chainweb.Test.Stoa.MempoolApi"
    [ mempoolSizeTests
    , memberEncodingTests
    , memberTests rdb
    , statusTests rdb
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
-- Utils

-- | Shift a time back, or forward, by a number of seconds.
--
secondsBefore, secondsAfter :: Int64 -> Time Micros -> Time Micros
secondsBefore s (Time (TimeSpan (Micros t))) = Time (TimeSpan (Micros (t - s * 1_000_000)))
secondsAfter s = secondsBefore (negate s)
