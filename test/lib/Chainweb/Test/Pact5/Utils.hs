{-# language
    FlexibleContexts
  , ImportQualifiedPost
  , LambdaCase
  , NumericUnderscores
  , OverloadedStrings
  , PackageImports
  , TypeApplications
#-}

module Chainweb.Test.Pact5.Utils
    ( initCheckpointer

        -- * Logging
    , getTestLogLevel
    , testLogFn
    , getTestLogger

        -- * Mempool
    , mempoolInsertPact5
    , mempoolLookupPact5

        -- * Resources
    , withTempSQLiteResource
    , withInMemSQLiteResource
    , withPactQueue
    , withMempool
    , withRunPactService
    , withBlockDbs

        -- * Properties
    , event
    , successfulTx
        -- * Utilities
    , coinModuleName
    )
    where

import Chainweb.Chainweb (validatingMempoolConfig)
import Chainweb.ChainId
import Chainweb.Logger
import Chainweb.Mempool.Consensus
import Chainweb.Mempool.InMem
import Chainweb.Mempool.Mempool (InsertType (..), LookupResult(..), MempoolBackend (..), TransactionHash(..))
import Chainweb.Mempool.Mempool qualified as Mempool
--import Chainweb.Pact.Backend.RelationalCheckpointer
import Chainweb.Pact.PactService.Checkpointer.Internal (initCheckpointerResources)
import Chainweb.Pact.Backend.Types (Checkpointer, IntraBlockPersistence(..), SQLiteEnv)
import Chainweb.Pact.Backend.Utils (openSQLiteConnection, closeSQLiteConnection, chainwebPragmas)
import Chainweb.Pact.PactService
import Chainweb.Pact.Service.PactInProcApi
import Chainweb.Pact.Service.PactQueue
import Chainweb.Pact.Types
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Payload.PayloadStore
import Chainweb.Payload.PayloadStore.RocksDB
import Chainweb.Storage.Table.RocksDB
import Chainweb.Version
import Chainweb.WebBlockHeaderDB
import Chainweb.WebPactExecutionService
import Control.Concurrent hiding (throwTo)
import Control.Exception (AsyncException (..), throwTo)
import Control.Monad
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource (ResourceT, allocate)
import Control.Monad.Trans.Resource qualified as Resource
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.IO qualified as Text
import Data.Vector (Vector)
import Data.Vector qualified as Vector
import Pact.Core.Command.Types qualified as Pact5
import Pact.Core.Hash qualified as Pact5
import System.Environment (lookupEnv)
import System.LogLevel
import PropertyMatchers ((?))
import PropertyMatchers qualified as P
import Pact.Core.PactValue
import Pact.Core.Capabilities
import Pact.Core.Names

withBlockDbs :: ChainwebVersion -> RocksDb -> ResourceT IO (PayloadDb RocksDbTable, WebBlockHeaderDb)
withBlockDbs v rdb = do
    webBHDb <- liftIO $ initWebBlockHeaderDb rdb v
    let payloadDb = newPayloadDb rdb
    liftIO $ initializePayloadDb v payloadDb
    return (payloadDb, webBHDb)

-- | Internal. See https://www.sqlite.org/c3ref/open.html
withSQLiteResource
    :: String
    -> ResourceT IO SQLiteEnv
withSQLiteResource file = snd <$> allocate
    (openSQLiteConnection file chainwebPragmas)
    closeSQLiteConnection

-- | Open a temporary file-backed SQLite database.
withTempSQLiteResource :: ResourceT IO SQLiteEnv
withTempSQLiteResource = withSQLiteResource ""

-- | Open a temporary in-memory SQLite database.
withInMemSQLiteResource :: ResourceT IO SQLiteEnv
withInMemSQLiteResource = withSQLiteResource ":memory:"

withPactQueue :: ResourceT IO PactQueue
withPactQueue = do
    liftIO (newPactQueue 2_000)

withMempool :: ()
    => ChainwebVersion
    -> ChainId
    -> PactQueue
    -> ResourceT IO (MempoolBackend Pact5.UnparsedTransaction)
withMempool v cid pactQueue = do
    pactExecutionServiceVar <- liftIO $ newMVar (mkPactExecutionService pactQueue)
    let mempoolCfg = validatingMempoolConfig cid v (Mempool.GasLimit 150_000) (Mempool.GasPrice 1e-8) pactExecutionServiceVar
    liftIO $ startInMemoryMempoolTest mempoolCfg

withRunPactService :: (Logger logger)
    => logger
    -> ChainwebVersion
    -> ChainId
    -> PactQueue
    -> MempoolBackend Pact5.UnparsedTransaction
    -> WebBlockHeaderDb
    -> PayloadDb RocksDbTable
    -> PactServiceConfig
    -> ResourceT IO ()
withRunPactService logger v cid pactQueue mempool webBHDb payloadDb pactServiceConfig = do
    sqlite <- withTempSQLiteResource
    blockHeaderDb <- liftIO $ getWebBlockHeaderDb webBHDb cid
    mempoolConsensus <- liftIO $ mkMempoolConsensus True mempool blockHeaderDb (Just payloadDb)
    let mempoolAccess = pactMemPoolAccess mempoolConsensus logger

    void $ Resource.allocate
        (forkIO $ runPactService v cid logger Nothing pactQueue mempoolAccess blockHeaderDb payloadDb sqlite pactServiceConfig) --bhdb (_bdbPayloadDb tdb) sqlite pactServiceConfig)
        (\tid -> throwTo tid ThreadKilled)

-- | Insert a 'Pact5.Transaction' into the mempool, which carries commands
-- with their Pact code left unparsed.
mempoolInsertPact5 :: MempoolBackend Pact5.UnparsedTransaction -> InsertType -> [Pact5.Transaction] -> IO ()
mempoolInsertPact5 mp insertType txs =
    mempoolInsert mp insertType $ Vector.fromList (map Pact5.unparseTransaction txs)

-- | Looks up transactions in the mempool. Returns a set which indicates pending membership of the mempool.
mempoolLookupPact5 :: MempoolBackend Pact5.UnparsedTransaction -> Vector Pact5.Hash -> IO (HashSet Pact5.Hash)
mempoolLookupPact5 mp hashes = do
    results <- mempoolLookup mp $ Vector.map (TransactionHash . Pact5.unHash) hashes
    return $ HashSet.fromList $ Vector.toList $ flip Vector.mapMaybe results $ \case
        Missing -> Nothing
        Pending tx -> Just $ Pact5._cmdHash tx

-- | Initializes a checkpointer for a given chain.
initCheckpointer :: ChainwebVersion -> ChainId -> SQLiteEnv -> IO (Checkpointer GenericLogger)
initCheckpointer v cid sql = do
    logLevel <- getTestLogLevel
    initCheckpointerResources defaultModuleCacheLimit sql DoNotPersistIntraBlockWrites (genericLogger logLevel (testLogFn logLevel)) v cid

getTestLogLevel :: IO LogLevel
getTestLogLevel = do
    let parseLogLevel txt = case Text.toUpper txt of
            "DEBUG" -> Debug
            "INFO" -> Info
            "WARN" -> Warn
            "ERROR" -> Error
            _ -> Error
    fromMaybe Error . fmap (parseLogLevel . Text.pack) <$> lookupEnv "CHAINWEB_TEST_LOG_LEVEL"

-- | Generally, we want tests to throw an exception on an Error log, but we don't want
--   to throw an exception on any other level of log.
testLogFn :: LogLevel -> Text -> IO ()
testLogFn ll msg = case ll of
    Error -> do
        error (Text.unpack msg)
    _ -> do
        Text.putStrLn msg

getTestLogger :: IO GenericLogger
getTestLogger = do
    logLevel <- getTestLogLevel
    return $ genericLogger logLevel (testLogFn logLevel)

-- usually we don't want to check the module hash
event
    :: P.Prop Text
    -> P.Prop [PactValue]
    -> P.Prop ModuleName
    -> P.Prop (PactEvent PactValue)
event n args modName = P.checkAll
    [ P.fun _peName n
    , P.fun _peArgs args
    , P.fun _peModule modName
    ]

coinModuleName :: ModuleName
coinModuleName = ModuleName "coin" Nothing

successfulTx :: P.Prop (Pact5.CommandResult log err)
successfulTx = P.fun Pact5._crResult ? P.match Pact5._PactResultOk P.succeed
