{-# LANGUAGE DataKinds #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module: Chainweb.Test.Stoa.WriteGasOnStoa
-- License: MIT
-- Stability: experimental
--
-- What ordinary transactions pay on stoa just below and at the 'StoaAuditFix'
-- height, per evaluation site, with the two row-write charges separated:
--
--   * engine (Pact 5.5.0): 'GWrite' over each re-encoded row, 0.2 gas/byte;
--   * chainweb: 'GRead' over the stored length of each replaced row,
--     0.1 gas/byte.
--
-- Everything is stoa's own: the genesis state of its chains (its coin
-- contract, the foundation account), its gas model, and the execution flags a
-- transaction has at the two heights ('execSiteFlags'). Each site runs the way
-- 'applyCmd' runs it (buying gas, then the payload; redeeming gas runs on a
-- free gas environment and is not metered), each on its own meter. Per site,
-- the rise at the fork must equal exactly the two charges computed from the
-- rows the site wrote (its tx logs) and the rows they replaced, and the
-- transaction's whole gas from 'applyCmd' must be the sum of the sites and the
-- initial gas: so nothing is charged twice and nothing is missed.
--
module Chainweb.Test.Stoa.WriteGasOnStoa
( tests
) where

import Control.Lens
import Control.Monad (forM, forM_, when)
import Control.Monad.Except (runExceptT)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (runReaderT)
import Control.Monad.Trans.Resource (ResourceT, runResourceT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (readIORef)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as Vector

import Chainweb.BlockHeader (ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeader.Internal (blockHeight)
import Chainweb.BlockHeight
import Chainweb.Logger (GenericLogger, genericLogger)
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact.Backend.Types (SQLiteEnv, blockHandleTxId, emptyPact5BlockHandle)
import Chainweb.Pact.PactService (initialPayloadState, withPactService)
import Chainweb.Pact.PactService.Checkpointer (SomeBlockM(..), readFrom)
import Chainweb.Pact.Types (testPactServiceConfig, throwIfNoHistory)
import Chainweb.Pact5.Backend.ChainwebPactDb
import Chainweb.Pact5.Transaction (Transaction, parseCommand, payloadObj)
import Chainweb.Pact5.TransactionExec
import Chainweb.Pact5.Types (TxContext(..), emptyCapState, noInfo, pbBlockHandle)
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Cut.TestBlockDb (TestBlockDb(..), mkTestBlockDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.Utils (withInMemSQLiteResource)
import Chainweb.Utils (T2(..))
import Chainweb.Version
import Chainweb.Version.Guards (pact5Serialiser)
import Chainweb.Version.Stoa (stoa)
import Chainweb.WebBlockHeaderDB (getWebBlockHeaderDb)

import Pact.Core.Builtin (CoreBuiltin)
import Pact.Core.Capabilities (CapToken(..))
import Pact.Core.ChainData qualified as PCD
import Pact.Core.Command.RPC (ContMsg(..), PactRPC)
import Pact.Core.Command.Types (CommandResult(..), ParsedCode(..), parsePact)
import Pact.Core.DefPacts.Types (DefPactExec(..))
import Pact.Core.Evaluate (EvalResult(..), Info, MsgData(..), RawCode(..), evalExec)
import Pact.Core.Gas
import Pact.Core.Hash (defaultPactHash)
import Pact.Core.Names
import Pact.Core.Namespace (NamespacePolicy(..))
import Pact.Core.PactValue
import Pact.Core.Persistence
import Pact.Core.SPV (ContProof(..), SPVSupport(..), noSPVSupport)
import Pact.Core.Serialise (PactSerialise(..), document)
import Pact.Core.Signer (SigCapability(..), Signer(..))
import Pact.Core.Serialise.CBOR_V1 (encodeRowDataNoGas)

import System.LogLevel (LogLevel(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "Stoa: what transactions pay for row writes at StoaAuditFix, per site"
    [ testCaseSteps "stoa genesis state, stoa gas model, stoa flags just below and at the height"
        (gasTable baseRdb)
    ]

-- -------------------------------------------------------------------------- --
-- Stoa, its fork height, its genesis state

cid0, cid1 :: ChainId
cid0 = unsafeChainId 0
cid1 = unsafeChainId 1

auditFixHeight :: BlockHeight
auditFixHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain cid0 of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

quietLogger :: GenericLogger
quietLogger = genericLogger Error (\_ -> return ())

-- | Stoa's genesis state of chain @cid@ in a fresh database, and the
-- transaction id its genesis block ended with.
stoaGenesis :: RocksDb -> ChainId -> ResourceT IO (SQLiteEnv, TxId)
stoaGenesis rdb cid = do
    sql <- withInMemSQLiteResource
    tdb <- mkTestBlockDb stoa rdb
    liftIO $ do
        bhdb <- getWebBlockHeaderDb (_bdbWebBlockHeaderDb tdb) cid
        T2 endTxId _ <- withPactService stoa cid quietLogger Nothing bhdb (_bdbPayloadDb tdb) sql testPactServiceConfig $ do
            initialPayloadState stoa cid
            throwIfNoHistory =<< readFrom (Just (ParentHeader (genesisBlockHeader stoa cid)))
                (SomeBlockM (use (pbBlockHandle . blockHandleTxId)))
        return (sql, endTxId)

-- | A fresh block at height @h@ on chain @cid@ over the genesis state; nothing
-- is committed, so every block starts from the same state.
inBlock :: (SQLiteEnv, TxId) -> ChainId -> BlockHeight -> (PactDb CoreBuiltin Info -> IO a) -> IO a
inBlock (sql, endTx) cid h act =
    fst <$> doPact5DbTransaction (chainwebPactBlockDb env) (emptyPact5BlockHandle endTx) Nothing act
  where
    env = BlockHandlerEnv
        { _blockHandlerDb = sql
        , _blockHandlerLogger = quietLogger
        , _blockHandlerVersion = stoa
        , _blockHandlerBlockHeight = h
        , _blockHandlerUpperBoundTxId = endTx
        , _blockHandlerChainId = cid
        , _blockHandlerMode = Transactional
        , _blockHandlerAtTip = True
        , _blockHandlerModuleCache = Nothing
        }

-- | The context of a transaction in the block at height @h@ on @cid@.
ctxAt :: ChainId -> BlockHeight -> TxContext
ctxAt cid h = TxContext
    { _tcParentHeader = ParentHeader (genesisBlockHeader stoa cid & blockHeight .~ h - 1)
    , _tcMiner = noMiner
    }

-- -------------------------------------------------------------------------- --
-- Transactions

foundation :: Text
foundation = "stoa-foundation"

foundationKey :: Text
foundationKey = "625ad78ab8c1df826d69e1f0e6457334b8e085b7d256d10be41726ced17fdf74"

-- | The paying account of every measured transaction: an ordinary @k:@
-- account (its guard is the keyset of its one key), funded from the
-- foundation account in each block's set-up.
payer :: Text
payer = "k:" <> fst sender00

-- | An existing account (created in the set-up) and one that does not exist.
existing, absent :: Text
existing = "k:" <> fst sender01
absent = "k:" <> absentKey

absentKey :: Text
absentKey = T.replicate 64 "a"

-- | The keysets of the three accounts, as transaction data.
ksData :: PactValue
ksData = PObject $ M.fromList
    [ (Field "ks0", PList (Vector.singleton (PString (fst sender00))))
    , (Field "ks1", PList (Vector.singleton (PString (fst sender01))))
    , (Field "ksA", PList (Vector.singleton (PString absentKey)))
    ]

coinCap :: Text -> [PactValue] -> CapToken QualifiedName PactValue
coinCap n = CapToken (QualifiedName n (ModuleName "coin" Nothing))

-- | A transaction of the payer, built once (its hash names a cross-chain
-- transfer's defpact, so every run must use the same command).
txFrom :: ChainId -> PactRPC Text -> [CapToken QualifiedName PactValue] -> IO Transaction
txFrom cid rpc caps = do
    c <- buildTextCmd stoa $ (defaultCmd cid)
        { _cbRPC = rpc
        , _cbSigners = [mkEd25519Signer' sender00 caps]
        , _cbSender = payer
        , _cbGasLimit = GasLimit (Gas 20_000)
        , _cbGasPrice = GasPrice 0.000_01
        }
    either (\e -> assertFailure ("parse: " <> show e)) return (parseCommand c)

-- | Free-gas set-up in the block, before the measured transaction: Pact code
-- run by the engine with a user transaction's flags, the given signers, root
-- namespace allowed.
setupCode :: PactDb CoreBuiltin Info -> ChainId -> BlockHeight -> [Signer] -> Text -> IO ()
setupCode pdb cid h signers code = do
    pc <- either (\e -> assertFailure ("parse: " <> show e)) return (parsePact code)
    free <- mkFreeGasEnv GasLogsDisabled
    r <- evalExec (RawCode (_pcCode pc)) Transactional pdb noSPVSupport free
        (execSiteFlags ExecCmd (ctxAt cid h)) SimpleNamespacePolicy
        (ctxToPublicData (PCD.PublicMeta (PCD.ChainId (chainIdToText cid)) foundation (GasLimit (Gas 0)) (GasPrice 0) (PCD.TTLSeconds 0) (PCD.TxCreationTime 0)) (ctxAt cid h))
        MsgData { mdData = ksData, mdHash = defaultPactHash, mdSigners = signers, mdVerifiers = [] }
        emptyCapState
        (_pcExps pc)
    either (\e -> assertFailure ("set-up: " <> show e)) (\_ -> return ()) r

-- | Fund the payer from the foundation account and create the existing
-- account, on chain 0.
fundAccounts :: PactDb CoreBuiltin Info -> BlockHeight -> IO ()
fundAccounts pdb h = setupCode pdb cid0 h
    [Signer Nothing foundationKey Nothing
        [SigCapability (coinCap "TRANSFER" [PString foundation, PString payer, PDecimal 1000.0])]]
    $ T.unlines
        [ "(coin.transfer-create \"" <> foundation <> "\" \"" <> payer <> "\" (read-keyset \"ks0\") 1000.0)"
        , "(coin.create-account \"" <> existing <> "\" (read-keyset \"ks1\"))"
        ]

bigSize :: Int
bigSize = 10_000

-- | The accounts, and a module with a table holding a row with a big field.
fundAndDeploy :: PactDb CoreBuiltin Info -> BlockHeight -> IO ()
fundAndDeploy pdb h = do
    fundAccounts pdb h
    setupCode pdb cid0 h [] $ T.unlines
        [ "(module m G"
        , "  (defcap G () true)"
        , "  (defschema s big:string f:integer)"
        , "  (deftable t:{s})"
        , "  (defun upd (f:integer) (update t \"k\" { \"f\": f })))"
        , "(create-table t)"
        , "(insert t \"k\" { \"big\": (concat (make-list " <> T.pack (show bigSize) <> " \"x\")), \"f\": 0 })"
        ]

-- | One kind of transaction.
data Scenario = Scenario
    { scName :: String
    , scChain :: ChainId
    , scSetup :: PactDb CoreBuiltin Info -> BlockHeight -> IO ()
    , scTx :: Transaction
    , scSpv :: SPVSupport
    , scBuysGas :: Bool
      -- ^ False only where genesis has no funded account to pay for gas
    }

-- | The scenarios, their transactions built once. The second step of the
-- cross-chain transfer continues the first, whose continuation the given
-- function computes.
mkScenarios :: (Transaction -> IO DefPactExec) -> IO [Scenario]
mkScenarios firstStepOf = do
    gasOnly <- txFrom cid0 (mkExec' "\"stoa\"") [coinCap "GAS" []]
    transfer <- txFrom cid0 (mkExec' ("(coin.transfer \"" <> payer <> "\" \"" <> existing <> "\" 1.0)"))
        [coinCap "GAS" [], coinCap "TRANSFER" [PString payer, PString existing, PDecimal 1.0]]
    transferNew <- txFrom cid0
        (mkExec ("(coin.transfer-create \"" <> payer <> "\" \"" <> absent <> "\" (read-keyset \"ksA\") 1.0)") ksData)
        [coinCap "GAS" [], coinCap "TRANSFER" [PString payer, PString absent, PDecimal 1.0]]
    xchain0 <- txFrom cid0
        (mkExec ("(coin.transfer-crosschain \"" <> payer <> "\" \"" <> existing <> "\" (read-keyset \"ks1\") \"1\" 1.0)") ksData)
        [coinCap "GAS" [], coinCap "TRANSFER_XCHAIN" [PString payer, PString existing, PDecimal 1.0, PString "1"]]
    firstStep <- firstStepOf xchain0
    xchain1 <- txFrom cid1 (mkCont ContMsg
        { _cmPactId = _peDefPactId firstStep
        , _cmStep = 1
        , _cmRollback = False
        , _cmData = PObject mempty
        , _cmProof = Just (ContProof "proof")
        }) []
    bigUpdate <- txFrom cid0 (mkExec' "(m.upd 1)") [coinCap "GAS" []]
    let proven = SPVSupport (\_ _ -> return (Left "unused")) (\_ -> return (Right firstStep))
    return
        [ Scenario "a transaction that only buys gas" cid0 fundAccounts gasOnly noSPVSupport True
        , Scenario "a transfer to an existing account" cid0 fundAccounts transfer noSPVSupport True
        , Scenario "a transfer that creates the receiving account" cid0 fundAccounts transferNew noSPVSupport True
        , Scenario "a cross-chain transfer, first step (chain 0)" cid0 fundAccounts xchain0 noSPVSupport True
        , Scenario "a cross-chain transfer, second step (chain 1, new account)" cid1 (\_ _ -> return ()) xchain1 proven False
        , Scenario ("a one-field update of a row with a " <> show bigSize <> "-byte field") cid0 fundAndDeploy bigUpdate noSPVSupport True
        ]

-- -------------------------------------------------------------------------- --
-- Measuring

-- | What one site charged, and the rows it wrote.
data Site = Site { siteGas :: MilliGas, siteLogs :: [TxLog ByteString] }
    deriving Eq

meter :: IO (GasEnv CoreBuiltin Info)
meter = mkTableGasEnv (MilliGasLimit (gasToMilliGas (Gas 1_000_000))) GasLogsDisabled

-- | Run the sites of a transaction in one fresh block at height @h@, the way
-- 'applyCmd' runs them, each on its own meter. Before the sites, returns the
-- stored length of every given row as the set-up left it.
runSites
    :: (SQLiteEnv, TxId) -> Scenario -> [(Text, Text)] -> BlockHeight
    -> IO (M.Map (Text, Text) Int, Maybe Site, Site)
runSites db sc rows h = inBlock db (scChain sc) h $ \pdb -> do
    scSetup sc pdb h
    let ctx = ctxAt (scChain sc) h
        cmd = view payloadObj <$> scTx sc
    preState <- fmap (M.fromList . concat) $ forM rows $ \(d, k) -> do
        v <- ignoreGas noInfo $ _pdbRead pdb (DUserTables (tableOfDomain d)) (RowKey k)
        forM (maybe [] pure v) $ \row -> (,) (d, k) . BS.length <$> storedDoc h row
    buy <- if not (scBuysGas sc) then return Nothing else do
        ge <- meter
        r <- buyGas quietLogger ge pdb ctx cmd
        er <- either (\e -> assertFailure ("buy gas: " <> show e)) return r
        mg <- readIORef (_geGasRef ge)
        return (Just (Site mg (_erLogs er)))
    ge <- meter
    r <- runExceptT $ runReaderT
        (runTransactionM (runPayload Transactional (execSiteFlags ExecCmd ctx) pdb (scSpv sc) []
            managedNamespacePolicy ge ctx (TxBlockIdx 0) cmd))
        (TransactionEnv quietLogger ge)
    er <- either (\e -> assertFailure ("payload: " <> show e)) return r
    mg <- readIORef (_geGasRef ge)
    return (preState, buy, Site mg (_erLogs er))

-- | The whole transaction through 'applyCmd', in a fresh block at height @h@.
wholeTx :: (SQLiteEnv, TxId) -> Scenario -> BlockHeight -> IO (Gas, Gas)
wholeTx db sc h = inBlock db (scChain sc) h $ \pdb -> do
    scSetup sc pdb h
    let ctx = ctxAt (scChain sc) h
        initial = initialGasOf stoa (scChain sc) (h - 1) 0 (scTx sc)
    r <- applyCmd quietLogger Nothing pdb ctx (TxBlockIdx 0) (scSpv sc) initial (view payloadObj <$> scTx sc)
    cr <- either (\e -> assertFailure ("applyCmd: " <> show e)) return r
    return (initial, _crGas cr)

-- | The two charges for a site's writes, given the stored length of every row
-- before it (updated as the site writes): (engine, chainweb, lengths after).
charges :: BlockHeight -> M.Map (Text, Text) Int -> [TxLog ByteString] -> IO (MilliGas, MilliGas, M.Map (Text, Text) Int)
charges h = go (MilliGas 0) (MilliGas 0)
  where
    go e n m [] = return (e, n, m)
    go e n m (l : ls)
        | "SYS:" `T.isPrefixOf` _txDomain l = go e n m ls
        | otherwise = do
            row <- maybe (assertFailure ("undecodable row in " <> show (_txDomain l))) (return . view document)
                (_decodeRowData (pact5Serialiser stoa cid0 h) (_txValue l))
            let k = (_txDomain l, _txKey l)
                e' = e <> MilliGas (_gcPerByteWriteCost costs * fromIntegral (BS.length (encodeRowDataNoGas row)))
                n' = maybe n (\old -> n <> MilliGas (_gcPerByteReadCost costs * fromIntegral old)) (M.lookup k m)
            go e' n' (M.insert k (BS.length (_txValue l)) m) ls

costs :: GasCostConfig
costs = _gmGasCostConfig (tableGasModel (MilliGasLimit (MilliGas 1)))

storedDoc :: BlockHeight -> RowData -> IO ByteString
storedDoc h rd = ignoreGas noInfo (_encodeRowData (pact5Serialiser stoa cid0 h) rd)

-- | "coin_coin-table" -> the table @coin-table@ of module @coin@.
tableOfDomain :: Text -> TableName
tableOfDomain d = let (m, t) = T.breakOn "_" d in TableName (T.drop 1 t) (ModuleName m Nothing)

userRows :: [TxLog ByteString] -> [(Text, Text)]
userRows ls = [ (_txDomain l, _txKey l) | l <- ls, not ("SYS:" `T.isPrefixOf` _txDomain l) ]

gasText :: MilliGas -> String
gasText (MilliGas mg) = show (fromIntegral mg / 1000 :: Double)

minus :: MilliGas -> MilliGas -> MilliGas
minus (MilliGas a) (MilliGas b) = MilliGas (a - b)

-- -------------------------------------------------------------------------- --
-- The table

gasTable :: RocksDb -> (String -> IO ()) -> Assertion
gasTable baseRdb step = runResourceT $ do
    db0 <- stoaGenesis baseRdb cid0
    db1 <- stoaGenesis baseRdb cid1
    liftIO $ do
        let belowH = auditFixHeight - 1
            at' = auditFixHeight
        step $ "stoa StoaAuditFix height " <> show auditFixHeight <> "; heights " <> show belowH <> " and " <> show at'
        -- the first step of a cross-chain transfer, run once, for the second
        -- step's proof
        let firstStepOf tx = inBlock db0 cid0 at' $ \pdb -> do
                fundAccounts pdb at'
                let ctx = ctxAt cid0 at'
                    cmd = view payloadObj <$> tx
                ge <- meter
                _ <- buyGas quietLogger ge pdb ctx cmd
                ge' <- meter
                r <- runExceptT $ runReaderT
                    (runTransactionM (runPayload Transactional (execSiteFlags ExecCmd ctx) pdb noSPVSupport []
                        managedNamespacePolicy ge' ctx (TxBlockIdx 0) cmd))
                    (TransactionEnv quietLogger ge')
                er <- either (\e -> assertFailure ("cross-chain step 0: " <> show e)) return r
                maybe (assertFailure "cross-chain step 0 yielded no continuation") return (_erExec er)
        scs <- mkScenarios firstStepOf

        forM_ scs $ \sc -> do
            let db = if scChain sc == cid1 then db1 else db0
            -- which rows does the transaction write? (the same at both heights)
            (_, buyA0, payA0) <- runSites db sc [] at'
            let rows = userRows (maybe [] siteLogs buyA0 <> siteLogs payA0)
            (preB, buyB, payB) <- runSites db sc rows belowH
            (preA, buyA, payA) <- runSites db sc rows at'
            assertEqual (scName sc <> ": the same rows before the transaction") preB preA

            -- below the fork the sites write the same bytes, and only the
            -- meter differs
            assertEqual (scName sc <> ": buy gas writes the same rows") (siteLogs <$> buyB) (siteLogs <$> buyA)
            assertEqual (scName sc <> ": the payload writes the same rows") (siteLogs payB) (siteLogs payA)

            -- per site: the rise at the fork is exactly the two charges
            (eBuy, nBuy, afterBuy) <- charges at' preA (maybe [] siteLogs buyA)
            (ePay, nPay, _) <- charges at' afterBuy (siteLogs payA)
            let riseBuy = maybe (MilliGas 0) siteGas buyA `minus` maybe (MilliGas 0) siteGas buyB
                risePay = siteGas payA `minus` siteGas payB
            assertEqual (scName sc <> ": buy gas rises by exactly the two charges") (eBuy <> nBuy) riseBuy
            assertEqual (scName sc <> ": the payload rises by exactly the two charges") (ePay <> nPay) risePay

            -- the whole transaction is the sites plus the initial gas
            whole <- if not (scBuysGas sc) then return Nothing else do
                (initB, totalB) <- wholeTx db sc belowH
                (initA, totalA) <- wholeTx db sc at'
                let predicted initial b p = milliGasToGas (gasToMilliGas initial <> maybe (MilliGas 0) siteGas b <> siteGas p)
                assertEqual (scName sc <> ": below, the transaction is its sites") (predicted initB buyB payB) totalB
                assertEqual (scName sc <> ": at, the transaction is its sites") (predicted initA buyA payA) totalA
                return (Just (initA, totalB, totalA))

            step $ scName sc <> ":" <> case whole of
                Just (initial, totalB, totalA) ->
                    " whole transaction " <> show (_gas totalB) <> " -> " <> show (_gas totalA) <> " gas"
                        <> " (+" <> show (_gas totalA - _gas totalB) <> "; initial gas " <> show (_gas initial) <> ")"
                Nothing -> " the payload only (no funded payer on this chain at genesis; buying gas costs what it costs any transaction)"
            when (scBuysGas sc) $
                step $ "    buy gas: " <> gasText (maybe (MilliGas 0) siteGas buyB) <> " -> " <> gasText (maybe (MilliGas 0) siteGas buyA)
                    <> " (+" <> gasText riseBuy <> " = engine " <> gasText eBuy <> " + chainweb " <> gasText nBuy <> ")"
            step $ "    payload: " <> gasText (siteGas payB) <> " -> " <> gasText (siteGas payA)
                <> " (+" <> gasText risePay <> " = engine " <> gasText ePay <> " + chainweb " <> gasText nPay <> ")"
            step "    redeem gas: runs on a free gas environment, nothing metered"
            step $ "    rows written: " <> show (length (userRows (maybe [] siteLogs buyA))) <> " by buy gas, "
                <> show (length (userRows (siteLogs payA))) <> " by the payload: "
                <> show (userRows (maybe [] siteLogs buyA <> siteLogs payA))
