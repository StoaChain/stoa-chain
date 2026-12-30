{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module: Chainweb.Test.Stoa.RowWriteGas
-- License: MIT
-- Stability: experimental
--
-- The gas a write to a user table pays for the work it does on the whole row,
-- below and at the 'StoaAuditFix' height.
--
-- A write ('writeUser') reads the row it replaces, merges the written fields
-- into it, re-encodes the merged row, appends that encoding to the tx log and
-- keeps it as the block's pending write. Below the fork none of this is
-- charged. From the fork on exactly two charges apply, each once:
--
--   * the engine (Pact 5.5.0, @_encodeRowData@): 'GWrite' over the re-encoded
--     row;
--   * chainweb ('chargeReadOfReplacedRow'): 'GRead' over the stored length of
--     the replaced row.
--
-- Both follow one switch, the engine's row-write switch of the evaluation
-- ('geChargeRowReencode'), which the engine sets from the absence of
-- 'FlagDisableStoaRowGasFix' in the evaluation's execution flags; chainweb
-- sets that flag at every execution site below the fork ('execSiteFlags').
--
-- Three layers:
--
--   1. The database layer: chainweb's real 'PactDb' ('chainwebPactBlockDb'),
--      driven directly with the meter set up as 'liftGasM' sets it, on the
--      real stoa version with the switch a user transaction has just below and
--      at its 'StoaAuditFix' height (read from its fork table). Every charge
--      is compared with a value computed independently from the row encoding.
--   2. The evaluator: the same write as Pact code run by the engine's
--      'evalExec' (as 'runPayload' runs a transaction) with the execution
--      flags of a stoa transaction below and at the height.
--   3. Real blocks: a network of 'auditFixTransitionCpmTestVersion' mined
--      across its fork height (20); the gas of a plain transfer, a one-field
--      update of a big row and a transaction that writes nothing, in the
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
import Data.ByteString qualified as BS
import Data.Decimal (Decimal)
import Data.Foldable (toList)
import Data.IORef (readIORef)
import Data.Map.Strict qualified as M
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T

import Chainweb.BlockHash (nullBlockHash)
import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.Cut (_cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (singletonChainGraph, petersenChainGraph)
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
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion, pact5InstantCpmTestVersion, pact5CheckpointerTestVersion)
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
import Pact.Core.Guards (Guard(..), KSPredicate(..), KeySet(..), PublicKeyText(..))
import Pact.Core.Hash (defaultPactHash)
import Pact.Core.Names
import Pact.Core.Namespace (NamespacePolicy(..))
import Pact.Core.PactValue
import Pact.Core.Persistence
import Pact.Core.SPV (noSPVSupport)
import Pact.Core.Serialise (PactSerialise(..), document)
import Pact.Core.Serialise.CBOR_V1 (encodeRowDataNoGas)

import PropertyMatchers qualified as P

import System.LogLevel (LogLevel(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "Stoa: a write pays for the whole row it rewrites (StoaAuditFix)"
    [ testCase "the per-byte costs are the table gas model's write and read costs" perByteCosts
    , testCase "stoa: the switch is off below the height and on at it, on every chain and site" switchOnStoa
    , testCaseSteps "a one-field update of a big row: nothing below the fork; re-encode + replaced-row read at it" atFork
    , testCase "the database layer follows the engine's switch and nothing else" followsSwitch
    , testCaseSteps "a coin account balance update at the fork" coinRowUpdate
    , testCase "a read charges nothing at the database layer (the read natives charge it)" readsUncharged
    , testCase "an insert of a new row replaces nothing: only the engine's encode" insertNewRow
    , testCase "a write over an existing row pays for the row it replaces" writeOverExisting
    , testCase "the charge is the same whether the replaced row comes from the database or the block" dbOrPending
    , testCase "the tx log keeps exactly the re-encoded rows the engine charged for" txLogPaidFor
    , testCase "test versions (StoaAuditFix = ForkNever): the switch is never on" testVersionsNeverCharge
    , testCaseSteps "through the evaluator with a stoa transaction's flags: exactly the two charges more at the fork" evaluatorAtFork
    , testCaseSteps "through real blocks across the transition version's fork height" (acrossFork baseRdb)
    ]

-- -------------------------------------------------------------------------- --
-- Heights and the switch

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

-- | The engine's row-write switch for an evaluation with these flags, as its
-- 'liftGasM' sets it for every database operation of the evaluation.
switchFor :: Set ExecutionFlag -> Bool
switchFor flags = not (S.member FlagDisableStoaRowGasFix flags)

-- | The switch of a user transaction in the block at height @h@ of stoa.
stoaSwitchAt :: ChainId -> BlockHeight -> Bool
stoaSwitchAt cid h = switchFor (txFlagsAt stoa cid h)

-- -------------------------------------------------------------------------- --
-- Rows and their charges, computed independently of the database layer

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

costs :: GasCostConfig
costs = _gmGasCostConfig (tableGasModel (MilliGasLimit (MilliGas 1)))

-- | The engine's charge for re-encoding a row: 'GWrite' over the encoded row.
engineCharge :: RowData -> MilliGas
engineCharge rd = MilliGas (_gcPerByteWriteCost costs * fromIntegral (BS.length (encodeRowDataNoGas rd)))

-- | Chainweb's charge for reading a replaced row of the given stored length.
readCharge :: Int -> MilliGas
readCharge len = MilliGas (_gcPerByteReadCost costs * fromIntegral len)

-- | The stored length of a row: the document the database keeps for it.
storedLength :: BlockHeight -> RowData -> IO Int
storedLength bh rd = BS.length <$> storedDoc bh rd

storedDoc :: BlockHeight -> RowData -> IO ByteString
storedDoc bh rd = ignoreGas noInfo (_encodeRowData (pact5Serialiser stoa cid0 bh) rd)

-- | What a one-field update of the big row costs from the fork on.
bigUpdateCharge :: IO MilliGas
bigUpdateCharge = do
    oldLen <- storedLength atH (bigRow bigSize 0)
    return (engineCharge (bigRow bigSize 1) <> readCharge oldLen)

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
-- table gas model, on a fresh meter, with the engine's row-write switch on or
-- off. Returns the result and the milligas charged.
metered :: Bool -> GasM CoreBuiltin Info a -> IO (a, MilliGas)
metered switch act = do
    ge0 <- mkTableGasEnv (MilliGasLimit (MilliGas 1_000_000_000_000)) GasLogsDisabled
    let ge = ge0 & geChargeRowReencode .~ switch
    r <- runExceptT (runReaderT (runGasM act) (ge, noInfo, []))
    a <- either (\e -> assertFailure ("database operation failed: " <> show e)) return r
    mg <- readIORef (_geGasRef ge)
    return (a, mg)

-- | In a fresh database: create the table and insert @row0@ under 'key' in one
-- Pact transaction of the block at height @bh@, then give @act@ the database
-- to run further Pact transactions in the same block ('pactTx'). The replaced
-- row therefore comes from the block's pending data.
withRowInBlock
    :: RowData -> ChainwebVersion -> ChainId -> BlockHeight
    -> (PactDb CoreBuiltin Info -> IO a) -> IO a
withRowInBlock row0 v cid bh act = runResourceT $ do
    sql <- withInMemSQLiteResource
    liftIO $ do
        initSchema sql
        let db = pactDbAt sql v cid bh (TxId 0)
        (a, _) <- doPact5DbTransaction db (emptyPact5BlockHandle (TxId 0)) Nothing $ \pdb -> do
            _ <- pactTx pdb $ ignoreGas noInfo $ do
                _pdbCreateUserTable pdb tbl
                _pdbWrite pdb Insert (DUserTables tbl) key row0
            act pdb
        return a

-- | The milligas of one database operation, run in its own Pact transaction
-- after the big row was inserted, at height @bh@ of @v@ on chain @cid@, with
-- the given switch.
chargeAt
    :: ChainwebVersion -> ChainId -> BlockHeight -> Bool
    -> (PactDb CoreBuiltin Info -> GasM CoreBuiltin Info a) -> IO (a, MilliGas)
chargeAt v cid bh switch dbOp =
    withRowInBlock (bigRow bigSize 0) v cid bh $ \pdb ->
        fst <$> pactTx pdb (metered switch (dbOp pdb))

-- | 'chargeAt' on stoa chain 0, with the switch of a user transaction at that
-- height.
chargeOnStoa :: BlockHeight -> (PactDb CoreBuiltin Info -> GasM CoreBuiltin Info a) -> IO (a, MilliGas)
chargeOnStoa bh = chargeAt stoa cid0 bh (stoaSwitchAt cid0 bh)

updateOp :: PactDb CoreBuiltin Info -> GasM CoreBuiltin Info ()
updateOp pdb = _pdbWrite pdb Update (DUserTables tbl) key (setF 1)

-- | The tx logs of the one-field update of the big row at height @bh@ of
-- stoa, with the switch of a user transaction at that height.
updateLogs :: BlockHeight -> IO [TxLog ByteString]
updateLogs bh = withRowInBlock (bigRow bigSize 0) stoa cid0 bh $ \pdb ->
    snd <$> pactTx pdb (metered (stoaSwitchAt cid0 bh) (updateOp pdb))

-- -------------------------------------------------------------------------- --
-- 1. The database layer

perByteCosts :: Assertion
perByteCosts = do
    assertEqual "GWrite milligas per byte" 200 (_gcPerByteWriteCost costs)
    assertEqual "GRead milligas per byte" 100 (_gcPerByteReadCost costs)
    assertBool "the fork is above genesis" (auditFixHeight > 1)

switchOnStoa :: Assertion
switchOnStoa =
    forM_ (toList (chainIds stoa)) $ \cid -> do
        forM_ [BlockHeight 1, BlockHeight 516_500, BlockHeight 600_000, belowH] $ \h ->
            forM_ [minBound .. maxBound] $ \site ->
                assertBool (show (cid, h, site) <> ": off below the height")
                    (not (switchFor (execSiteFlags site (ctxAt stoa cid h))))
        forM_ [atH, atH + 1, atH + 1_000_000] $ \h ->
            forM_ [minBound .. maxBound] $ \site ->
                assertBool (show (cid, h, site) <> ": on at and after the height")
                    (switchFor (execSiteFlags site (ctxAt stoa cid h)))

atFork :: (String -> IO ()) -> Assertion
atFork step = do
    oldLen <- storedLength atH (bigRow bigSize 0)
    let new = bigRow bigSize 1
        engine = engineCharge new
        node = readCharge oldLen
    step $ "row with a " <> show bigSize <> "-byte field: encoded " <> show (BS.length (encodeRowDataNoGas new))
        <> " bytes, stored " <> show oldLen <> " bytes"
    (_, belowCharge) <- chargeOnStoa belowH updateOp
    (_, atCharge) <- chargeOnStoa atH updateOp
    -- the engine's charge for re-encoding the merged row, measured on its own
    (_, reencode) <- metered True (_encodeRowData (pact5Serialiser stoa cid0 atH) new)
    step $ "below the fork: " <> show belowCharge <> "; at the fork: " <> show atCharge
        <> " = engine re-encode " <> show reencode <> " + read of the replaced row "
        <> show (readCharge oldLen)
    assertEqual "below the fork nothing is charged" (MilliGas 0) belowCharge
    assertEqual "the engine's re-encode of the merged row, measured alone" engine reencode
    assertEqual "at the fork: the re-encode + the read of the replaced row, each once"
        (engine <> node) atCharge
    assertBool "the charge follows the full row, not the supplied field"
        (atCharge > MilliGas (fromIntegral bigSize * (_gcPerByteWriteCost costs + _gcPerByteReadCost costs)))
    -- only the meter moves: what is written is the same below and at the fork
    logsBelow <- updateLogs belowH
    logsAt <- updateLogs atH
    assertEqual "the written row (tx log = pending write) is byte-identical below and at the fork"
        logsBelow logsAt
    assertEqual "one tx log entry, the full merged row" [new] =<<
        forM logsAt (\l -> maybe (assertFailure "undecodable row") (return . view document)
            (_decodeRowData (pact5Serialiser stoa cid0 atH) (_txValue l)))

followsSwitch :: Assertion
followsSwitch = do
    twoCharges <- bigUpdateCharge
    forM_ [belowH, atH] $ \h -> do
        (_, offCharge) <- chargeAt stoa cid0 h False updateOp
        (_, onCharge) <- chargeAt stoa cid0 h True updateOp
        assertEqual (show h <> ": switch off") (MilliGas 0) offCharge
        assertEqual (show h <> ": switch on") twoCharges onCharge

-- | A coin-table account row, as @coin.create-account@ writes it: a balance and
-- a one-key keyset guard.
coinRow :: Decimal -> RowData
coinRow bal = RowData $ M.fromList
    [ (Field "balance", PDecimal bal)
    , (Field "guard", PGuard (GKeyset (KeySet (S.singleton (PublicKeyText pk)) KeysAll)))
    ]
  where
    pk = "368820f80c324bbc7c2b0610688a7da43e39f91d118732671cd9c7500ff43cca"

-- | What one balance update of a coin account costs at the fork: the engine's
-- re-encode plus the read of the replaced row. Every transaction makes at least
-- one (buying gas debits the payer), a transfer three.
coinRowUpdate :: (String -> IO ()) -> Assertion
coinRowUpdate step = do
    let old = coinRow 100_000_000.0
        new = coinRow 99_999_998.9
        setBalance = RowData (M.singleton (Field "balance") (PDecimal 99_999_998.9))
        updateBalance pdb = _pdbWrite pdb Update (DUserTables tbl) key setBalance
    oldLen <- storedLength atH old
    let engine = engineCharge new
        node = readCharge oldLen
    step $ "coin account row: encoded " <> show (BS.length (encodeRowDataNoGas new))
        <> " bytes, stored " <> show oldLen <> " bytes; per balance update: engine "
        <> show engine <> " + chainweb " <> show node
    (_, belowCharge) <- withRowInBlock old stoa cid0 belowH $ \pdb ->
        fst <$> pactTx pdb (metered (stoaSwitchAt cid0 belowH) (updateBalance pdb))
    (_, atCharge) <- withRowInBlock old stoa cid0 atH $ \pdb ->
        fst <$> pactTx pdb (metered (stoaSwitchAt cid0 atH) (updateBalance pdb))
    assertEqual "below the fork" (MilliGas 0) belowCharge
    assertEqual "at the fork" (engine <> node) atCharge

readsUncharged :: Assertion
readsUncharged =
    forM_ [belowH, atH] $ \bh -> do
        (r, charged) <- chargeOnStoa bh $ \pdb -> _pdbRead pdb (DUserTables tbl) key
        assertEqual ("the row is read back at " <> show bh) (Just (bigRow bigSize 0)) r
        assertEqual ("a read at " <> show bh) (MilliGas 0) charged

insertNewRow :: Assertion
insertNewRow = do
    let other = RowKey "other"
        row = bigRow bigSize 7
        insertOp pdb = _pdbWrite pdb Insert (DUserTables tbl) other row
    (_, atCharge) <- chargeOnStoa atH insertOp
    assertEqual "insert of a new row at the fork = the engine's encode only" (engineCharge row) atCharge
    (_, belowCharge) <- chargeOnStoa belowH insertOp
    assertEqual "insert of a new row below the fork" (MilliGas 0) belowCharge

writeOverExisting :: Assertion
writeOverExisting = do
    oldLen <- storedLength atH (bigRow bigSize 0)
    let row = bigRow 100 5
        merged = row   -- every field of the old row is written
    (_, charged) <- chargeOnStoa atH $ \pdb -> _pdbWrite pdb Write (DUserTables tbl) key row
    assertEqual "write over the big row at the fork = engine encode + read of the replaced row"
        (engineCharge merged <> readCharge oldLen) charged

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
                fmap fst $ pactTx pdb $ snd <$> metered (stoaSwitchAt cid0 (atH + 1)) (updateOp pdb)
            return charged
    assertEqual "replaced row from the database vs from the block's pending data" fromPending fromDb

txLogPaidFor :: Assertion
txLogPaidFor = do
    let rows = [ bigRow bigSize f | f <- [0 .. 3] ]
    lens' <- forM rows (storedLength atH)
    docs <- forM (drop 1 rows) (storedDoc atH)
    (charges, logs) <- withRowInBlock (bigRow bigSize 0) stoa cid0 atH $ \pdb ->
        pactTx pdb $ forM [1 .. 3] $ \f ->
            snd <$> metered (stoaSwitchAt cid0 atH) (_pdbWrite pdb Update (DUserTables tbl) key (setF f))
    -- each update: the engine's re-encode of the new row + the read of the
    -- row it replaced, the one written just before
    assertEqual "per-update charges"
        [ engineCharge new <> readCharge oldLen
        | (new, oldLen) <- zip (drop 1 rows) lens' ]
        charges
    let rowLogs = [ _txValue l | l <- logs, _txKey l == "k" ]
    assertEqual "the tx log holds each re-encoded row, in order" docs rowLogs
    -- A logged row is the re-encoded row the engine charged for (GWrite over
    -- its encoding) plus a small document header: so the bytes the tx log
    -- keeps grow only as fast as the gas paid for them.
    forM_ (zip (drop 1 rows) rowLogs) $ \(new, logged) -> do
        let encoded = BS.length (encodeRowDataNoGas new)
        assertBool "a logged row is its encoding plus a header of at most 6 bytes"
            (BS.length logged > encoded && BS.length logged - encoded <= 6)

testVersionsNeverCharge :: Assertion
testVersionsNeverCharge =
    forM_ versions $ \v ->
        forM_ [BlockHeight 1, BlockHeight 20, atH, atH + 1_000_000] $ \bh -> do
            let switch = switchFor (txFlagsAt v cid0 bh)
            assertBool (show (_versionName v, bh) <> ": the switch is off") (not switch)
            (_, charged) <- chargeAt v cid0 bh switch updateOp
            assertEqual (show (_versionName v, bh)) (MilliGas 0) charged
  where
    versions =
        [ pact5InstantCpmTestVersion singletonChainGraph
        , pact5InstantCpmTestVersion petersenChainGraph
        , pact5CheckpointerTestVersion singletonChainGraph
        ]

-- -------------------------------------------------------------------------- --
-- 2. The evaluator

-- | Deploys a module with a table and inserts the big row into it.
setupCode :: Text
setupCode = T.unlines
    [ "(module m G"
    , "  (defcap G () true)"
    , "  (defschema s big:string f:integer)"
    , "  (deftable t:{s})"
    , "  (defun upd (f:integer) (update t \"k\" { \"f\": f })))"
    , "(create-table t)"
    , "(insert t \"k\" { \"big\": (concat (make-list " <> T.pack (show bigSize) <> " \"x\")), \"f\": 0 })"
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

-- | In one block at height @bh@ of stoa: deploy the module and insert the big
-- row, then run @(m.upd 1)@ on the table gas model, both with the execution
-- flags of a user transaction at that height. Returns the milligas of the
-- update's evaluation.
updateGasThroughEvaluator :: BlockHeight -> IO MilliGas
updateGasThroughEvaluator bh = runResourceT $ do
    sql <- withInMemSQLiteResource
    liftIO $ do
        initSchema sql
        let db = pactDbAt sql stoa cid0 bh (TxId 0)
            flags = txFlagsAt stoa cid0 bh
        (mg, _) <- doPact5DbTransaction db (emptyPact5BlockHandle (TxId 0)) Nothing $ \pdb -> do
            free <- mkFreeGasEnv GasLogsDisabled
            _ <- evalCode pdb free flags bh setupCode
            ge <- mkTableGasEnv (MilliGasLimit (MilliGas 1_000_000_000_000)) GasLogsDisabled
            _ <- evalCode pdb ge flags bh "(m.upd 1)"
            readIORef (_geGasRef ge)
        return mg

evaluatorAtFork :: (String -> IO ()) -> Assertion
evaluatorAtFork step = do
    belowGas <- updateGasThroughEvaluator belowH
    atGas <- updateGasThroughEvaluator atH
    twoCharges <- bigUpdateCharge
    step $ "(m.upd 1) through the evaluator: below the fork " <> show belowGas
        <> ", at the fork " <> show atGas <> "; the two charges: " <> show twoCharges
    assertEqual "at the fork the update costs exactly the re-encode and the replaced-row read more"
        (belowGas <> twoCharges) atGas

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
        assertEqual "below the height the transfer pays the same" transfer18 transfer19
        assertEqual "below the height the update pays the same" update18 update19
        assertEqual "below the height the no-write transaction pays the same" noWrite18 noWrite19

        -- Every transaction pays more from the height on, because buying gas
        -- updates the payer's coin account inside the transaction's metered
        -- gas: that update now pays both charges.
        let noWriteRise = noWrite20 - noWrite19
            updateRise = update20 - update19
            transferRise = transfer20 - transfer19
        step $ "rise at the height: no write +" <> show noWriteRise <> ", transfer +" <> show transferRise
            <> ", big-row update +" <> show updateRise
        assertBool "every transaction pays more at the height" (noWriteRise > 0)

        -- The update's own rise is the two charges for the big row: the
        -- re-encode of the merged row and the read of the replaced one, each
        -- once. Gas is rounded up to whole units per transaction, so allow one.
        MilliGas twoCharges <- bigUpdateCharge
        let own = updateRise - noWriteRise
            exact = fromIntegral twoCharges / 1000 :: Double
        step $ "the update's own rise: +" <> show own <> " (the two charges: " <> show exact <> " gas)"
        assertBool ("the update's own rise is the two charges, within rounding: " <> show own)
            (abs (fromIntegral own - exact) <= 1)
        -- A transfer updates two coin accounts more than the no-write
        -- transaction does (the sender's debit and the receiver's credit).
        assertBool "a transfer rises by more than a transaction that writes nothing"
            (transferRise > noWriteRise)
