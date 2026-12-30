{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.ModuleCache
--
-- The checkpointer's cache of decoded modules ('Chainweb.Pact.Backend.DbCache')
-- changes no result and no gas:
--
-- * the same blocks, run by a checkpointer with the cache and by one without
--   it, give the same outputs and the same gas, across module upgrades (in a
--   block of their own and inside the transaction that calls the module),
--   a rewind past an upgrade, and a different upgrade on the new fork;
-- * a module that many blocks use is decoded once;
-- * two chains sharing one cache (as the node's chains do), used at the same
--   time, each get their own chain's modules;
-- * the cache itself: keyed by the stored bytes, bounded (least recently used
--   entries go first), off at limit 0, safe from many threads.
--
module Chainweb.Test.Stoa.ModuleCache
( tests
) where

import Control.Concurrent.Async (forConcurrently, forConcurrently_)
import Control.Concurrent.MVar (readMVar)
import Control.Monad (forM, forM_, replicateM, unless)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (runResourceT)
import Control.Lens (view)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.IORef (readIORef)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Streaming.Prelude qualified as Stream

import Chainweb.BlockHeader
import Chainweb.BlockHeight (BlockHeight)
import Chainweb.Graph (singletonChainGraph)
import Chainweb.Logger (GenericLogger, genericLogger)
import Chainweb.MerkleLogHash
import Chainweb.MerkleUniverse (ChainwebMerkleHashAlgorithm)
import Chainweb.Pact.Backend.DbCache
import Chainweb.Pact.Backend.Types
import Chainweb.Pact.Types (RunnableBlock(..))
import Chainweb.Pact.PactService.Checkpointer.Internal qualified as Checkpointer
import Chainweb.Pact5.Backend.ChainwebPactDb (Pact5Db(doPact5DbTransaction))
import Chainweb.Pact5.Types (emptyCapState)
import Chainweb.Test.Pact5.Utils (withTempSQLiteResource)
import Chainweb.Test.TestVersions (pact5CheckpointerTestVersion)
import Chainweb.Time
import Chainweb.Utils (fromJuste)
import Chainweb.Utils.Serialization (runGetS, runPutS)
import Chainweb.Version

import Data.MerkleLog (MerkleNodeType(..), merkleRoot, merkleTree)
import Numeric.AffineSpace

import Pact.Core.Builtin (CoreBuiltin)
import Pact.Core.ChainData qualified as PCD
import Pact.Core.Command.Types (ParsedCode(..), parsePact)
import Pact.Core.Compile (CompileValue(..))
import Pact.Core.Evaluate (EvalResult(..), Info, MsgData(..), RawCode(..), evalExec)
import Pact.Core.Gas
import Pact.Core.Hash (defaultPactHash)
import Pact.Core.Namespace (NamespacePolicy(..))
import Pact.Core.PactValue
import Pact.Core.Persistence
import Pact.Core.SPV (noSPVSupport)

import System.LogLevel (LogLevel(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa: the cache of decoded modules changes no result and no gas"
    [ testCaseSteps "with and without the cache: the same outputs and gas across upgrades and a rewind" upgradesAndRewind
    , testCase "a module that many blocks use is decoded once" decodedOnce
    , testCase "two chains sharing one cache at the same time each get their own modules" twoChains
    , testCase "the cache is keyed by the stored bytes" keyedByBytes
    , testCase "the cache keeps within its limit, dropping the least recently used entry" boundedLru
    , testCase "a limit of 0 keeps nothing" disabledKeepsNothing
    , testCase "many threads at once get the decoder's result" manyThreads
    ]

-- -------------------------------------------------------------------------- --
-- Blocks through a real checkpointer

testVer :: ChainwebVersion
testVer = pact5CheckpointerTestVersion singletonChainGraph

cid :: ChainId
cid = unsafeChainId 0

gh :: BlockHeader
gh = genesisBlockHeader testVer cid

quietLogger :: GenericLogger
quietLogger = genericLogger Error (\_ -> return ())

-- | A checkpointer on a fresh SQLite file, with a module cache of the given
-- limit, extended with the genesis block.
withCheckpointer :: Int -> (Checkpointer GenericLogger -> IO a) -> IO a
withCheckpointer limit act = do
    cache <- newDbCache limit
    withCheckpointerSharing cache act

-- | A checkpointer as 'withCheckpointer', with the given (shared) module cache.
withCheckpointerSharing
    :: DbCache (ModuleData CoreBuiltin Info) -> (Checkpointer GenericLogger -> IO a) -> IO a
withCheckpointerSharing cache act = runResourceT $ do
    sql <- withTempSQLiteResource
    liftIO $ do
        cp <- Checkpointer.initCheckpointerResourcesWith cache sql DoNotPersistIntraBlockWrites quietLogger testVer cid
        ((), ()) <- Checkpointer.restoreAndSave cp Nothing $ Stream.yield $ Pact5RunnableBlock $ \_ _ hndl ->
            return (((), gh), hndl)
        act cp

-- | What a block's transaction gave: its outputs, or its error, and its gas.
data Outcome = Outcome Text MilliGas
    deriving (Eq, Show)

-- | Craft a block header from a block's writes, so that two forks with
-- different writes get different headers.
headerFor :: ParentHeader -> [TxLog ByteString] -> Text -> IO BlockHeader
headerFor ph txLogs code = do
    let tree = merkleTree @ChainwebMerkleHashAlgorithm @ByteString
            ( InputNode (T.encodeUtf8 code)
            : [ TreeNode $ merkleRoot $ merkleTree
                [ InputNode (T.encodeUtf8 (_txDomain l))
                , InputNode (T.encodeUtf8 (_txKey l))
                , InputNode (_txValue l)
                ]
              | l <- txLogs
              ])
        root = runPutS $ encodeMerkleLogHash $ MerkleLogHash $ merkleRoot tree
    payloadHash <- runGetS decodeBlockPayloadHash root
    return $ newBlockHeader
        (_versionForkNumber (_chainwebVersion ph))
        mempty
        payloadHash
        (Nonce 0)
        (view blockCreationTime (_parentHeader ph) .+^ TimeSpan (1_000_000 :: Micros))
        ph

publicDataAt :: BlockHeight -> PCD.PublicData
publicDataAt h = PCD.PublicData
    { PCD._pdPublicMeta = PCD.PublicMeta
        { PCD._pmChainId = PCD.ChainId "0"
        , PCD._pmSender = "sender00"
        , PCD._pmGasLimit = GasLimit (Gas 1_000_000)
        , PCD._pmGasPrice = GasPrice 0.000_1
        , PCD._pmTTL = PCD.TTLSeconds 300
        , PCD._pmCreationTime = PCD.TxCreationTime 0
        }
    , PCD._pdBlockHeight = fromIntegral h
    , PCD._pdBlockTime = 0
    , PCD._pdPrevBlockHash = ""
    }

-- | Evaluate one transaction's code on the given database, on the table gas
-- model; its outputs (or error) and gas.
evalTx :: PactDb CoreBuiltin Info -> BlockHeight -> Text -> IO (Outcome, [TxLog ByteString])
evalTx pdb bh code = do
    pc <- either (\e -> assertFailure ("parse: " <> show e)) return (parsePact code)
    ge <- mkTableGasEnv (MilliGasLimit (MilliGas 1_000_000_000_000)) GasLogsDisabled
    r <- evalExec (RawCode (_pcCode pc)) Transactional pdb noSPVSupport ge S.empty SimpleNamespacePolicy
        (publicDataAt bh)
        MsgData { mdData = PObject mempty, mdHash = defaultPactHash, mdSigners = [], mdVerifiers = [] }
        emptyCapState
        (_pcExps pc)
    mg <- readIORef (_geGasRef ge)
    return $ case r of
        Left e -> (Outcome ("error: " <> T.pack (show e)) mg, [])
        Right er -> (Outcome (T.pack (show (map render (_erOutput er)))) mg, _erLogs er)
  where
    render (InterpretValue v _) = T.pack (show v)
    render _ = "-"

-- | Rewind to the parent and run one block per code; the blocks' outcomes and
-- headers.
runBlocks :: Checkpointer GenericLogger -> ParentHeader -> [Text] -> IO [(Outcome, BlockHeader)]
runBlocks cp parent codes = do
    ((), outcomes) <- Checkpointer.restoreAndSave cp (Just parent) $ forM_ codes $ \code ->
        Stream.yield $ Pact5RunnableBlock $ \db ph hndl ->
            doPact5DbTransaction db hndl Nothing $ \txdb -> do
                let bh = succ (view blockHeight (_parentHeader (fromJuste ph)))
                (o, logs) <- evalTx txdb bh code
                hdr <- headerFor (fromJuste ph) logs code
                return ([(o, hdr)], hdr)
    return outcomes

-- | Run one transaction at the given parent without saving anything.
readAt :: Checkpointer GenericLogger -> ParentHeader -> Text -> IO Outcome
readAt cp ph code = do
    h <- Checkpointer.readFrom cp (Just ph) Pact5T $ \db hndl ->
        fst <$> doPact5DbTransaction db hndl Nothing (\txdb ->
            fst <$> evalTx txdb (succ (view blockHeight (_parentHeader ph))) code)
    case h of
        Historical o -> return o
        NoHistory -> assertFailure "readFrom: no history"

modV :: Integer -> Text
modV n = "(module m G (defcap G () true) (defun v () " <> T.pack (show n) <> ") (defun w () (+ (v) 100)))"

bigMod :: Text
bigMod = "(module big G (defcap G () true) "
    <> T.unwords [ "(defun f" <> T.pack (show j) <> " (a:integer) (if (> a " <> T.pack (show j) <> ") (+ a 1) (* a 2)))" | j <- [0 :: Int .. 299] ]
    <> ")"

-- | The scenario, on one checkpointer: every block's outcome, then the reads
-- at every parent of the final fork.
scenario :: Checkpointer GenericLogger -> IO ([Outcome], [Outcome], DbCacheStats)
scenario cp = do
    -- fork 1: deploy, call, upgrade in its own block, call, upgrade and call in one transaction, call
    fork1 <- runBlocks cp (ParentHeader gh)
        [ modV 1 <> " " <> bigMod
        , "[(m.v) (m.w) (big.f7 3)]"
        , modV 2
        , "[(m.v) (m.w) (big.f9 30)]"
        , modV 3 <> " [(m.v) (m.w)]"
        , "[(m.v) (m.w) (big.f1 1)]"
        ]
    let hdr i = ParentHeader (snd (fork1 !! i))
    -- fork 2: rewind to just after the first call (before any upgrade), call, a different upgrade, call
    fork2 <- runBlocks cp (hdr 1)
        [ "[(m.v) (m.w) (big.f2 0)]"
        , modV 7
        , "[(m.v) (m.w)]"
        ]
    -- reads at earlier blocks of the old fork's ancestors and on the new fork
    atReads <- forM (ParentHeader gh : hdr 0 : hdr 1 : map (ParentHeader . snd) fork2) $ \ph ->
        readAt cp ph "(m.v)"
    st <- cacheStats =<< readMVar (cpModuleCacheVar cp)
    return (map fst (fork1 ++ fork2), atReads, st)

upgradesAndRewind :: (String -> IO ()) -> Assertion
upgradesAndRewind step = do
    (off, offReads, offStats) <- withCheckpointer 0 scenario
    (on, onReads, onStats) <- withCheckpointer defaultModuleCacheLimit scenario
    step $ "without the cache: " <> show offStats <> "; with it: " <> show onStats
    assertEqual "every block: the same outputs and gas" off on
    assertEqual "every read at an earlier block: the same outputs and gas" offReads onReads
    let values = [ t | Outcome t _ <- on ]
    step $ "outputs: " <> show values
    assertBool "the calls see the module of their own fork and height"
        (and (zipWith T.isInfixOf
            ["", "LInteger 1", "", "LInteger 2", "LInteger 3", "LInteger 3", "LInteger 1", "", "LInteger 7"]
            values))
    let readTexts = [ t | Outcome t _ <- onReads ]
    step $ "reads: " <> show readTexts
    assertBool "the reads see the module of their block"
        (and (zipWith T.isInfixOf
            ["error", "LInteger 1", "LInteger 1", "LInteger 1", "LInteger 7", "LInteger 7"]
            readTexts))
    assertEqual "without the cache nothing is kept" 0 (_dbCacheStatsCount offStats)
    assertBool "with the cache, modules were served from it" (_dbCacheStatsHits onStats > 0)

decodedOnce :: Assertion
decodedOnce = withCheckpointer defaultModuleCacheLimit $ \cp -> do
    _ <- runBlocks cp (ParentHeader gh) (modV 1 <> " " <> bigMod : replicate 20 "[(m.v) (big.f5 6)]")
    st <- updateCacheStats =<< readMVar (cpModuleCacheVar cp)
    -- the deploy block writes both modules; the first call block decodes each
    -- once, the 19 later ones are served from the cache
    assertEqual "two modules decoded once each" 2 (_dbCacheStatsMisses st)
    assertEqual "the later blocks hit the cache" (2 * 19) (_dbCacheStatsHits st)
    assertEqual "two entries" 2 (_dbCacheStatsCount st)

twoChains :: Assertion
twoChains = do
    -- one cache for both, as the node shares one between its chains
    shared <- newDbCache defaultModuleCacheLimit
    rs <- forConcurrently [41 :: Integer, 42] $ \value ->
        withCheckpointerSharing shared $ \cp -> do
            -- the same module name, different contents, on each chain
            outs <- runBlocks cp (ParentHeader gh) (modV value : replicate 30 "(m.v)")
            return (value, map fst (drop 1 outs))
    forM_ rs $ \(value, outcomes) -> do
        assertEqual "thirty calls" 30 (length outcomes)
        forM_ outcomes $ \(Outcome t _) ->
            unless (("LInteger " <> T.pack (show value)) `T.isInfixOf` t) $
                assertFailure ("a chain saw another chain's module: " <> T.unpack t)

-- -------------------------------------------------------------------------- --
-- The cache itself

decodeLen :: ByteString -> Maybe Int
decodeLen = Just . B8.length

keyedByBytes :: Assertion
keyedByBytes = do
    c <- newDbCache defaultModuleCacheLimit
    rs <- forM [("m", "aaaa"), ("m", "bbbbbb"), ("m", "aaaa"), ("n", "aaaa")] $ \(name, b) ->
        lookupOrDecode c name b decodeLen
    assertEqual "each lookup gives its own bytes' value" [Just 4, Just 6, Just 4, Just 4] rs
    st <- cacheStats c
    assertEqual "a different name or different bytes is a different entry" 3 (_dbCacheStatsCount st)
    assertEqual "the repeated name and bytes hit" 1 (_dbCacheStatsHits st)

boundedLru :: Assertion
boundedLru = do
    let entry = 100
        limit = 3 * entry * decodedBytesPerStoredByte
        bytes i = B8.pack (show (i :: Int) <> replicate (entry - length (show i)) 'x')
    c <- newDbCache limit
    forM_ [1, 2, 3] $ \i -> lookupOrDecode c "m" (bytes i) decodeLen
    _ <- lookupOrDecode c "m" (bytes 1) decodeLen   -- 1 is now the most recently used
    _ <- lookupOrDecode c "m" (bytes 4) decodeLen   -- over the limit: 2 goes
    st <- updateCacheStats c
    assertEqual "three entries" 3 (_dbCacheStatsCount st)
    assertBool "within the limit" (_dbCacheStatsSize st <= limit)
    forM_ [1, 3, 4] $ \i -> lookupOrDecode c "m" (bytes i) decodeLen
    st' <- updateCacheStats c
    assertEqual "1, 3 and 4 stayed" (3, 0) (_dbCacheStatsHits st', _dbCacheStatsMisses st')
    _ <- lookupOrDecode c "m" (bytes 2) decodeLen
    st'' <- updateCacheStats c
    assertEqual "2 was dropped" (0, 1) (_dbCacheStatsHits st'', _dbCacheStatsMisses st'')

disabledKeepsNothing :: Assertion
disabledKeepsNothing = do
    c <- disabledDbCache
    rs <- replicateM 3 (lookupOrDecode c "m" "abc" decodeLen)
    assertEqual "the decoder's result" (replicate 3 (Just 3)) rs
    st <- cacheStats c
    assertEqual "nothing kept, nothing counted" (0, 0, 0) (_dbCacheStatsCount st, _dbCacheStatsHits st, _dbCacheStatsMisses st)

manyThreads :: Assertion
manyThreads = do
    let limit = 20 * 64 * decodedBytesPerStoredByte
        bytes i = B8.pack (replicate (1 + i `mod` 64) (toEnum (97 + i `mod` 26)))
    c <- newDbCache limit
    forConcurrently_ [1 .. 8 :: Int] $ \t ->
        forM_ [1 .. 2000 :: Int] $ \i -> do
            let b = bytes (i * t)
            r <- lookupOrDecode c (T.pack (show ((i * t) `mod` 7))) b decodeLen
            unless (r == Just (B8.length b)) $ assertFailure "a thread got another value"
    st <- cacheStats c
    assertBool "within the limit" (_dbCacheStatsSize st <= limit)
