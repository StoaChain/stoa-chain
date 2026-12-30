{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE ViewPatterns #-}

module Chainweb.Pact.RestAPI.Server
( PactServerData(..)
, PactServerData_
, PactCmdLog(..)
, SomePactServerData(..)
, somePactServerData
, sendHandler
, pollHandler
, listenHandler
, localHandler
, localBatchHandler
, spvHandler
, mempoolMemberHandler
, mempoolStatusHandler
, somePactServer
, somePactServers
) where

import Control.Applicative
import Control.Concurrent.STM (atomically)
import Control.Concurrent.STM.TVar
import Control.DeepSeq
import Control.Lens hiding ((.=))
import Control.Monad
import Control.Monad.Catch hiding (Handler)
import Control.Monad.Reader
import Control.Monad.Trans.Except (ExceptT, runExceptT, except)

import Data.Aeson as Aeson
import qualified Data.Aeson.KeyMap as KM
import qualified Data.Aeson.Types as AT
import Data.Bifunctor (second)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BSL
import qualified Data.ByteString.Lazy.Char8 as BSL8
import qualified Data.ByteString.Short as SB
import Data.Either (partitionEithers)
import Data.Foldable
import Data.Function
import Data.HashMap.Strict (HashMap)
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import qualified Data.HashMap.Strict as HM
import qualified Data.HashSet as HS
import qualified Data.List as L
import Data.List.NonEmpty (NonEmpty)
import qualified Data.List.NonEmpty as NEL
import Data.Maybe
import Data.Scientific (Scientific)
import Data.Singletons
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding
import Data.Vector (Vector)
import qualified Data.Vector as V

import GHC.Generics
import GHC.Stack

import Numeric.Natural

import Prelude hiding (init, lookup)

import Servant

import System.LogLevel

import Text.Read (readMaybe)

-- internal modules

import Chainweb.BlockCreationTime (BlockCreationTime(..))
import Chainweb.BlockHash
import Chainweb.BlockHeader
import Chainweb.BlockHeaderDB
import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.Crypto.MerkleLog
import Chainweb.Cut
import qualified Chainweb.CutDB as CutDB
import Chainweb.Graph
import Chainweb.Logger
import Chainweb.Mempool.Mempool
    (InsertError(..), InsertType(..), MempoolBackend(..), MempoolFull(..), TransactionHash(..), pact5RequestKeyToTransactionHash)
import Chainweb.Pact.NumberBounds (checkPayloadGas, checkRequestNumbers, payloadRequestWork)
import Chainweb.Pact.RestAPI
import Chainweb.Pact.RestAPI.Command
import Chainweb.Pact.RestAPI.LocalBatch
import Chainweb.Pact.RestAPI.Mempool
import Chainweb.Pact.RestAPI.SPV
import Chainweb.Pact.Types
import Chainweb.Pact5.SPV qualified as Pact5SPV
import Chainweb.Payload
import Chainweb.Payload.PayloadStore
import Chainweb.RestAPI.Backpressure (retryAfterHeader)
import Chainweb.RestAPI.Orphans ()
import Chainweb.RestAPI.Utils
import Chainweb.SPV (SpvException(..))
import Chainweb.SPV.CreateProof
import Chainweb.SPV.EventProof
import Chainweb.SPV.OutputProof
import Chainweb.SPV.PayloadProof
import Chainweb.Time (Micros, Time)
import qualified Chainweb.TreeDB as TreeDB
import Chainweb.Utils
import Chainweb.Version
import Chainweb.WebPactExecutionService

import qualified Pact.JSON.Encode as J

import qualified Pact.Core.ChainData as Pact5 (ChainId(..), pmGasLimit)
import qualified Pact.Core.Command.Types as Pact5
import qualified Chainweb.Pact5.Transaction as Pact5
import qualified Chainweb.Pact5.Types as Pact5
import Data.Coerce
import qualified Pact.Core.Command.Server as Pact5
import qualified Pact.Core.Errors as Pact5
import qualified Pact.Core.Hash as Pact5
import qualified Pact.Core.Gas as Pact5

-- -------------------------------------------------------------------------- --

data PactServerData logger tbl = PactServerData
    { _pactServerDataCutDb :: !(CutDB.CutDb tbl)
    , _pactServerDataMempool :: !(MempoolBackend Pact5.UnparsedTransaction)
    , _pactServerDataLogger :: !logger
    , _pactServerDataPact :: !PactExecutionService
    , _pactServerDataLocalBatchGasLimit :: !Natural
        -- ^ the most gas one @\/local\/batch@ request may ask for
    , _pactServerDataPollOutputLimit :: !Natural
        -- ^ the most bytes of stored outputs one @\/poll@ or @\/listen@
        -- request decodes ('PollOutputsTooLarge')
    }

newtype PactServerData_ (v :: ChainwebVersionT) (c :: ChainIdT) logger tbl
    = PactServerData_ { _unPactServerData :: PactServerData logger tbl }

data SomePactServerData = forall v c logger tbl
    . (KnownChainwebVersionSymbol v,
       KnownChainIdSymbol c,
       CanReadablePayloadCas tbl,
       Logger logger)
    => SomePactServerData (PactServerData_ v c logger tbl)


somePactServerData
    :: CanReadablePayloadCas tbl
    => Logger logger
    => ChainwebVersion
    -> ChainId
    -> PactServerData logger tbl
    -> SomePactServerData
somePactServerData v cid db =
    case someChainwebVersionVal v of
      (SomeChainwebVersionT (Proxy :: Proxy vt)) ->
          case someChainIdVal cid of
              (SomeChainIdT (Proxy :: Proxy cidt)) ->
                  SomePactServerData (PactServerData_ @vt @cidt db)


pactServer
    :: forall v c tbl logger
     . KnownChainwebVersionSymbol v
    => KnownChainIdSymbol c
    => CanReadablePayloadCas tbl
    => Logger logger
    => PactServerData logger tbl
    -> Server (PactServiceApi v c)
pactServer d =
    pactApiHandlers
        :<|> pactSpvHandler
        :<|> pactSpv2Handler
        :<|> pactMempoolHandlers
  where
    cid = FromSing (SChainId :: Sing c)
    mempool = _pactServerDataMempool d
    logger = _pactServerDataLogger d
    pact = _pactServerDataPact d
    cdb = _pactServerDataCutDb d

    pactApiHandlers
      = sendHandler logger mempool
      :<|> pollHandler logger cdb cid pact mempool (_pactServerDataPollOutputLimit d)
      :<|> listenHandler logger cdb cid pact mempool (_pactServerDataPollOutputLimit d)
      :<|> localHandler logger pact
      :<|> localBatchHandler logger pact (_pactServerDataLocalBatchGasLimit d)

    pactSpvHandler = spvHandler logger cdb cid
    pactSpv2Handler = spv2Handler logger cdb cid

    pactMempoolHandlers
      = mempoolMemberHandler logger mempool
      :<|> mempoolStatusHandler mempool

somePactServer :: SomePactServerData -> SomeServer
somePactServer (SomePactServerData (db :: PactServerData_ v c logger tbl))
    = SomeServer (Proxy @(PactServiceApi v c)) (pactServer @v @c $ _unPactServerData db)


somePactServers
    :: CanReadablePayloadCas tbl
    => Logger logger
    => ChainwebVersion
    -> [(ChainId, PactServerData logger tbl)]
    -> SomeServer
somePactServers v =
    mconcat . fmap (somePactServer . uncurry (somePactServerData v))

data PactCmdLog
    = PactCmdLogSend (NonEmpty (Command Text))
    | PactCmdLogPoll (NonEmpty Text)
    | PactCmdLogListen Text
    | PactCmdLogLocal (Command Text)
    | PactCmdLogLocalBatch (NonEmpty (Command Text))
    | PactCmdLogSpv Text
    | PactCmdLogMempoolMember (NonEmpty Text)
    deriving (Show, Generic, NFData)

instance ToJSON PactCmdLog where
    toJSON (PactCmdLogSend x) = object
        [ "tag" .= ("PactCmdLogSend" :: T.Text)
        , "contents" .= fmap J.toJsonViaEncode x
        ]
    toJSON (PactCmdLogPoll x) = object
        [ "tag" .= ("PactCmdLogPoll" :: T.Text)
        , "contents" .= x
        ]
    toJSON (PactCmdLogListen x) = object
        [ "tag" .= ("PactCmdLogListen" :: T.Text)
        , "contents" .= x
        ]
    toJSON (PactCmdLogLocal x) = object
        [ "tag" .= ("PactCmdLogLocal" :: T.Text)
        , "contents" .= J.toJsonViaEncode x
        ]
    toJSON (PactCmdLogLocalBatch x) = object
        [ "tag" .= ("PactCmdLogLocalBatch" :: T.Text)
        , "contents" .= fmap J.toJsonViaEncode x
        ]
    toJSON (PactCmdLogSpv x) = object
        [ "tag" .= ("PactCmdLogSpv" :: T.Text)
        , "contents" .= x
        ]
    toJSON (PactCmdLogMempoolMember x) = object
        [ "tag" .= ("PactCmdLogMempoolMember" :: T.Text)
        , "contents" .= x
        ]
    {-# INLINEABLE toJSON #-}

-- -------------------------------------------------------------------------- --
-- Send Handler

-- TODO: convert to Pact 5
sendHandler
    :: Logger logger
    => logger
    -> MempoolBackend Pact5.UnparsedTransaction
    -> SubmitBatch
    -> Handler Pact5.RequestKeys
sendHandler logger mempool (SubmitBatch cmds) = Handler $ do
    liftIO $ logg Info (PactCmdLogSend cmds)
    -- the numbers of the whole batch, before any of it is decoded
    either (failWith . T.pack) return $ requestNumbers cmds
    -- admission to the mempool: a command whose size and numbers cannot fit
    -- its gas limit is refused before it is parsed
    either (failWith . T.pack) return $ mapM_ (checkPayloadGas . encodeUtf8 . _cmdPayload) cmds
    let cmdPayloads :: Either String (NonEmpty Pact5.UnparsedTransaction)
        cmdPayloads = traverse toPact5Unparsed cmds
    case cmdPayloads of
      Right cmdsWithParsedPayloads -> do
          let cmdsWithParsedPayloadsV = V.fromList $ NEL.toList cmdsWithParsedPayloads
          -- If any of the txs in the batch fail validation, we reject them all.
          liftIO (mempoolInsertCheckVerbose mempool cmdsWithParsedPayloadsV) >>= checkResult
          -- The mempool takes all of the batch, or none of it if it has no
          -- room for it.
          liftIO (try (mempoolInsert mempool UncheckedInsertAllOrNone cmdsWithParsedPayloadsV)) >>= \case
            Left full -> mempoolFull full
            Right () -> return $! Pact5.RequestKeys $ NEL.map (toPact5RequestKey . cmdToRequestKey) cmds
      Left err -> failWith $ "reading JSON for transaction failed: " <> T.pack err
  where
    failWith :: Text -> ExceptT ServerError IO a
    failWith err = do
      liftIO $ logFunctionText logger Info err
      throwError $ setErrText err err400

    -- HTTP 503 with Retry-After, the body as for the Service API's 429s
    -- ("Chainweb.RestAPI.Backpressure"), and how full the mempool is.
    mempoolFull :: MempoolFull -> ExceptT ServerError IO a
    mempoolFull (MempoolFull held cap notHeld) = do
      let why = "the mempool of this chain holds " <> sshow held
            <> " of at most " <> sshow cap <> " transactions, and "
            <> sshow notHeld <> " of the batch are not among them: they do not fit"
      liftIO $ logFunctionText logger Info $ "/send refused: " <> why
      throwError $ setErrJSON
        (object
          [ "error" .= ("mempool at capacity" :: Text)
          , "reason" .= why
          , "retryAfterSeconds" .= sendRetryAfterSeconds
          , "pending" .= held
          , "capacity" .= cap
          , "submitted" .= NEL.length cmds
          ])
        err503 { errHeaders = [(retryAfterHeader, sshow sendRetryAfterSeconds)] }

    -- one block time of Stoa: a new block takes transactions out of the
    -- mempool
    sendRetryAfterSeconds :: Int
    sendRetryAfterSeconds = 30

    logg = logFunctionJson (setComponent "send-handler" logger)

    checkResult :: Vector (T2 TransactionHash (Either InsertError Pact5.UnparsedTransaction)) -> ExceptT ServerError IO ()
    checkResult vec
        | V.null vec = return ()
        | otherwise = do
            let errors = flip mapMaybe (L.zip [0..] (V.toList vec)) $ \(i, T2 txHash e) -> case e of
                    Left err -> Just $ "Transaction " <> sshow txHash <> " at index " <> sshow @Word i <> " failed with: " <> sshow err
                    Right _ -> Nothing
            if null errors
            then do
                return ()
            else do
                let err = "One or more transactions were invalid: " <> T.intercalate ", " errors
                failWith err

-- -------------------------------------------------------------------------- --
-- Poll Handler

-- TODO: convert to Pact 5?
pollHandler
    :: (HasCallStack, CanReadablePayloadCas tbl, Logger logger)
    => logger
    -> CutDB.CutDb tbl
    -> ChainId
    -> PactExecutionService
    -> MempoolBackend Pact5.UnparsedTransaction
    -> Natural
        -- ^ the most bytes of stored outputs the request decodes
    -> Maybe ConfirmationDepth
    -> Pact5.PollRequest
    -> Handler Pact5.PollResponse
pollHandler logger cdb cid pact mem outputLimit confDepth (Pact5.PollRequest request) = do
    liftIO $! logg Info $ PactCmdLogPoll $ fmap Pact5.requestKeyToB64Text request
    -- The chain's newest block, read once, before the lookup. The results say
    -- how deep they are below it.
    tip <- liftIO $ HM.lookup cid . _cutMap <$> CutDB._cut cdb
    Pact5.PollResponse <$!> pollOutputLimited
        (internalPoll logger pdb bdb mem pact outputLimit tip confDepth request)
  where
    pdb = view CutDB.cutDbPayloadDb cdb
    bdb = fromJuste $ preview (CutDB.cutDbBlockHeaderDb cid) cdb
    logg = logFunctionJson (setComponent "poll-handler" logger)

-- -------------------------------------------------------------------------- --
-- Listen Handler

-- TODO: convert to Pact 5?
listenHandler
    :: (CanReadablePayloadCas tbl, Logger logger)
    => logger
    -> CutDB.CutDb tbl
    -> ChainId
    -> PactExecutionService
    -> MempoolBackend Pact5.UnparsedTransaction
    -> Natural
        -- ^ the most bytes of stored outputs the request decodes
    -> Pact5.ListenRequest
    -> Handler Pact5.ListenResponse
listenHandler logger cdb cid pact mem outputLimit (Pact5.ListenRequest key) = do
    liftIO $ logg Info $ PactCmdLogListen $ Pact5.requestKeyToB64Text key
    liftIO (registerDelay defaultTimeout) >>= runListen
  where
    pdb = view CutDB.cutDbPayloadDb cdb
    bdb = fromJuste $ preview (CutDB.cutDbBlockHeaderDb cid) cdb
    logg = logFunctionJson (setComponent "listen-handler" logger)
    runListen :: TVar Bool -> Handler Pact5.ListenResponse
    runListen timedOut = do
      startCut <- liftIO $ CutDB._cut cdb
      case HM.lookup cid (_cutMap startCut) of
        Nothing -> throwError err504
        Just bh -> poll bh
      where
        go :: BlockHeader -> Handler Pact5.ListenResponse
        go !prevBlock = do
          m <- liftIO $ waitForNewBlock prevBlock
          case m of
            Nothing -> throwError err504
            Just block -> poll block

        poll :: BlockHeader -> Handler Pact5.ListenResponse
        poll bh = do
          hm <- pollOutputLimited $ internalPoll logger pdb bdb mem pact outputLimit Nothing Nothing (pure key)
          if HM.null hm
          then go bh
          else pure $! Pact5.ListenResponse $ snd $ unsafeHead "Chainweb.Pact.RestAPI.Server.listenHandler.poll" $ HM.toList hm

        waitForNewBlock :: BlockHeader -> IO (Maybe BlockHeader)
        waitForNewBlock lastBlockHeader = atomically $ do
          isTimedOut <- readTVar timedOut
          if isTimedOut
          then do
            pure Nothing
          else do
            Just <$!> CutDB.awaitNewBlockStm cdb cid (view blockHash lastBlockHeader)

    -- TODO: make configurable
    defaultTimeout = 180 * 1000000 -- two minutes

-- -------------------------------------------------------------------------- --
-- Local Handler

-- TODO: convert to Pact 5?
localHandler
    :: Logger logger
    => logger
    -> PactExecutionService
    -> Maybe LocalPreflightSimulation
      -- ^ Preflight flag
    -> Maybe LocalSignatureVerification
      -- ^ No sig verification flag
    -> Maybe RewindDepth
      -- ^ Rewind depth
    -> Maybe BlockHeight
      -- ^ Height; it takes precedence over the rewind depth
    -> Command Text
    -> Handler LocalResult
localHandler logger pact preflight sigVerify rewindDepth height cmd = do
    liftIO $ logg Info $ PactCmdLogLocal cmd
    cmd' <- case validateLocalCommand sigVerify cmd of
      Right c -> return c
      Left err ->
        throwError $ setErrText ("Validation failed: " <> T.pack err) err400

    r <- liftIO $ try $ _pactLocal pact preflight sigVerify (LocalReadAt rewindDepth height Nothing) cmd'
    case r of
      Left (err :: PactException)  -> throwError $ setErrText
        ("Execution failed: " <> T.pack (show err)) err400
      Right (preview _MetadataValidationFailure -> Just e) -> do
        throwError $ setErrText
          ("Metadata validation failed: " <> decodeUtf8 (BSL.toStrict (Aeson.encode e))) err400
      Right lr -> return $! lr
  where
    logg = logFunctionJson (setComponent "local-handler" logger)

-- | What @\/local@ checks before it runs a command: the command must read as a
-- Pact 5 command, and, without signature verification, its hash must match its
-- payload; and its gas limit and gas price must not be negative
-- ('refuseNegativeGas').
--
validateLocalCommand
    :: Maybe LocalSignatureVerification
    -> Command Text
    -> Either String Pact5.UnparsedTransaction
validateLocalCommand sigVerify cmd = do
    tx <- readCommand
    tx <$ refuseNegativeGas (_cmdPayload cmd)
  where
    readCommand
      | Just NoVerify <- sigVerify = do
          --
          -- desnote(emily): This workflow is 'Pact.Types.Command.verifyCommand'
          -- lite - only decode the pact command, no sig checking.
          -- We at least check the consistency of the payload hash. Further
          -- down in the 'execLocal' code, 'noSigVerify' triggers a nop on
          -- checking again if 'preflight' is set.
          --
          let payloadBS = encodeUtf8 (_cmdPayload cmd)

          void $ Pact5.verifyHash (toPact5Hash (_cmdHash cmd)) payloadBS
          toPact5Unparsed cmd
      | otherwise = toPact5Unparsed cmd

-- | Chainweb 3.2.1 read a command for @\/local@ with Pact 4, which refused a
-- negative gas limit or gas price, the gas limit first:
-- @Error in $.meta.gasLimit: value must be greater than 0@ (or @gasPrice@).
-- Pact 5 reads both, and turns a negative gas limit into a huge one. This
-- refuses them again, with the same text, once Pact 5 has read the command.
-- Each value is taken as Pact 5 takes it: the gas limit as a JSON number
-- (which Pact 5 rounds), a string with an integer, or @{"int": ...}@; the gas
-- price as a JSON number or a string with a number. (@\/send@ refuses both
-- when the mempool checks the command.)
--
refuseNegativeGas :: Text -> Either String ()
refuseNegativeGas payload = case Aeson.decodeStrict' (encodeUtf8 payload) of
    Just (Object o) -> AT.parseEither (const (void (AT.explicitParseFieldMaybe meta o "meta"))) ()
    _ -> Right ()
  where
    meta (Object m) = do
        void $ AT.explicitParseFieldMaybe (refuseIf negativeInteger) m "gasLimit"
        void $ AT.explicitParseFieldMaybe (refuseIf negativeDecimal) m "gasPrice"
    meta _ = return ()

    refuseIf :: (Value -> Bool) -> Value -> AT.Parser ()
    refuseIf negative v = when (negative v) $ fail "value must be greater than 0"

    -- a JSON number that Pact 5 rounds below 0
    negativeInteger (Number n) = n < -0.5
    negativeInteger (String s) = maybe False (< 0) (readMaybe @Integer (T.unpack s))
    negativeInteger (Object o) = maybe False negativeInteger (KM.lookup "int" o)
    negativeInteger _ = False

    negativeDecimal (Number n) = n < 0
    negativeDecimal (String s) = maybe False (< 0) (readMaybe @Scientific (T.unpack s))
    negativeDecimal _ = False

-- -------------------------------------------------------------------------- --
-- Local Batch Handler

-- | @\/local\/batch@ (see "Chainweb.Pact.RestAPI.LocalBatch"): every command
-- of the batch is checked and run as by @\/local@, with the flags of the batch,
-- one after the other, in order; the results come back in the same order.
--
-- What @\/local@ answers with HTTP 400 is, for a command of a batch, its
-- result: @{"preflightValidationFailures": [text]}@ with the text of that 400.
-- Before anything runs, the gas limits that the commands declare are added up;
-- if the sum is more than the node allows one batch, the batch is answered
-- with 413 and none of its commands runs. Each command goes through the
-- chain's @\/local@ path ('_pactLocal'), so the read lane admits it as any
-- @\/local@; if the lane is saturated, the batch is answered with 429.
--
-- All commands of a batch read at the same block ('LocalAnchor'): the block
-- that @?height=@, or else @?rewindDepth=@, gives when the first of them runs,
-- also if the chain grows while the batch runs.
--
localBatchHandler
    :: Logger logger
    => logger
    -> PactExecutionService
    -> Natural
        -- ^ the most gas one batch may ask for, summed over its commands
    -> Maybe LocalPreflightSimulation
    -> Maybe LocalSignatureVerification
    -> Maybe RewindDepth
    -> Maybe BlockHeight
    -> SubmitBatch
    -> Handler LocalBatchResult
localBatchHandler logger pact gasBudget preflight sigVerify rewindDepth height (SubmitBatch cmds) = do
    liftIO $ logg Info $ PactCmdLogLocalBatch cmds
    -- the numbers of the whole batch, before any of it is decoded
    either (\e -> throwError $ setErrText (T.pack e) err400) return $ requestNumbers cmds
    let checked = validateLocalCommand sigVerify <$> NEL.toList cmds
        summed = sum [ declaredGasLimit tx | Right tx <- checked ]
    when (summed > toInteger gasBudget) $ throwError err413
        { errBody = batchGasExceededBody (BatchGasExceeded summed gasBudget)
        , errHeaders = [("Content-Type", "application/json;charset=utf-8")]
        }
    anchor <- liftIO newLocalAnchor
    LocalBatchResult <$> liftIO (mapM (runOne (LocalReadAt rewindDepth height (Just anchor))) checked)
  where
    logg = logFunctionJson (setComponent "local-handler" logger)

    runOne _ (Left err) = return $ MetadataValidationFailure (pure ("Validation failed: " <> T.pack err))
    runOne readAt (Right tx) = try (_pactLocal pact preflight sigVerify readAt tx) <&> \case
        Left (err :: PactException) -> MetadataValidationFailure (pure ("Execution failed: " <> T.pack (show err)))
        Right lr -> lr

-- | The admission check of the numbers of a batch: their work, summed over
-- its commands, is at most what one request may take (see
-- "Chainweb.Pact.NumberBounds").
--
requestNumbers :: NonEmpty (Command Text) -> Either String ()
requestNumbers cmds = checkRequestNumbers
    [ payloadRequestWork (encodeUtf8 (_cmdPayload c)) | c <- NEL.toList cmds ]

-- | The gas limit that a command declares.
--
declaredGasLimit :: Pact5.UnparsedTransaction -> Integer
declaredGasLimit tx =
    case view (Pact5.cmdPayload . Pact5.payloadObj . Pact5.pMeta . Pact5.pmGasLimit) tx of
        Pact5.GasLimit g -> toInteger (Pact5.unSatWord (Pact5._gas g))

-- -------------------------------------------------------------------------- --
-- Cross Chain SPV Handler

spvHandler
    :: forall tbl l
    . ( Logger l
      , CanReadablePayloadCas tbl
      )
    => l
    -> CutDB.CutDb tbl
        -- ^ cut db
    -> ChainId
        -- ^ the chain id of the source chain id used in the
        -- execution of a cross-chain-transfer.
    -> SpvRequest
        -- ^ Contains the (pact) chain id of the target chain id used in the
        -- 'target-chain' field of a cross-chain-transfer.
        -- Also contains the request key of of the cross-chain transfer
        -- tx request.
    -> Handler TransactionOutputProofB64
spvHandler l cdb cid (SpvRequest rk (Pact5.ChainId ptid)) = do
    validateRequestKey rk

    liftIO $! logg (sshow ph)

    T2 bhe _bha <- liftIO (try $ _pactLookup pe cid Nothing (pure $ coerce ph)) >>= \case
      Left (e :: PactException) ->
        toErr $ "Internal error: transaction hash lookup failed: " <> sshow e
      Right v -> case HM.lookup (coerce ph) v of
        Nothing -> toErr $ "Transaction hash not found: " <> sshow ph
        Just t -> return t

    idx <- liftIO (Pact5SPV.getTxIdx bdb pdb bhe ph5) >>= \case
      Left e -> toErr
        $ "Internal error: Index lookup for hash failed: "
        <> sshow e
      Right i -> return i

    -- The target must be a chain of this network, written the way chainweb
    -- writes a chain id: the plain decimal number. Anything else is the
    -- client's error: a number outside the chain graph, no number at all, and
    -- also the other spellings that the number parser reads (" 1", "01",
    -- "0x1", "(1)", "-0") or a number past 2^32 that wraps around to a chain
    -- id ("4294967296"), which used to name a chain.
    tid <- case chainIdFromText ptid of
      Just t | chainIdToText t == ptid, HS.member t (chainIds cdb) -> return t
      _ -> toErr $ "Invalid target chain: " <> ptid
    p <- liftIO (try $ createTransactionOutputProof cdb tid cid bhe idx) >>= \case
      Left e@SpvExceptionTargetNotReachable{} ->
        toErr $ "SPV target not reachable: " <> _spvExceptionMsg e
      Left e@SpvExceptionVerificationFailed{} ->
        toErr $ "SPV verification failed: " <> _spvExceptionMsg e
      Left e ->
        toErr $ "Internal error: SPV verification failed: " <> _spvExceptionMsg e
      Right q -> return q

    return $! b64 p
  where
    pe = _webPactExecutionService $ view CutDB.cutDbPactService cdb
    ph = unRequestKey rk
    ph5 = toPact5Hash ph
    bdb = fromJuste $ preview (CutDB.cutDbBlockHeaderDb cid) cdb
    pdb = view CutDB.cutDbPayloadDb cdb
    b64 = TransactionOutputProofB64
      . encodeB64UrlNoPaddingText
      . BSL8.toStrict
      . Aeson.encode

    logg = logFunctionJson (setComponent "spv-handler" l) Info
      . PactCmdLogSpv

    toErr e = throwError $ setErrText e err400

-- -------------------------------------------------------------------------- --
-- SPV2 Handler

spv2Handler
    :: forall tbl l
    . ( Logger l
      , CanReadablePayloadCas tbl
      )
    => l
    -> CutDB.CutDb tbl
        -- ^ CutDb contains the cut, payload, and block db
    -> ChainId
        -- ^ ChainId of the target
    -> Spv2Request
        -- ^ Contains the (pact) chain id of the target chain id used in the
        -- 'target-chain' field of a cross-chain-transfer.
        -- Also contains the request key of of the cross-chain transfer
        -- tx request.
    -> Handler SomePayloadProof
spv2Handler l cdb cid r = case (_spvSubjectIdType sid, _spv2ReqAlgorithm r) of
    (SpvSubjectResult, SpvSHA512t_256)
        -- A result proof runs to the payload hash in a block header of the
        -- chain that serves the request, so its subject must be on that chain.
        -- A subject on another chain asks for a cross chain proof, which /spv2
        -- does not make. (The subject chain used to be ignored: the request key
        -- was looked up on the serving chain whatever chain the subject named.)
        | cid /= _spvSubjectIdChain sid -> toErr $ BSL.fromStrict $ encodeUtf8
            $ "Cross chain SPV proofs are not supported for Pact results: the subject is on chain "
            <> chainIdToText (_spvSubjectIdChain sid) <> ", this is chain " <> chainIdToText cid
        | otherwise -> proof createOutputProofDb
    (SpvSubjectEvents, SpvSHA512t_256)
        | cid /= _spvSubjectIdChain sid ->
            toErr "Cross chain SPV proofs for are not supported for Pact events"
        | otherwise -> proof createEventsProofDb
  where
    proof
        :: forall a
        . MerkleHashAlgorithm a
        => MerkleHashAlgorithmName a
        => (BlockHeaderDb -> PayloadDb tbl -> Natural -> BlockHash -> RequestKey -> IO (PayloadProof a))
        -> Handler SomePayloadProof
    proof f = SomePayloadProof <$> do
        validateRequestKey rk
        liftIO $! logg (sshow ph)
        T2 bhe bha <- liftIO (try $ _pactLookup pe cid Nothing (pure $ coerce ph)) >>= \case
            Left (e :: PactException) ->
                toErr $ "Internal error: transaction hash lookup failed: " <> sshow e
            Right v -> case HM.lookup (coerce ph) v of
                Nothing -> toErr $ "Transaction hash not found: " <> sshow ph
                Just t -> return t

        let confDepth = fromMaybe (diameter (chainGraphAt cdb bhe)) $ _spv2ReqMinimalProofDepth r

        liftIO (tryAllSynchronous $ f bdb pdb confDepth bha rk) >>= \case
            Left e -> toErr $ "SPV proof creation failed:" <> sshow e
            Right q -> return q

    sid = _spv2ReqSubjectIdentifier r

    rk = _spvSubjectIdReqKey sid
    pe = _webPactExecutionService $ view CutDB.cutDbPactService cdb
    ph = unRequestKey rk

    bdb = fromJuste $ preview (CutDB.cutDbBlockHeaderDb cid) cdb
    pdb = view CutDB.cutDbPayloadDb cdb

    logg = logFunctionJson (setComponent "spv-handler" l) Info
      . PactCmdLogSpv

    toErr e = throwError $ err400 { errBody = e }

-- -------------------------------------------------------------------------- --
-- Mempool Handlers

-- | @POST .../pact/api/v1/mempool/member@: for each request key, whether this
-- chain's mempool holds the transaction ('MempoolPending'), has put it on its
-- badlist ('MempoolBadlisted'), or neither ('MempoolUnknown'). The answer
-- lists the keys in the order of the request, each once.
--
-- Two reads of the mempool, one after the other; a transaction that moves
-- between them is reported as it was at one of them.
--
mempoolMemberHandler
    :: Logger logger
    => logger
    -> MempoolBackend Pact5.UnparsedTransaction
    -> MempoolMemberRequest
    -> Handler MempoolMemberResponse
mempoolMemberHandler logger mempool (MempoolMemberRequest rks) = do
    liftIO $ logg Info $ PactCmdLogMempoolMember $ fmap Pact5.requestKeyToB64Text rks
    let !reqKeys = V.fromList $ distinct HS.empty $ NEL.toList rks
        !txHashes = V.map pact5RequestKeyToTransactionHash reqKeys
    held <- liftIO $ mempoolMember mempool txHashes
    onBadlist <- liftIO $ mempoolCheckBadList mempool txHashes
    return $! MempoolMemberResponse $ V.toList $ V.zipWith3 membership reqKeys held onBadlist
  where
    logg = logFunctionJson (setComponent "mempool-member-handler" logger)

    membership rk h b
        | h = (rk, MempoolPending)
        | b = (rk, MempoolBadlisted)
        | otherwise = (rk, MempoolUnknown)

    -- the keys in their order, each at its first place
    distinct _ [] = []
    distinct seen (k : ks)
        | HS.member k seen = distinct seen ks
        | otherwise = k : distinct (HS.insert k seen) ks

-- | @GET .../pact/api/v1/mempool/status@: how many transactions this chain's
-- mempool holds ('mempoolPendingCount'), and how many it can hold
-- ('mempoolMaxPending').
--
mempoolStatusHandler
    :: MempoolBackend Pact5.UnparsedTransaction
    -> Handler MempoolStatus
mempoolStatusHandler mempool = liftIO $ MempoolStatus
    <$> mempoolPendingCount mempool
    <*> mempoolMaxPending mempool

-- --------------------------------------------------------------------------- --
-- Poll Helper

-- | A @/poll@ or @/listen@ whose found outputs add up to more bytes than the
-- node decodes for one request (the limit). Decoding a stored output takes
-- about 30 times its size in memory, so the outputs past the limit are not
-- decoded at all.
--
newtype PollOutputsTooLarge = PollOutputsTooLarge Natural
    deriving (Show)

instance Exception PollOutputsTooLarge

-- | Run a poll; past the output limit, answer HTTP 413 with
--
-- > {"error": "poll outputs too large", "maxOutputBytes": n, "reason": "..."}
--
pollOutputLimited :: IO a -> Handler a
pollOutputLimited act = liftIO (try act) >>= \case
    Right a -> return a
    Left (PollOutputsTooLarge limit) -> throwError err413
        { errBody = Aeson.encode $ object
            [ "error" .= ("poll outputs too large" :: Text)
            , "maxOutputBytes" .= limit
            , "reason" .= ("the stored outputs of the transactions found for this request add up to more than "
                <> sshow limit <> " bytes, the most this node decodes for one request; ask for fewer request keys at once" :: Text)
            ]
        , errHeaders = [("Content-Type", "application/json;charset=utf-8")]
        }

internalPoll
    :: (CanReadablePayloadCas tbl, Logger logger)
    => logger
    -> PayloadDb tbl
    -> BlockHeaderDb
    -> MempoolBackend Pact5.UnparsedTransaction
    -> PactExecutionService
    -> Natural
        -- ^ The most bytes of stored outputs to decode; past them the poll
        -- fails with 'PollOutputsTooLarge'.
    -> Maybe BlockHeader
        -- ^ The newest block of the chain, if the results report how deep they
        -- are below it and which transactions can no longer be mined (@\/poll@
        -- does, @\/listen@ does not).
    -> Maybe ConfirmationDepth
    -> NonEmpty Pact5.RequestKey
    -> IO (HashMap Pact5.RequestKey (Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError))
internalPoll logger pdb bhdb mempool pactEx outputLimit tip confDepth requestKeys0 = do
    let dbg txt = logFunctionText logger Debug txt
    -- the bytes of the stored outputs decoded so far
    decoded <- newIORef (0 :: Natural)
    -- get leaf block header for our chain from current best cut
    results0 <- _pactLookup pactEx cid confDepth (coerce requestKeys)
    dbg $ "internalPoll.results0: " <> sshow results0
        -- TODO: are we sure that all of these are raised locally. This will cause the
        -- server to shut down the connection without returning a result to the user.
    let results1 = V.map (\rk -> (rk, HM.lookup (coerce $ Pact5.unRequestKey rk) results0)) requestKeysV
    let (present0, missing) = V.unstablePartition (isJust . snd) results1
    let present = V.map (second fromJuste) present0
    badlisted <- V.toList <$> checkBadList (V.map fst missing)
    dbg $ "internalPoll.badlisted: " <> sshow badlisted
    let badlistedKeys = HS.fromList (fst <$> badlisted)
    expired <- checkExpired $ V.filter (not . (`HS.member` badlistedKeys)) (V.map fst missing)
    dbg $ "internalPoll.expired: " <> sshow expired
    -- each block that holds found keys is read and decoded once, for all of
    -- them
    let byBlock = HM.toList $ HM.fromListWith (flip (<>))
            [ (ha, [key]) | (key, T2 _ ha) <- V.toList present ]
    vs <- concat <$> mapM (uncurry (lookupInBlock decoded)) byBlock
    let (errs, notErrs) = partitionEithers vs
    let good = catMaybes notErrs
    logFunctionJson logger Warn errs
    return $! HM.fromList (good ++ badlisted ++ expired)
  where
    cid = _chainId bhdb
    !requestKeysV = V.fromList $ NEL.toList requestKeys0
    !requestKeys = V.map Pact5.unRequestKey requestKeysV

    -- the results of the given keys, all found in the block with the given
    -- hash: the block's header and payload are read and its transactions
    -- decoded once. An error of the block is the error of each of its keys,
    -- as when each key read the block on its own.
    lookupInBlock
        :: IORef Natural
        -> BlockHash
        -> [Pact5.RequestKey]
        -> IO [Either String (Maybe (Pact5.RequestKey, Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError))]
    lookupInBlock decoded bHash keys = TreeDB.lookup bhdb bHash >>= \case
        Nothing -> return [ Left ("missing block header: " <> sshow key) | key <- keys ]
        Just blockHeader -> runExceptT (blockTxs blockHeader) >>= \case
            Left err -> return (Left err <$ keys)
            Right txs -> do
                -- the first transaction with a hash, as 'find' took it
                let byHash = HM.fromListWith (\_ first -> first)
                        [ (Pact5._cmdHash cmd, out) | (cmd, out) <- txs ]
                forM keys $ \key -> do
                    let found = HM.lookup (Pact5.unRequestKey key) byHash
                    -- the output is decoded only within the limit
                    forM_ found $ \(TransactionOutput o) -> do
                        total <- atomicModifyIORef' decoded $ \n ->
                            let n' = n + fromIntegral (BS.length o) in (n', n')
                        when (total > outputLimit) $ throwM (PollOutputsTooLarge outputLimit)
                    runExceptT $ fmap (key,) <$> resultIn blockHeader found key

    blockTxs :: BlockHeader -> ExceptT String IO [(Pact5.Command Text, TransactionOutput)]
    blockTxs blockHeader = do
        let payloadHash = view blockPayloadHash blockHeader
        (_payloadWithOutputsTransactions -> txsBs) <-
          barf
            ("payload lookup failed: " <> T.unpack (blockHeaderShortDescription blockHeader)
            <> " w/ payload hash " <> sshow (view blockPayloadHash blockHeader))
          =<< liftIO (lookupPayloadWithHeight pdb (Just $ view blockHeight blockHeader) payloadHash)
        V.toList <$> mapM fromTx txsBs

    resultIn
      :: BlockHeader
      -> Maybe TransactionOutput
      -> Pact5.RequestKey
      -> ExceptT String IO (Maybe (Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError))
    resultIn blockHeader found key =
        case found of
            Just (TransactionOutput output) -> do
                out <- case eitherDecodeStrict' output of
                    Left err -> throwError $
                      "error decoding tx output for command " <> sshow (Pact5.unRequestKey key) <> ": " <> err
                    Right decodedOutput -> return decodedOutput
                when (Pact5._crReqKey out /= key) $
                    throwError "internal error: Transaction output doesn't match its hash!"
                return $ Just $ enrichCR blockHeader out
            Nothing -> return Nothing

    fromTx :: (Transaction, TransactionOutput) -> ExceptT String IO (Pact5.Command Text, TransactionOutput)
    fromTx (Transaction txBytes, !out) = do
        !tx' <- except $ eitherDecodeStrict' txBytes & _Left %~
          (\decodeErr -> "Transaction failed to decode: " <> decodeErr)
        return (tx', out)

    checkBadList :: Vector Pact5.RequestKey -> IO (Vector (Pact5.RequestKey, Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError))
    checkBadList rkeys = do
        let !hashes = V.map pact5RequestKeyToTransactionHash rkeys
        out <- mempoolCheckBadList mempool hashes
        let bad = V.map (Pact5.RequestKey . Pact5.Hash . unTransactionHash . fst) $
                  V.filter snd $ V.zip hashes out
        return $! V.map hashIsOnBadList bad

    hashIsOnBadList :: Pact5.RequestKey -> (Pact5.RequestKey, Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError)
    hashIsOnBadList rk =
        let res = Pact5.PactResultErr err
            err = Pact5.PactOnChainError
              -- the only legal error type, once chainweaver is really gone, we
              -- can use a real error type
              (Pact5.ErrorType "TxFailure")
              (Pact5.mkBoundedText "Transaction is badlisted because it previously failed to validate.")
              (Pact5.LocatedErrorInfo Pact5.TopLevelErrorOrigin Pact5.noInfo)
            !cr = Pact5.CommandResult rk Nothing res (mempty :: Pact5.Gas) Nothing Nothing Nothing []
        in (rk, cr)

    -- The keys, among those the lookup did not find, whose transactions can
    -- no longer be mined: this node's mempool knows their expiry times (it
    -- holds them, or dropped them when their time to live ran out), and each
    -- expired by the deadline below. For a key the mempool never held it says
    -- nothing, as before.
    checkExpired :: Vector Pact5.RequestKey -> IO [(Pact5.RequestKey, Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError)]
    checkExpired rkeys
        | V.null rkeys = return []
        | otherwise = expiryDeadline >>= \case
            Nothing -> return []
            Just deadline -> do
                let !hashes = V.map pact5RequestKeyToTransactionHash rkeys
                out <- mempoolCheckExpired mempool deadline hashes
                return $! V.toList $ V.map (hasExpired . fst) $ V.filter snd $ V.zip rkeys out

    -- A block can hold a transaction only if the transaction's time to live
    -- runs out after the creation time of the block's parent. Take the block at
    -- the requested depth below the tip (the one the lookup read from) and its
    -- parent: a transaction that expired by the parent's creation time is in
    -- neither that block nor any later block of the chain, and the lookup did
    -- not find it in an earlier one. Short of a reorganization deeper than the
    -- requested depth, it can no longer be mined. Using the parent, not the
    -- block itself, keeps that true when the lookup read one block more, or
    -- one block fewer, than the tip read before it.
    expiryDeadline :: IO (Maybe (Time Micros))
    expiryDeadline = case tip of
        Nothing -> return Nothing
        Just t
            | tipHeight < depth + 1 -> return Nothing
            | otherwise -> do
                r <- tryAllSynchronous $ TreeDB.seekAncestor bhdb t (tipHeight - depth - 1)
                return $ case r of
                    Right (Just p) -> Just (_bct (view blockCreationTime p))
                    _ -> Nothing
          where
            tipHeight = int (view blockHeight t) :: Natural
            depth = maybe 0 (int . _confirmationDepth) confDepth :: Natural

    -- Like a badlisted transaction, a failure that is in no block.
    hasExpired :: Pact5.RequestKey -> (Pact5.RequestKey, Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError)
    hasExpired rk =
        let res = Pact5.PactResultErr err
            err = Pact5.PactOnChainError
              (Pact5.ErrorType "TxExpired")
              (Pact5.mkBoundedText "Transaction time-to-live has elapsed; it can no longer be mined.")
              (Pact5.LocatedErrorInfo Pact5.TopLevelErrorOrigin Pact5.noInfo)
            !cr = Pact5.CommandResult rk Nothing res (mempty :: Pact5.Gas) Nothing Nothing Nothing []
        in (rk, cr)

    enrichCR :: BlockHeader -> Pact5.CommandResult i e -> Pact5.CommandResult i e
    enrichCR bh = set Pact5.crMetaData
      (Just $ object $
       [ "blockHeight" .= view blockHeight bh
       , "blockTime" .= view blockCreationTime bh
       , "blockHash" .= view blockHash bh
       , "prevBlockHash" .= view blockParent bh
       ] <> depthBelowTip bh)

    -- @currentBlockHeight@, the height of the chain's newest block, and
    -- @confirmationDepth@, the number of blocks on top of the block @bh@ (0 if
    -- it is the newest). It is the depth that @?confirmationDepth=@ asks for:
    -- a request with @?confirmationDepth=n@ finds the transaction once this
    -- number is @n@ or more. The lookup can see a block newer than the tip read
    -- before it; then that block is the newest.
    depthBelowTip :: BlockHeader -> [(Aeson.Key, Aeson.Value)]
    depthBelowTip bh = case tip of
        Nothing -> []
        Just t ->
            let current = max (view blockHeight t) (view blockHeight bh)
            in [ "currentBlockHeight" .= current
               , "confirmationDepth" .= (current - view blockHeight bh)
               ]

-- -------------------------------------------------------------------------- --
-- Misc Utils

barf :: Monad m => e -> Maybe a -> ExceptT e m a
barf e = maybe (throwError e) return

-- TODO: all of the functions in this module can instead grab the current block height from consensus
-- and pass it here to get a better estimate of what behavior is correct.
-- | Re-read a request command as the Pact-5 mempool carrier.
--
-- The @\/send@ and @\/local@ endpoints still decode requests the way Pact 4
-- did (that is a public REST surface, see "Chainweb.Pact.RestAPI.Command"),
-- while the mempool and PactService carry Pact-5 commands. Re-encoding and
-- decoding through JSON is the faithful conversion: the @cmd@ payload text is
-- carried over verbatim, so the command hash still describes it, and Pact 5's
-- decoder is what validates the hash and correctly classifies each signature
-- as ED25519 or WebAuthn.
toPact5Unparsed :: Command Text -> Either String Pact5.UnparsedTransaction
toPact5Unparsed c =
    Pact5.unparsedCommand =<< Aeson.eitherDecodeStrict' (J.encodeStrict c)

-- | Validate the length of the request key's underlying hash.
--
validateRequestKey :: RequestKey -> Handler ()
validateRequestKey (RequestKey h'@(Hash h))
    | keyLength == blakeHashLength = return ()
    | otherwise = throwError $ setErrText
        ( "Request Key "
        <> hashToText h'
        <> " has incorrect hash of length "
        <> sshow keyLength
        ) err400
  where
    -- length of the encoded request key hash
    --
    keyLength = SB.length h

    -- Blake hash length = 32 - the length of a
    -- Blake2b_256 hash
    --
    blakeHashLength :: Int
    blakeHashLength = Pact5.pactHashLength
{-# INLINE validateRequestKey #-}
