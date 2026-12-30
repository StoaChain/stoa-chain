{-# language
    DataKinds
    , FlexibleContexts
    , ImportQualifiedPost
    , LambdaCase
    , NumericUnderscores
    , OverloadedStrings
    , RecordWildCards
    , ScopedTypeVariables
    , TupleSections
    , TypeApplications
#-}

-- | Tests of the @/local@ read lane ("Chainweb.Pact.Service.ReadLane") and of
-- the Service API's 429 backpressure ("Chainweb.RestAPI.Backpressure").
--
-- The read lane needs a Pact database that a second connection can open, so
-- unlike the other Pact service tests the fixture here keeps the chain's Pact
-- state in a SQLite FILE, opened by the block path exactly as a node opens it
-- ('chainwebPragmas'), with the read lane opened on the same file next to it.
--
module Chainweb.Test.Pact5.ReadLaneTest
    ( tests
    ) where

import Control.Concurrent hiding (throwTo)
import Control.Concurrent.Async
import Control.Concurrent.STM (atomically, newTVarIO, readTVar, writeTVar)
import Control.Exception (AsyncException(..), evaluate)
import GHC.Stats (RTSStats(..), getRTSStats)
import System.Mem (performGC)
import Control.Exception.Safe
import Control.Lens hiding (only)
import Control.Monad
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource
import Control.Monad.Trans.Resource qualified as Resource
import Data.Aeson qualified as A
import Data.Aeson.Lens qualified as A
import Data.Aeson.Types qualified as AT
import Data.Aeson (eitherDecodeStrict')
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Decimal (Decimal)
import Data.Int (Int64)
import Data.IORef
import Data.List qualified as List
import Data.List.NonEmpty qualified as NE
import Data.Maybe
import Data.Proxy
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as Text
import Data.Vector (Vector)
import Data.Vector qualified as Vector
import Database.SQLite3.Direct qualified as SQ3
import Network.HTTP.Types
import Network.Wai
import Network.Wai.Test qualified as WaiTest
import Numeric.Natural (Natural)
import System.CPUTime (getCPUTime)
import System.Environment (lookupEnv)
import System.IO (IOMode(..), hFileSize, withBinaryFile)
import Test.Tasty
import Test.Tasty.HUnit
import Text.Printf (printf)

import Pact.Core.Capabilities
import Pact.Core.Command.Types qualified as Pact5
import Pact.Core.Gas.Types
import Pact.Core.Hash qualified as Pact5
import Pact.Core.Errors qualified as PactErrors
import Pact.Core.Names
import Pact.Core.PactValue
import Pact.JSON.Encode qualified as J

import Chainweb.BlockHeader
import Chainweb.BlockHeight (BlockHeight)
import Chainweb.ChainId
import Chainweb.Chainweb (validatingMempoolConfig)
import Chainweb.Chainweb.Configuration
import Chainweb.Graph (singletonChainGraph)
import Chainweb.Logger
import Chainweb.Mempool.Consensus
import Chainweb.Mempool.InMem
import Chainweb.Mempool.Mempool (InsertType (..), MempoolBackend (..))
import Chainweb.Mempool.Mempool qualified as Mempool
import Chainweb.Miner.Pact
import Chainweb.Pact.Backend.SQLite.Types qualified as SQL
import Chainweb.Pact.Backend.Types (SQLiteEnv)
import Chainweb.Pact.Backend.Utils (chainDbFileName, chainwebPragmas, closeSQLiteConnection, openSQLiteConnection)
import Chainweb.Pact.PactService
import Chainweb.Pact.RestAPI
import Chainweb.Pact.RestAPI.Command qualified as Wire
import Chainweb.Pact.RestAPI.Server (localBatchHandler, localHandler)
import Chainweb.Pact.Service.BlockValidation
import Chainweb.Pact.Service.PactInProcApi
import Chainweb.Pact.Service.PactQueue
import Chainweb.Pact.Service.ReadLane
import Chainweb.Pact.Service.ReadLane.Connection
import Chainweb.Pact.Service.ReadLane.Gate
import Chainweb.Pact.Types
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Payload
import Chainweb.RestAPI.Backpressure
import Chainweb.RestAPI.Utils (SomeServer(..), someServerApplication)
import Chainweb.Storage.Table.RocksDB
import Chainweb.Test.Cut.TestBlockDb
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.Utils hiding (withInMemSQLiteResource, withTempSQLiteResource)
import Chainweb.Test.TestVersions
import Chainweb.Test.Utils
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Version
import Chainweb.WebBlockHeaderDB (getWebBlockHeaderDb)
import Chainweb.WebPactExecutionService

tests :: RocksDb -> TestTree
tests rdb = testGroup "Chainweb.Test.Pact5.ReadLaneTest"
    [ testGroup "gate"
        [ testCase "admits up to the pool, queues up to the depth, rejects beyond" gateAdmission
        , testCase "never loses a resource under cancellation" gateCancellation
        , testCase "a pause gives out nothing, and is given up while a resource stays in use" gatePause
        , testCase "a held gate gives out nothing until the hold ends" gateHold
        , testCase "waiting requests are served first come, first served" gateOrder
        , testCase "many requests at once on two resources are all served" gateManyWaiters
        , testCase "gates that share a budget give out at most its units together" gateBudget
        ]
    , testCase "block work counts submitted block messages until they finish, and only those" (blockWorkCount rdb)
    , testGroup "read lane"
        [ testCase "opening the lane does not touch the database file" (openingTouchesNothing rdb)
        , testCase "connections are read-only, the block path keeps its durability settings" (connectionsReadOnly rdb)
        , testCase "/local on the read lane answers what /local on the Pact service worker answers" (localParity rdb)
        , testCase "the read lane never writes" (neverWrites rdb)
        , testCase "a saturated lane rejects with ReadLaneBusy and recovers" (saturation rdb)
        , testCase "block validation and production run while the lane is flooded" (blocksDuringFlood rdb)
        , testCase "workers 0 means no lane" (laneOff rdb)
        , testCase "the lane pauses at its configured interval" (lanePauses rdb)
        ]
    , testGroup "service api 429"
        [ testCase "a saturated lane answers /local with 429 and Retry-After" (http429FromLane rdb)
        , testCase "per-address read throttle answers 429 with Retry-After on read paths only" readThrottle
        , testCase "read-path classification" readPaths
        , testCase "configuration: defaults, JSON round trip, validation" configTests
        ]
    , testGroup "local batch"
        [ testCase "each command is answered as /local answers it, in order, with the flags of the batch" (batchParity rdb)
        , testCase "an empty or malformed batch is answered with 400" (batchMalformed rdb)
        , testCase "a batch over its gas budget is answered with 413 and runs nothing" (batchGasBudget rdb)
        , testCase "a saturated lane answers a batch with 429 and Retry-After" (batch429 rdb)
        , testCase "a command out of gas, one that does not parse and an unreadable one are their own results; the others answer" (batchFailures rdb)
        ]
    , testGroup "local gas checks"
        [ testCase "a negative gas limit or gas price is refused, with the text 3.2.1 gave" (negativeGas rdb)
        , testCase "with the defaults, a /local with gas limit 100,000,000 runs past 2,000,000 gas to completion" (bigGasRead rdb)
        ]
    , testGroup "local run limit"
        [ testCase "a read longer than maxRunTime is stopped, answered as timed out, and frees its reader" (runLimitCut rdb)
        , testCase "a read that turns a big number into a string is stopped at the limit" (runLimitBigNumber rdb)
        , testCase "while a long read runs the WAL cannot be checkpointed; once it is stopped, it can" (runLimitWal rdb)
        ]
    , testGroup "local height"
        [ testCase "?height= reads at the block of that height, as the rewind depth to it does, and wins over the depth" (heightRead rdb)
        , testCase "a height the chain has no block at is answered with 400, in a batch as each command's result" (heightOutOfRange rdb)
        , testCase "calls that share an anchor read at one block, also after the chain grew" (anchorHolds rdb)
        , testCase "all commands of a batch read at one block, also while the chain grows" (batchOneBlock rdb)
        , testCase "a batch at ?height= reads every command at the block of that height" (batchAtHeight rdb)
        , testCase "a command whose batch's block has left the chain fails, and reads nowhere else" (anchorGone rdb)
        ]
    , testCase "load: block latency under a /local flood (set CHAINWEB_READLANE_LOAD=1 to run)" (loadTest rdb)
    , testCase "memory of decoding one large stored output, as /poll does (set CHAINWEB_POLL_OUTPUT_MB to run)" pollOutputMemory
    , testCase "load: a /local flood on every chain, with node read budgets (set CHAINWEB_READLANE_ALLCHAIN=1 to run)" (allChainLoad rdb)
    ]

-- -------------------------------------------------------------------------- --
-- Gate

gateAdmission :: IO ()
gateAdmission = withNewGate unlimitedBudget (return False) [1 :: Int] 1 $ \gate -> do
    holding <- newEmptyMVar
    letGo <- newEmptyMVar
    -- the only resource is taken and held
    holder <- async $ withGate gate 10_000_000 $ \r -> putMVar holding r >> takeMVar letGo
    _ <- takeMVar holding
    -- a second request waits in the queue
    waiter <- async $ withGate gate 10_000_000 return
    waitUntil "one request waiting" $ (== 1) <$> gateWaiting gate
    -- the queue is full: a third is rejected at once
    withGate gate 10_000_000 return >>= \r -> r @?= Left GateFull
    -- the holder lets go; the waiter gets the resource
    putMVar letGo ()
    wait holder >>= \r -> r @?= Right ()
    wait waiter >>= \r -> r @?= Right 1
    -- a request that waits longer than its maximum is rejected
    holder2 <- async $ withGate gate 10_000_000 $ \_ -> putMVar holding 1 >> takeMVar letGo
    _ <- takeMVar holding
    withGate gate 50_000 return >>= \r -> r @?= Left GateTimeout
    putMVar letGo ()
    _ <- wait holder2
    gateWaiting gate >>= (@?= 0)
    gateBusy gate >>= (@?= 0)
    c <- readGateCounters gate
    _gcAdmitted c @?= 3
    _gcRejectedFull c @?= 1
    _gcRejectedTimeout c @?= 1
    _gcPeakWaiting c @?= 1

-- | Many requests, some cancelled while they wait and some while they run:
-- afterwards every resource is free again and nobody is left waiting.
gateCancellation :: IO ()
gateCancellation = withNewGate unlimitedBudget (return False) [1 .. 3 :: Int] 8 $ \gate -> do
    done <- newIORef (0 :: Int)
    threads <- forM [1 .. 200 :: Int] $ \i -> async $
        void $ withGate gate 2_000_000 $ \_ -> do
            threadDelay (100 * (i `mod` 7))
            atomicModifyIORef' done (\n -> (n + 1, ()))
    -- cancel every third request, wherever it is
    forM_ (zip [0 :: Int ..] threads) $ \(i, t) -> when (i `mod` 3 == 0) $ cancel t
    mapM_ waitCatch threads
    gateBusy gate >>= (@?= 0)
    gateWaiting gate >>= (@?= 0)
    -- all three resources can be taken again at once
    held <- newEmptyMVar
    letGo <- newEmptyMVar
    hs <- forM [1 .. 3 :: Int] $ \_ -> async $ withGate gate 1_000_000 $ \r -> putMVar held r >> takeMVar letGo
    rs <- replicateM 3 (takeMVar held)
    List.sort rs @?= [1, 2, 3]
    replicateM_ 3 (putMVar letGo ())
    mapM_ wait hs

-- | While the gate pauses no request gets a resource, also when one is free;
-- they wait and are served when the pause ends. A pause during which a
-- resource stays in use is given up after its drain limit.
gatePause :: IO ()
gatePause = withNewGate unlimitedBudget (return False) [1, 2 :: Int] 4 $ \gate -> do
    -- an idle gate: the pause drains at once and holds for its length
    pausing <- async $ pauseGate gate 50_000 300_000
    waitUntil "the gate paused" (gatePaused gate)
    -- the request below has to wait for the end of the pause
    t0 <- getCurrentTimeIntegral
    r <- withGate gate 2_000_000 return
    t1 <- getCurrentTimeIntegral
    admittedOk r @? "a request during a pause is served after the pause"
    wait pausing >>= (@?= True)
    let Micros waited = timeSpanToMicros (diff t1 (t0 :: Time Micros))
    assertBool ("the request waited for the pause (" <> show waited <> "us)") (waited >= 100_000)
    -- a resource in use for longer than the drain limit: the pause is given up
    holding <- newEmptyMVar
    letGo <- newEmptyMVar
    holder <- async $ withGate gate 2_000_000 $ \_ -> putMVar holding () >> takeMVar letGo
    takeMVar holding
    pauseGate gate 20_000 1_000_000 >>= (@?= False)
    -- and the gate is open again: the other resource is given out at once
    withGate gate 1_000 return >>= \r2 -> admittedOk r2 @? "the gate opens again after a given-up pause"
    putMVar letGo ()
    _ <- wait holder
    c <- readGateCounters gate
    _gcPauses c @?= 1
    _gcPausesSkipped c @?= 1
    gatePaused gate >>= (@?= False)
  where
    admittedOk = either (const False) (const True)

-- | While its hold condition is true the gate gives out nothing, though
-- resources are free; a request waits, and is served when the hold ends, or
-- times out.
gateHold :: IO ()
gateHold = do
    held <- newTVarIO True
    withNewGate unlimitedBudget (readTVar held) [1 :: Int] 4 $ \gate -> do
        withGate gate 30_000 return >>= (@?= Left GateTimeout)
        waiter <- async $ withGate gate 5_000_000 return
        waitUntil "one request waiting" $ (== 1) <$> gateWaiting gate
        gateBusy gate >>= (@?= 0)
        atomically $ writeTVar held False
        wait waiter >>= (@?= Right 1)
        withGate gate 30_000 return >>= (@?= Right 1)

-- | First come, first served: requests that wait are served in the order in
-- which they arrived.
gateOrder :: IO ()
gateOrder = withNewGate unlimitedBudget (return False) [()] 16 $ \gate -> do
    holding <- newEmptyMVar
    letGo <- newEmptyMVar
    holder <- async $ withGate gate 5_000_000 $ \_ -> putMVar holding () >> takeMVar letGo
    takeMVar holding
    servedOrder <- newIORef ([] :: [Int])
    waiters <- forM [1 .. 8] $ \i -> do
        w <- async $ withGate gate 5_000_000 $ \_ -> atomicModifyIORef' servedOrder (\o -> (i : o, ()))
        waitUntil ("request " <> show i <> " waiting") $ (== i) <$> gateWaiting gate
        return w
    putMVar letGo ()
    _ <- wait holder
    mapM_ wait waiters
    reverse <$> readIORef servedOrder >>= (@?= [1 .. 8])
    gateWaiting gate >>= (@?= 0)
    gateBusy gate >>= (@?= 0)

-- | Many requests at once on two resources: each is served once, none is
-- rejected.
gateManyWaiters :: IO ()
gateManyWaiters = withNewGate unlimitedBudget (return False) [1, 2 :: Int] 64 $ \gate -> do
    served <- newIORef (0 :: Int)
    ws <- forM [1 .. 64 :: Int] $ \_ -> async $
        withGate gate 10_000_000 $ \_ -> atomicModifyIORef' served (\n -> (n + 1, ()))
    rs <- mapM wait ws
    length [ () | Right () <- rs ] @?= 64
    readIORef served >>= (@?= 64)
    c <- readGateCounters gate
    _gcAdmitted c @?= 64
    _gcRejectedFull c @?= 0
    _gcRejectedTimeout c @?= 0

-- | Two gates share a budget of one unit: while one gate's resource holds the
-- unit, the other gate gives out nothing, though its resources are free; its
-- request waits and is served once the unit is back.
gateBudget :: IO ()
gateBudget = do
    budget <- newBudget 1
    withNewGate budget (return False) [1, 2 :: Int] 4 $ \a ->
        withNewGate budget (return False) [3, 4 :: Int] 4 $ \b -> do
            holding <- newEmptyMVar
            letGo <- newEmptyMVar
            holder <- async $ withGate a 5_000_000 $ \_ -> putMVar holding () >> takeMVar letGo
            takeMVar holding
            budgetFree budget >>= (@?= Just 0)
            withGate b 30_000 return >>= (@?= Left GateTimeout)
            waiter <- async $ withGate b 5_000_000 return
            waitUntil "one request waiting at the other gate" $ (== 1) <$> gateWaiting b
            gateBusy b >>= (@?= 0)
            putMVar letGo ()
            _ <- wait holder
            wait waiter >>= \r -> either (const False) (const True) r @? "served once the unit is back"
            budgetFree budget >>= (@?= Just 1)
    -- no limit
    budgetFree unlimitedBudget >>= (@?= Nothing)

-- | 'pactQueueBlockWork': true from the submission of a block message until
-- its caller is done with it, and not for other messages. No Pact service
-- runs on this queue, so the messages stay pending until cancelled.
blockWorkCount :: RocksDb -> IO ()
blockWorkCount _ = do
    q <- newPactQueue 16
    let blockWork = atomically (pactQueueBlockWork q)
    blockWork >>= (@?= False)
    cmd <- buildCwCmdNoParse v ((defaultCmd chain) { _cbRPC = mkExec' "1" })
    localCall <- async $ local Nothing Nothing Nothing cmd q
    threadDelay 50_000
    blockWork >>= (@?= False)
    let gh = ParentHeader (genesisBlockHeader v chain)
    nb1 <- async $ newBlock noMiner NewBlockEmpty gh q
    nb2 <- async $ newBlock noMiner NewBlockEmpty gh q
    waitUntil "block work after a new block request" blockWork
    cancel nb1
    blockWork >>= (@?= True)
    cancel nb2
    waitUntil "no block work after the requests ended" (not <$> blockWork)
    cancel localCall

-- -------------------------------------------------------------------------- --
-- Fixture: one chain, its Pact state in a SQLite file, the read lane on it

data Fixture = Fixture
    { _fxBlockDb :: !TestBlockDb
    , _fxMempool :: !(MempoolBackend Pact5.UnparsedTransaction)
    , _fxQueue :: !PactQueue
    , _fxQueueService :: !PactExecutionService
        -- ^ /local on the Pact service worker (the 3.2.1 path)
    , _fxLane :: !(Maybe ReadLane)
    , _fxLaneService :: !PactExecutionService
        -- ^ /local on the read lane
    , _fxMainConn :: !SQLiteEnv
        -- ^ the block path's connection
    , _fxDbFile :: !FilePath
    }

chain :: ChainId
chain = unsafeChainId 0

v :: ChainwebVersion
v = pact5InstantCpmTestVersion singletonChainGraph

-- | A lane for the tests, without its periodic pauses (they would make the
-- admission tests timing-dependent); 'gatePause' tests the pauses themselves.
laneConfig :: Natural -> Natural -> Micros -> ReadLaneConfig
laneConfig workers depth maxWait = defaultReadLaneConfig
    { _readLaneWorkers = workers
    , _readLaneQueueDepth = depth
    , _readLaneMaxWait = maxWait
    , _readLanePauseEvery = 0
    }

mkFixture :: ReadLaneConfig -> RocksDb -> ResourceT IO Fixture
mkFixture = mkFixtureWith unlimitedBudget

-- | 'mkFixture' whose lane takes its reads from the given budget.
mkFixtureWith :: Budget -> ReadLaneConfig -> RocksDb -> ResourceT IO Fixture
mkFixtureWith budget rlc baseRdb = do
    tdb <- mkTestBlockDb v baseRdb
    dir <- withTempDir "chainweb-readlane-test"
    let dbFile = dir <> "/" <> chainDbFileName chain
    -- the block path's connection, as 'startSqliteDb' opens it
    mainConn <- snd <$> allocate (openSQLiteConnection dbFile chainwebPragmas) closeSQLiteConnection
    bhdb <- liftIO $ getWebBlockHeaderDb (_bdbWebBlockHeaderDb tdb) chain
    queue <- liftIO $ newPactQueue 2_000
    pexVar <- liftIO $ newMVar (mkPactExecutionService queue)
    let mempoolCfg = validatingMempoolConfig chain v (Mempool.GasLimit 150_000) (Mempool.GasPrice 1e-8) pexVar
    logger <- liftIO getTestLogger
    mempool <- liftIO $ startInMemoryMempoolTest mempoolCfg
    mpc <- liftIO $ mkMempoolConsensus True mempool bhdb (Just (_bdbPayloadDb tdb))
    let mpa = pactMemPoolAccess mpc logger
        psConfig = testPactServiceConfig { _pactReadLane = rlc }
    _ <- Resource.allocate
        (forkIO $ runPactService v chain logger Nothing queue mpa bhdb (_bdbPayloadDb tdb) mainConn psConfig)
        (\tid -> throwTo tid ThreadKilled)
    -- the read lane, opened like 'withChainResources' opens it: after the block
    -- path has the database open, and closed before the block path closes it
    laneVar <- liftIO newEmptyMVar
    doneVar <- liftIO newEmptyMVar
    (_, laneThread) <- allocate
        (async $ withReadLane logger v chain bhdb (_bdbPayloadDb tdb) dbFile psConfig (pactQueueBlockWork queue) budget $ \ml ->
            putMVar laneVar ml >> takeMVar doneVar)
        (\a -> putMVar doneVar () >> void (waitCatch a))
    lane <- liftIO $ either (\_ -> error "withReadLane failed") id
        <$> race (waitCatch laneThread) (takeMVar laneVar)
    let queueService = mkPactExecutionService queue
        fx = Fixture
            { _fxBlockDb = tdb
            , _fxMempool = mempool
            , _fxQueue = queue
            , _fxQueueService = queueService
            , _fxLane = lane
            , _fxLaneService = readLaneService lane queueService
            , _fxMainConn = mainConn
            , _fxDbFile = dbFile
            }
    -- a first empty block, so that the mempool and block creation agree on time
    _ <- liftIO $ advance fx []
    return fx

theLane :: Fixture -> ReadLane
theLane = fromMaybe (error "the fixture has no read lane") . _fxLane

-- | Mine and validate one block with the given transactions, through the Pact
-- service queue, as 'Chainweb.Test.Pact5.PactServiceTest' does.
advance :: Fixture -> [Pact5.Transaction] -> IO (Vector TestPact5CommandResult)
advance Fixture{..} txs = do
    ph <- getParentTestBlockDb _fxBlockDb chain
    creationTime <- getCurrentTimeIntegral
    mempoolClear _fxMempool
    mempoolInsertPact5 _fxMempool CheckedInsert txs
    bip <- throwIfNotPact5 =<< throwIfNoHistory =<<
        newBlock noMiner NewBlockFill (ParentHeader ph) _fxQueue
    let payload = finalizeBlock bip
    added <- addTestBlockDb _fxBlockDb (succ $ view blockHeight ph) (Nonce 0) (\_ _ -> creationTime) chain payload
    unless added $ assertFailure "failed to mine block"
    ph' <- getParentTestBlockDb _fxBlockDb chain
    payload' <- validateBlock ph' (CheckablePayloadWithOutputs payload) _fxQueue
    assertEqual "payloads must not be altered by validateBlock" payload payload'
    forM (_payloadWithOutputsTransactions payload') $
        decodeOrThrow' . LBS.fromStrict . _transactionOutputBytes . snd

throwIfNotPact5 :: ForSomePactVersion f -> IO (f Pact5)
throwIfNotPact5 = \case
    ForSomePactVersion Pact5T a -> return a
    ForSomePactVersion Pact6T _ -> error "throwIfNotPact5: expected Pact5, got Pact6"

-- | A chain history for the /local battery: transfers, and a module with a
-- table whose rows change from block to block (so that reads at different
-- rewind depths see different values).
seedHistory :: Fixture -> IO ()
seedHistory fx = do
    deploy <- buildCwCmd v (defaultCmd chain)
        { _cbRPC = mkExec' $ T.unlines
            [ "(namespace 'free)"
            , "(module t8 G"
            , "  (defcap G () true)"
            , "  (defschema row v:integer)"
            , "  (deftable tbl:{row})"
            , "  (defun put-row (k:string val:integer) (write tbl k {'v: val}))"
            , "  (defun get-row (k:string) (at 'v (read tbl k))))"
            , "(create-table tbl)"
            , "(put-row \"a\" 1)"
            ]
        , _cbGasLimit = GasLimit (Gas 60_000)
        }
    r1 <- advance fx [deploy]
    assertSuccess "deploy t8" r1
    forM_ [2 .. 4 :: Int] $ \i -> do
        put <- buildCwCmd v (defaultCmd chain)
            { _cbRPC = mkExec' $ "(free.t8.put-row \"a\" " <> sshow i <> ") (free.t8.put-row \"k" <> sshow i <> "\" " <> sshow i <> ")"
            , _cbNonce = Just ("put-" <> sshow i)
            , _cbGasLimit = GasLimit (Gas 10_000)
            }
        xfer <- buildCwCmd v (transfer (fromIntegral i))
        rs <- advance fx [put, xfer]
        assertSuccess ("block " <> show i) rs
  where
    assertSuccess msg rs = forM_ rs $ \r -> case Pact5._crResult r of
        Pact5.PactResultOk _ -> return ()
        Pact5.PactResultErr e -> assertFailure (msg <> ": " <> show e)

transfer :: Decimal -> CmdBuilder
transfer amount = (defaultCmd chain)
    { _cbRPC = mkExec' $ "(coin.transfer \"sender00\" \"sender01\" "
        -- the amount needs a decimal part, or Pact does not read a decimal
        <> T.pack (printf "%.4f" (realToFrac amount :: Double)) <> ")"
    , _cbSigners =
        [ mkEd25519Signer' sender00
            [ CapToken (QualifiedName "GAS" (ModuleName "coin" Nothing)) []
            , CapToken (QualifiedName "TRANSFER" coinModuleName) [PString "sender00", PString "sender01", PDecimal amount]
            ]
        ]
    , _cbNonce = Just ("xfer-" <> sshow amount)
    , _cbGasLimit = GasLimit (Gas 1_000)
    }

-- | The /local calls of the parity and never-writes tests: every flag
-- combination over reads, failures, parse errors and calls that would write.
localBattery :: IO [(String, LocalCall)]
localBattery = do
    let exec' n code = (defaultCmd chain) { _cbRPC = mkExec' code, _cbNonce = Just n, _cbGasLimit = GasLimit (Gas 20_000) }
    details <- buildCwCmdNoParse v (exec' "details" "(coin.details \"sender00\")")
    tableRead <- buildCwCmdNoParse v (exec' "row" "[(free.t8.get-row \"a\") (keys free.t8.tbl)]")
    chainData <- buildCwCmdNoParse v (exec' "chain-data" "(chain-data)")
    writes <- buildCwCmdNoParse v (exec' "writes" "(free.t8.put-row \"a\" 100) (free.t8.put-row \"new\" 7) (free.t8.get-row \"a\")")
    tableCmd <- buildCwCmdNoParse v (exec' "new-table" $ T.unlines
        [ "(namespace 'free)"
        , "(module t8b G (defcap G () true) (defschema s x:integer) (deftable t2:{s}))"
        , "(create-table t2)"
        , "(insert t2 \"k\" {'x: 1})"
        , "(read t2 \"k\")"
        ])
    xfer <- buildCwCmdNoParse v (transfer 9)
    failCmd <- buildCwCmdNoParse v (exec' "enforce" "(enforce false \"no\")")
    parseErr <- buildCwCmdNoParse v (exec' "parse" "(+ 1")
    unbound <- buildCwCmdNoParse v (exec' "unbound" "(free.t8.nope 1)")
    noTable <- buildCwCmdNoParse v (exec' "no-table" "(free.t8.get-row \"missing\")")
    bigGas <- buildCwCmdNoParse v ((exec' "big-gas" "1") { _cbGasLimit = GasLimit (Gas 10_000_000) })
    let cmds =
            [ ("details", details), ("table read", tableRead), ("chain-data", chainData)
            , ("writes", writes), ("new table", tableCmd), ("transfer", xfer)
            , ("enforce failure", failCmd), ("parse error", parseErr), ("unbound", unbound)
            , ("missing row", noTable), ("gas over block limit", bigGas)
            ]
        flagSets =
            [ ("legacy", Nothing, Nothing, Nothing)
            , ("preflight", Just PreflightSimulation, Nothing, Nothing)
            , ("noverify", Nothing, Just NoVerify, Nothing)
            , ("preflight noverify", Just PreflightSimulation, Just NoVerify, Nothing)
            , ("depth 1", Nothing, Nothing, Just (RewindDepth 1))
            , ("depth 3", Nothing, Nothing, Just (RewindDepth 3))
            , ("preflight depth 2", Just PreflightSimulation, Nothing, Just (RewindDepth 2))
            , ("depth beyond genesis", Nothing, Nothing, Just (RewindDepth 1000))
            ]
    return
        [ (n <> " / " <> fn, LocalCall pf sv rd cmd)
        | (n, cmd) <- cmds
        , (fn, pf, sv, rd) <- flagSets
        ]

data LocalCall = LocalCall
    (Maybe LocalPreflightSimulation)
    (Maybe LocalSignatureVerification)
    (Maybe RewindDepth)
    Pact5.UnparsedTransaction

runLocal :: PactExecutionService -> LocalCall -> IO Text
runLocal pes (LocalCall pf sv rd tx) = J.encodeText <$> _pactLocal pes pf sv (localReadAtDepth rd) tx

-- -------------------------------------------------------------------------- --
-- Read lane tests

-- | The first connection that accesses a WAL database builds its WAL index
-- under an exclusive lock; a block path access at that moment fails with
-- SQLITE_BUSY. So opening the lane must not access the file at all: on a fresh
-- database that the block path has opened but not yet used, there is still no
-- WAL index (@-shm@) and no WAL after the lane is open, and the block path's
-- first transactions succeed.
openingTouchesNothing :: RocksDb -> IO ()
openingTouchesNothing rdb = runResourceT $ do
    tdb <- mkTestBlockDb v rdb
    dir <- withTempDir "chainweb-readlane-open"
    let dbFile = dir <> "/" <> chainDbFileName chain
    mainConn <- snd <$> allocate (openSQLiteConnection dbFile chainwebPragmas) closeSQLiteConnection
    bhdb <- liftIO $ getWebBlockHeaderDb (_bdbWebBlockHeaderDb tdb) chain
    logger <- liftIO getTestLogger
    let psConfig = testPactServiceConfig { _pactReadLane = laneConfig 4 4 1_000_000 }
    liftIO $ withReadLane logger v chain bhdb (_bdbPayloadDb tdb) dbFile psConfig (return False) unlimitedBudget $ \case
        Nothing -> assertFailure "the read lane did not open"
        Just lane -> do
            length (readLaneConnections lane) @?= 4
            shm <- exists (dbFile <> "-shm")
            wal <- exists (dbFile <> "-wal")
            assertEqual "WAL index created by opening the lane" False shm
            assertEqual "WAL created by opening the lane" False wal
            -- the block path's first transactions
            SQL.exec_ mainConn "CREATE TABLE t8_first (x INTEGER)"
            SQL.exec_ mainConn "INSERT INTO t8_first VALUES (1)"
            -- and now the lane can read what the block path committed
            readLaneWithConnection lane (\c -> SQL.qry_ c "SELECT x FROM t8_first" [SQL.RInt])
                >>= (@?= Right [[SQL.SInt 1]])
  where
    exists f = either (\(_ :: IOException) -> False) (const True) <$> try (BS.readFile f)

connectionsReadOnly :: RocksDb -> IO ()
connectionsReadOnly rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 4 1_000_000) rdb
    liftIO $ do
        seedHistory fx
        let conns = readLaneConnections (theLane fx)
        length conns @?= 2
        forM_ conns $ \c -> do
            readOnlyStatus c >>= (@?= ReadOnlyStatus True True)
            connectionJournalMode c >>= (@?= "wal")
            -- SQLite itself refuses writes through a lane connection
            refused c "CREATE TABLE t8_probe (x INTEGER)"
            refused c "DELETE FROM BlockHistory"
            refused c "INSERT INTO TransactionIndex VALUES (x'00', 0)"
            -- nor can it change the database's journal mode (checked below)
            _ <- try @_ @SomeException (SQL.exec_ c "PRAGMA journal_mode = DELETE")
            SQ3.totalChanges c >>= (@?= 0)
        -- the block path's connection is unchanged: WAL, synchronous NORMAL (1),
        -- normal locking, writable
        connectionJournalMode (_fxMainConn fx) >>= (@?= "wal")
        connectionPragmaInt (_fxMainConn fx) "synchronous" >>= (@?= 1)
        connectionPragmaText (_fxMainConn fx) "locking_mode" >>= (@?= "normal")
        connectionPragmaInt (_fxMainConn fx) "query_only" >>= (@?= 0)
        readOnlyStatus (_fxMainConn fx) >>= (@?= ReadOnlyStatus False False)
        -- and blocks still commit through it
        r <- advance fx []
        Vector.length r @?= 0
  where
    refused c stmt = try (SQL.exec_ c stmt) >>= \case
        Left (_ :: SomeException) -> return ()
        Right () -> assertFailure $ "a read-lane connection accepted: " <> show stmt

localParity :: RocksDb -> IO ()
localParity rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 200 10_000_000) rdb
    liftIO $ do
        seedHistory fx
        battery <- localBattery
        forM_ battery $ \(name, call) -> do
            onQueue <- runLocal (_fxQueueService fx) call
            onLane <- runLocal (_fxLaneService fx) call
            assertEqual ("/local " <> name) onQueue onLane
        -- and the same, all at once on the lane (concurrent reads)
        concurrentResults <- forConcurrently battery $ \(_, call) -> runLocal (_fxLaneService fx) call
        serialResults <- forM battery $ \(_, call) -> runLocal (_fxQueueService fx) call
        assertEqual "concurrent /local on the lane" serialResults concurrentResults

neverWrites :: RocksDb -> IO ()
neverWrites rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 200 10_000_000) rdb
    liftIO $ do
        seedHistory fx
        battery <- localBattery
        let conns = readLaneConnections (theLane fx)
        -- data_version on the block path's connection changes when any OTHER
        -- connection commits a change to the database
        dv0 <- connectionPragmaInt (_fxMainConn fx) "data_version"
        files0 <- fileDigests (_fxDbFile fx)
        replicateM_ 3 $ forConcurrently_ battery $ \(_, call) -> runLocal (_fxLaneService fx) call
        dv1 <- connectionPragmaInt (_fxMainConn fx) "data_version"
        files1 <- fileDigests (_fxDbFile fx)
        assertEqual "data_version of the block path's connection" dv0 dv1
        assertEqual "database and WAL file contents" files0 files1
        forM_ conns $ \c -> SQ3.totalChanges c >>= (@?= 0)
        -- the lane did run: three times the battery
        s <- readLaneStats (theLane fx)
        assertBool "the lane admitted the battery" (_gcAdmitted (_readLaneStatsCounters s) >= 3 * length battery)
        -- no transaction is left open on any lane connection
        forM_ conns $ \c -> SQ3.getAutoCommit c >>= (@?= True)

fileDigests :: FilePath -> IO [(FilePath, Maybe BS.ByteString)]
fileDigests db = forM [db, db <> "-wal"] $ \f ->
    (f,) . either (\(_ :: IOException) -> Nothing) Just <$> try (BS.readFile f)

saturation :: RocksDb -> IO ()
saturation rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 1 1 300_000) rdb
    liftIO $ do
        seedHistory fx
        let lane = theLane fx
        cmd <- buildCwCmdNoParse v ((defaultCmd chain) { _cbRPC = mkExec' "(+ 1 2)" })
        let call = LocalCall Nothing Nothing Nothing cmd
        -- hold the only reader
        holding <- newEmptyMVar
        letGo <- newEmptyMVar
        holder <- async $ readLaneWithConnection lane $ \_ -> putMVar holding () >> takeMVar letGo
        takeMVar holding
        -- the next call queues; the one after it is rejected, after a hold of
        -- Retry-After (1 s) but at most the maximum wait (300 ms)
        queued <- async $ try @_ @ReadLaneBusy $ runLocal (_fxLaneService fx) call
        waitUntil "one call queued" $ (== 1) . _readLaneStatsWaiting <$> readLaneStats lane
        (rejected, held) <- timed $ try (runLocal (_fxLaneService fx) call)
        case rejected of
            Left e -> do
                _readLaneBusyReason e @?= GateFull
                _readLaneBusyRetryAfter e @?= 1
                _readLaneBusyChain e @?= chain
            Right _ -> assertFailure "a call beyond the queue was admitted"
        assertBool ("a call beyond the queue is held before it is rejected, held " <> show held <> " s")
            (held >= 0.25 && held < 0.9)
        -- the queued call gives up after the maximum wait
        wait queued >>= \case
            Left e -> _readLaneBusyReason e @?= GateTimeout
            Right _ -> assertFailure "a queued call was served while the reader was held"
        -- the block path is not affected meanwhile
        r <- advance fx []
        Vector.length r @?= 0
        -- once the reader is free again, /local is served (at the new block,
        -- as on the Pact service worker)
        putMVar letGo ()
        wait holder >>= (@?= Right ())
        expected <- runLocal (_fxQueueService fx) call
        runLocal (_fxLaneService fx) call >>= (@?= expected)
        c <- _readLaneStatsCounters <$> readLaneStats lane
        _gcRejectedFull c @?= 1
        _gcRejectedTimeout c @?= 1

-- | Blocks are produced and validated while the lane is flooded with /local
-- calls (on the same chain), and every block validates with its payload
-- unchanged ('advance' checks that).
blocksDuringFlood :: RocksDb -> IO ()
blocksDuringFlood rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        battery <- localBattery
        stop <- newIORef False
        served <- newIORef (0 :: Int)
        busy <- newIORef (0 :: Int)
        let flooder = forever' stop $ forM_ battery $ \(_, call) ->
                try (runLocal (_fxLaneService fx) call) >>= \case
                    Left (_ :: ReadLaneBusy) -> atomicModifyIORef' busy (\n -> (n + 1, ()))
                    Right _ -> atomicModifyIORef' served (\n -> (n + 1, ()))
        withAsync (replicateConcurrently_ 6 flooder) $ \flood -> do
            forM_ [1 .. 10 :: Int] $ \i -> do
                xfer <- buildCwCmd v ((transfer (fromIntegral i)) { _cbNonce = Just ("flood-" <> sshow i) })
                rs <- advance fx [xfer]
                Vector.length rs @?= 1
            writeIORef stop True
            wait flood
        n <- readIORef served
        assertBool "the lane served /local during the blocks" (n > 0)

forever' :: IORef Bool -> IO () -> IO ()
forever' stop act = do
    s <- readIORef stop
    unless s $ act >> forever' stop act

laneOff :: RocksDb -> IO ()
laneOff rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 0 8 1_000_000) rdb
    liftIO $ do
        isNothing (_fxLane fx) @? "workers 0 opens no read lane"
        -- /local then goes through the Pact service worker, as in 3.2.1
        cmd <- buildCwCmdNoParse v ((defaultCmd chain) { _cbRPC = mkExec' "(+ 1 2)" })
        let call = LocalCall Nothing Nothing Nothing cmd
        a <- runLocal (_fxQueueService fx) call
        b <- runLocal (_fxLaneService fx) call
        a @?= b

-- | With a pause every 50 ms, an idle lane pauses (drained at once) about
-- twenty times in 1.5 s; /local keeps being served meanwhile.
lanePauses :: RocksDb -> IO ()
lanePauses rdb = runResourceT $ do
    fx <- mkFixture ((laneConfig 2 16 2_000_000) { _readLanePauseEvery = 50_000 }) rdb
    liftIO $ do
        let lane = theLane fx
        c0 <- _readLaneStatsCounters <$> readLaneStats lane
        cmd <- buildCwCmdNoParse v ((defaultCmd chain) { _cbRPC = mkExec' "(+ 1 2)" })
        let call = LocalCall Nothing Nothing Nothing cmd
        expected <- runLocal (_fxQueueService fx) call
        t0 <- getCurrentTimeIntegral
        let loop = do
                runLocal (_fxLaneService fx) call >>= (@?= expected)
                t <- getCurrentTimeIntegral
                let Micros e = timeSpanToMicros (diff t (t0 :: Time Micros))
                when (e < 1_500_000) $ threadDelay 20_000 >> loop
        loop
        c1 <- _readLaneStatsCounters <$> readLaneStats lane
        let pauses = _gcPauses c1 + _gcPausesSkipped c1 - _gcPauses c0 - _gcPausesSkipped c0
        assertBool ("the lane paused " <> show pauses <> " times in 1.5 s") (pauses >= 15)

-- -------------------------------------------------------------------------- --
-- Service API 429

-- | The real lane, the real /local handler and the real middleware: with the
-- only reader held and no queue, POST /local answers 429 with Retry-After
-- (after a hold of Retry-After, at most the maximum wait: here 200 ms).
http429FromLane :: RocksDb -> IO ()
http429FromLane rdb = runResourceT $ do
    fx <- mkFixture ((laneConfig 1 0 200_000) { _readLaneRetryAfter = 3 }) rdb
    liftIO $ do
        logger <- getTestLogger
        cmd <- buildTextCmd v ((defaultCmd chain) { _cbRPC = mkExec' "(+ 1 2)" })
        let app = readLaneBusyMiddleware (localApp logger (_fxLaneService fx))
            path = "/chainweb/0.0/" <> T.encodeUtf8 (toText (_versionName v)) <> "/chain/0/pact/api/v1/local"
            req = WaiTest.SRequest
                (WaiTest.setPath defaultRequest { requestMethod = methodPost, requestHeaders = [(hContentType, "application/json")] } path)
                (J.encode (Wire.fromPact5Command cmd))
        -- a free reader: 200
        ok <- WaiTest.runSession (WaiTest.srequest req) app
        WaiTest.simpleStatus ok @?= status200
        -- the reader held: 429, Retry-After 3, the JSON body
        holding <- newEmptyMVar
        letGo <- newEmptyMVar
        holder <- async $ readLaneWithConnection (theLane fx) $ \_ -> putMVar holding () >> takeMVar letGo
        takeMVar holding
        busy <- WaiTest.runSession (WaiTest.srequest req) app
        WaiTest.simpleStatus busy @?= status429
        lookup retryAfterHeader (WaiTest.simpleHeaders busy) @?= Just "3"
        let body = WaiTest.simpleBody busy
        body ^? A.key "error" . A._String @?= Just "rate limited"
        body ^? A.key "retryAfterSeconds" . A._Integer @?= Just 3
        isJust (body ^? A.key "reason" . A._String) @? "the 429 names its reason"
        putMVar letGo ()
        _ <- wait holder
        -- free again: 200, same answer as before
        ok2 <- WaiTest.runSession (WaiTest.srequest req) app
        WaiTest.simpleStatus ok2 @?= status200
        WaiTest.simpleBody ok2 @?= WaiTest.simpleBody ok

localApp :: Logger logger => logger -> PactExecutionService -> Application
localApp logger pes = case someChainwebVersionVal v of
    SomeChainwebVersionT (_ :: Proxy vt) -> case someChainIdVal chain of
        SomeChainIdT (_ :: Proxy ct) -> someServerApplication $
            SomeServer (Proxy @(PactLocalWithQueryApi vt ct)) (localHandler logger pes)

-- -------------------------------------------------------------------------- --
-- /local/batch

-- | /local and /local/batch with the real handlers, a batch gas budget, and
-- the 429 middleware.
batchApp :: Logger logger => logger -> PactExecutionService -> Natural -> Application
batchApp logger pes budget = readLaneBusyMiddleware $ case someChainwebVersionVal v of
    SomeChainwebVersionT (_ :: Proxy vt) -> case someChainIdVal chain of
        SomeChainIdT (_ :: Proxy ct) -> someServerApplication $
            SomeServer (Proxy @(PactLocalWithQueryApi vt ct)) (localHandler logger pes)
            <> SomeServer (Proxy @(PactLocalBatchApi vt ct)) (localBatchHandler logger pes budget)

apiPath :: BS.ByteString -> BS.ByteString
apiPath p = "/chainweb/0.0/" <> T.encodeUtf8 (toText (_versionName v)) <> "/chain/0/pact/api/v1/" <> p

postTo :: BS.ByteString -> LBS.ByteString -> WaiTest.Session WaiTest.SResponse
postTo path body = WaiTest.srequest $ WaiTest.SRequest
    (WaiTest.setPath defaultRequest
        { requestMethod = methodPost, requestHeaders = [(hContentType, "application/json")] }
        path)
    body

batchBody :: [Wire.Command Text] -> LBS.ByteString
batchBody cs = J.encode (Wire.SubmitBatch (NE.fromList cs))

-- | Commands for the batch tests: reads, a write, a Pact failure, a parse
-- error, the chain data, each with gas limit 20,000.
batchCmds :: IO [Wire.Command Text]
batchCmds = forM
    [ ("b-details", "(coin.details \"sender00\")")
    , ("b-row", "[(free.t8.get-row \"a\") (keys free.t8.tbl)]")
    , ("b-writes", "(free.t8.put-row \"a\" 100) (free.t8.get-row \"a\")")
    , ("b-enforce", "(enforce false \"no\")")
    , ("b-parse", "(+ 1")
    , ("b-chain-data", "(chain-data)")
    ] $ \(n, code) -> Wire.fromPact5Command <$> buildTextCmd v
        ((defaultCmd chain) { _cbRPC = mkExec' code, _cbNonce = Just n, _cbGasLimit = GasLimit (Gas 20_000) })

-- | What a batch carries for a command, given what /local answers for it
-- alone: the result, or, for a 400, @{"preflightValidationFailures": ...}@ with
-- the failures or the text of that 400.
expectedElement :: WaiTest.SResponse -> A.Value
expectedElement r
    | WaiTest.simpleStatus r == status200 = jsonBody r
    | Just failures <- T.stripPrefix "Metadata validation failed: " text =
        A.object [ "preflightValidationFailures" A..= jsonText failures ]
    | otherwise = A.object [ "preflightValidationFailures" A..= [text] ]
  where
    text = T.decodeUtf8 (LBS.toStrict (WaiTest.simpleBody r))
    jsonText t = fromMaybe (error "not JSON") (A.decodeStrict (T.encodeUtf8 t)) :: A.Value

jsonBody :: WaiTest.SResponse -> A.Value
jsonBody r = fromMaybe (error ("not JSON: " <> show (WaiTest.simpleBody r))) (A.decode (WaiTest.simpleBody r))

batchResults :: WaiTest.SResponse -> [A.Value]
batchResults r = maybe (error "no results") Vector.toList (jsonBody r ^? A.key "results" . A._Array)

-- | Every command of a batch is answered as /local answers it alone, with the
-- flags of the batch, in the order of the commands; a command that /local
-- answers with 400 is a result of the batch, which still answers 200; and no
-- write of the batch persists.
batchParity :: RocksDb -> IO ()
batchParity rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        logger <- getTestLogger
        cs <- batchCmds
        bad <- case cs of
            c0 : c1 : _ -> return c0 { Wire._cmdHash = Wire._cmdHash c1 }
            _ -> assertFailure "too few commands"
        rowCmd <- Wire.fromPact5Command <$> buildTextCmd v
            ((defaultCmd chain) { _cbRPC = mkExec' "(free.t8.get-row \"a\")", _cbNonce = Just "b-row-check", _cbGasLimit = GasLimit (Gas 20_000) })
        -- a payload that does not read as a command at all
        let garbage = Wire.Command "not json" [] (Wire.Hash (Pact5.unHash (Pact5.hash "not json")))
            cmds = cs <> [bad, garbage]
            app = batchApp logger (_fxLaneService fx) 20_000_000
            rowRead = WaiTest.runSession (postTo (apiPath "local") (J.encode rowCmd)) app
        rowBefore <- rowRead
        forM_ ["", "?preflight=true", "?signatureVerification=false", "?rewindDepth=1", "?preflight=true&signatureVerification=false"] $ \q -> do
            singles <- forM cmds $ \c -> WaiTest.runSession (postTo (apiPath ("local" <> q)) (J.encode c)) app
            batch <- WaiTest.runSession (postTo (apiPath ("local/batch" <> q)) (batchBody cmds)) app
            assertEqual ("status of the batch " <> show q) status200 (WaiTest.simpleStatus batch)
            assertEqual ("results of the batch " <> show q) (expectedElement <$> singles) (batchResults batch)
        -- what /local answers with 400 is a result of the batch, which answers 200
        forM_ [bad, garbage] $ \c -> do
            alone <- WaiTest.runSession (postTo (apiPath "local") (J.encode c)) app
            WaiTest.simpleStatus alone @?= status400
            batch <- WaiTest.runSession (postTo (apiPath "local/batch") (batchBody [c])) app
            WaiTest.simpleStatus batch @?= status200
            batchResults batch @?= [expectedElement alone]
            all (isJust . (^? A.key "preflightValidationFailures")) (batchResults batch)
                @? "the failure is carried as preflightValidationFailures"
        -- the batch wrote nothing: the row it wrote reads the same as before
        rowAfter <- rowRead
        WaiTest.simpleStatus rowAfter @?= status200
        WaiTest.simpleBody rowAfter @?= WaiTest.simpleBody rowBefore

-- | A batch must be @{"cmds": [...]}@ with at least one command.
batchFailures :: RocksDb -> IO ()
batchFailures rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        logger <- getTestLogger
        let cmd n code g = Wire.fromPact5Command <$> buildTextCmd v
                ((defaultCmd chain) { _cbRPC = mkExec' code, _cbNonce = Just n, _cbGasLimit = GasLimit (Gas g) })
            app = batchApp logger (_fxLaneService fx) 20_000_000
        before <- cmd "f-before" "(+ 1 2)" 1_000
        outOfGas <- cmd "f-gas" "(fold (+) 0 (enumerate 0 1000000))" 1_000
        noParse <- cmd "f-parse" "(+ 1" 1_000
        after' <- cmd "f-after" "(+ 3 4)" 1_000
        let unreadable = Wire.Command "not json" [] (Wire.Hash (Pact5.unHash (Pact5.hash "not json")))
            cmds = [before, outOfGas, noParse, unreadable, after']
        singles <- forM cmds $ \c -> WaiTest.runSession (postTo (apiPath "local") (J.encode c)) app
        batch <- WaiTest.runSession (postTo (apiPath "local/batch") (batchBody cmds)) app
        WaiTest.simpleStatus batch @?= status200
        let rs = batchResults batch
            status r = r ^? A.key "result" . A.key "status" . A._String
        rs @?= (expectedElement <$> singles)
        map status rs @?= [Just "success", Just "failure", Just "failure", Nothing, Just "success"]
        -- out of gas: charged its whole gas limit, as on chain
        (rs !! 1) ^? A.key "gas" . A._Integer @?= Just 1_000
        isJust ((rs !! 3) ^? A.key "preflightValidationFailures") @? "the unreadable command is a failure result"

batchMalformed :: RocksDb -> IO ()
batchMalformed rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        logger <- getTestLogger
        let app = batchApp logger (_fxLaneService fx) 20_000_000
        forM_ ["{\"cmds\":[]}", "[]", "{\"cmds\":\"x\"}", "{}", "not json"] $ \body -> do
            r <- WaiTest.runSession (postTo (apiPath "local/batch") body) app
            assertEqual ("status for " <> show body) status400 (WaiTest.simpleStatus r)

-- | The gas limits of the commands of a batch add up to at most the budget:
-- exactly the budget is answered; one command more is answered with 413, which
-- names the sum and the budget, and none of its commands runs.
batchGasBudget :: RocksDb -> IO ()
batchGasBudget rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        logger <- getTestLogger
        cs <- forM [1 .. 4 :: Int] $ \i -> Wire.fromPact5Command <$> buildTextCmd v
            ((defaultCmd chain) { _cbRPC = mkExec' "(+ 1 2)", _cbNonce = Just ("gas-" <> sshow i), _cbGasLimit = GasLimit (Gas 1_000) })
        let app = batchApp logger (_fxLaneService fx) 3_000
            admitted = _gcAdmitted . _readLaneStatsCounters <$> readLaneStats (theLane fx)
        ok <- WaiTest.runSession (postTo (apiPath "local/batch") (batchBody (take 3 cs))) app
        WaiTest.simpleStatus ok @?= status200
        length (batchResults ok) @?= 3
        before <- admitted
        overBudget <- WaiTest.runSession (postTo (apiPath "local/batch") (batchBody cs)) app
        WaiTest.simpleStatus overBudget @?= status413
        lookup hContentType (WaiTest.simpleHeaders overBudget) @?= Just "application/json;charset=utf-8"
        let body = jsonBody overBudget
        body ^? A.key "error" . A._String @?= Just "batch gas budget exceeded"
        body ^? A.key "summedGasLimit" . A._Integer @?= Just 4_000
        body ^? A.key "maxBatchGasLimit" . A._Integer @?= Just 3_000
        admitted >>= (@?= before)

-- | A command with no signers whose meta carries the given gas limit and gas
-- price, as JSON text, with the hash of its payload.
rawGasCmd :: Text -> Text -> Text -> Wire.Command Text
rawGasCmd nonce gasLimit gasPrice =
    Wire.Command payload [] (Wire.Hash (Pact5.unHash (Pact5.hash (T.encodeUtf8 payload))))
  where
    payload = T.concat
        [ "{\"networkId\":\"", toText (_versionName v), "\""
        , ",\"payload\":{\"exec\":{\"data\":{},\"code\":\"1\"}}"
        , ",\"signers\":[]"
        , ",\"meta\":{\"chainId\":\"", chainIdToText chain, "\",\"sender\":\"sender00\""
        , ",\"gasLimit\":", gasLimit, ",\"gasPrice\":", gasPrice
        , ",\"ttl\":600,\"creationTime\":0}"
        , ",\"nonce\":\"", nonce, "\"}"
        ]

-- | A negative gas limit or gas price is refused by /local, as Chainweb 3.2.1
-- refused it, with the same text, in every form Pact 5 reads; in a batch it is
-- the command's result. Zero is not negative.
negativeGas :: RocksDb -> IO ()
negativeGas rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        logger <- getTestLogger
        let app = batchApp logger (_fxLaneService fx) 20_000_000
            refusedLimit = "Validation failed: Error in $.meta.gasLimit: value must be greater than 0"
            refusedPrice = "Validation failed: Error in $.meta.gasPrice: value must be greater than 0"
            refused =
                [ ("gas limit -1", rawGasCmd "n1" "-1" "0.00000001", refusedLimit)
                , ("gas price -1", rawGasCmd "n2" "1000" "-1", refusedPrice)
                , ("both negative", rawGasCmd "n3" "-1" "-1", refusedLimit)
                , ("gas limit as string", rawGasCmd "n4" "\"-5\"" "0.00000001", refusedLimit)
                , ("gas limit as int object", rawGasCmd "n5" "{\"int\":-3}" "0.00000001", refusedLimit)
                , ("gas price as string", rawGasCmd "n6" "1000" "\"-0.5\"", refusedPrice)
                , ("tiny negative gas price", rawGasCmd "n7" "1000" "-0.000000000001", refusedPrice)
                ]
        forM_ refused $ \(name, c, expected) -> forM_ ["", "?preflight=true", "?signatureVerification=false"] $ \q -> do
            r <- WaiTest.runSession (postTo (apiPath ("local" <> q)) (J.encode c)) app
            assertEqual (name <> " " <> show q <> ": status") status400 (WaiTest.simpleStatus r)
            assertEqual (name <> " " <> show q <> ": text") expected (T.decodeUtf8 (LBS.toStrict (WaiTest.simpleBody r)))
            b <- WaiTest.runSession (postTo (apiPath ("local/batch" <> q)) (batchBody [c])) app
            assertEqual (name <> " " <> show q <> ": batch status") status200 (WaiTest.simpleStatus b)
            assertEqual (name <> " " <> show q <> ": batch result")
                [A.object [ "preflightValidationFailures" A..= [expected] ]] (batchResults b)
        forM_ [rawGasCmd "z1" "0" "0.00000001", rawGasCmd "z2" "1000" "0"] $ \c -> do
            r <- WaiTest.runSession (postTo (apiPath "local") (J.encode c)) app
            let body = T.decodeUtf8 (LBS.toStrict (WaiTest.simpleBody r))
            assertBool ("zero is not refused as negative: " <> T.unpack body)
                (not ("value must be greater than 0" `T.isInfixOf` body))

-- | A read that runs for about a second on the box (and uses under 1,000,000
-- gas).
slowRead :: Text -> IO Pact5.UnparsedTransaction
slowRead n = buildCwCmdNoParse v ((defaultCmd chain)
    { _cbRPC = mkExec' "(fold (+) 0 (enumerate 0 4000000))"
    , _cbNonce = Just n
    , _cbGasLimit = GasLimit (Gas 2_000_000)
    })

-- | Another read that runs for a while: it turns a big number into a string.
bigNumberRead :: Text -> IO Pact5.UnparsedTransaction
bigNumberRead n = buildCwCmdNoParse v ((defaultCmd chain)
    { _cbRPC = mkExec' "(length (int-to-str 10 (^ 7 300000)))"
    , _cbNonce = Just n
    , _cbGasLimit = GasLimit (Gas 200_000)
    })

timedOutAnswer :: Text
timedOutAnswer = "\"Transaction timed out\""

-- | With readLane.maxRunTime 300 ms, a read that would run about a second is
-- stopped at the limit and answered "Transaction timed out", as with
-- --enable-local-timeout; the lane counts it; the only reader is free again at
-- once and serves the next call as the Pact service worker does; and no
-- transaction is left open on it.
runLimitCut :: RocksDb -> IO ()
runLimitCut rdb = runResourceT $ do
    fx <- mkFixture ((laneConfig 1 4 5_000_000) { _readLaneMaxRunTime = 300_000 }) rdb
    liftIO $ do
        slow <- slowRead "slow-cut"
        (r, t) <- timed $ runLocal (_fxLaneService fx) (LocalCall Nothing Nothing Nothing slow)
        r @?= timedOutAnswer
        assertBool ("stopped at the limit, after " <> show t <> " s") (t >= 0.29 && t < 0.9)
        s <- readLaneStats (theLane fx)
        _readLaneStatsStopped s @?= 1
        _readLaneStatsBusy s @?= 0
        forM_ (readLaneConnections (theLane fx)) $ \c -> SQ3.getAutoCommit c >>= (@?= True)
        quick <- buildCwCmdNoParse v ((defaultCmd chain) { _cbRPC = mkExec' "(+ 1 2)", _cbNonce = Just "after-cut" })
        expected <- runLocal (_fxQueueService fx) (LocalCall Nothing Nothing Nothing quick)
        (r2, t2) <- timed $ runLocal (_fxLaneService fx) (LocalCall Nothing Nothing Nothing quick)
        r2 @?= expected
        assertBool ("the next call is served at once, after " <> show t2 <> " s") (t2 < 0.25)
        -- the limit applies to the lane only: the Pact service worker runs the
        -- same read to its end
        full <- runLocal (_fxQueueService fx) (LocalCall Nothing Nothing Nothing slow)
        assertBool "the worker runs it to its end" (full /= timedOutAnswer)

-- | The WAL frames the checkpoint has copied, and the frames in the WAL, as a
-- passive checkpoint on the block path's connection reports them.
walCheckpoint :: SQLiteEnv -> IO (Int64, Int64)
walCheckpoint c = SQL.qry_ c "PRAGMA wal_checkpoint(PASSIVE)" [SQL.RInt, SQL.RInt, SQL.RInt] >>= \case
    [[_, SQL.SInt walFrames, SQL.SInt copied]] -> return (copied, walFrames)
    other -> assertFailure ("unexpected checkpoint result: " <> show other)

-- | While a long read runs, the blocks committed meanwhile cannot be
-- checkpointed (its snapshot pins them in the WAL); once the read is stopped
-- at the run limit, a checkpoint copies every frame, so the WAL can start over.
runLimitWal :: RocksDb -> IO ()
runLimitWal rdb = runResourceT $ do
    fx <- mkFixture ((laneConfig 1 4 5_000_000) { _readLaneMaxRunTime = 2_000_000 }) rdb
    liftIO $ do
        seedHistory fx
        slow <- bigNumberRead "slow-wal"
        reading <- async $ runLocal (_fxLaneService fx) (LocalCall Nothing Nothing Nothing slow)
        waitUntil "the read runs" $ (== 1) . _readLaneStatsBusy <$> readLaneStats (theLane fx)
        threadDelay 50_000
        forM_ [1 .. 2 :: Int] $ \i -> do
            xfer <- buildCwCmd v ((transfer (fromIntegral i)) { _cbNonce = Just ("wal-pin-" <> sshow i) })
            void $ advance fx [xfer]
        (copiedPinned, framesPinned) <- walCheckpoint (_fxMainConn fx)
        stillRunning <- (== 1) . _readLaneStatsBusy <$> readLaneStats (theLane fx)
        assertBool "the read still runs at the checkpoint" stillRunning
        assertBool ("while the read runs, frames stay in the WAL: " <> show (copiedPinned, framesPinned))
            (copiedPinned < framesPinned)
        wait reading >>= (@?= timedOutAnswer)
        (copied, frames) <- walCheckpoint (_fxMainConn fx)
        assertEqual "once the read is stopped, the checkpoint copies every frame" frames copied

-- | A read that turns a big number into a string is stopped at the run limit,
-- well before its end, and its reader is free again.
runLimitBigNumber :: RocksDb -> IO ()
runLimitBigNumber rdb = runResourceT $ do
    fx <- mkFixture ((laneConfig 1 4 5_000_000) { _readLaneMaxRunTime = 500_000 }) rdb
    liftIO $ do
        slow <- bigNumberRead "big-number"
        (r, t) <- timed $ runLocal (_fxLaneService fx) (LocalCall Nothing Nothing Nothing slow)
        r @?= timedOutAnswer
        assertBool ("stopped at the limit, after " <> show t <> " s") (t >= 0.49 && t < 1.5)
        s <- readLaneStats (theLane fx)
        _readLaneStatsStopped s @?= 1
        _readLaneStatsBusy s @?= 0
        forM_ (readLaneConnections (theLane fx)) $ \c -> SQ3.getAutoCommit c >>= (@?= True)

-- | With the lane's defaults, as they ship, there is no run limit and no gas
-- cap: a /local with gas limit 100,000,000 that uses more than 2,000,000 gas
-- runs to completion on the lane, and its reader is free afterwards. The read
-- adds up small lists of small numbers, over and over: harmless, only long
-- (about 3 s on the box). CHAINWEB_READLANE_BIGREAD_LISTS sets how many lists
-- of 1,000 numbers it adds up, to make it longer (it prints its gas and run
-- time then).
bigGasRead :: RocksDb -> IO ()
bigGasRead rdb = runResourceT $ do
    lists <- liftIO $ lookupEnv "CHAINWEB_READLANE_BIGREAD_LISTS"
    let n = maybe 10000 read lists :: Int
    budget <- liftIO $ newReadBudget defaultReadLaneConfig
    fx <- mkFixtureWith budget defaultReadLaneConfig rdb
    liftIO $ do
        logger <- getTestLogger
        cmd <- Wire.fromPact5Command <$> buildTextCmd v ((defaultCmd chain)
            { _cbRPC = mkExec' $ "(fold (+) 0 (map (lambda (i) (fold (+) 0 (enumerate 1 1000))) (enumerate 1 " <> sshow n <> ")))"
            , _cbNonce = Just "big-gas-read"
            , _cbGasLimit = GasLimit (Gas 100_000_000)
            })
        let app = batchApp logger (_fxLaneService fx) 20_000_000
        (r, t) <- timed $ WaiTest.runSession (postTo (apiPath "local") (J.encode cmd)) app
        let body = jsonBody r
            gasUsed = body ^? A.key "gas" . A._Integer
            answer = body ^? A.key "result" . A.key "data" . A.key "int" . A._Integer
        when (isJust lists) $ Text.putStrLn $ T.pack $ printf
            "\nbig read: %d lists, gas %s of 100,000,000, %.1f s, status %s" n (show gasUsed) t (show (WaiTest.simpleStatus r))
        WaiTest.simpleStatus r @?= status200
        assertEqual "it ran to completion" (Just "success") (body ^? A.key "result" . A.key "status" . A._String)
        assertEqual "its result" (Just (fromIntegral n * 500500)) answer
        assertBool ("it used more than 2,000,000 gas, and less than its limit: " <> show gasUsed)
            (maybe False (\g -> g > 2_000_000 && g < 100_000_000) gasUsed)
        st <- readLaneStats (theLane fx)
        _readLaneStatsStopped st @?= 0
        _readLaneStatsBusy st @?= 0

-- -------------------------------------------------------------------------- --
-- /local at a height, and one block per batch

-- | A read of the row "a" of 'seedHistory' and of the block height that Pact
-- runs the command at (the height of the block read at, plus one).
rowAndHeight :: Text -> IO (Wire.Command Text)
rowAndHeight n = Wire.fromPact5Command <$> buildTextCmd v ((defaultCmd chain)
    { _cbRPC = mkExec' "[(free.t8.get-row \"a\") (at 'block-height (chain-data))]"
    , _cbNonce = Just n
    , _cbGasLimit = GasLimit (Gas 20_000)
    })

-- | The row "a" and the block height of a 'rowAndHeight' result (of /local or
-- of a command of a batch).
rowHeight :: A.Value -> Maybe (Integer, Integer)
rowHeight r = case r ^? A.key "result" . A.key "data" . A._Array of
    Just xs | a : h : _ <- Vector.toList xs -> (,) <$> intOf a <*> intOf h
    _ -> Nothing
  where
    intOf (A.Number n) = Just (round n)
    intOf o = o ^? A.key "int" >>= intOf

-- | The height of the chain's latest block.
tipHeight :: Fixture -> IO BlockHeight
tipHeight fx = view blockHeight <$> getParentTestBlockDb (_fxBlockDb fx) chain

heightQuery :: String -> BS.ByteString
heightQuery = T.encodeUtf8 . T.pack

-- | @?height=H@ reads what @?rewindDepth=@ reads at the depth of H: the state
-- after the block at H, in which the command runs as in the block after it;
-- with preflight too. The latest block's height reads what no parameter
-- reads, and the height wins over the depth. On the read lane and on the
-- Pact service worker alike.
heightRead :: RocksDb -> IO ()
heightRead rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        logger <- getTestLogger
        tip <- tipHeight fx
        cmd <- rowAndHeight "g-row"
        forM_ [("lane", _fxLaneService fx), ("worker", _fxQueueService fx)] $ \(path, pes) -> do
            let app = batchApp logger pes 20_000_000
                askAt q = WaiTest.runSession (postTo (apiPath ("local" <> heightQuery q)) (J.encode cmd)) app
            -- the row "a" is 4 at the latest block, and 3, 2, 1 at the blocks before
            forM_ [0 .. 3 :: Int] $ \d -> do
                let h = tip - fromIntegral d
                atDepth <- askAt ("?rewindDepth=" <> show d)
                atHeight <- askAt ("?height=" <> show h)
                WaiTest.simpleStatus atHeight @?= status200
                assertEqual (path <> ": height " <> show h <> " reads what depth " <> show d <> " reads")
                    (WaiTest.simpleBody atDepth) (WaiTest.simpleBody atHeight)
                assertEqual (path <> ": the row and the block height at height " <> show h)
                    (Just (4 - fromIntegral d, fromIntegral h + 1)) (rowHeight (jsonBody atHeight))
            plain <- askAt ""
            atTip <- askAt ("?height=" <> show tip)
            assertEqual (path <> ": the latest block's height reads what no parameter reads")
                (WaiTest.simpleBody plain) (WaiTest.simpleBody atTip)
            heightAndDepth <- askAt ("?rewindDepth=2&height=" <> show tip)
            assertEqual (path <> ": the height wins over the depth") (WaiTest.simpleBody plain) (WaiTest.simpleBody heightAndDepth)
            pfDepth <- askAt "?preflight=true&rewindDepth=1"
            pfHeight <- askAt ("?preflight=true&height=" <> show (tip - 1))
            assertEqual (path <> ": with preflight") (WaiTest.simpleBody pfDepth) (WaiTest.simpleBody pfHeight)

-- | A height above the latest block is answered with 400, and that text; in a
-- batch, each command gets that answer as its result. A height that is not a
-- number is answered with 400 too.
heightOutOfRange :: RocksDb -> IO ()
heightOutOfRange rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        logger <- getTestLogger
        tip <- tipHeight fx
        cmds <- forM ["g-above-1", "g-above-2"] rowAndHeight
        firstCmd <- rowAndHeight "g-above-1"
        forM_ [("lane", _fxLaneService fx), ("worker", _fxQueueService fx)] $ \(path, pes) -> do
            let app = batchApp logger pes 20_000_000
                above = heightQuery ("?height=" <> show (tip + 1))
            singles <- forM cmds $ \c -> WaiTest.runSession (postTo (apiPath ("local" <> above)) (J.encode c)) app
            forM_ singles $ \r -> do
                assertEqual (path <> ": status") status400 (WaiTest.simpleStatus r)
                assertEqual (path <> ": text")
                    ("Metadata validation failed: [\"this chain has no block at height " <> sshow (tip + 1)
                        <> " yet: its latest block is at height " <> sshow tip <> "\"]")
                    (WaiTest.simpleBody r)
            batch <- WaiTest.runSession (postTo (apiPath ("local/batch" <> above)) (batchBody cmds)) app
            WaiTest.simpleStatus batch @?= status200
            assertEqual (path <> ": in a batch") (expectedElement <$> singles) (batchResults batch)
            forM_ ["?height=x", "?height=-1", "?height="] $ \q -> do
                r <- WaiTest.runSession (postTo (apiPath ("local" <> q)) (J.encode firstCmd)) app
                assertEqual (path <> ": " <> show q) status400 (WaiTest.simpleStatus r)

-- | A batch whose first command runs for a while, during which the chain grows
-- by two blocks that change the row "a": every command of the batch reads at
-- the block that was the latest when the batch began, while /local after it
-- reads at the new latest block.
batchOneBlock :: RocksDb -> IO ()
batchOneBlock rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        logger <- getTestLogger
        tip <- tipHeight fx
        slow <- Wire.fromPact5Command <$> buildTextCmd v ((defaultCmd chain)
            { _cbRPC = mkExec' "[(free.t8.get-row \"a\") (at 'block-height (chain-data)) (fold (+) 0 (enumerate 0 4000000))]"
            , _cbNonce = Just "g-slow"
            , _cbGasLimit = GasLimit (Gas 2_000_000)
            })
        quick <- forM ["g-quick-1", "g-quick-2", "g-quick-3"] rowAndHeight
        quickAgain <- rowAndHeight "g-quick-1"
        let app = batchApp logger (_fxLaneService fx) 20_000_000
        running <- async $ WaiTest.runSession (postTo (apiPath "local/batch") (batchBody (slow : quick))) app
        waitUntil "the first command of the batch runs" $ (== 1) . _readLaneStatsBusy <$> readLaneStats (theLane fx)
        threadDelay 200_000
        forM_ [50, 51 :: Int] $ \val -> do
            put <- buildCwCmd v (defaultCmd chain)
                { _cbRPC = mkExec' ("(free.t8.put-row \"a\" " <> sshow val <> ")")
                , _cbNonce = Just ("g-put-" <> sshow val)
                , _cbGasLimit = GasLimit (Gas 10_000)
                }
            void $ advance fx [put]
        grown <- tipHeight fx
        grown @?= tip + 2
        -- the first command still runs: the others run after the two blocks
        pending <- poll running
        assertBool "the batch still runs after the two blocks" (isNothing pending)
        batch <- wait running
        WaiTest.simpleStatus batch @?= status200
        assertEqual "every command of the batch read at the block that was the latest when it began"
            (replicate 4 (Just (4, fromIntegral tip + 1))) (rowHeight <$> batchResults batch)
        latestRead <- WaiTest.runSession (postTo (apiPath "local") (J.encode quickAgain)) app
        assertEqual "/local after the batch reads at the new latest block"
            (Just (51, fromIntegral tip + 3)) (rowHeight (jsonBody latestRead))

-- | Calls that share an anchor read at the block that the first of them read
-- at, also after the chain has grown by two blocks; a call without the anchor
-- reads at the new latest block. On the read lane and on the Pact service
-- worker. (No timing involved: the blocks come between the calls.)
anchorHolds :: RocksDb -> IO ()
anchorHolds rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        cmd <- buildCwCmdNoParse v ((defaultCmd chain)
            { _cbRPC = mkExec' "[(free.t8.get-row \"a\") (at 'block-height (chain-data))]"
            , _cbNonce = Just "g-anchor"
            , _cbGasLimit = GasLimit (Gas 20_000)
            })
        forM_ (zip [100, 200 :: Int] [("lane", _fxLaneService fx), ("worker", _fxQueueService fx)]) $ \(val, (via, pes)) -> do
            let readWith anchor = do
                    r <- _pactLocal pes Nothing Nothing (LocalReadAt Nothing Nothing anchor) cmd
                    return $ rowHeight $ fromMaybe (error "not JSON") $ A.decode (J.encode r)
            tip <- tipHeight fx
            atLatest <- readWith Nothing
            anchor <- newLocalAnchor
            firstRead <- readWith (Just anchor)
            assertEqual (via <> ": the first call reads at the latest block") atLatest firstRead
            held <- fmap (view blockHeight . _parentHeader) <$> localAnchorBlock anchor
            assertEqual (via <> ": the anchor holds the latest block") (Just tip) held
            forM_ [val, val + 1] $ \x -> do
                put <- buildCwCmd v (defaultCmd chain)
                    { _cbRPC = mkExec' ("(free.t8.put-row \"a\" " <> sshow x <> ")")
                    , _cbNonce = Just ("g-anchor-put-" <> sshow x)
                    , _cbGasLimit = GasLimit (Gas 10_000)
                    }
                void $ advance fx [put]
            later <- readWith (Just anchor)
            assertEqual (via <> ": a later call with the anchor reads at the same block") firstRead later
            unanchored <- readWith Nothing
            assertEqual (via <> ": a call without it reads at the new latest block")
                (Just (fromIntegral val + 1, fromIntegral tip + 3)) unanchored

-- | A batch at @?height=@ reads every command at the block of that height, and
-- the height wins over the depth; without a height, at the depth.
batchAtHeight :: RocksDb -> IO ()
batchAtHeight rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        seedHistory fx
        logger <- getTestLogger
        tip <- tipHeight fx
        cmds <- forM ["g-at-1", "g-at-2", "g-at-3"] rowAndHeight
        let app = batchApp logger (_fxLaneService fx) 20_000_000
            batchAt q = WaiTest.runSession (postTo (apiPath ("local/batch" <> heightQuery q)) (batchBody cmds)) app
        atHeight <- batchAt ("?height=" <> show (tip - 2))
        assertEqual "at the height" (replicate 3 (Just (2, fromIntegral tip - 1))) (rowHeight <$> batchResults atHeight)
        heightAndDepth <- batchAt ("?rewindDepth=1&height=" <> show (tip - 2))
        assertEqual "the height wins over the depth" (batchResults atHeight) (batchResults heightAndDepth)
        atDepth <- batchAt "?rewindDepth=1"
        assertEqual "at the depth" (replicate 3 (Just (3, fromIntegral tip))) (rowHeight <$> batchResults atDepth)

-- | A block that the block header database has but that Pact has not run:
-- not on the chain that Pact reads.
mineUnvalidated :: Fixture -> IO BlockHeader
mineUnvalidated Fixture{..} = do
    ph <- getParentTestBlockDb _fxBlockDb chain
    creationTime <- getCurrentTimeIntegral
    mempoolClear _fxMempool
    bip <- throwIfNotPact5 =<< throwIfNoHistory =<<
        newBlock noMiner NewBlockFill (ParentHeader ph) _fxQueue
    added <- addTestBlockDb _fxBlockDb (succ $ view blockHeight ph) (Nonce 0) (\_ _ -> creationTime) chain (finalizeBlock bip)
    unless added $ assertFailure "failed to mine block"
    getParentTestBlockDb _fxBlockDb chain

-- | A later command of a batch reads at the block that the batch's first
-- command read at; if that block is no longer on the chain, it fails, and does
-- not read at another block. On the read lane and on the Pact service worker.
anchorGone :: RocksDb -> IO ()
anchorGone rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 2 16 2_000_000) rdb
    liftIO $ do
        stray <- mineUnvalidated fx
        cmd <- buildCwCmdNoParse v ((defaultCmd chain)
            { _cbRPC = mkExec' "(at 'block-height (chain-data))", _cbNonce = Just "g-gone", _cbGasLimit = GasLimit (Gas 20_000) })
        forM_ [("lane", _fxLaneService fx), ("worker", _fxQueueService fx)] $ \(path, pes) -> do
            anchor <- newLocalAnchor
            setLocalAnchorBlock anchor (ParentHeader stray)
            r <- _pactLocal pes Nothing Nothing (LocalReadAt Nothing Nothing (Just anchor)) cmd
            assertEqual path
                (Just (pure ("the block that this batch reads at, at height " <> sshow (view blockHeight stray)
                    <> ", is no longer on the chain; run the batch again")))
                (r ^? _MetadataValidationFailure)

-- | With the only reader held and no queue, a batch is answered with 429 and
-- Retry-After; once the reader is free, with 200.
batch429 :: RocksDb -> IO ()
batch429 rdb = runResourceT $ do
    fx <- mkFixture (laneConfig 1 0 200_000) rdb
    liftIO $ do
        logger <- getTestLogger
        cs <- batchCmds
        let app = batchApp logger (_fxLaneService fx) 20_000_000
        holding <- newEmptyMVar
        letGo <- newEmptyMVar
        holder <- async $ readLaneWithConnection (theLane fx) $ \_ -> putMVar holding () >> takeMVar letGo
        takeMVar holding
        busy <- WaiTest.runSession (postTo (apiPath "local/batch") (batchBody cs)) app
        WaiTest.simpleStatus busy @?= status429
        lookup retryAfterHeader (WaiTest.simpleHeaders busy) @?= Just "1"
        putMVar letGo ()
        _ <- wait holder
        ok <- WaiTest.runSession (postTo (apiPath "local/batch") (batchBody cs)) app
        WaiTest.simpleStatus ok @?= status200
        length (batchResults ok) @?= length cs

readThrottle :: IO ()
readThrottle = do
    mkServiceReadThrottle 0 >>= \t -> isNothing t @? "rate 0: no throttle"
    Just t <- mkServiceReadThrottle 1
    let app = serviceReadThrottleMiddleware (Just t) $ \_ respond -> respond (responseLBS status200 [] "ok")
        get p = WaiTest.request (WaiTest.setPath defaultRequest p)
        post p = WaiTest.request (WaiTest.setPath defaultRequest { requestMethod = methodPost } p)
        local' = post "/chainweb/0.0/stoa/chain/0/pact/api/v1/local"
    flip WaiTest.runSession app $ do
        -- a burst of 4 (4 * rate) passes
        replicateM_ 4 $ local' >>= WaiTest.assertStatus 200
        -- then 429 with Retry-After
        r <- local'
        WaiTest.assertStatus 429 r
        WaiTest.assertHeader retryAfterHeader "1" r
        WaiTest.assertHeader "Access-Control-Allow-Origin" "*" r
        -- other read paths share the bucket
        get "/chainweb/0.0/stoa/cut" >>= WaiTest.assertStatus 429
        -- not throttled: /send, mining, /info, /health-check
        replicateM_ 10 $ post "/chainweb/0.0/stoa/chain/0/pact/api/v1/send" >>= WaiTest.assertStatus 200
        replicateM_ 10 $ get "/chainweb/0.0/stoa/mining/work" >>= WaiTest.assertStatus 200
        replicateM_ 10 $ get "/info" >>= WaiTest.assertStatus 200
        replicateM_ 10 $ get "/health-check" >>= WaiTest.assertStatus 200

readPaths :: IO ()
readPaths = do
    let cls m p = isServiceReadRequest (WaiTest.setPath defaultRequest { requestMethod = m } p)
    cls methodPost "/chainweb/0.0/stoa/chain/3/pact/api/v1/local" @?= True
    cls methodPost "/chainweb/0.0/stoa/chain/3/pact/api/v1/poll" @?= True
    cls methodPost "/chainweb/0.0/stoa/chain/3/pact/api/v1/listen" @?= True
    cls methodPost "/chainweb/0.0/stoa/chain/3/pact/spv" @?= True
    cls methodGet "/chainweb/0.0/stoa/cut" @?= True
    cls methodGet "/chainweb/0.0/stoa/chain/3/header" @?= True
    cls methodPost "/chainweb/0.0/stoa/chain/3/pact/api/v1/send" @?= False
    cls methodGet "/chainweb/0.0/stoa/mining/work" @?= False
    cls methodPost "/chainweb/0.0/stoa/mining/solved" @?= False
    cls methodGet "/info" @?= False
    cls methodGet "/health-check" @?= False
    cls methodPut "/chainweb/0.0/stoa/cut" @?= False

configTests :: IO ()
configTests = do
    let c = defaultChainwebConfiguration v
    _configReadLane c @?= defaultReadLaneConfig
    _readLaneWorkers defaultReadLaneConfig @?= 2
    _serviceApiReadRateLimit (_configServiceApi c) @?= 0
    _readLaneWorkers disabledReadLaneConfig @?= 0
    _pactReadLane testPactServiceConfig @?= disabledReadLaneConfig
    -- JSON: every field round-trips; an absent field keeps its default
    _readLanePauseEvery defaultReadLaneConfig @?= 250_000
    _readLaneBatchGasLimit defaultReadLaneConfig @?= 20_000_000
    _readLaneMaxRunTime defaultReadLaneConfig @?= defaultReadLaneMaxRunTime
    -- no run limit unless an operator sets one
    defaultReadLaneMaxRunTime @?= 0
    _readLaneNodeReaders defaultReadLaneConfig @?= 8
    let rlc = defaultReadLaneConfig
            { _readLaneWorkers = 5
            , _readLaneQueueDepth = 7
            , _readLaneMaxWait = 123_456
            , _readLaneRetryAfter = 4
            , _readLanePauseEvery = 77_000
            , _readLaneBatchGasLimit = 1_234_567
            , _readLaneMaxRunTime = 4_321
            , _readLaneNodeReaders = 3
            }
        update :: A.Value -> Maybe ReadLaneConfig
        update j = AT.parseMaybe A.parseJSON j <*> pure defaultReadLaneConfig
    update (A.toJSON rlc) @?= Just rlc
    update (A.object ["workers" A..= (0 :: Int)]) @?= Just disabledReadLaneConfig
    -- the node configuration carries both settings
    let j = A.toJSON c
    j ^? A.key "readLane" . A.key "workers" . A._Integer @?= Just 2
    j ^? A.key "serviceApi" . A.key "readRateLimit" . A._Number @?= Just 0

-- -------------------------------------------------------------------------- --
-- Load test

-- | How much memory /poll's decoding of one stored output takes: a command
-- result whose data is a list of numbers, CHAINWEB_POLL_OUTPUT_MB megabytes of it, decoded
-- as /poll decodes a stored output. Prints the output size, the run time, the
-- bytes allocated and the peak of live memory, before and after. Run the test
-- binary with +RTS -T.
pollOutputMemory :: IO ()
pollOutputMemory = lookupEnv "CHAINWEB_POLL_OUTPUT_MB" >>= \case
    Nothing -> return ()
    Just mb -> do
        let n = read mb * 1_000_000 :: Int
            output = BS.concat
                [ "{\"gas\":1,\"result\":{\"status\":\"success\",\"data\":["
                , BS.concat (replicate (n `div` 2) "1,")
                , "1]},\"reqKey\":\"_nqGjKl6NpBbLrHVQDvqhGU1pL7mdz7Ec-rfTe3VW-k\",\"logs\":null,\"metaData\":null,\"continuation\":null,\"txId\":1,\"events\":[]}"
                ]
        _ <- evaluate (BS.length output)
        performGC
        rss0 <- procStatus "VmRSS:"
        s0 <- getRTSStats
        (r, t) <- timed $ case eitherDecodeStrict' output :: Either String (Pact5.CommandResult Pact5.Hash PactErrors.PactOnChainError) of
            Left e -> assertFailure e >> return 0
            Right cr -> evaluate (T.length (T.pack (show (Pact5._crGas cr))))
        s1 <- getRTSStats
        hwm1 <- procStatus "VmHWM:"
        _ <- evaluate r
        let mib x = fromIntegral x / 1048576 :: Double
        Text.putStrLn $ T.pack $ printf
            "\npoll output decode: output %.1f MiB, %.2f s, allocated %.1f MiB; resident %.1f MiB before, peak %.1f MiB during (%.1f bytes of memory per output byte)"
            (mib (BS.length output)) t (mib (allocated_bytes s1 - allocated_bytes s0))
            (mib rss0) (mib hwm1)
            (fromIntegral (hwm1 - rss0) / fromIntegral (BS.length output) :: Double)
  where
    -- a value of /proc/self/status, in bytes
    procStatus key = do
        st <- readFile "/proc/self/status"
        case [ read (head (words rest)) | l <- lines st, Just rest <- [T.unpack <$> T.stripPrefix key (T.pack l)] ] of
            kb : _ -> return (kb * 1024 :: Integer)
            [] -> return 0

loadTest :: RocksDb -> IO ()
loadTest rdb = lookupEnv "CHAINWEB_READLANE_LOAD" >>= \case
    Nothing -> return ()
    Just _ -> do
        let env :: String -> Int -> IO Int
            env name d = maybe d read <$> lookupEnv ("CHAINWEB_READLANE_LOAD_" <> name)
        caps <- env "CAPS" 8
        blocks <- env "BLOCKS" 100
        flooders <- env "FLOODERS" 8
        heavyN <- env "HEAVY" 4000
        rate <- env "RATE" 200
        rounds <- env "ROUNDS" 3
        -- reader counts of the lane runs, e.g. CHAINWEB_READLANE_LOAD_READERS=1,2
        readerCounts <- maybe [2] (\s -> read ("[" <> s <> "]")) <$> lookupEnv "CHAINWEB_READLANE_LOAD_READERS"
        caps0 <- getNumCapabilities
        setNumCapabilities caps
        flip finally (setNumCapabilities caps0) $ do
            Text.putStrLn $ T.pack $ printf
                "\nread lane load test: %d capabilities, %d blocks per run, %d clients, heavy call (enumerate 0 %d), %d interleaved rounds"
                caps blocks flooders heavyN rounds
            let lane :: Natural -> ReadLaneConfig
                lane n = (laneConfig n 64 2_000_000) { _readLanePauseEvery = _readLanePauseEvery defaultReadLaneConfig }
                modes = ("3.2.1 (/local on the Pact service worker)", disabledReadLaneConfig)
                    : [ (printf "read lane (%d readers, defaults)" n, lane n) | n <- readerCounts ]
                loads = [(printf "paced %d/s" rate, Just rate), ("saturating", Nothing)]
            base <- forM [1 .. rounds] $ \_ -> loadRun rdb heavyN disabledReadLaneConfig 0 Nothing blocks
            Text.putStrLn $ T.pack $ summary "no /local" base
            forM_ loads $ \(loadName, pace) -> do
                rs <- forM [1 .. rounds] $ \_ -> forM modes $ \(_, rlc) -> loadRun rdb heavyN rlc flooders pace blocks
                forM_ (zip [0 :: Int ..] modes) $ \(i, (modeName, _)) ->
                    Text.putStrLn $ T.pack $ summary (loadName <> ", " <> modeName) (map (!! i) rs)

data LoadResult = LoadResult
    { _lrNewBlock :: ![Double]
    , _lrValidate :: ![Double]
    , _lrServed :: !Int
    , _lrBusy :: !Int
    , _lrPerSecond :: !Double
    , _lrLocal :: ![Double]
    , _lrWal :: !Integer
    , _lrCpu :: !Double
        -- ^ CPU seconds of the test process (all threads) during the run
    , _lrElapsed :: !Double
    }

-- | Over the rounds: the median of the per-run p50 and p95, the largest max.
summary :: String -> [LoadResult] -> String
summary label rs = printf
    "%-55s newBlock ms p50 %5.1f p95 %5.1f max %6.1f | validateBlock ms p50 %5.1f p95 %5.1f max %6.1f | /local %5.0f/s (ms p50 %5.1f p95 %6.1f), 429 %d | WAL max %d bytes | CPU %5.2f cores, %5.2f ms per /local"
    label
    (med (pct 50 . _lrNewBlock)) (med (pct 95 . _lrNewBlock)) (mx _lrNewBlock)
    (med (pct 50 . _lrValidate)) (med (pct 95 . _lrValidate)) (mx _lrValidate)
    (med _lrPerSecond) (1000 * med (pct 50 . _lrLocal)) (1000 * med (pct 95 . _lrLocal))
    (sum (map _lrBusy rs)) (maximum (0 : map _lrWal rs))
    (med (\r -> _lrCpu r / _lrElapsed r))
    (med (\r -> if _lrServed r > 0 then 1000 * _lrCpu r / fromIntegral (_lrServed r) else 0))
  where
    med f = pct 50 (map f rs)
    mx f = maximum (0 : concatMap f rs)

-- | A /local flood on many chains at once while every chain produces and
-- validates blocks, with the lane off (the 3.2.1 path) and with the lane
-- under node-wide read budgets: block latency, CPU, /local answered, and the
-- largest WAL. Each chain is a fixture of its own (its own Pact service,
-- database and lane) in this process; their lanes share the budget. Prints
-- the numbers, rounds interleaved. Runs only with CHAINWEB_READLANE_ALLCHAIN
-- set; CHAINWEB_READLANE_ALLCHAIN_ CHAINS, _BLOCKS, _CLIENTS, _CAPS, _ROUNDS,
-- _HEAVY and _BUDGETS (a list, 0: no budget) set its parameters.
allChainLoad :: RocksDb -> IO ()
allChainLoad rdb = lookupEnv "CHAINWEB_READLANE_ALLCHAIN" >>= \case
    Nothing -> return ()
    Just _ -> do
        let env :: String -> Int -> IO Int
            env name d = maybe d read <$> lookupEnv ("CHAINWEB_READLANE_ALLCHAIN_" <> name)
        nChains <- env "CHAINS" 10
        blocks <- env "BLOCKS" 60
        clients <- env "CLIENTS" 8
        caps <- env "CAPS" 16
        rounds <- env "ROUNDS" 3
        heavyN <- env "HEAVY" 20000
        -- milliseconds each chain waits between its blocks (0: back to back)
        gap <- env "GAP" 0
        budgets <- maybe [0, 10, 6] (\s -> read ("[" <> s <> "]")) <$> lookupEnv "CHAINWEB_READLANE_ALLCHAIN_BUDGETS"
        caps0 <- getNumCapabilities
        setNumCapabilities caps
        flip finally (setNumCapabilities caps0) $ do
            Text.putStrLn $ T.pack $ printf
                "\nall-chain load: %d chains, %d blocks each %d ms apart, %d clients per chain, %d capabilities, heavy call (enumerate 0 %d), %d interleaved rounds"
                nChains blocks gap clients caps heavyN rounds
            let lane = (laneConfig 2 64 2_000_000) { _readLanePauseEvery = _readLanePauseEvery defaultReadLaneConfig }
                modes = ("3.2.1 (lane off)", disabledReadLaneConfig, 0 :: Int)
                    : [ (if b <= 0 then "lane, no node budget" else printf "lane, node budget %d reads" b, lane, b) | b <- budgets ]
            results <- forM [1 .. rounds] $ \_ -> forM modes $ \(_, rlc, b) ->
                allChainRun rdb heavyN gap nChains blocks clients rlc b
            forM_ (zip [0 :: Int ..] modes) $ \(i, (name, _, _)) ->
                Text.putStrLn $ T.pack $ summary name (map (!! i) results)

allChainRun :: RocksDb -> Int -> Int -> Int -> Int -> Int -> ReadLaneConfig -> Int -> IO LoadResult
allChainRun rdb heavyN gap nChains blocks clients rlc budgetUnits = runResourceT $ do
    budget <- liftIO $ newBudget budgetUnits
    fxs <- replicateM nChains (mkFixtureWith budget rlc rdb)
    liftIO $ do
        mapM_ seedHistory fxs
        heavy <- buildCwCmdNoParse v ((defaultCmd chain)
            { _cbRPC = mkExec' $ "(fold (+) 0 (enumerate 0 " <> sshow heavyN <> "))"
            , _cbNonce = Just "heavy"
            , _cbGasLimit = GasLimit (Gas 2_000_000)
            })
        battery <- (("heavy", LocalCall Nothing Nothing Nothing heavy) :) <$> localBattery
        stop <- newIORef False
        served <- newIORef (0 :: Int)
        busyN <- newIORef (0 :: Int)
        localTimes <- newIORef ([] :: [Double])
        let flooder fx = forever' stop $ forM_ battery $ \(_, call) -> readIORef stop >>= \s -> unless s $ do
                (r, t) <- timed $ try (runLocal (_fxLaneService fx) call)
                counting <- not <$> readIORef stop
                when counting $ case r of
                    Left (_ :: ReadLaneBusy) -> atomicModifyIORef' busyN (\n -> (n + 1, ()))
                    Right _ -> do
                        atomicModifyIORef' served (\n -> (n + 1, ()))
                        atomicModifyIORef' localTimes (\ts -> (t : ts, ()))
            producer fx = forM [1 .. blocks] $ \i -> do
                when (gap > 0) $ threadDelay (gap * 1_000)
                xfer <- buildCwCmd v ((transfer (fromIntegral (i `mod` 50 + 1))) { _cbNonce = Just ("all-" <> sshow i) })
                timedAdvance fx [xfer]
        cpu0 <- getCPUTime
        (res, elapsed) <- withAsync (mapConcurrently_ (replicateConcurrently_ clients . flooder) fxs) $ \flood -> do
            (r, el) <- timed $ mapConcurrently producer fxs
            writeIORef stop True
            wait flood
            return (r, el)
        cpu1 <- getCPUTime
        n <- readIORef served
        b <- readIORef busyN
        lts <- readIORef localTimes
        wals <- forM fxs $ \fx -> either (\(_ :: IOException) -> 0) id
            <$> try (withBinaryFile (_fxDbFile fx <> "-wal") ReadMode hFileSize)
        return LoadResult
            { _lrNewBlock = concatMap (map fst) res
            , _lrValidate = concatMap (map snd) res
            , _lrServed = n
            , _lrBusy = b
            , _lrPerSecond = fromIntegral n / elapsed
            , _lrLocal = lts
            , _lrWal = maximum (0 : wals)
            , _lrCpu = fromIntegral (cpu1 - cpu0) / 1e12
            , _lrElapsed = elapsed
            }

loadRun :: RocksDb -> Int -> ReadLaneConfig -> Int -> Maybe Int -> Int -> IO LoadResult
loadRun rdb heavyN rlc flooders pace blocks = runResourceT $ do
    fx <- mkFixture rlc rdb
    liftIO $ do
        seedHistory fx
        -- a heavier /local next to the cheap ones of the battery
        heavy <- buildCwCmdNoParse v ((defaultCmd chain)
            { _cbRPC = mkExec' $ "(fold (+) 0 (enumerate 0 " <> sshow heavyN <> "))"
            , _cbNonce = Just "heavy"
            , _cbGasLimit = GasLimit (Gas 10_000_000)
            })
        battery <- (("heavy", LocalCall Nothing Nothing Nothing heavy) :) <$> localBattery
        stop <- newIORef False
        served <- newIORef (0 :: Int)
        busyN <- newIORef (0 :: Int)
        localTimes <- newIORef ([] :: [Double])
        -- paced: each client keeps to its share of the rate
        let interval = maybe 0 (\r -> fromIntegral flooders / fromIntegral r) pace :: Double
            -- only calls that end while blocks are produced count
            flooder = forever' stop $ forM_ battery $ \(_, call) -> readIORef stop >>= \s -> unless s $ do
                (r, t) <- timed $ try (runLocal (_fxLaneService fx) call)
                counting <- not <$> readIORef stop
                when counting $ case r of
                    Left (_ :: ReadLaneBusy) -> atomicModifyIORef' busyN (\n -> (n + 1, ()))
                    Right _ -> do
                        atomicModifyIORef' served (\n -> (n + 1, ()))
                        atomicModifyIORef' localTimes (\ts -> (t : ts, ()))
                when (interval > t) $ threadDelay (round ((interval - t) * 1_000_000))
        cpu0 <- getCPUTime
        (newBlockTimes, validateTimes, elapsed) <- withAsync (replicateConcurrently_ flooders flooder) $ \flood -> do
            (res, el) <- timed $ forM [1 .. blocks] $ \i -> do
                xfer <- buildCwCmd v ((transfer (fromIntegral (i `mod` 50 + 1))) { _cbNonce = Just ("load-" <> sshow i) })
                timedAdvance fx [xfer]
            writeIORef stop True
            wait flood
            return (map fst res, map snd res, el)
        cpu1 <- getCPUTime
        n <- readIORef served
        b <- readIORef busyN
        lts <- readIORef localTimes
        walBytes <- either (\(_ :: IOException) -> 0) id
            <$> try (withBinaryFile (_fxDbFile fx <> "-wal") ReadMode hFileSize)
        return LoadResult
            { _lrNewBlock = newBlockTimes
            , _lrValidate = validateTimes
            , _lrServed = n
            , _lrBusy = b
            , _lrPerSecond = fromIntegral n / elapsed
            , _lrLocal = lts
            , _lrWal = walBytes
            , _lrCpu = fromIntegral (cpu1 - cpu0) / 1e12
            , _lrElapsed = elapsed
            }

-- | 'advance', timing newBlock and validateBlock (milliseconds).
timedAdvance :: Fixture -> [Pact5.Transaction] -> IO (Double, Double)
timedAdvance Fixture{..} txs = do
    ph <- getParentTestBlockDb _fxBlockDb chain
    creationTime <- getCurrentTimeIntegral
    mempoolClear _fxMempool
    mempoolInsertPact5 _fxMempool CheckedInsert txs
    (bip, tNew) <- timed $ throwIfNotPact5 =<< throwIfNoHistory =<<
        newBlock noMiner NewBlockFill (ParentHeader ph) _fxQueue
    let payload = finalizeBlock bip
    added <- addTestBlockDb _fxBlockDb (succ $ view blockHeight ph) (Nonce 0) (\_ _ -> creationTime) chain payload
    unless added $ assertFailure "failed to mine block"
    ph' <- getParentTestBlockDb _fxBlockDb chain
    (payload', tVal) <- timed $ validateBlock ph' (CheckablePayloadWithOutputs payload) _fxQueue
    assertEqual "payloads must not be altered by validateBlock" payload payload'
    return (tNew * 1000, tVal * 1000)

-- | Seconds.
timed :: IO a -> IO (a, Double)
timed act = do
    t0 <- getCurrentTimeIntegral
    r <- act
    t1 <- getCurrentTimeIntegral
    let Micros d = timeSpanToMicros (diff t1 (t0 :: Time Micros))
    return (r, fromIntegral d / 1_000_000)

pct :: Double -> [Double] -> Double
pct _ [] = 0
pct p xs = sorted !! min (length xs - 1) (floor (p / 100 * fromIntegral (length xs)))
  where
    sorted = List.sort xs

-- -------------------------------------------------------------------------- --
-- Utils

waitUntil :: String -> IO Bool -> IO ()
waitUntil msg cond = go (500 :: Int)
  where
    go 0 = assertFailure $ "timed out waiting until " <> msg
    go n = cond >>= \case
        True -> return ()
        False -> threadDelay 10_000 >> go (n - 1)
