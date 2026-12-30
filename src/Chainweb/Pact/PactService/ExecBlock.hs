{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE ViewPatterns #-}

-- |
-- Module: Chainweb.Pact.PactService.ExecBlock
-- Copyright: Copyright © 2018 Kadena LLC.
-- License: See LICENSE file
--
-- The engine-neutral block-assembly algorithm, extracted from
-- @Chainweb.Pact.PactService.Pact5.ExecBlock@ and parameterized on a
-- 'BlockEngine' record so that both Pact engine arms run the SAME refill loop,
-- block-gas accounting, badlisting, validation ordering and payload framing.
-- Every behaviour here is observable in @_blockPayloadHash@, so it must never
-- differ between arms — which is exactly why it lives in one copy and the
-- per-engine operations are plugged in through 'BlockEngine' rather than
-- copy-pasted. See @docs/stoa/_private/pact6-planning/B1-pact6-arm-design.md@
-- section 5.3.
--
-- This module is Pact-5-only today (one inhabitant of @PactVersion@, with
-- @pact5BlockEngine@ the single instantiation); extracting it against Pact 5
-- alone and gating it on a byte-clean replay is what makes it provably
-- behaviour-preserving before a second arm exists.
--
module Chainweb.Pact.PactService.ExecBlock
    ( BlockEngine(..)
    , GasLimitFor
    , GasFor
    , GasPurchaseFailureFor
    , CoinbaseErrorFor
    , pact6BlockEngine
    , continueBlock
    , execExistingBlock
    , checkTxsDistinct
    , repeatedTxHashes
    , validateHashes
    , transactionsFromPayload
    , newTimeout
    , CompletedTransactions
    , InvalidTransactions
    ) where

import Chainweb.BlockHash (blockHashToText)
import Chainweb.BlockHeader
import Chainweb.BlockHeight
import Chainweb.Logger
import Chainweb.Mempool.Mempool (BlockFill(..), InsertError(..), TransactionHash)
import Chainweb.Miner.Pact
import Chainweb.Pact.BlockM
import Chainweb.Pact.Backend.Types
import Chainweb.Pact.Types
import Chainweb.Pact5.Transaction (UnparsedTransaction)
import Chainweb.Payload
import Chainweb.Payload.PayloadStore
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Version
import Chainweb.Version.Guards
import Chronos qualified
import Control.DeepSeq
import Control.Exception (evaluate)
import Control.Exception.Safe
import Control.Lens
import Control.Monad
import Control.Monad.Except
import Control.Monad.IO.Class
import Control.Monad.Reader
import Control.Monad.State.Strict
import Data.ByteString (ByteString)
import Data.Either (partitionEithers)
import Data.Foldable
import Data.Maybe
import Data.List.NonEmpty (NonEmpty)
import Data.List.NonEmpty qualified as NEL
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector (Vector)
import Data.Vector qualified as V
import Data.Word (Word64)
import Pact.Core.Gas qualified as P
import Chainweb.Pact.Gas (GasLimit)
import Pact.JSON.Encode qualified as J
-- Pact 6 engine (Pact6.Core.* via the chainweb.cabal mixins rename); only the
-- stubbed-arm type-family instances and 'pact6BlockEngine' reference these.
import Pact6.Core.Gas qualified as P6
import Pact6.Core.Errors qualified as P6E
import Pact6.Core.Info qualified as P6I
import System.LogLevel
import System.Timeout
import Data.Aeson qualified as Aeson

-- -------------------------------------------------------------------------- --
-- Per-engine type families used by the BlockEngine record

-- | The engine's block-gas-limit counter type (threaded through the refill
-- loop and payload loop in the apply StateT). Pact 5 uses its own GasLimit.
type family GasLimitFor (pv :: PactVersion) where
  GasLimitFor Pact5 = P.GasLimit
  GasLimitFor Pact6 = P6.GasLimit

-- | The engine's per-command gas type (summed into the block total).
type family GasFor (pv :: PactVersion) where
  GasFor Pact5 = P.Gas
  GasFor Pact6 = P6.Gas

-- | The engine-specific gas-purchase failure raised by applying a command.
type family GasPurchaseFailureFor (pv :: PactVersion) where
  GasPurchaseFailureFor Pact5 = Pact5GasPurchaseFailure
  -- stub: the real Pact 6 arm (step 5) gives this its own structured type in
  -- Pact6/TransactionExec; the placeholder is a bare Pact 6 'PactError'.
  GasPurchaseFailureFor Pact6 = P6E.PactError P6I.LineInfo

-- | The engine-specific coinbase error.
type family CoinbaseErrorFor (pv :: PactVersion) where
  CoinbaseErrorFor Pact5 = Pact5CoinbaseError
  -- stub: see 'GasPurchaseFailureFor' Pact6 above.
  CoinbaseErrorFor Pact6 = P6E.PactError P6I.LineInfo

-- -------------------------------------------------------------------------- --
-- The engine seam

-- | The set of engine operations that block assembly invokes on engine
-- values. Everything else — the refill-loop state machine, the fetch/time
-- limits, block-gas accounting, badlisting, transaction ordering, the
-- \"transaction not allowed to fail if it would overrun the block gas limit\"
-- rule and the debug logging — lives in the single hub copy below. Only these
-- fields are allowed to differ between engine arms.
data BlockEngine (pv :: PactVersion) logger tbl = BlockEngine
  { bePactVersion :: PactVersionT pv
    -- ^ runtime witness, for the payload-framing dispatch in 'validateHashes'
  , beDecodeTransaction :: ChainwebVersion -> ChainId -> BlockHeight -> ByteString -> Either Text (TransactionFor pv)
    -- ^ the transaction of a block at the given height
  , beValidateRaw
      :: logger -> ChainwebVersion -> ChainId -> PactDbFor logger pv -> BlockHandle pv
      -> ParentCreationTime -> BlockHeight -> Bool -> UnparsedTransaction
      -> ExceptT InsertError IO (TransactionFor pv)
  , beValidateParsed
      :: logger -> ChainwebVersion -> ChainId -> PactDbFor logger pv -> BlockHandle pv
      -> ParentCreationTime -> BlockHeight -> Bool -> TransactionFor pv
      -> ExceptT InsertError IO ()
  , beApplyCoinbase
      :: Miner -> PactBlockM pv logger tbl (Either (CoinbaseErrorFor pv) (CommandResultFor pv))
  , beApplyCmd
      :: forall t. Traversable t
      => PactBlockEnv logger pv tbl -> Miner -> TxIdxInBlock -> TransactionFor pv
      -> StateT (BlockHandle pv, t (GasLimitFor pv))
           (ExceptT (GasPurchaseFailureFor pv) IO) (CommandResultFor pv)
  , beTxHash :: TransactionFor pv -> TransactionHash
    -- ^ transaction identity, used for badlisting, invalid-tx marking and logs
  , beTxPayloadText :: TransactionFor pv -> Text
    -- ^ the raw payload text, for the newblock-timeout log entry
  , beResultRequestKeyHash :: CommandResultFor pv -> TransactionHash
    -- ^ the request key of a completed command, as a transaction hash
  , beResultGas :: CommandResultFor pv -> GasFor pv
  , beToEngineGasLimit :: Word64 -> GasLimitFor pv
  , beFromEngineGasLimit :: GasLimitFor pv -> GasLimit
  , beCoinbaseException :: CoinbaseErrorFor pv -> PactException
  , beBuyGasFailure :: GasPurchaseFailureFor pv -> PactException
  , bePrettyGasPurchaseFailure :: GasPurchaseFailureFor pv -> Text
  , beValidationException :: NonEmpty (TransactionFor pv, Text) -> PactException
  }

type CompletedTransactions pv = [(TransactionFor pv, CommandResultFor pv)]
type InvalidTransactions = [TransactionHash]

-- | The Pact 6 instantiation of the engine seam (stubbed).
--
-- Step 4 widens the @PactVersion@ kind and makes the arm type-check; the real
-- Pact 6 operations (decode, validation, coinbase, apply, result framing) are
-- built in step 5 in @Chainweb.Pact6.*@, at which point this moves there next
-- to the engine modules (design section 5.3) and the field 'error's are
-- replaced one by one. It is never forced today: 'Pact6Fork' is 'ForkNever'
-- and every dispatch site routes to the Pact 5 arm.
pact6BlockEngine :: BlockEngine Pact6 logger tbl
pact6BlockEngine = error "pact6 arm not wired"

-- -------------------------------------------------------------------------- --
-- Block assembly (hub; identical across arms)

-- | Continue adding transactions to an existing block.
continueBlock
    :: forall pv logger tbl
    . (Logger logger, CanReadablePayloadCas tbl)
    => BlockEngine pv logger tbl
    -> MemPoolAccess
    -> BlockInProgress pv
    -> PactBlockM pv logger tbl (BlockInProgress pv)
continueBlock be mpAccess blockInProgress = do
  pbBlockHandle .= _blockInProgressHandle blockInProgress
  -- update the mempool, ensuring that we reintroduce any transactions that
  -- were removed due to being completed in a block on a different fork.
  case maybeBlockParentHeader of
    Just blockParentHeader -> do
      liftIO $ do
        mpaProcessFork mpAccess blockParentHeader
        mpaSetLastHeader mpAccess $ blockParentHeader
      liftPactServiceM $
        logInfoPact $ T.unwords
            [ "(parent height = " <> sshow (view blockHeight blockParentHeader) <> ")"
            , "(parent hash = " <> sshow (view blockHash blockParentHeader) <> ")"
            ]
    Nothing ->
      liftPactServiceM $ logInfoPact "Continuing genesis block"

  blockGasLimit <- view (psServiceEnv . psBlockGasLimit)
  mTxTimeLimit <- view (psServiceEnv . psTxTimeLimit)
  let txTimeHeadroomFactor :: Double
      txTimeHeadroomFactor = 5
  let txTimeLimit :: Micros
      -- 2.5 us per unit gas
      txTimeLimit = fromMaybe (round $ 2.5 * txTimeHeadroomFactor * fromIntegral blockGasLimit) mTxTimeLimit
  liftPactServiceM $ do
    logDebugPact $ T.unwords
        [ "Block gas limit:"
        , sshow blockGasLimit <> ","
        , "Transaction time limit:"
        , sshow txTimeLimit
        ]

  let startTxs = _transactionPairs (_blockInProgressTransactions blockInProgress)
  let startTxsRequestKeys =
        foldMap' (S.singleton . beResultRequestKeyHash be . snd) startTxs
  let initState = BlockFill
        { _bfTxHashes = startTxsRequestKeys
        , _bfGasLimit = _blockInProgressRemainingGasLimit blockInProgress
        , _bfCount = 0
        }

  let fetchLimit = fromIntegral $ blockGasLimit `div` 1000

  (BlockFill { _bfGasLimit = finalGasLimit }, valids, invalids) <-
    refill fetchLimit txTimeLimit initState

  finalBlockHandle <- use pbBlockHandle

  liftIO $ mpaBadlistTx mpAccess
    (V.fromList $ concat invalids)

  liftPactServiceM $ logDebugPact $ "Order of completed transactions: " <> sshow (map (beResultRequestKeyHash be . snd) $ concat $ reverse valids)
  let !blockInProgress' = blockInProgress
        & blockInProgressHandle .~
          finalBlockHandle
        & blockInProgressTransactions . transactionPairs .~
          startTxs <> V.fromList (concat valids)
        & blockInProgressRemainingGasLimit .~
          finalGasLimit

  liftPactServiceM $ logDebugPact $ "Final block transaction order: " <> sshow (fmap (beResultRequestKeyHash be . snd) $ _transactionPairs (_blockInProgressTransactions blockInProgress'))

  return blockInProgress'

  where
  maybeBlockParentHeader = _parentHeader <$> _blockInProgressParentHeader blockInProgress
  refill fetchLimit txTimeLimit blockFillState = over _2 reverse <$> go [] [] blockFillState
    where
    go
      :: [CompletedTransactions pv]
      -> [InvalidTransactions]
      -> BlockFill
      -> PactBlockM pv logger tbl (BlockFill, [CompletedTransactions pv], [InvalidTransactions])
    go completedTransactions invalidTransactions prevBlockFillState@BlockFill
      { _bfGasLimit = prevRemainingGas, _bfCount = prevFillCount, _bfTxHashes = prevTxHashes }
      | prevFillCount > fetchLimit = liftPactServiceM $ do
        logInfoPact $ "Refill fetch limit exceeded (" <> sshow fetchLimit <> ")"
        pure stop
      | prevRemainingGas < 0 =
        throwM $ MempoolFillFailure $ "Internal error, negative gas limit: " <> sshow prevBlockFillState
      | prevRemainingGas == 0 =
        pure stop
      | otherwise = do
        newTxs <- getBlockTxs prevBlockFillState
        liftPactServiceM $ logDebugPact $ "Refill: fetched transaction: " <> sshow (V.length newTxs)
        if V.null newTxs
        then do
          liftPactServiceM $ logDebugPact $ "Refill: no new transactions"
          pure stop
        else do
          (newCompletedTransactions, newInvalidTransactions, newBlockGasLimit, timedOut) <-
            execNewTransactions (_blockInProgressMiner blockInProgress) prevRemainingGas txTimeLimit newTxs

          liftPactServiceM $ do
            logDebugPact $ "Refill: included request keys: " <> sshow (fmap (beResultRequestKeyHash be . snd) newCompletedTransactions)
            logDebugPact $ "Refill: badlisted request keys: " <> sshow newInvalidTransactions

          let newBlockFillState = BlockFill
                { _bfCount = succ prevFillCount
                , _bfGasLimit = newBlockGasLimit
                , _bfTxHashes =
                  flip
                    (foldr (S.insert . beResultRequestKeyHash be . snd))
                    newCompletedTransactions
                  $ flip
                    (foldr S.insert)
                    newInvalidTransactions
                  $ prevTxHashes
                }
          let completedTransactions' = newCompletedTransactions : completedTransactions
          let invalidTransactions' = newInvalidTransactions : invalidTransactions
          if timedOut
          then
            -- stop; we've used so much time already that we should just return what we have
            pure (newBlockFillState, completedTransactions', invalidTransactions')
          else
            go completedTransactions' invalidTransactions' newBlockFillState

      where
      stop = (prevBlockFillState, completedTransactions, invalidTransactions)

      execNewTransactions
        :: Miner
        -> GasLimit
        -> Micros
        -> Vector (TransactionFor pv)
        -> PactBlockM pv logger tbl (CompletedTransactions pv, InvalidTransactions, GasLimit, Bool)
      execNewTransactions miner remainingGas timeLimit txs = do
        env <- ask
        startBlockHandle <- use pbBlockHandle
        let p5RemainingGas = beToEngineGasLimit be (fromIntegral remainingGas)
        logger' <- view (psServiceEnv . psLogger)
        isGenesis <- view psIsGenesis
        ((txResults, timedOut), (finalBlockHandle, Identity finalRemainingGas)) <-
          liftIO $ flip runStateT (startBlockHandle, Identity p5RemainingGas) $ foldr
            (\(txIdxInBlock, tx) rest -> StateT $ \s -> do
              let logger = addLabel ("transactionHash", sshow (beTxHash be tx)) logger'
              let env' = env & psServiceEnv . psLogger .~ logger
              let timeoutFunc runTx =
                    if isGenesis
                    then do
                      logFunctionText logger Info $ "Running genesis command"
                      fmap Just runTx
                    else
                      newTimeout (fromIntegral @Micros @Int timeLimit) runTx
              m <- liftIO $ timeoutFunc
                $ runExceptT $ runStateT (beApplyCmd be env' miner (TxBlockIdx txIdxInBlock) tx) s
              case m of
                Nothing -> do
                  logFunctionJson logger Warn $ Aeson.object
                    [ "type" Aeson..= Aeson.String "newblock timeout"
                    , "hash" Aeson..= Aeson.String (sshow (beTxHash be tx))
                    , "payload" Aeson..= Aeson.String (beTxPayloadText be tx)
                    ]
                  return (([Left (beTxHash be tx)], True), s)
                Just (Left err) -> do
                  logFunctionText logger Debug $
                    "applyCmd failed to buy gas: " <> bePrettyGasPurchaseFailure be err
                  ((as, timedOut), s') <- runStateT rest s
                  return ((Left (beTxHash be tx):as, timedOut), s')
                Just (Right (a, s')) -> do
                  logFunctionText logger Debug "applyCmd buy gas succeeded"
                  ((as, timedOut), s'') <- runStateT rest s'
                  return ((Right (tx, a):as, timedOut), s'')
              )
              (return ([], False))
              (zip [0..] (V.toList txs))
        pbBlockHandle .= finalBlockHandle
        let (invalidTxHashes, completedTxs) = partitionEithers txResults
        let p4FinalRemainingGas = beFromEngineGasLimit be finalRemainingGas
        return (completedTxs, invalidTxHashes, p4FinalRemainingGas, timedOut)

  getBlockTxs :: BlockFill -> PactBlockM pv logger tbl (Vector (TransactionFor pv))
  getBlockTxs blockFillState = do
    liftPactServiceM $ logDebugPact "Refill: fetching transactions"
    v <- view chainwebVersion
    cid <- view chainId
    logger <- view (psServiceEnv . psLogger)
    dbEnv <- view psBlockDbEnv
    let (pHash, pHeight, parentTime) = blockInProgressParent blockInProgress
    isGenesis <- view psIsGenesis
    let validate bhi _bha txs = do
          forM txs $
            runExceptT . beValidateRaw be logger v cid dbEnv (_blockInProgressHandle blockInProgress) (ParentCreationTime parentTime) bhi isGenesis
    liftIO $ mpaGetBlock mpAccess blockFillState validate
      (succ pHeight)
      pHash
      parentTime

execExistingBlock
  :: forall pv logger tbl
  . (CanReadablePayloadCas tbl, Logger logger, Monoid (GasFor pv), NFData (TransactionFor pv))
  => BlockEngine pv logger tbl
  -> BlockHeader
  -> CheckablePayload
  -> PactBlockM pv logger tbl (GasFor pv, PayloadWithOutputs)
execExistingBlock be currHeader payload = do
  parentBlockHeader <- _parentHeader <$> view psParentHeader
  let plData = checkablePayloadToPayloadData payload
  miner :: Miner <- decodeStrictOrThrow (_minerData $ view payloadDataMiner plData)
  v0 <- view chainwebVersion
  cid0 <- view chainId
  txs <- liftIO $ transactionsFromPayload be (beDecodeTransaction be v0 cid0 (view blockHeight currHeader)) plData
  logger <- view (psServiceEnv . psLogger)
  -- TODO: Pact5: ACTUALLY log gas
  _gasLogger <- view (psServiceEnv . psGasLogger)
  v <- view chainwebVersion
  cid <- view chainId
  db <- view psBlockDbEnv
  isGenesis <- view psIsGenesis
  blockHandlePreCoinbase <- use pbBlockHandle
  -- From 'StoaAuditFix' on, a block may carry a transaction at most once. This
  -- is a property of the whole block, so it is checked here, once, before any
  -- transaction is validated or run: the per-transaction checks below each see
  -- one transaction against the state before the block, and cannot see its
  -- siblings. Below the fork height nothing is checked.
  case checkTxsDistinct v cid (view blockHeight currHeader) (beTxHash be <$> V.toList txs) of
    Right () -> return ()
    Left dups -> throwM $ BlockValidationFailure $ BlockValidationFailureMsg $
      "duplicate transaction hashes within block " <> blockHashToText (view blockHash currHeader)
        <> " at height " <> sshow (view blockHeight currHeader)
        <> ": " <> T.intercalate ", " (toText <$> dups)
  let
    txValidationTime = ParentCreationTime (parentBlockHeader ^. blockCreationTime)
  errors <- liftIO $ flip foldMap txs $ \tx -> do
    errorOrSuccess <- runExceptT $
      beValidateParsed be logger v cid db blockHandlePreCoinbase txValidationTime
        (view blockHeight currHeader)
        isGenesis
        tx
    case errorOrSuccess of
      Right () -> return []
      Left err -> return [(tx, sshow err)]
  case NEL.nonEmpty errors of
    Nothing -> return ()
    Just errorsNel -> throwM $ beValidationException be errorsNel

  coinbaseResult <- beApplyCoinbase be miner >>= \case
    Left err -> throwM $ beCoinbaseException be err
    Right r -> return r

  -- TODO pact 5: make this less nasty?
  postCoinbaseBlockHandle <- use pbBlockHandle

  let blockGasLimit =
        beToEngineGasLimit be . fromIntegral <$> maxBlockGasLimit v (parentBlockHeader ^. blockForkNumber) (currHeader ^. blockHeight)

  env <- ask
  (V.fromList -> results, (finalHandle, _finalBlockGasLimit)) <-
    liftIO $ flip runStateT (postCoinbaseBlockHandle, blockGasLimit) $
      forM (zip [0..] (V.toList txs)) $ \(txIdxInBlock, tx) ->
        (tx,) <$> mapStateT
          (either (throwM . beBuyGasFailure be) return <=< runExceptT)
          (beApplyCmd be env miner (TxBlockIdx txIdxInBlock) tx)
  -- incorporate the final state of the transactions into the block state
  pbBlockHandle .= finalHandle

  let !totalGasUsed = foldOf (folded . _2 . to (beResultGas be)) results

  pwo <- either throwM return $
    validateHashes be currHeader payload miner (Transactions results coinbaseResult)
  return (totalGasUsed, pwo)

transactionsFromPayload
    :: NFData (TransactionFor pv)
    => BlockEngine pv logger tbl
    -> (ByteString -> Either Text (TransactionFor pv))
    -> PayloadData
    -> IO (Vector (TransactionFor pv))
transactionsFromPayload _ decodeTx plData = do
    vtrans <- mapM toCWTransaction $
              toList (view payloadDataTransactions plData)
    let (theLefts, theRights) = partitionEithers vtrans
    unless (null theLefts) $ do
        throwM $ TransactionDecodeFailure $ "Failed to decode pact transactions: "
            <> T.intercalate ". " theLefts
    return $! V.fromList theRights
  where
    toCWTransaction bs =
      evaluate (force (decodeTx $ _transactionBytes bs))

-- | The block-level transaction check of 'StoaAuditFix', given the hashes
-- ('beTxHash', the request key) of a block's transactions in block order.
--
-- At and after the fork height a block is valid only if no transaction occurs
-- in it twice; @Left@ lists the ones that do. Below the height this is always
-- @Right ()@ and does not look at the hashes, so replaying history is
-- unchanged.
checkTxsDistinct
    :: ChainwebVersion -> ChainId -> BlockHeight -> [TransactionHash]
    -> Either [TransactionHash] ()
checkTxsDistinct v cid bh hashes
    | not (stoaAuditFix v cid bh) = Right ()
    | otherwise = case repeatedTxHashes hashes of
        [] -> Right ()
        dups -> Left dups

-- | The values that occur more than once, each listed once, in the order in
-- which they first repeat.
repeatedTxHashes :: Ord h => [h] -> [h]
repeatedTxHashes = go S.empty S.empty
  where
    go _ _ [] = []
    go seen reported (h : hs)
        | h `S.member` reported = go seen reported hs
        | h `S.member` seen = h : go seen (S.insert h reported) hs
        | otherwise = go (S.insert h seen) reported hs

-- | Check that the two payloads agree. If we have access to the outputs, we
-- check those too.
validateHashes
  :: BlockEngine pv logger tbl
  -> BlockHeader
  -> CheckablePayload
  -> Miner
  -> Transactions pv (CommandResultFor pv)
  -> Either PactException PayloadWithOutputs
validateHashes be bHeader payload miner transactions =
    if newHash == prevHash
      then do
        Right actualPwo
      else do
        let jsonText =
              J.encodeText $ J.object
                [ "header" J..= J.encodeWithAeson (ObjectEncoded bHeader)
                , "actual" J..= J.encodeWithAeson actualPwo
                , "expected" J..?= case payload of
                    CheckablePayload _ -> Nothing
                    CheckablePayloadWithOutputs pwo -> Just $ J.encodeWithAeson pwo
                ]

        Left (BlockValidationFailure $ BlockValidationFailureMsg jsonText)
  where

    actualPwo = toPayloadWithOutputs (bePactVersion be) miner transactions

    newHash = _payloadWithOutputsPayloadHash actualPwo
    prevHash = view blockPayloadHash bHeader

-- | This timeout variant returns Nothing if the timeout elapsed, regardless of whether or not it was actually able to interrupt its argument.
--   This is more robust in the face of scheduler behavior than the standard 'System.Timeout.timeout', with small timeouts.
newTimeout :: Int -> IO a -> IO (Maybe a)
newTimeout n f = do
  (timeSpan, a) <- Chronos.stopwatch (timeout n f)
  if Chronos.getTimespan timeSpan > fromIntegral (n * 1000)
  then return Nothing
  else return a
