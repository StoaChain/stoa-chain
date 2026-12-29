{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE PartialTypeSignatures #-}

{-# OPTIONS_GHC -Wno-partial-type-signatures #-}

module Chainweb.Pact.Backend.ForkingBench ( bench ) where

import Chainweb.BlockCreationTime
import Chainweb.BlockHeader
import Chainweb.BlockHeaderDB
import Chainweb.BlockHeaderDB.Internal
import Chainweb.ChainId
import Chainweb.Graph
import Chainweb.Logger
import Chainweb.Mempool.Mempool (BlockFill(..), MempoolPreBlockCheck)
import Chainweb.Miner.Pact
import Chainweb.Pact.Backend.Types
import Chainweb.Pact.Backend.Utils
import Chainweb.Pact.PactService
import Chainweb.Pact.Service.BlockValidation
import Chainweb.Pact.Service.PactQueue
import Chainweb.Pact.Types
import Chainweb.Pact5.Transaction qualified as Pact5Tx
import Chainweb.Payload
import Chainweb.Payload.PayloadStore
import Chainweb.Payload.PayloadStore.InMemory
import Chainweb.Storage.Table.HashMap hiding (toList)
import Chainweb.Storage.Table.RocksDB
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.TestVersions (pact5InstantCpmTestVersion)
import Chainweb.Test.Utils (TestPact5CommandResult)
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Utils.Bench
import Chainweb.Version
import Chainweb.Version.Utils
import Control.Concurrent.Async
import Control.Concurrent.MVar
import Control.Lens hiding (elements, from, to, (.=))
import Control.Monad
import Control.Monad.Catch
import Control.Monad.Reader
import Control.Monad.State
import Criterion.Main qualified as C
import Data.ByteString.Lazy qualified as BL
import Data.Char
import Data.Decimal
import Data.Either
import Data.Foldable (toList)
import Data.IORef
import Data.List (uncons)
import Data.List.NonEmpty (NonEmpty)
import Data.List.NonEmpty qualified as NEL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import Data.Word
import GHC.Generics hiding (from, to)
import Pact.Core.Capabilities (CapToken(..))
import Pact.Core.ChainData (TTLSeconds(..), TxCreationTime(..))
import Pact.Core.Command.Crypto (generateEd25519KeyPair, getPrivate, getPublic)
import Pact.Core.Command.Types (CommandResult(..), PactResult(..))
import Pact.Core.Command.Util (toB16Text)
import Pact.Core.Gas.Types qualified as Pact5
import Pact.Core.Names (ModuleName(..), QualifiedName(..))
import Pact.Core.PactValue (PactValue, pattern PDecimal, pattern PString)
import System.LogLevel
import System.Random
import Text.Printf (printf)

-- -------------------------------------------------------------------------- --
-- Benchmarks

bench :: RocksDb -> C.Benchmark
bench rdb = C.bgroup "ForkingBench" $
    [ forkingBench
    , doubleForkingBench
    ]
  where
    forkingBench = withResources rdb 10 Quiet PersistIntraBlockWrites
        $ \mainLineBlocks pdb bhdb nonceCounter pactQueue _ ->
            C.bench "forkingBench"  $ C.whnfIO $ do
              let (T3 _ join1 _) = mainLineBlocks !! 5
              void $ playLine pdb bhdb 5 join1 pactQueue nonceCounter

    doubleForkingBench = withResources rdb 10 Quiet PersistIntraBlockWrites
        $ \mainLineBlocks pdb bhdb nonceCounter pactQueue _ ->
            C.bench "doubleForkingBench"  $ C.whnfIO $ do
              let (T3 _ join1 _) = mainLineBlocks !! 5
                  forkLength1 = 5
                  forkLength2 = 5
              void $ playLine pdb bhdb forkLength1 join1 pactQueue nonceCounter
              void $ playLine pdb bhdb forkLength2 join1 pactQueue nonceCounter

-- -------------------------------------------------------------------------- --
-- Benchmark Function

playLine
    :: PayloadDb HashMapTable
    -> BlockHeaderDb
    -> Word64
    -> BlockHeader
    -> PactQueue
    -> IORef Word64
    -> IO [T3 ParentHeader BlockHeader PayloadWithOutputs]
playLine pdb bhdb trunkLength startingBlock pactQueue counter = do
    pactSyncToBlock startingBlock pactQueue
    mineLine startingBlock trunkLength counter
  where
    mineLine :: BlockHeader -> Word64 -> IORef Word64 -> IO [T3 ParentHeader BlockHeader PayloadWithOutputs]
    mineLine start l ncounter =
        evalStateT (runReaderT (mapM (const go) [startHeight :: Word64 .. pred (startHeight + l)]) pactQueue) start
      where
        startHeight :: Num a => a
        startHeight = fromIntegral $ view blockHeight start
        go = do
            r <- ask
            pblock <- gets ParentHeader
            n <- liftIO $ Nonce <$> readIORef ncounter
            ret@(T3 _ newblock _) <- liftIO $ mineBlock pblock n pdb bhdb r
            liftIO $ modifyIORef' ncounter succ
            put newblock
            return ret

mineBlock
    :: ParentHeader
    -> Nonce
    -> PayloadDb HashMapTable
    -> BlockHeaderDb
    -> PactQueue
    -> IO (T3 ParentHeader BlockHeader PayloadWithOutputs)
mineBlock parent nonce pdb bhdb pact = do
    r@(T3 _ newHeader payload) <- createBlock parent nonce pact
    addNewPayload pdb (succ (view blockHeight (_parentHeader parent))) payload
    -- NOTE: this doesn't validate the block header, which is fine in this test case
    unsafeInsertBlockHeaderDb bhdb newHeader
    return r

createBlock
    :: ParentHeader
    -> Nonce
    -> PactQueue
    -> IO (T3 ParentHeader BlockHeader PayloadWithOutputs)
createBlock parent nonce pact = do
    -- assemble block without nonce and timestamp

    bip <- throwIfNoHistory =<< newBlock noMiner NewBlockFill parent pact
    let payload = forAnyPactVersion finalizeBlock bip

    let creationTime = add second $ view blockCreationTime $ _parentHeader parent
    let bh = newBlockHeader
              (_versionForkNumber $ _chainwebVersion parent)
              mempty
              (_payloadWithOutputsPayloadHash payload)
              nonce
              creationTime
              parent

    void $ validateBlock bh (CheckablePayloadWithOutputs payload) pact

    return $ T3 parent bh payload

-- -------------------------------------------------------------------------- --
-- Benchmark Resources

data Resources
  = Resources
    { payloadDb :: !(PayloadDb HashMapTable)
    , blockHeaderDb :: !BlockHeaderDb
    , pactService :: !(Async (), PactQueue)
    , mainTrunkBlocks :: ![T3 ParentHeader BlockHeader PayloadWithOutputs]
    , coinAccounts :: !(MVar (Map Account TextKeyPair))
    , nonceCounter :: !(IORef Word64)
    , txPerBlock :: !(IORef Int)
    , sqlEnv :: !SQLiteEnv
    }

type RunPactService =
  [T3 ParentHeader BlockHeader PayloadWithOutputs]
  -> PayloadDb HashMapTable
  -> BlockHeaderDb
  -> IORef Word64
  -> PactQueue
  -> IORef Int
  -> C.Benchmark

withResources :: ()
  => RocksDb
  -> Word64
  -> LogLevel
  -> IntraBlockPersistence
  -> RunPactService
  -> C.Benchmark
withResources rdb trunkLength logLevel p f = C.envWithCleanup create destroy unwrap
  where

    unwrap ~(NoopNFData (Resources {..})) =
      f mainTrunkBlocks payloadDb blockHeaderDb nonceCounter (snd pactService) txPerBlock

    create = do
        payloadDb <- createPayloadDb
        blockHeaderDb <- testBlockHeaderDb
        coinAccounts <- newMVar mempty
        nonceCounter <- newIORef 1
        txPerBlock <- newIORef 10
        mp <- testMemPoolAccess txPerBlock coinAccounts
        (sqlEnv, pactService, mainTrunkBlocks) <- do
          sqlEnv <- openSQLiteConnection "" {- temporary SQLite db -} chainwebBenchPragmas
          pactService <-
            startPact testVer logger blockHeaderDb payloadDb mp sqlEnv
          mainTrunkBlocks <-
            playLine payloadDb blockHeaderDb trunkLength genesisBlock (snd pactService) nonceCounter
          checkTrunk txPerBlock mainTrunkBlocks
          pure (sqlEnv, pactService, mainTrunkBlocks)

        return $ NoopNFData $ Resources {..}

    destroy (NoopNFData (Resources {..})) = do
      stopPact pactService
      stopSqliteDb sqlEnv

    pactQueueSize = 2000

    logger = genericLogger logLevel T.putStrLn

    startPact version l bhdb pdb mempool sqlEnv = do
        reqQ <- newPactQueue pactQueueSize
        a <- async $ runPactService version cid l Nothing reqQ mempool bhdb pdb sqlEnv testPactServiceConfig
            { _pactNewBlockGasLimit = 180_000
            , _pactPersistIntraBlockWrites = p
            }

        return (a, reqQ)

    stopPact (a, _) = cancel a

    chainwebBenchPragmas =
        [ "synchronous = NORMAL"
        , "journal_mode = WAL"
        , "locking_mode = EXCLUSIVE"
            -- this is different from the prodcution database that uses @NORMAL@
        , "temp_store = MEMORY"
        , "auto_vacuum = NONE"
        , "page_size = 1024"
        ]

    genesisBlock :: BlockHeader
    genesisBlock = genesisBlockHeader testVer cid

    -- | The benchmark measures what it claims only if the blocks carry the
    -- transactions: block 1 the account creations, every later block a full
    -- set of transfers, and all of them successful.
    --
    checkTrunk :: IORef Int -> [T3 ParentHeader BlockHeader PayloadWithOutputs] -> IO ()
    checkTrunk txsPerBlock blocks = do
        blockSize <- readIORef txsPerBlock
        forM_ (zip [1 :: Int ..] blocks) $ \(i, T3 _ _ payload) -> do
            let txs = _payloadWithOutputsTransactions payload
                expected = if i == 1 then length names else blockSize
            when (V.length txs /= expected) $ throwM $ userError $
                "block " <> show i <> ": " <> show (V.length txs) <> " transactions, expected " <> show expected
            forM_ txs $ \(_, out) -> do
                cr <- decodeOrThrow' @_ @TestPact5CommandResult $ BL.fromStrict $ _transactionOutputBytes out
                case _crResult cr of
                    PactResultOk _ -> return ()
                    PactResultErr e -> throwM $ userError $
                        "block " <> show i <> ": a transaction failed: " <> show e

    -- | Creates an in-memory Payload database that is managed by the garbage
    -- collector.
    --
    createPayloadDb :: IO (PayloadDb HashMapTable)
    createPayloadDb = newPayloadDb

    -- | This block header db is created on an isolated namespace within the
    -- given RocksDb. There's no need to clean this up. It will be deleted
    -- along with the RocksDb instance.
    --
    testBlockHeaderDb :: IO BlockHeaderDb
    testBlockHeaderDb = do
        prefix <- ("BlockHeaderDb" <>) . sshow <$> (randomIO @Word64)
        let t = rdb { _rocksDbNamespace = prefix }
        initBlockHeaderDb (Configuration genesisBlock t)

-- | Mempool Access
--
-- Block 1 creates the benchmark's coin accounts (funded by sender00); every
-- later block is filled with transfers between them.
--
testMemPoolAccess :: IORef Int -> MVar (Map Account TextKeyPair) -> IO MemPoolAccess
testMemPoolAccess txsPerBlock accounts = do
  return $ mempty
    { mpaGetBlock = \bf validate bh hash bct -> do
        if _bfCount bf /= 0 then pure mempty else do
          testBlock <- getTestBlock accounts (_bct bct) validate bh hash
          pure testBlock
    }
  where

    getTestBlock :: _ -> _ -> MempoolPreBlockCheck Pact5Tx.UnparsedTransaction to -> _ -> _ -> IO (V.Vector to)
    getTestBlock mVarAccounts txOrigTime validate bHeight hash
        | bHeight == 1 = do
            (as, kss, cmds) <- unzip3 . toList <$> createCoinAccounts testVer creationTime
            modifyMVar_ mVarAccounts
              (const $ return $! M.fromList $ zip as kss)

            vs <- validate bHeight hash (V.fromList cmds)
            -- TODO: something better should go here
            unless (all isRight vs) $ throwM $ userError $ "at blockheight 1: tx validation failed " <> sshow cmds
            return $! V.fromList [v | Right v <- toList vs]

        | otherwise = do
          withMVar mVarAccounts $ \accs -> do
            blockSize <- readIORef txsPerBlock
            coinReqs <- V.replicateM blockSize (mkTransferRequest accs)
            txs <- forM coinReqs $ \req@(TransferRequest (SenderName sender) _ _) ->
                createTransfer testVer creationTime (fromJuste $ M.lookup sender accs) req
            vs <- validate bHeight hash txs
            unless (all isRight vs) $ throwM $ userError $ "tx validation failed " <> sshow txs
            return $! V.fromList [v | Right v <- toList vs]
      where
        creationTime = toTxCreationTime txOrigTime

-- -------------------------------------------------------------------------- --
-- Utils

cid :: ChainId
cid = someChainId testVer

testVer :: ChainwebVersion
testVer = pact5InstantCpmTestVersion petersenChainGraph

-- | The command defaults of this benchmark: gas limit 10000, gas price 1e-12,
-- a TTL of one hour, created at the creation time of the parent block.
--
benchCmd :: TxCreationTime -> CmdBuilder
benchCmd t = (defaultCmd cid)
    { _cbGasLimit = Pact5.GasLimit (Pact5.Gas 10_000)
    , _cbGasPrice = Pact5.GasPrice 0.000_000_000_001
    , _cbTTL = TTLSeconds 3600
    , _cbCreationTime = Just t
    }

-- | The capabilities that a coin transfer is signed with.
--
transferCaps :: String -> String -> Decimal -> [CapToken QualifiedName PactValue]
transferCaps s r m =
    [ CapToken (QualifiedName "GAS" coin) []
    , CapToken (QualifiedName "TRANSFER" coin) [PString (T.pack s), PString (T.pack r), PDecimal m]
    ]
  where
    coin = ModuleName "coin" Nothing

-- | Create a coin account with a fresh key, funded with 1000.0 by sender00.
--
createCoinAccount
    :: ChainwebVersion
    -> TxCreationTime
    -> String
    -> IO (TextKeyPair, Pact5Tx.UnparsedTransaction)
createCoinAccount v t name = do
    kp <- generateEd25519KeyPair
    let nameKeyPair = (toB16Text (getPublic kp), toB16Text (getPrivate kp))
    tx <- buildCwCmdNoParse v (benchCmd t)
        { _cbRPC = mkExec (T.pack theCode) (mkKeySetData (T.pack name) [nameKeyPair])
        , _cbSigners = [mkEd25519Signer' sender00 (transferCaps "sender00" name 1000.0)]
        }
    pure (nameKeyPair, tx)
  where
    theCode :: String
    theCode = printf "(coin.transfer-create \"sender00\" \"%s\" (read-keyset \"%s\") 1000.0)" name name

createCoinAccounts
    :: ChainwebVersion
    -> TxCreationTime
    -> IO (NonEmpty (Account, TextKeyPair, Pact5Tx.UnparsedTransaction))
createCoinAccounts v t = forM names $ \name -> do
    (kp, tx) <- createCoinAccount v t name
    return (Account name, kp, tx)

names :: NonEmpty String
names = NEL.map safeCapitalize . NEL.fromList $ Prelude.take 2 $ words "mary elizabeth patricia jennifer linda barbara margaret susan dorothy jessica james john robert michael william david richard joseph charles thomas"

safeCapitalize :: String -> String
safeCapitalize = maybe [] (uncurry (:) . bimap toUpper (Prelude.map toLower)) . Data.List.uncons

data TransferRequest = TransferRequest !SenderName !ReceiverName !Amount

mkTransferRequest :: ()
  => M.Map Account TextKeyPair
  -> IO TransferRequest
mkTransferRequest kacts = do
  (from, to) <- distinctAccounts (M.keys kacts)
  case M.lookup to kacts of
    Nothing -> error $ errmsg ++ getAccount to
    Just _keyset -> do
      amt <- fakeAmount
      pure (TransferRequest (SenderName from) (ReceiverName to) amt)
  where
    errmsg =
      "mkTransferRequest: something went wrong." ++
      " Cannot find account name: "

mkTransferTx :: TransferRequest -> String
mkTransferTx (TransferRequest (SenderName (Account s)) (ReceiverName (Account r)) (Amount amt)) =
  "(coin.transfer " ++ inQuotes s ++ " " ++ inQuotes r ++ " " ++ show amt ++ ")"
  where
    -- the amount is a 'Decimal' with 12 places, so it always renders as a
    -- Pact decimal literal, never in exponent notation
    inQuotes x = "\"" ++ x ++ "\""

newtype Account = Account
  { getAccount :: String
  } deriving (Eq, Ord, Show, Generic)

newtype SenderName = SenderName Account
newtype ReceiverName = ReceiverName Account

instance Show SenderName where
    show (SenderName account) = "sender: " ++ show account

instance Show ReceiverName where
    show (ReceiverName account) = "sender: " ++ show account

pick :: Foldable l => l a -> IO a
pick l = (toList l !!) <$> randomRIO (0, length l - 1)

newtype Amount = Amount
  { getAmount :: Decimal
  } deriving (Eq, Show, Generic)

fakeAmount :: IO Amount
fakeAmount =
    (Amount . realFracToDecimal 12) <$>
    (randomRIO @Double (lowerLimit, upperLimit))
  where
      lowerLimit = 0
      upperLimit = 5

distinctAccounts :: [Account] -> IO (Account, Account)
distinctAccounts xs = pick xs >>= go
  where
    go a = do
        b <- pick xs
        if (a == b) then (go a) else return (a,b)

-- | Transfer coins between two of the benchmark's accounts, signed by and
-- paid for by the sender.
--
createTransfer :: ()
  => ChainwebVersion
  -> TxCreationTime
  -> TextKeyPair
  -> TransferRequest
  -> IO Pact5Tx.UnparsedTransaction
createTransfer v t senderKeyPair req@(TransferRequest (SenderName (Account s)) (ReceiverName (Account r)) (Amount amt)) =
    buildCwCmdNoParse v (benchCmd t)
        { _cbRPC = mkExec' (T.pack (mkTransferTx req))
        , _cbSigners = [mkEd25519Signer' senderKeyPair (transferCaps s r amt)]
        , _cbSender = T.pack s
        }

-- | The creation time of a benchmark command, in whole seconds.
toTxCreationTime :: Time Micros -> TxCreationTime
toTxCreationTime (Time timespan) =
    TxCreationTime $ fromIntegral $ timeSpanToSeconds timespan
