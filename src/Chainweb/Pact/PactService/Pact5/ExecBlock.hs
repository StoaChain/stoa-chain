{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE ViewPatterns #-}

module Chainweb.Pact.PactService.Pact5.ExecBlock
    ( runCoinbase
    , continueBlock
    , execExistingBlock
    , validateRawChainwebTx
    , validateParsedChainwebTx
    , pact5BlockEngine
    ) where

import Chainweb.BlockHeader
import Chainweb.BlockHeight
import Chainweb.Logger
import Chainweb.Mempool.Mempool(pact5RequestKeyToTransactionHash, InsertError (..))
import Chainweb.Miner.Pact
import Chainweb.Pact5.Backend.ChainwebPactDb (Pact5Db(doPact5DbTransaction))
import Chainweb.Pact5.SPV qualified as Pact5
import Chainweb.Pact.Types
import Chainweb.Pact5.Transaction
import Chainweb.Pact5.TransactionExec
import Chainweb.Pact5.Types
import Chainweb.Payload
import Chainweb.Payload.PayloadStore
import Chainweb.ForkState (ForkNumber(..))
import Chainweb.Pact.NumberBounds (checkCommandGas)
import Chainweb.Utils
import Chainweb.Version
import Chainweb.Version.Guards
import Chainweb.Pact.PactService.ExecBlock (BlockEngine(..))
import Chainweb.Pact.PactService.ExecBlock qualified as Hub
import Control.Lens
import Control.Monad
import Control.Monad.Except
import Control.Monad.IO.Class
import Control.Monad.Reader
import Control.Monad.State.Strict
import Data.ByteString (ByteString)
import Data.Coerce
import Data.Decimal
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Void
import Pact.Core.ChainData hiding (ChainId)
import Chainweb.Pact.Gas (GasLimit, GasPrice(..), ParsedDecimal(..))
import Pact.Core.Command.Types qualified as Pact5
import Pact.Core.Command.RPC qualified as PactRPC
import Pact.Core.Persistence qualified as Pact5
import Pact.Core.Hash
import Control.Exception.Safe
import qualified Pact.Core.Gas as Pact5
import qualified Pact.JSON.Encode as J
import Utils.Logging.Trace
import qualified Pact.Core.Gas as P
import qualified Data.Text.Encoding as T
import qualified Data.HashMap.Strict as HashMap
import qualified Chainweb.Pact5.Backend.ChainwebPactDb as Pact5
import qualified Chainweb.Pact5.Transaction as Pact5
import qualified Chainweb.Pact5.Validations as Pact5
import Pact.Core.Pretty qualified as Pact5
import qualified Data.ByteString.Short as SB
import qualified Pact.Core.Hash as Pact5
import System.LogLevel
import qualified Data.Aeson as Aeson
import Chainweb.Pact5.NoCoinbase
import qualified Pact.Core.Errors as Pact5
import qualified Pact.Core.Evaluate as Pact5
import Chainweb.Pact.Backend.Types
import qualified Pact.Core.ChainData as Pact5

runCoinbase
    :: (Logger logger)
    => Miner
    -> PactBlockM Pact5 logger tbl (Either Pact5CoinbaseError (Pact5.CommandResult [Pact5.TxLog ByteString] Void))
runCoinbase miner = do
    isGenesis <- view psIsGenesis
    if isGenesis
    then return $ Right noCoinbase
    else do
      logger <- view (psServiceEnv . psLogger)
      v <- view chainwebVersion
      txCtx <- TxContext <$> view psParentHeader <*> pure miner

      let reward = _versionMinerReward v

      -- the coinbase request key is not passed here because TransactionIndex
      -- does not contain coinbase transactions
      pactTransaction Nothing $ \db ->
        applyCoinbase logger db reward txCtx

-- | Continue adding transactions to an existing block. Pact-5 arm wrapper
-- over the engine-neutral hub assembler.
continueBlock
    :: (Logger logger, CanReadablePayloadCas tbl)
    => MemPoolAccess
    -> BlockInProgress Pact5
    -> PactBlockM Pact5 logger tbl (BlockInProgress Pact5)
continueBlock = Hub.continueBlock pact5BlockEngine

execExistingBlock
  :: (CanReadablePayloadCas tbl, Logger logger)
  => BlockHeader
  -> CheckablePayload
  -> PactBlockM Pact5 logger tbl (P.Gas, PayloadWithOutputs)
execExistingBlock = Hub.execExistingBlock pact5BlockEngine

-- | The single Pact-5 instantiation of the engine-neutral 'BlockEngine' seam.
-- Each field is the Pact-5 operation the hub assembler invokes on engine
-- values; everything consensus-shaped (the refill loop, block-gas accounting,
-- badlisting, validation ordering and payload framing) lives in the hub and is
-- shared by construction.
pact5BlockEngine :: Logger logger => BlockEngine Pact5 logger tbl
pact5BlockEngine = BlockEngine
  { bePactVersion = Pact5T
  , beDecodeTransaction = \v cid bh bs -> either (Left . T.pack) Right $ do
      -- from StoaAuditFix on, a transaction whose size and numbers cannot
      -- fit its gas limit is refused before it is parsed
      when (stoaAuditFix v cid bh) $ checkCommandGas bs
      codecDecode payloadCodec bs
  , beValidateRaw = validateRawChainwebTx
  , beValidateParsed = validateParsedChainwebTx
  , beApplyCoinbase = \miner -> runCoinbase miner >>= \case
      Left err -> return (Left err)
      Right r -> return (Right (absurd <$> r))
  , beApplyCmd = applyPactCmd
  , beTxHash = pact5RequestKeyToTransactionHash . Pact5.RequestKey . Pact5._cmdHash
  , beTxPayloadText = T.decodeUtf8 . SB.fromShort . view (Pact5.cmdPayload . Pact5.payloadBytes)
  , beResultRequestKeyHash = pact5RequestKeyToTransactionHash . view Pact5.crReqKey
  , beResultGas = Pact5._crGas
  , beToEngineGasLimit = Pact5.GasLimit . Pact5.Gas . fromIntegral
  , beFromEngineGasLimit = \gl -> fromIntegral @Pact5.SatWord @GasLimit (gl ^. Pact5._GasLimit . to Pact5._gas)
  , beCoinbaseException = CoinbaseFailure . Pact5CoinbaseFailure
  , beBuyGasFailure = Pact5BuyGasFailure
  , bePrettyGasPurchaseFailure = prettyPact5GasPurchaseFailure
  , beValidationException = Pact5TransactionValidationException . fmap (\(tx, t) -> (Pact5._cmdHash tx, t))
  }


addGas :: Pact5.Gas -> Pact5.Gas -> Pact5.Gas
addGas (Pact5.Gas a) (Pact5.Gas b) = Pact5.Gas (a + b)

-- Apply a Pact command in the current block.
-- This function completely ignores timeouts!
applyPactCmd
  :: (Traversable t, Logger logger)
  => PactBlockEnv logger Pact5 tbl
  -> Miner -> TxIdxInBlock -> Pact5.Transaction
  -> StateT
    (BlockHandle Pact5, t P.GasLimit)
    (ExceptT Pact5GasPurchaseFailure IO)
    (Pact5.CommandResult [Pact5.TxLog ByteString] (Pact5.PactError Pact5.Info))
applyPactCmd env miner txIdxInBlock tx = StateT $ \(blockHandle, blockGasRemaining) -> do
  -- we set the command gas limit to the minimum of its original value and the remaining gas in the block
  -- this way Pact never uses more gas than remains in the block, and the tx fails otherwise
  let alteredTx = (view payloadObj <$> tx) & Pact5.cmdPayload . Pact5.pMeta . pmGasLimit %~ maybe id min (blockGasRemaining ^? traversed)
  resultOrGasError <- liftIO $ runReaderT
    (unsafeApplyPactCmd blockHandle
      (addGas
        (initialGasOf (_chainwebVersion env) (Chainweb.Version._chainId env)
          (env ^. psParentHeader . parentHeader . blockHeight)
          (env ^. psParentHeader . parentHeader . blockForkNumber)
          tx)
        (numberGasOf (_chainwebVersion env) (Chainweb.Version._chainId env)
          (env ^. psParentHeader . parentHeader . blockHeight + 1)
          tx))
      alteredTx)
    env
  case resultOrGasError of
    Left err -> throwError err
    Right (result, nextHandle)
      -- if there is a fixed remaining amount of gas in the block
      | Just blockGas <- blockGasRemaining ^? traversed
      -- and the transaction gas limit is more than that
      , let txGasLimit = tx ^. Pact5.cmdPayload . payloadObj . Pact5.pMeta . pmGasLimit
      , txGasLimit > blockGas
      -- then the transaction is not allowed to fail, or it would consume more gas than remains in the block
      , Pact5.PactResultErr _ <- Pact5._crResult result
      -> throwM $ BlockGasLimitExceeded (fromIntegral $ txGasLimit ^. Pact5._GasLimit . to Pact5._gas)
      | otherwise -> do
        let subtractGasLimit limit subtrahend =
              let limitGas = limit ^. Pact5._GasLimit
              in if limitGas < subtrahend
              -- this should be impossible.
              -- we never allow a transaction to run with a gas limit higher than the block gas limit.
              then internalError $
                "subtractGasLimit: transaction ran with higher gas limit than block gas limit: " <>
                sshow subtrahend <> " > " <> sshow limit
              else pure $ Pact5.GasLimit $ Pact5.Gas (Pact5._gas limitGas - Pact5._gas subtrahend)
        blockGasRemaining' <-
          traverse (`subtractGasLimit` (Pact5._crGas result)) blockGasRemaining
        return (result, (nextHandle, blockGasRemaining'))
  where
  -- | Apply a Pact command in the current block.
  -- This function completely ignores timeouts and the block gas limit!
  unsafeApplyPactCmd
    :: (Logger logger)
    => BlockHandle Pact5
    -> Pact5.Gas
    -> Pact5.Command (Pact5.Payload PublicMeta Pact5.ParsedCode)
    -> ReaderT
      (PactBlockEnv logger Pact5 tbl)
      IO
      (Either Pact5GasPurchaseFailure
        (Pact5.CommandResult [Pact5.TxLog ByteString] (Pact5.PactError Pact5.Info), BlockHandle Pact5))
  unsafeApplyPactCmd blockHandle initialGas cmd = do
    _txFailuresCounter <- view (psServiceEnv . psTxFailuresCounter)
    logger <- view (psServiceEnv . psLogger)
    gasLogger <- view (psServiceEnv . psGasLogger)
    dbEnv <- view psBlockDbEnv
    bhdb <- view (psServiceEnv . psBlockHeaderDb)
    parent <- view psParentHeader
    let spv = Pact5.pactSPV bhdb (_parentHeader parent)
    let txCtx = TxContext parent miner
    -- TODO: trace more info?
    let rk = Pact5.RequestKey $ Pact5._cmdHash cmd
    (resultOrError, blockHandle') <-
      liftIO $ trace' (logFunction logger) "applyCmd" computeTrace (\_ -> 0) $
        doPact5DbTransaction dbEnv blockHandle (Just rk) $ \pactDb ->
          if _psIsGenesis env
          then do
            logFunctionText logger Debug "running genesis command!"
            r <- runGenesisPayload logger pactDb spv txCtx cmd
            case r of
              Left genesisError -> throwM $ Pact5GenesisCommandFailed (Pact5._cmdHash cmd) (sshow genesisError)
              -- pretend that genesis commands can throw non-fatal errors,
              -- to make types line up
              Right res -> return (Right (absurd <$> res))
          else applyCmd logger gasLogger pactDb txCtx txIdxInBlock spv initialGas cmd
    liftIO $ case resultOrError of
      -- unknown exceptions are logged specially, because they indicate bugs in Pact or chainweb
      Right
        Pact5.CommandResult
          {
            _crResult =
              Pact5.PactResultErr (Pact5.PEExecutionError (Pact5.UnknownException unknownExceptionMessage) _ _)
          } -> logFunctionText logger Error $ "Unknown exception encountered " <> unknownExceptionMessage
      Left gasBuyError ->
        liftIO $ logFunction logger Debug
          -- TODO: replace with better print function for gas buy errors
          (Pact5TxFailureLog rk (sshow gasBuyError))
      Right Pact5.CommandResult
          { _crResult = Pact5.PactResultErr err
          } ->
        liftIO $ logFunction logger Debug
          (Pact5TxFailureLog rk (sshow err))
      _ ->
        return ()
    return $ (,blockHandle') <$> resultOrError
    where
    computeTrace (Left gasPurchaseFailure, _) = Aeson.object
      [ "result" Aeson..= Aeson.String "gas purchase failure"
      , "hash" Aeson..= J.toJsonViaEncode (Pact5._cmdHash cmd)
      , "error" Aeson..= Aeson.String (sshow gasPurchaseFailure)
      ]
    computeTrace (Right result, _) = Aeson.object
      [ "gas" Aeson..= Pact5._gas (Pact5._crGas result)
      , "result" Aeson..= Aeson.String (case Pact5._crResult result of
        Pact5.PactResultOk _ ->
          "success"
        Pact5.PactResultErr _ ->
          "failure"
        )
      , "hash" Aeson..= J.toJsonViaEncode (Pact5._cmdHash cmd)
      ]

-- | The principal validation logic for groups of Pact Transactions.
-- This is used by the mempool to estimate tx validity
-- before inclusion into blocks, but it's also used by ExecBlock to check
-- if all of the txs in a block are valid.
--
-- Skips validation for genesis transactions, since gas accounts, etc. don't
-- exist yet.
--
validateParsedChainwebTx
    :: (Logger logger)
    => logger
    -> ChainwebVersion
    -> ChainId
    -> Pact5Db
    -> BlockHandle Pact5
    -> ParentCreationTime
        -- ^ reference time for tx validation.
    -> BlockHeight
        -- ^ Current block height
    -> Bool
        -- ^ Genesis?
    -> Pact5.Transaction
    -> ExceptT InsertError IO ()
validateParsedChainwebTx _logger v cid db _blockHandle txValidationTime bh isGenesis tx
  | isGenesis = pure ()
  | otherwise = do
      checkUnique tx
      checkTxHash tx
      checkChain
      checkTxSigs tx
      checkTimes tx
      checkGasPrice tx
      checkEmptyCode tx
      checkNetworkId tx
      checkNumbers tx
      return ()
  where

    -- | From the StoaAuditFix fork on, the work of building the numbers of a
    -- transaction is gas, within its gas limit; see 'checkNumberRules'.
    -- (Stoa's fork number is always 0.)
    checkNumbers :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkNumbers t = forM_ (checkNumberRules v cid bh (ForkNumber 0) t) $ throwError . InsertErrorOther

    checkChain :: ExceptT InsertError IO ()
    checkChain = unless (Pact5.assertChainId cid txCid) $
        throwError $ InsertErrorWrongChain (chainIdToText cid) (Pact5._chainId txCid)
      where
      txCid = view (Pact5.cmdPayload . Pact5.payloadObj . Pact5.pMeta . Pact5.pmChainId) tx

    checkUnique :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkUnique t = do
      found <- liftIO $
        HashMap.lookup (coerce $ Pact5._cmdHash t) <$>
          Pact5.lookupPactTransactions db
            (V.singleton $ coerce $ Pact5._cmdHash t)
      case found of
        Nothing -> pure ()
        Just _ -> throwError InsertErrorDuplicate

    checkTimes :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkTimes t = do
        if | not (Pact5.assertTxNotInFuture txValidationTime (view Pact5.payloadObj <$> t)) -> do
               throwError InsertErrorTimeInFuture
           | not (Pact5.assertTxTimeRelativeToParent txValidationTime (view Pact5.payloadObj <$> t)) -> do
               throwError InsertErrorTTLExpired
           | otherwise -> do
               pure ()

    -- | StoaChain's "Yin engine": from the StoaMinGasPrice fork height a
    -- transaction must pay at least the protocol minimum gas price as of its
    -- OWN creation time -- not the block time, and not "now". Using the
    -- transaction's own field is what makes the rule raceless for clients:
    -- they derive gasPrice from the very value they stamp, and this function
    -- is later handed that same value.
    --
    -- The comparison is done in whole ANU by scaling the gas price UP, never
    -- by dividing the floor DOWN. 'Pact5.assertGasPrice' caps the price at 12
    -- decimal places, which is exactly ANU granularity, so the scaled value is
    -- always integral and the comparison is exact. Do NOT rewrite this as a
    -- division, and do not relax that precision check.
    --
    -- ForkNever on every version except stoa, so this is a no-op elsewhere.
    -- The decision itself lives in 'Pact5.assertMinGasPrice' so that it is pure
    -- and unit-testable without a database; this is only the plumbing that turns
    -- a False into the right InsertError. 'InsertErrorUndersized' already carries
    -- exactly (actual, minimum), so no new error constructor is needed.
    checkGasPrice :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkGasPrice t =
        unless (Pact5.assertMinGasPrice v cid bh pay) $
            throwError $ InsertErrorUndersized
                (GasPrice (ParsedDecimal gasPriceDec))
                (GasPrice (ParsedDecimal (Decimal 12 (Pact5.txMinGasPriceAnu pay))))
      where
        pay = view Pact5.payloadObj <$> t
        P.GasPrice gasPriceDec = view (Pact5.cmdPayload . Pact5.pMeta . pmGasPrice) pay

    -- | StoaChain, from 'StoaAuditFix' on: a transaction whose code holds no
    -- Pact expression at all (empty, blank, or only comments) is refused.
    -- This function is both the mempool's admission check and block
    -- validation, so such a transaction is neither admitted nor accepted in
    -- a block. Below the fork it is a no-op, so every block before it
    -- validates exactly as before.
    checkEmptyCode :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkEmptyCode t =
        when (stoaAuditFix v cid bh) $
            case view (Pact5.cmdPayload . Pact5.payloadObj . Pact5.pPayload) t of
                PactRPC.Exec (PactRPC.ExecMsg code _)
                    | null (Pact5._pcExps code) -> throwError InsertErrorEmptyCode
                _ -> pure ()

    -- | StoaChain, from 'StoaAuditFix' on: a transaction must carry this
    -- network's id ('Pact5.assertNetworkId'); one made for another network,
    -- or for none, is refused. The mempool already refuses such a
    -- transaction (its pure pre-insert check), but that is admission policy;
    -- this makes it a rule of block validation. Below the fork it is a no-op,
    -- so every block before it validates exactly as before.
    checkNetworkId :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkNetworkId t =
        when (stoaAuditFix v cid bh) $
            unless (Pact5.assertNetworkId v nid) $
                throwError $ InsertErrorWrongNetwork
                    (getChainwebVersionName (_versionName v))
                    (maybe "(none)" _networkId nid)
      where
        nid = view (Pact5.cmdPayload . Pact5.payloadObj . Pact5.pNetworkId) t

    checkTxHash :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkTxHash t = do
        case Pact5.verifyHash (Pact5._cmdHash t) (SB.fromShort $ view Pact5.payloadBytes $ Pact5._cmdPayload t) of
            Left _ -> throwError InsertErrorInvalidHash
            Right _ -> pure ()


    checkTxSigs :: Pact5.Transaction -> ExceptT InsertError IO ()
    checkTxSigs t = do
      case Pact5.assertValidateSigs hsh signers sigs of
          Right _ -> do
              pure ()
          Left err -> do
              throwError $ InsertErrorInvalidSigs (displayAssertValidateSigsError err)
      where
        hsh = Pact5._cmdHash t
        sigs = Pact5._cmdSigs t
        signers = Pact5._pSigners $ view Pact5.payloadObj $ Pact5._cmdPayload t

-- | The validation logic for Pact Transactions that have not had their
-- code parsed yet. This is used by the mempool to estimate tx validity
-- before inclusion into blocks, but it's also used by ExecBlock to check
-- if all of the txs in a block are valid.
--
-- Skips validation for genesis transactions, since gas accounts, etc. don't
-- exist yet.
--
validateRawChainwebTx
    :: (Logger logger)
    => logger
    -> ChainwebVersion
    -> ChainId
    -> Pact5Db
    -> BlockHandle Pact5
    -> ParentCreationTime
        -- ^ reference time for tx validation.
    -> BlockHeight
        -- ^ Current block height
    -> Bool
        -- ^ Genesis?
    -> Pact5.UnparsedTransaction
    -> ExceptT InsertError IO Pact5.Transaction
validateRawChainwebTx logger v cid db blockHandle parentTime bh isGenesis tx = do
  tx' <- either (throwError . InsertErrorPactParseError . Pact5.renderText) return $ Pact5.parseUnparsedTransaction tx
  liftIO $ do
    logDebug_ logger $ "validateRawChainwebTx: parse succeeded"
  validateParsedChainwebTx logger v cid db blockHandle parentTime bh isGenesis tx'
  return $! tx'

data CRLogPair = CRLogPair Hash [Pact5.TxLog ByteString]

instance J.Encode CRLogPair where
  build (CRLogPair h logs) = J.object
    [ "hash" J..= h
    , "rawLogs" J..= J.Array
      [ J.text (_txDomain <> ": " <> _txKey <> " -> " <> T.decodeUtf8 _txValue)
      | Pact5.TxLog {..} <- logs
      ]
    ]
  {-# INLINE build #-}
