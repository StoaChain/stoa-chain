{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.MempoolAdmission
-- License: MIT
-- Stability: experimental
--
-- What the mempool admits, and what it answers when it refuses.
--
-- * Transactions put back into the mempool after a fork, because the block
--   that contained them left the best chain, go through the mempool's own
--   checks ('PureCheckedInsert'), and @--disable-tx-reintro@ turns the
--   reintroduction off. Either way such a transaction is no longer recorded
--   as included in a block, so it can be sent again, and with reintroduction
--   off it is not logged as reintroduced.
--
-- * A transaction that fails a mempool check is refused with the reason, also
--   at log level info, where logging the failure used to throw (and @\/send@
--   answered 500 instead of 400).
--
-- * The mempool refuses a transaction with a signer whose address is not its
--   public key. Block validation does not check that, so this is admission
--   policy only: a node applies it from the moment it runs, without a fork.
--
-- * The mempool refuses code without a Pact expression (empty, blank, only
--   comments) at every height, also below 'StoaAuditFix', from which block
--   validation refuses it too.
--
-- * The gas settings of the node configuration, the minimum gas price
--   (@minGasPrice@, @--min-gas-price@) and the block gas limit
--   (@gasLimitOfBlock@, @--block-gas-limit@), are not misread when they are
--   given as JSON strings (golden files
--   @test/golden/min-gas-price-config-expected.txt@ and
--   @test/golden/block-gas-limit-config-expected.txt@).
--
-- None of this is consensus: the mempool decides what this node accepts and
-- puts into its own blocks, never whether a block is valid.
--
module Chainweb.Test.Stoa.MempoolAdmission
( tests
) where

import Chainweb.BlockHeader (Nonce(..), ParentHeader(..), genesisBlockHeader)
import Chainweb.BlockHeaderDB.Internal (unsafeInsertBlockHeaderDb)
import Chainweb.BlockHeight (BlockHeight(..))
import Chainweb.Chainweb (validatingMempoolConfig)
import Chainweb.Chainweb.Configuration
    (ChainwebConfiguration(..), defaultChainwebConfiguration, pChainwebConfiguration)
import Chainweb.Graph (petersenChainGraph, singletonChainGraph)
import Chainweb.Logger (GenericLogger, genericLogger)
import Chainweb.Mempool.Consensus (MempoolConsensus(..), processFork', reintroLogFunction)
import Chainweb.Mempool.InMem (startInMemoryMempoolTest, withInMemoryMempool)
import Chainweb.Mempool.InMemTypes (InMemConfig(..), defaultMaxPending)
import Chainweb.Mempool.Mempool
import Chainweb.Pact.Service.BlockValidation (pactPreInsertCheck)
import Chainweb.Pact.Service.PactInProcApi (pactMemPoolAccess)
import Chainweb.Pact.Types (MemPoolAccess(..))
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest (Fixture(..), _FailureResponse, mkFixture, send, textContains)
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion, pact5InstantCpmTestVersion)
import Chainweb.Test.Utils (golden, toyChainId, withToyDB)
import Chainweb.Test.Utils.BlockHeader (testBlockHeader)
import Chainweb.Time
import Chainweb.Utils (T2(..), codecEncode, sshow, toText)
import Chainweb.Version
import Chainweb.Version.Guards (stoaAuditFix)
import Chainweb.WebPactExecutionService (PactExecutionService(..), emptyPactExecutionService)

import Control.Concurrent.MVar (newEmptyMVar, newMVar)
import Control.Exception (evaluate)
import Control.Lens (set, (&), (?~), (^?!))
import Control.Monad (forM_, void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Resource (runResourceT)

import Data.Aeson qualified as Aeson
import Data.Aeson.Types qualified as Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SB
import Data.Either (isLeft)
import Data.HashSet qualified as HS
import Data.IORef
import Data.LogMessage (LogFunction)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Vector qualified as V

import Network.HTTP.Types.Status (badRequest400)

import Options.Applicative qualified as O

import Pact.Core.ChainData qualified as PCD
import Pact.Core.Command.Client (mkCommandWithDynKeys')
import Pact.Core.Command.Types (Command, Payload(..), StableEncoding(..), siAddress)
import Pact.Core.Gas.Types qualified as Pact5Gas
import Pact.JSON.Encode qualified as J

import PropertyMatchers ((?))
import PropertyMatchers qualified as P

import Servant.Client (responseBody, responseStatusCode)

import System.LogLevel (LogLevel(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: RocksDb -> TestTree
tests rdb = testGroup "Chainweb.Test.Stoa.MempoolAdmission"
    [ testGroup "transactions reintroduced after a fork"
        [ reintroChecksTest
        , uncheckedInsertControl
        , checkedInsertControl
        , unmarkTest
        , reintroSwitchTest True
        , reintroSwitchTest False
        , resendTest True
        , resendTest False
        , reintroLogTest rdb
        ]
    , infoLevelFailureTest
    , testGroup "a signer whose address is not its public key"
        [ signerAddressCheckTest
        , signerAddressSendTest rdb
        ]
    , testGroup "code without a Pact expression"
        [ emptyCodeCheckTest
        , emptyCodeInsertTest
        , emptyCodeSendTest rdb
        ]
    , minGasPriceGolden
    , blockGasLimitGolden
    ]

-- -------------------------------------------------------------------------- --
-- Fixtures

v :: ChainwebVersion
v = pact5InstantCpmTestVersion singletonChainGraph

-- | Another version, for a transaction whose network id is not this one's.
otherV :: ChainwebVersion
otherV = pact5InstantCpmTestVersion petersenChainGraph

chain0 :: ChainId
chain0 = unsafeChainId 0

-- | A logger at the node's default level that renders every message it
-- accepts, as the node's own logger does.
infoLogger :: GenericLogger
infoLogger = genericLogger Info (void . evaluate . T.length)

isPending :: MempoolBackend t -> [t] -> IO [Bool]
isPending mp txs =
    V.toList <$> mempoolMember mp (V.fromList (txHasher (mempoolTxConfig mp) <$> txs))

-- | Mock transactions, in an in-memory mempool whose minimum gas price is
-- 0.001. A transaction with nonce 13 fails the pure pre-insert check (which
-- stands in for the node's chain id, network id and signature count checks),
-- and the pre-insert batch check counts how often it is called.
withMockMempool :: (IORef Int -> MempoolBackend MockTx -> IO a) -> IO a
withMockMempool f = do
    batchCalls <- newIORef (0 :: Int)
    mp <- startInMemoryMempoolTest (mockConfig batchCalls)
    f batchCalls mp

mockConfig :: IORef Int -> InMemConfig MockTx
mockConfig batchCalls = InMemConfig
    { _inmemTxCfg = mockTxConfig
    , _inmemTxBlockSizeLimit = mockBlockGasLimit
    , _inmemTxMinGasPrice = 0.001
    , _inmemMaxRecentItems = 2048
    , _inmemPreInsertPureChecks = \tx ->
        if mockNonce tx == 13 then Left (InsertErrorOther "pure check") else Right tx
    , _inmemPreInsertBatchChecks = \txs -> do
        modifyIORef' batchCalls (+ 1)
        pure (V.map Right txs)
    , _inmemCurrentTxsSize = 1024 * 10
    , _inmemMaxPending = defaultMaxPending
    }

mockTxConfig :: TransactionConfig MockTx
mockTxConfig = TransactionConfig
    mockCodec
    (chainwebTestHasher . codecEncode mockCodec)
    chainwebTestHashMeta
    mockGasPrice
    mockGasLimit
    mockMeta

-- | One of each: a clean transaction, one recorded as included in a block
-- (it fails the duplicate check), and one failing each of the mempool's other
-- checks.
data MockSet = MockSet
    { _msClean :: !MockTx
    , _msIncluded :: !MockTx
    , _msFailing :: ![MockTx]
    }

mockSet :: MempoolBackend MockTx -> IO MockSet
mockSet mp = do
    now <- getCurrentTimeIntegral
    let tx nonce price = MockTx nonce price 100 (TransactionMetadata now (add tenMinutes now))
        tenMinutes = secondsToTimeSpan (Seconds 600)
        included = tx 2 0.01
        badlisted = tx 7 0.01
    mempoolMarkValidated mp (V.singleton included)
    mempoolAddToBadList mp (V.singleton (txHasher mockTxConfig badlisted))
    return MockSet
        { _msClean = tx 1 0.01
        , _msIncluded = included
        , _msFailing =
            [ tx 3 0.0001 -- below the minimum gas price
            , tx 4 0.0010000000001 -- more than 12 decimal places
            , (tx 5 0.01) { mockGasLimit = mockBlockGasLimit + 1 }
            , (tx 6 0.01) { mockMeta = TransactionMetadata epoch (add tenMinutes epoch) } -- expired
            , badlisted
            , tx 13 0.01 -- fails the pure pre-insert check
            ]
        }

-- | A chain's mempool as the node configures it ('validatingMempoolConfig',
-- minimum gas price 0.00001), logging at the node's default level. Its
-- pre-insert batch check fails the test if it is ever called.
withPactMempool :: (MempoolBackend Pact5.UnparsedTransaction -> IO a) -> IO a
withPactMempool = withPactMempoolChecking $ \_ ->
    assertFailure "the pre-insert batch check was called"

-- | 'withPactMempool' with the given pre-insert batch check (the Pact
-- service's part of it).
withPactMempoolChecking
    :: (V.Vector Pact5.UnparsedTransaction -> IO (V.Vector (Maybe InsertError)))
    -> (MempoolBackend Pact5.UnparsedTransaction -> IO a)
    -> IO a
withPactMempoolChecking batchCheck f = do
    pex <- newMVar emptyPactExecutionService
        { _pactPreInsertCheck = \_ txs -> batchCheck txs
        }
    let cfg = validatingMempoolConfig chain0 v 150_000 0.00001 pex
    withInMemoryMempool infoLogger cfg v f

-- -------------------------------------------------------------------------- --
-- Reintroduction after a fork

-- | 'PureCheckedInsert' runs every check of the mempool, the duplicate check
-- included, but not the pre-insert batch check (which would call back into the
-- Pact service that is doing the reintroduction).
reintroChecksTest :: TestTree
reintroChecksTest = testCase "PureCheckedInsert: every mempool check, no batch check" $
    withMockMempool $ \batchCalls mp -> do
        MockSet clean included failing <- mockSet mp
        mempoolInsert mp PureCheckedInsert (V.fromList (clean : included : failing))
        isPending mp [clean] >>= assertEqual "kept" [True]
        isPending mp (included : failing) >>= assertEqual "dropped" (False <$ (included : failing))
        readIORef batchCalls >>= assertEqual "batch check calls" 0

-- | Control: the same transactions through 'UncheckedInsert', which is how
-- they were reintroduced before, are all admitted.
uncheckedInsertControl :: TestTree
uncheckedInsertControl = testCase "control: UncheckedInsert admits all of them" $
    withMockMempool $ \_ mp -> do
        MockSet clean included failing <- mockSet mp
        mempoolInsert mp UncheckedInsert (V.fromList (clean : included : failing))
        isPending mp (clean : included : failing) >>= assertEqual "kept" (True <$ (clean : included : failing))

-- | Control: 'CheckedInsert' does refuse the included transaction, and does
-- call the batch check.
checkedInsertControl :: TestTree
checkedInsertControl = testCase "control: CheckedInsert refuses the included transaction and calls the batch check" $
    withMockMempool $ \batchCalls mp -> do
        MockSet clean included _ <- mockSet mp
        mempoolInsert mp CheckedInsert (V.fromList [clean, included])
        isPending mp [clean, included] >>= assertEqual "kept" [True, False]
        readIORef batchCalls >>= assertEqual "batch check calls" 1

-- | 'mempoolUnmarkValidated' undoes 'mempoolMarkValidated': a transaction
-- recorded as included in a block is refused as a duplicate, and admitted once
-- that record is removed.
unmarkTest :: TestTree
unmarkTest = testCase "mempoolUnmarkValidated: a transaction no longer in a block is admitted again" $
    withMockMempool $ \_ mp -> do
        MockSet _ included _ <- mockSet mp
        mempoolInsert mp CheckedInsert (V.singleton included)
        isPending mp [included] >>= assertEqual "while recorded as included" [False]
        mempoolUnmarkValidated mp (V.singleton included)
        mempoolInsert mp CheckedInsert (V.singleton included)
        isPending mp [included] >>= assertEqual "after mempoolUnmarkValidated" [True]

-- | The fork step of the Pact service's mempool access ('pactMemPoolAccess')
-- on the node's mempool configuration, with reintroduction on or off
-- ('mpcReintroTxs', set from @--tx-reintro@ / @--disable-tx-reintro@).
--
-- With it on, the clean transaction of the block that left the best chain is
-- back in the mempool, and the ones failing a check of the node's mempool are
-- not: below the minimum gas price, another network's, more than 100
-- signatures, a signer whose address is not its key. With it off, none is.
-- Either way, the transaction included by the new best chain leaves the
-- pending set.
--
reintroSwitchTest :: Bool -> TestTree
reintroSwitchTest reintro = testCase name $ withPactMempool $ \mp -> do
    let build nonce = buildCwCmdNoParse v . set cbNonce (Just nonce)
    clean <- build "clean" (defaultCmd chain0)
    cheap <- build "cheap" $ set cbGasPrice (Pact5Gas.GasPrice 0.000_000_01) (defaultCmd chain0)
    foreignNet <- buildCwCmdNoParse otherV $ set cbNonce (Just "foreign") (defaultCmd chain0)
    manySigs <- build "many-sigs"
        $ set cbSigners (replicate 101 (mkEd25519Signer' sender00 [])) (defaultCmd chain0)
    claimsKey <- signerTx "claims-another-key"
            (withAddress (fst sender01) (mkWebAuthnSigner' sender02WebAuthn []))
        >>= either (assertFailure . ("unparsedCommand: " <>)) pure . Pact5.unparsedCommand
    included <- build "included" (defaultCmd chain0)

    -- pending before the fork; the new best chain includes it
    mempoolInsert mp UncheckedInsert (V.singleton included)

    lastParent <- newIORef Nothing
    let failing = [cheap, foreignNet, manySigs, claimsKey]
        mpc = MempoolConsensus
            { mpcMempool = mp
            , mpcLastNewBlockParent = lastParent
            , mpcProcessFork = \_ _ -> pure (V.fromList (clean : failing), V.singleton included)
            , mpcReintroTxs = reintro
            }
    mpaProcessFork (pactMemPoolAccess mpc infoLogger) (genesisBlockHeader v chain0)

    isPending mp [clean] >>= assertEqual "the clean transaction" [reintro]
    isPending mp failing >>= assertEqual "the transactions failing a check" (False <$ failing)
    isPending mp [included] >>= assertEqual "the transaction the new best chain includes" [False]
  where
    name
        | reintro = "--tx-reintro: the clean transaction is reintroduced, the failing ones are not"
        | otherwise = "--disable-tx-reintro: nothing is reintroduced"

-- | A transaction of a block that left the best chain can be sent again, with
-- reintroduction on and with it off: the fork step takes it out of the record
-- of included transactions ('mempoolUnmarkValidated') before anything else.
-- Before the fork, sending it again is refused, as it is in a block. With
-- reintroduction on it is also back in the mempool, through every mempool
-- check, the duplicate check included.
--
resendTest :: Bool -> TestTree
resendTest reintro = testCase name $ do
    batchCalls <- newIORef (0 :: Int)
    let countingBatchCheck txs = do
            modifyIORef' batchCalls (+ 1)
            pure (Nothing <$ txs)
    withPactMempoolChecking countingBatchCheck $ \mp -> do
        orphan <- buildCwCmdNoParse v $ set cbNonce (Just "orphan") (defaultCmd chain0)
        let sendAgain = do
                r <- mempoolInsertCheckVerbose mp (V.singleton orphan)
                pure [ either Left (const (Right ())) e | T2 _ e <- V.toList r ]

        -- its block is on the best chain
        mempoolMarkValidated mp (V.singleton orphan)
        sendAgain >>= assertEqual "sent again while its block is on the best chain"
            [Left InsertErrorDuplicate]

        -- the block leaves the best chain
        lastParent <- newIORef Nothing
        let mpc = MempoolConsensus
                { mpcMempool = mp
                , mpcLastNewBlockParent = lastParent
                , mpcProcessFork = \_ _ -> pure (V.singleton orphan, V.empty)
                , mpcReintroTxs = reintro
                }
        mpaProcessFork (pactMemPoolAccess mpc infoLogger) (genesisBlockHeader v chain0)
        readIORef batchCalls >>= assertEqual "batch checks so far" 0
        isPending mp [orphan] >>= assertEqual "reintroduced" [reintro]
        sendAgain >>= assertEqual "sent again after the fork" [Right ()]
  where
    name
        | reintro = "--tx-reintro: a transaction of a block that left the best chain is reintroduced and can be sent again"
        | otherwise = "--disable-tx-reintro: a transaction of a block that left the best chain can be sent again"

-- | 'processFork'' on a real fork, a genesis block with two children: the
-- block that left the best chain, with one transaction, and the block that
-- joined it. It gets the log function that 'processFork' gives it
-- ('reintroLogFunction'): the reintroduction log line is written with
-- reintroduction on, and not with it off. The transaction is returned for
-- reintroduction either way; the caller decides what to do with it.
--
reintroLogTest :: RocksDb -> TestTree
reintroLogTest rdb = testCase "the reintroduction log line: written with --tx-reintro, not with --disable-tx-reintro" $
    runResourceT $ do
        (g, db) <- withToyDB rdb toyChainId
        liftIO $ do
            let old = testBlockHeader mempty (Nonce 1) (ParentHeader g)
                new = testBlockHeader mempty (Nonce 2) (ParentHeader g)
                orphan = chainwebTestHasher "orphaned"
                txsOf h = pure (if h == old then HS.singleton orphan else HS.empty)
            unsafeInsertBlockHeaderDb db old
            unsafeInsertBlockHeaderDb db new
            forM_ [True, False] $ \reintro -> do
                logged <- newIORef (0 :: Int)
                let counting :: LogFunction
                    counting _ _ = modifyIORef' logged (+ 1)
                (reintroduced, _) <- processFork' (reintroLogFunction reintro counting)
                    db new (Just old) txsOf (const True)
                assertEqual "returned for reintroduction" [orphan] (V.toList reintroduced)
                readIORef logged >>= assertEqual
                    ("log lines with reintroduction " <> if reintro then "on" else "off")
                    (if reintro then 1 else 0)

-- -------------------------------------------------------------------------- --
-- Check failures at log level info

-- | A transaction that fails a mempool check, at the node's default log level,
-- through the three ways in: the @\/send@ check ('mempoolInsertCheckVerbose'),
-- the short-circuiting check ('mempoolInsertCheck') and gossip
-- ('CheckedInsert'). The first 6 bytes of its hash are not UTF-8, which is
-- what made the failure's log line throw.
--
infoLevelFailureTest :: TestTree
infoLevelFailureTest = testCase "a failing transaction at log level info: the reason comes back, the batch is kept" $ do
    logged <- newIORef []
    let logger = genericLogger Info $ \t -> do
            void (evaluate (T.length t))
            atomicModifyIORef' logged (\ls -> (t : ls, ()))
    batchCalls <- newIORef (0 :: Int)
    withInMemoryMempool logger (mockConfig batchCalls) v $ \mp -> do
        now <- getCurrentTimeIntegral
        let tx nonce price = MockTx nonce price 100
                (TransactionMetadata now (add (secondsToTimeSpan (Seconds 600)) now))
            hash = txHasher mockTxConfig
            hashStartIsNotUtf8 t =
                isLeft (T.decodeUtf8' (BS.take 6 (SB.fromShort (unTransactionHash (hash t)))))
            clean = tx 0 0.01
            refusal = InsertErrorUndersized 0.0001 0.001
        cheap <- case filter hashStartIsNotUtf8 [ tx n 0.0001 | n <- [1 .. 1000] ] of
            t : _ -> return t
            [] -> assertFailure "no transaction whose hash does not start with UTF-8"

        r <- mempoolInsertCheckVerbose mp (V.fromList [clean, cheap])
        assertEqual "mempoolInsertCheckVerbose (/send)"
            [(hash clean, Right clean), (hash cheap, Left refusal)]
            [ (h, e) | T2 h e <- V.toList r ]

        r' <- mempoolInsertCheck mp (V.fromList [cheap])
        assertEqual "mempoolInsertCheck"
            (Left (hash cheap, refusal))
            (either (\(T2 h e) -> Left (h, e)) Right r')

        mempoolInsert mp CheckedInsert (V.fromList [cheap, clean])
        isPending mp [clean, cheap] >>= assertEqual "CheckedInsert (gossip)" [True, False]

        let line = T.take 8 (toText (hash cheap)) <> "... failed mempool check. " <> sshow refusal
        ls <- readIORef logged
        assertBool ("the log names the request key: " <> T.unpack line) (any (line `T.isInfixOf`) ls)

-- -------------------------------------------------------------------------- --
-- A signer whose address is not its public key

-- | Like 'buildTextCmd', except that the payload's signers keep each
-- 'CmdSigner''s '_siAddress'. 'mkCommandWithDynKeys', which 'buildTextCmd'
-- goes through, always writes 'Nothing' there.
--
buildTextCmdKeepAddr :: CmdBuilder -> IO (Command T.Text)
buildTextCmdKeepAddr cb = do
    kps <- traverse mkDynKeyPairs (_cbSigners cb)
    now <- do
        Time ts <- getCurrentTimeIntegral @Integer
        pure (PCD.TxCreationTime (fromIntegral (timeSpanToSeconds ts)))
    let pm = PCD.PublicMeta
            { PCD._pmChainId = PCD.ChainId (_cbChainId cb)
            , PCD._pmSender = _cbSender cb
            , PCD._pmGasLimit = _cbGasLimit cb
            , PCD._pmGasPrice = _cbGasPrice cb
            , PCD._pmTTL = _cbTTL cb
            , PCD._pmCreationTime = fromMaybe now (_cbCreationTime cb)
            }
        payload = Payload
            (_cbRPC cb)
            (fromMaybe "signer-address" (_cbNonce cb))
            (StableEncoding pm)
            (_csSigner <$> _cbSigners cb)
            Nothing
            (Just (PCD.NetworkId (sshow v)))
    fmap T.decodeUtf8 <$> mkCommandWithDynKeys' kps (J.encodeStrict payload)

-- | A transaction whose gas sender00 pays, with one more signer.
signerTx :: T.Text -> CmdSigner -> IO (Command T.Text)
signerTx nonce signer = buildTextCmdKeepAddr
    $ set cbNonce (Just nonce)
    $ set cbSigners [signer, mkEd25519Signer' sender00 []]
    $ defaultCmd chain0

withAddress :: T.Text -> CmdSigner -> CmdSigner
withAddress a = csSigner . siAddress ?~ a

-- | The refusal, with the text Pact already uses when an ED25519 signer's
-- address is not its key.
addressRefused :: InsertError
addressRefused = InsertErrorInvalidSigs "address does not match pubkey"

-- | The node's pure pre-insert check ('validatingMempoolConfig'), which runs
-- for @\/send@, gossip and reintroduction.
signerAddressCheckTest :: TestTree
signerAddressCheckTest = testCase "the node's pre-insert check refuses it, and only it" $ do
    pex <- newEmptyMVar
    let check = _inmemPreInsertPureChecks (validatingMempoolConfig chain0 v 150_000 0.00001 pex)
        webAuthn = mkWebAuthnSigner' sender02WebAuthn []
        ed25519 = mkEd25519Signer' sender01 []
        cases =
            [ ("WebAuthn, address = another key", withAddress (fst sender01) webAuthn, Just addressRefused)
            , ("WebAuthn, address = its own key", withAddress (fst sender02WebAuthn) webAuthn, Nothing)
            , ("WebAuthn, no address", webAuthn, Nothing)
            , ("ED25519, address = another key", withAddress (fst sender00) ed25519, Just addressRefused)
            , ("ED25519, address = its own key", withAddress (fst sender01) ed25519, Nothing)
            , ("ED25519, no address", ed25519, Nothing)
            ]
    forM_ cases $ \(name, signer, expected) -> do
        cmd <- signerTx name signer
        tx <- either (assertFailure . ("unparsedCommand: " <>)) pure (Pact5.unparsedCommand cmd)
        assertEqual (T.unpack name) expected (either Just (const Nothing) (check tx))

-- | @\/send@ on a running node: the transaction is refused with 400 and the
-- reason, and the same signer without the address is admitted.
signerAddressSendTest :: RocksDb -> TestTree
signerAddressSendTest rdb = testCase "/send refuses it with 400 and the reason, and admits the signer without the address" $
    runResourceT $ do
        fx <- mkFixture v rdb
        liftIO $ do
            let webAuthn = mkWebAuthnSigner' sender02WebAuthn []
            refused <- signerTx "claims-another-key" (withAddress (fst sender01) webAuthn)
            send fx v chain0 [refused]
                & P.throws ? P.match _FailureResponse ? P.checkAll
                    [ P.fun responseStatusCode ? P.equals badRequest400
                    , P.fun responseBody
                        ? textContains "failed with: Invalid transaction sigs: address does not match pubkey"
                    ]
            admitted <- signerTx "no-address" webAuthn
            send fx v chain0 [admitted]

-- -------------------------------------------------------------------------- --
-- Code without a Pact expression

-- | An @exec@ with the given code, paid by sender00.
codeTx :: ChainwebVersion -> T.Text -> IO (Command T.Text)
codeTx cv code = buildTextCmd cv
    $ set cbNonce (Just ("code-" <> code))
    $ set cbRPC (mkExec' code)
    $ defaultCmd chain0

-- | The node's pure pre-insert check ('validatingMempoolConfig') refuses code
-- without a Pact expression, on a version without 'StoaAuditFix', so below the
-- fork, where block validation still accepts such code. Code with an
-- expression passes, and so does code that does not parse: the later checks
-- refuse that with the parse error.
emptyCodeCheckTest :: TestTree
emptyCodeCheckTest = testCase "the node's pre-insert check refuses code without a Pact expression, below the fork" $ do
    assertBool "the version never reaches StoaAuditFix" (not (stoaAuditFix v chain0 (BlockHeight 10_000_000)))
    pex <- newEmptyMVar
    let check = _inmemPreInsertPureChecks (validatingMempoolConfig chain0 v 150_000 0.00001 pex)
        verdict code = do
            tx <- codeTx v code
                >>= either (assertFailure . ("unparsedCommand: " <>)) pure . Pact5.unparsedCommand
            pure (either Just (const Nothing) (check tx))
    forM_ emptyCodes $ \code ->
        verdict code >>= assertEqual (show code) (Just InsertErrorEmptyCode)
    forM_ otherCodes $ \code ->
        verdict code >>= assertEqual (show code) Nothing
  where
    emptyCodes = ["", "   ", ";; a comment and nothing else", "\n\t ;; one\n ; two\n"]
    otherCodes = ["1", ";; a comment\n(+ 1 2)", "  \"; not a comment\"", "(+ 1"]

-- | Gossip ('CheckedInsert', how the transactions of a peer come in) and the
-- reintroduction after a fork ('PureCheckedInsert') refuse code without a
-- Pact expression too, below the fork: both run the node's pre-insert check.
-- Code with an expression, otherwise the same, is admitted both ways.
emptyCodeInsertTest :: TestTree
emptyCodeInsertTest = testCase "gossip and reintroduction refuse code without a Pact expression too, below the fork" $
    withPactMempoolChecking (\txs -> pure (Nothing <$ txs)) $ \mp ->
        forM_ [CheckedInsert, PureCheckedInsert] $ \how -> do
            let build nonce code = buildCwCmdNoParse v
                    $ set cbNonce (Just (sshow how <> "-" <> nonce))
                    $ set cbRPC (mkExec' code)
                    $ defaultCmd chain0
            noCode <- build "empty" ""
            commentOnly <- build "comment" ";; a comment and nothing else"
            withExpression <- build "expression" "1"
            mempoolInsert mp how (V.fromList [noCode, commentOnly, withExpression])
            isPending mp [noCode, commentOnly, withExpression]
                >>= assertEqual (show how) [False, False, True]

-- | @/send@ below the 'StoaAuditFix' height, on the version that reaches it
-- at 20: code without a Pact expression is refused with 400 and the reason,
-- although block validation still accepts it there, as the Pact service's own
-- admission check (the fork's rule) shows.
emptyCodeSendTest :: RocksDb -> TestTree
emptyCodeSendTest rdb = testCase "/send refuses code without a Pact expression below the fork height, with 400 and the reason" $
    runResourceT $ do
        fx <- mkFixture vt rdb
        liftIO $ do
            cmd <- codeTx vt ";; nothing but a comment"
            tx <- either (assertFailure . ("unparsedCommand: " <>)) pure (Pact5.unparsedCommand cmd)
            let pactQueue = _cutFixture fx ^?! CutFixture.fixturePactQueues . atChain chain0
            pactPreInsertCheck (V.singleton tx) pactQueue
                >>= assertEqual "the fork's rule, below the height" [Nothing] . V.toList
            send fx vt chain0 [cmd]
                & P.throws ? P.match _FailureResponse ? P.checkAll
                    [ P.fun responseStatusCode ? P.equals badRequest400
                    , P.fun responseBody ? textContains "failed with: Transaction code is empty"
                    ]
  where
    vt = auditFixTransitionCpmTestVersion petersenChainGraph

-- -------------------------------------------------------------------------- --
-- The gas settings in the node configuration

-- | A gas setting of the node configuration for a fixed list of JSON inputs:
-- what the configuration file and the command line give for each, next to the
-- node's plain decoder for the setting's type, which reads JSON strings the way
-- Pact 4 did.
--
-- They differ exactly on the strings that Pact 4 misreads: one that is exactly
-- a JSON number the setting can take is read as that number, and one that is
-- not, but starts with a number, is rejected.
--
configGolden
    :: forall a. (Aeson.FromJSON a, Show a, J.Encode a)
    => String
        -- ^ the name of the golden file
    -> Aeson.Key
        -- ^ the key in the configuration file
    -> String
        -- ^ the command line option
    -> (ChainwebConfiguration -> a)
    -> [T.Text]
    -> TestTree
configGolden goldenName configKey cliOption getter inputs = golden goldenName
    $ pure $ BL.fromStrict $ T.encodeUtf8 $ T.unlines $ concatMap render inputs
  where
    render input =
        [ input
        , "  configuration file: " <> outcome (configFile input)
        , "  command line:       " <> outcome (commandLine input)
        , "  plain decoder:      " <> outcome (plainDecoder input)
        ]

    outcome :: Either String a -> T.Text
    outcome (Right p) = "accepted " <> sshow p <> ", printed as "
        <> T.decodeUtf8 (BL.toStrict (Aeson.encode (J.toJsonViaEncode p)))
    outcome (Left e) = "rejected: " <> T.pack e

    json :: T.Text -> Either String Aeson.Value
    json = Aeson.eitherDecodeStrict' . T.encodeUtf8

    configFile input = do
        val <- json input
        f <- Aeson.parseEither (Aeson.parseJSON @(ChainwebConfiguration -> ChainwebConfiguration))
            (Aeson.object [configKey Aeson..= val])
        pure (getter (f (defaultChainwebConfiguration v)))

    commandLine input =
        case O.execParserPure O.defaultPrefs (O.info pChainwebConfiguration mempty)
                [cliOption, T.unpack input] of
            O.Success f -> Right (getter (f (defaultChainwebConfiguration v)))
            O.Failure failure ->
                Left (takeWhile (/= '\n') (fst (O.renderFailure failure "chainweb-node")))
            O.CompletionInvoked _ -> Left "completion invoked"

    plainDecoder input = json input >>= Aeson.parseEither (Aeson.parseJSON @a)

minGasPriceGolden :: TestTree
minGasPriceGolden = configGolden "min-gas-price-config" "minGasPrice" "--min-gas-price"
    _configMinGasPrice minGasPriceInputs

blockGasLimitGolden :: TestTree
blockGasLimitGolden = configGolden "block-gas-limit-config" "gasLimitOfBlock" "--block-gas-limit"
    _configBlockGasLimit blockGasLimitInputs

blockGasLimitInputs :: [T.Text]
blockGasLimitInputs =
    -- JSON numbers
    [ "2000000", "1600000", "1e6", "1E3", "1.6e6", "2000000.0", "1999999.5", "1.5", "2.5"
    , "0", "-1", "99999999999999999999999", "1e30"
    -- JSON strings that are exactly a JSON number
    , "\"2000000\"", "\"1e6\"", "\"1E3\"", "\"1.6e6\"", "\"2.0e6\"", "\"2000000.0\"", "\"0\""
    , "\"-5\"", "\"1.5\"", "\"2000000.5\"", "\"1e-3\""
    -- JSON strings that are not
    , "\"12abc\"", "\"1.\"", "\"1. 5\"", "\"1.;x\"", "\"5 \"", "\" 5\"", "\"+1\"", "\"0x10\""
    , "\"abc\"", "\"\""
    -- Pact integer objects, other JSON values, and no JSON at all
    , "{\"int\":2000000}", "{\"int\":\"2000000\"}", "{\"int\":2.5}", "{\"decimal\":\"1.5\"}"
    , "null", "true", "[1]", "abc"
    ]

minGasPriceInputs :: [T.Text]
minGasPriceInputs =
    -- JSON numbers
    [ "0.00000001", "1e-8", "1.0e-8", "1E-8", "0.000000010", "0", "1", "0.1", "1e-20", "-1e-8"
    , "123456789012345678901234567890.5"
    -- JSON strings that are exactly a JSON number
    , "\"0.00000001\"", "\"1e-8\"", "\"1.0e-8\"", "\"1E-8\"", "\"0.1e1\"", "\"0.000000010\""
    , "\"0.000000000001\"", "\"0.000000009\"", "\"0\"", "\"-0.1\""
    -- JSON strings that are not
    , "\"12abc\"", "\"1.\"", "\"1. 5\"", "\"1.5;x\"", "\"5 \"", "\" 5\"", "\"+1\"", "\".5\""
    , "\"abc\"", "\"\""
    -- other JSON values, and no JSON at all
    , "{\"decimal\":\"1\"}", "null", "true", "[1]", "abc"
    ]
