{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module: Chainweb.Test.Stoa.RowWriteGas
-- License: MIT
-- Stability: experimental
--
-- The gas a write to a user table pays, below and at the 'StoaAuditFix'
-- height: the same. 3.3.0 changes no gas, row writes included.
--
-- A write ('writeUser') reads the row it replaces, merges the written fields
-- into it, re-encodes the merged row, appends that encoding to the tx log and
-- keeps it as the block's pending write. The caller pays for the fields it
-- supplied (the native's write cost), as in 3.2.1; the read of the replaced
-- row and the re-encode of the merged row are charged by nobody, below or at
-- the fork. Pricing that work is Pact 6 work.
--
-- Three layers:
--
--   1. The database layer: chainweb's real 'PactDb' ('chainwebPactBlockDb'),
--      driven directly on the table gas model, on the real stoa version just
--      below and at its 'StoaAuditFix' height (read from its fork table):
--      nothing is charged at either height, and the rows written are the same.
--   2. The evaluator: the same write as Pact code run by the engine's
--      'evalExec' (as 'runPayload' runs a transaction) with the execution
--      flags of a stoa transaction below and at the height: the same gas, and
--      the same on a 10 KB row as on a 1-byte row.
--   3. Real blocks: a network of 'auditFixTransitionCpmTestVersion' mined
--      across its fork height (20); a plain transfer, a one-field update of a
--      big row and a transaction that writes nothing pay the same in the
--      blocks at 18, 19 and 20.
--
module Chainweb.Test.Stoa.RowWriteGas
( tests
) where

import Control.Lens
import Control.Monad (forM, forM_, replicateM_, when)
import Control.Monad.Except (runExceptT)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (runReaderT)
import Control.Monad.Trans.Resource (runResourceT)
import Data.ByteString (ByteString)
import Data.IORef (readIORef)
import Data.Map.Strict qualified as M
import Data.Set (Set)
import Data.Text (Text)
import Data.Text qualified as T

import Chainweb.BlockHash (nullBlockHash)
import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.Cut (_cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Logger (GenericLogger, genericLogger)
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact.Backend.Types (SQLiteEnv, emptyPact5BlockHandle, _blockHandleTxId)
import Chainweb.Pact5.Backend.ChainwebPactDb
import Chainweb.Pact5.TransactionExec (ExecSite(..), execSiteFlags)
import Chainweb.Pact5.Types (TxContext(..), emptyCapState, noInfo)
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest hiding (tests)
import Chainweb.Test.Pact5.Utils (coinModuleName, successfulTx, withInMemSQLiteResource)
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion)
import Chainweb.Test.Utils (TestPact5CommandResult)
import Chainweb.Utils (int)
import Chainweb.Version
import Chainweb.Version.Guards (pact5Serialiser)
import Chainweb.Version.Stoa (stoa)

import Pact.Core.Builtin (CoreBuiltin)
import Pact.Core.Capabilities (CapToken(..))
import Pact.Core.ChainData qualified as PCD
import Pact.Core.Command.Types (Command, CommandResult(..), ParsedCode(..), cmdToRequestKey, parsePact)
import Pact.Core.Environment (ExecutionFlag(..))
import Pact.Core.Evaluate (EvalResult, Info, MsgData(..), RawCode(..), evalExec)
import Pact.Core.Gas
import Pact.Core.Hash (defaultPactHash)
import Pact.Core.Names
import Pact.Core.Namespace (NamespacePolicy(..))
import Pact.Core.PactValue
import Pact.Core.Persistence
import Pact.Core.SPV (noSPVSupport)
import Pact.Core.Serialise (PactSerialise(..), document)

import PropertyMatchers qualified as P

import System.LogLevel (LogLevel(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "Stoa: a write pays the same below and at StoaAuditFix (no row-write charge)"
    [ testCaseSteps "a one-field update of a big row: nothing charged at the database layer, below or at the fork" atFork
    , testCase "a read charges nothing at the database layer (the read natives charge it)" readsUncharged
    , testCase "an insert of a new row: nothing charged at the database layer, below or at the fork" insertNewRow
    , testCase "a write over an existing row: nothing charged at the database layer, below or at the fork" writeOverExisting
    , testCase "the same whether the replaced row comes from the database or the block" dbOrPending
    , testCaseSteps "through the evaluator with a stoa transaction's flags: the same gas below and at the fork, on a big row as on a small one" evaluatorAtFork
    , testCaseSteps "through real blocks across the transition version's fork height: the same gas" (acrossFork baseRdb)
    ]

-- -------------------------------------------------------------------------- --
-- Heights

cid0 :: ChainId
cid0 = unsafeChainId 0

-- | The 'StoaAuditFix' height of stoa, read from its fork table, so that these
-- tests follow whatever height is set there.
auditFixHeight :: BlockHeight
auditFixHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain cid0 of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

belowH, atH :: BlockHeight
belowH = auditFixHeight - 1
atH = auditFixHeight

-- | The context of a transaction in the block at height @h@ (at least 1) on
-- chain @cid@ of @v@: its parent header is at @h - 1@.
ctxAt :: ChainwebVersion -> ChainId -> BlockHeight -> TxContext
ctxAt v cid h = TxContext
    { _tcParentHeader = ParentHeader (genesisBlockHeader v cid & blockHeight .~ h - 1)
    , _tcMiner = noMiner
    }

-- | The execution flags of a user transaction in that block.
txFlagsAt :: ChainwebVersion -> ChainId -> BlockHeight -> Set ExecutionFlag
txFlagsAt v cid h = execSiteFlags ExecCmd (ctxAt v cid h)

-- -------------------------------------------------------------------------- --
-- Rows

tbl :: TableName
tbl = TableName "rows" (ModuleName "m" Nothing)

key :: RowKey
key = RowKey "k"

-- | A row with a big field of @n@ bytes and a small field @f@.
bigRow :: Int -> Integer -> RowData
bigRow n f = RowData $ M.fromList
    [ (Field "big", PString (T.replicate n "x"))
    , (Field "f", PInteger f)
    ]

-- | The one-field partial update that sets @f@.
setF :: Integer -> RowData
setF f = RowData (M.singleton (Field "f") (PInteger f))

bigSize :: Int
bigSize = 10_000

-- -------------------------------------------------------------------------- --
-- Driving chainweb's PactDb

-- | Chainweb's Pact database over @sql@, as the checkpointer hands it to the
-- engine for the block at height @bh@ on chain @cid@ of @v@, reading the state
-- committed below transaction id @upper@.
pactDbAt :: SQLiteEnv -> ChainwebVersion -> ChainId -> BlockHeight -> TxId -> Pact5Db
pactDbAt sql v cid bh upper = chainwebPactBlockDb BlockHandlerEnv
    { _blockHandlerDb = sql
    , _blockHandlerLogger = quietLogger
    , _blockHandlerVersion = v
    , _blockHandlerBlockHeight = bh
    , _blockHandlerUpperBoundTxId = upper
    , _blockHandlerChainId = cid
    , _blockHandlerMode = Transactional
    , _blockHandlerAtTip = True
    , _blockHandlerModuleCache = Nothing
    }

quietLogger :: GenericLogger
quietLogger = genericLogger Error (\_ -> return ())

-- | One Pact transaction around an action; returns the action's result and the
-- transaction's tx logs.
pactTx :: PactDb CoreBuiltin Info -> IO a -> IO (a, [TxLog ByteString])
pactTx pdb act = do
    _ <- ignoreGas noInfo $ _pdbBeginTx pdb Transactional
    a <- act
    logs <- ignoreGas noInfo $ _pdbCommitTx pdb
    return (a, logs)

-- | Run a database operation the way the engine's 'liftGasM' does: on the
-- table gas model, on a fresh meter. Returns the result and the milligas
-- charged.
metered :: GasM CoreBuiltin Info a -> IO (a, MilliGas)
metered act = do
    ge <- mkTableGasEnv (MilliGasLimit (MilliGas 1_000_000_000_000)) GasLogsDisabled
    r <- runExceptT (runReaderT (runGasM act) (ge, noInfo, []))
    a <- either (\e -> assertFailure ("database operation failed: " <> show e)) return r
    mg <- readIORef (_geGasRef ge)
    return (a, mg)

-- | In a fresh database: create the table and insert @row0@ under 'key' in one
-- Pact transaction of the block at height @bh@ of stoa, then give @act@ the
-- database to run further Pact transactions in the same block ('pactTx'). The
-- replaced row therefore comes from the block's pending data.
withRowInBlock :: RowData -> BlockHeight -> (PactDb CoreBuiltin Info -> IO a) -> IO a
withRowInBlock row0 bh act = runResourceT $ do
    sql <- withInMemSQLiteResource
    liftIO $ do
        initSchema sql
        let db = pactDbAt sql stoa cid0 bh (TxId 0)
        (a, _) <- doPact5DbTransaction db (emptyPact5BlockHandle (TxId 0)) Nothing $ \pdb -> do
            _ <- pactTx pdb $ ignoreGas noInfo $ do
                _pdbCreateUserTable pdb tbl
                _pdbWrite pdb Insert (DUserTables tbl) key row0
            act pdb
        return a

-- | The milligas of one database operation, run in its own Pact transaction
-- after the big row was inserted, at height @bh@ of stoa on chain 0.
chargeOnStoa :: BlockHeight -> (PactDb CoreBuiltin Info -> GasM CoreBuiltin Info a) -> IO (a, MilliGas)
chargeOnStoa bh dbOp =
    withRowInBlock (bigRow bigSize 0) bh $ \pdb ->
        fst <$> pactTx pdb (metered (dbOp pdb))

updateOp :: PactDb CoreBuiltin Info -> GasM CoreBuiltin Info ()
updateOp pdb = _pdbWrite pdb Update (DUserTables tbl) key (setF 1)

-- | The tx logs of the one-field update of the big row at height @bh@ of
-- stoa.
updateLogs :: BlockHeight -> IO [TxLog ByteString]
updateLogs bh = withRowInBlock (bigRow bigSize 0) bh $ \pdb ->
    snd <$> pactTx pdb (metered (updateOp pdb))

-- | Nothing charged at the database layer for @dbOp@, below and at the fork.
unchargedBelowAndAt :: String -> (PactDb CoreBuiltin Info -> GasM CoreBuiltin Info a) -> Assertion
unchargedBelowAndAt what dbOp =
    forM_ [belowH, atH] $ \bh -> do
        (_, charged) <- chargeOnStoa bh dbOp
        assertEqual (what <> " at " <> show bh) (MilliGas 0) charged

-- -------------------------------------------------------------------------- --
-- 1. The database layer

atFork :: (String -> IO ()) -> Assertion
atFork step = do
    assertBool "the fork is above genesis" (auditFixHeight > 1)
    (_, belowCharge) <- chargeOnStoa belowH updateOp
    (_, atCharge) <- chargeOnStoa atH updateOp
    step $ "one-field update of a row with a " <> show bigSize <> "-byte field: below the fork "
        <> show belowCharge <> ", at the fork " <> show atCharge
    assertEqual "below the fork nothing is charged" (MilliGas 0) belowCharge
    assertEqual "at the fork nothing is charged" (MilliGas 0) atCharge
    -- what is written is the same below and at the fork
    logsBelow <- updateLogs belowH
    logsAt <- updateLogs atH
    assertEqual "the written row (tx log = pending write) is byte-identical below and at the fork"
        logsBelow logsAt
    assertEqual "one tx log entry, the full merged row" [bigRow bigSize 1] =<<
        forM logsAt (\l -> maybe (assertFailure "undecodable row") (return . view document)
            (_decodeRowData (pact5Serialiser stoa cid0 atH) (_txValue l)))

readsUncharged :: Assertion
readsUncharged =
    forM_ [belowH, atH] $ \bh -> do
        (r, charged) <- chargeOnStoa bh $ \pdb -> _pdbRead pdb (DUserTables tbl) key
        assertEqual ("the row is read back at " <> show bh) (Just (bigRow bigSize 0)) r
        assertEqual ("a read at " <> show bh) (MilliGas 0) charged

insertNewRow :: Assertion
insertNewRow = unchargedBelowAndAt "insert of a new big row" $ \pdb ->
    _pdbWrite pdb Insert (DUserTables tbl) (RowKey "other") (bigRow bigSize 7)

writeOverExisting :: Assertion
writeOverExisting = unchargedBelowAndAt "write over the big row" $ \pdb ->
    _pdbWrite pdb Write (DUserTables tbl) key (bigRow 100 5)

dbOrPending :: Assertion
dbOrPending = do
    -- From the block's pending data: the same block inserted the row.
    (_, fromPending) <- chargeOnStoa atH updateOp
    -- From the database: one block inserts the row and is committed; the next
    -- block updates it, reading it from SQLite.
    fromDb <- runResourceT $ do
        sql <- withInMemSQLiteResource
        liftIO $ do
            initSchema sql
            let db1 = pactDbAt sql stoa cid0 atH (TxId 0)
            ((), h1) <- doPact5DbTransaction db1 (emptyPact5BlockHandle (TxId 0)) Nothing $ \pdb ->
                fmap fst $ pactTx pdb $ ignoreGas noInfo $ do
                    _pdbCreateUserTable pdb tbl
                    _pdbWrite pdb Insert (DUserTables tbl) key (bigRow bigSize 0)
            commitBlockStateToDatabase sql nullBlockHash atH h1
            let upper = _blockHandleTxId h1
                db2 = pactDbAt sql stoa cid0 (atH + 1) upper
            (charged, _) <- doPact5DbTransaction db2 (emptyPact5BlockHandle upper) Nothing $ \pdb ->
                fmap fst $ pactTx pdb $ snd <$> metered (updateOp pdb)
            return charged
    assertEqual "replaced row from the block's pending data" (MilliGas 0) fromPending
    assertEqual "replaced row from the database" (MilliGas 0) fromDb

-- -------------------------------------------------------------------------- --
-- 2. The evaluator

-- | Deploys a module with a table and inserts a row with a field of @n@ bytes
-- into it.
setupCode :: Int -> Text
setupCode n = T.unlines
    [ "(module m G"
    , "  (defcap G () true)"
    , "  (defschema s big:string f:integer)"
    , "  (deftable t:{s})"
    , "  (defun upd (f:integer) (update t \"k\" { \"f\": f })))"
    , "(create-table t)"
    , "(insert t \"k\" { \"big\": (concat (make-list " <> T.pack (show n) <> " \"x\")), \"f\": 0 })"
    ]

publicDataAt :: BlockHeight -> PCD.PublicData
publicDataAt (BlockHeight h) = PCD.PublicData
    { PCD._pdPublicMeta = PCD.PublicMeta
        { PCD._pmChainId = PCD.ChainId "0"
        , PCD._pmSender = "sender00"
        , PCD._pmGasLimit = GasLimit (Gas 1_000_000)
        , PCD._pmGasPrice = GasPrice 0.000_1
        , PCD._pmTTL = PCD.TTLSeconds 300
        , PCD._pmCreationTime = PCD.TxCreationTime 0
        }
    , PCD._pdBlockHeight = h
    , PCD._pdBlockTime = 0
    , PCD._pdPrevBlockHash = ""
    }

-- | Run Pact code through the engine's evaluator, as 'runPayload' runs a
-- transaction's code, on chainweb's database.
evalCode
    :: PactDb CoreBuiltin Info -> GasEnv CoreBuiltin Info -> Set ExecutionFlag -> BlockHeight
    -> Text -> IO EvalResult
evalCode pdb ge flags bh code = do
    pc <- either (\e -> assertFailure ("parse: " <> show e)) return (parsePact code)
    r <- evalExec (RawCode (_pcCode pc)) Transactional pdb noSPVSupport ge flags SimpleNamespacePolicy
        (publicDataAt bh)
        MsgData { mdData = PObject mempty, mdHash = defaultPactHash, mdSigners = [], mdVerifiers = [] }
        emptyCapState
        (_pcExps pc)
    either (\e -> assertFailure ("evaluation: " <> show e)) return r

-- | In one block at height @bh@ of stoa: deploy the module and insert a row
-- with an @n@-byte field, then run @(m.upd 1)@ on the table gas model, both
-- with the execution flags of a user transaction at that height. Returns the
-- milligas of the update's evaluation.
updateGasThroughEvaluator :: Int -> BlockHeight -> IO MilliGas
updateGasThroughEvaluator n bh = runResourceT $ do
    sql <- withInMemSQLiteResource
    liftIO $ do
        initSchema sql
        let db = pactDbAt sql stoa cid0 bh (TxId 0)
            flags = txFlagsAt stoa cid0 bh
        (mg, _) <- doPact5DbTransaction db (emptyPact5BlockHandle (TxId 0)) Nothing $ \pdb -> do
            free <- mkFreeGasEnv GasLogsDisabled
            _ <- evalCode pdb free flags bh (setupCode n)
            ge <- mkTableGasEnv (MilliGasLimit (MilliGas 1_000_000_000_000)) GasLogsDisabled
            _ <- evalCode pdb ge flags bh "(m.upd 1)"
            readIORef (_geGasRef ge)
        return mg

evaluatorAtFork :: (String -> IO ()) -> Assertion
evaluatorAtFork step = do
    bigBelow <- updateGasThroughEvaluator bigSize belowH
    bigAt <- updateGasThroughEvaluator bigSize atH
    smallBelow <- updateGasThroughEvaluator 1 belowH
    smallAt <- updateGasThroughEvaluator 1 atH
    step $ "(m.upd 1) through the evaluator: big row " <> show bigBelow <> " below, " <> show bigAt
        <> " at the fork; 1-byte row " <> show smallBelow <> " below, " <> show smallAt <> " at the fork"
    assertEqual "big row: the same below and at the fork" bigBelow bigAt
    assertEqual "1-byte row: the same below and at the fork" smallBelow smallAt
    assertEqual "at the fork the update costs the same on the big row as on the 1-byte row" smallAt bigAt

-- -------------------------------------------------------------------------- --
-- 3. Real blocks

-- | 'StoaAuditFix' at block height 20 on every chain.
tv :: ChainwebVersion
tv = auditFixTransitionCpmTestVersion petersenChainGraph

tvForkHeight :: BlockHeight
tvForkHeight = BlockHeight 20

gasOf :: Maybe TestPact5CommandResult -> IO Int
gasOf = maybe (assertFailure "no command result") (pure . fromEnum . _crGas)

acrossFork :: RocksDb -> (String -> IO ()) -> Assertion
acrossFork baseRdb step = runResourceT $ do
    fx <- mkFixture tv baseRdb
    liftIO $ do
        let tipHeight = do
                cf <- CutFixture.cutFixture fx
                _cutMaxHeight <$> cf ^. CutFixture.fixtureCutDb . cut
            mineTo :: BlockHeight -> IO ()
            mineTo h = do
                cur <- tipHeight
                when (cur > h) $ assertFailure ("already at " <> show cur <> ", past " <> show h)
                replicateM_ (int (h - cur)) (CutFixture.advanceAllChains_ fx)
            sendAndMine :: [Command Text] -> IO [Maybe TestPact5CommandResult]
            sendAndMine txs = do
                send fx tv cid0 txs
                CutFixture.advanceAllChains_ fx
                poll fx tv cid0 (cmdToRequestKey <$> txs)
            mkTx :: Text -> IO (Command Text)
            mkTx code = buildTextCmd tv
                $ set cbRPC (mkExec' code)
                $ set cbGasLimit (GasLimit (Gas 50_000))
                $ defaultCmd cid0
            transferTx :: IO (Command Text)
            transferTx = buildTextCmd tv
                $ set cbRPC (mkExec' "(coin.transfer \"sender00\" \"sender01\" 1.0)")
                $ set cbSigners
                    [ mkEd25519Signer' sender00
                        [ CapToken (QualifiedName "GAS" coinModuleName) []
                        , CapToken (QualifiedName "TRANSFER" coinModuleName)
                            [PString "sender00", PString "sender01", PDecimal 1.0]
                        ]
                    ]
                $ defaultCmd cid0
            -- a plain transfer, a one-field update of the big row, and a
            -- transaction that writes nothing of its own, in one block
            batch :: Integer -> IO [Int]
            batch n = do
                txs <- sequence
                    [ transferTx
                    , mkTx ("(free.rowgas.upd " <> T.pack (show n) <> ")")
                    , mkTx "(+ 1 2)"
                    ]
                rs <- sendAndMine txs
                rs & P.list (replicate 3 (P.match _Just successfulTx))
                traverse gasOf rs

        step "deploy a module with a table and write a row with a 10,000-byte field, below the height"
        setup <- mkTx $ T.unlines
            [ "(namespace 'free)"
            , "(module rowgas G"
            , "  (defcap G () true)"
            , "  (defschema s big:string f:integer)"
            , "  (deftable t:{s})"
            , "  (defun upd (f:integer) (update t \"k\" { \"f\": f }))"
            , "  (defun ins () (insert t \"k\" { \"big\": (concat (make-list " <> T.pack (show bigSize) <> " \"x\")), \"f\": 0 })))"
            , "(create-table t)"
            , "(free.rowgas.ins)"
            ]
        sendAndMine [setup] >>= P.list [P.match _Just successfulTx]
        h0 <- tipHeight
        assertBool "set up below the height" (h0 < tvForkHeight - 3)

        mineTo (tvForkHeight - 3)
        step "the same three transactions in the blocks at 18 and 19 (below the height) and at 20 (the height)"
        [transfer18, update18, noWrite18] <- batch 18
        [transfer19, update19, noWrite19] <- batch 19
        [transfer20, update20, noWrite20] <- batch 20
        hEnd <- tipHeight
        assertEqual "the last batch went into the block at the height" tvForkHeight hEnd

        step $ "gas at 18 / 19 / 20: transfer " <> show (transfer18, transfer19, transfer20)
            <> "; one-field update of the big row " <> show (update18, update19, update20)
            <> "; no write " <> show (noWrite18, noWrite19, noWrite20)
        -- Buying gas updates the payer's coin account inside every
        -- transaction's metered gas, so a row-write charge at the height would
        -- raise all three; the big-row update by about 3,000 gas.
        forM_ [ ("the transfer", (transfer18, transfer19, transfer20))
              , ("the big-row update", (update18, update19, update20))
              , ("the no-write transaction", (noWrite18, noWrite19, noWrite20)) ] $ \(what, (g18, g19, g20)) ->
            assertEqual (what <> " pays the same in the blocks at 18, 19 and 20") (g18, g18, g18) (g18, g19, g20)
