{-# language
    BangPatterns
  , FlexibleContexts
  , ImportQualifiedPost
  , LambdaCase
  , OverloadedStrings
  , ScopedTypeVariables
  , TypeApplications
#-}

module Chainweb.Pact5.SPV
    ( pactSPV
    , requireCrossChainYield
    , crossChainYieldTo
    , getTxIdx
    ) where

import Chainweb.BlockHeader (BlockHeader, blockPayloadHash)
import Chainweb.BlockHeaderDB (BlockHeaderDb)
import Chainweb.BlockHeaderDB.HeaderOracle qualified as Oracle
import Chainweb.Payload (Transaction(..), TransactionOutput(..), _payloadWithOutputsTransactions)
import Chainweb.Payload.PayloadStore (CanReadablePayloadCas, PayloadDb, lookupPayloadWithHeight)
import Chainweb.SPV (SpvException(..), TransactionOutputProof(..), outputProofChainId)
import Chainweb.SPV.VerifyProof (verifyTransactionOutputProof)
import Chainweb.TreeDB (maxEntry, seekAncestor)
import Chainweb.Utils (decodeB64UrlNoPaddingText, decodeStrictOrThrow', int)
import Chainweb.Version qualified as CW
import Control.Error.Util (note)
import Control.Lens
import Control.Monad (when)
import Control.Monad.Catch (MonadThrow, catch, throwM)
import Control.Monad.Except (ExceptT, runExceptT, throwError)
import Control.Monad.IO.Class (liftIO)
import Crypto.Hash.Algorithms (SHA512t_256)
import Data.Aeson qualified as Aeson
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text.Encoding qualified as Text
import GHC.Stack (HasCallStack)
import Chainweb.BlockHeight (BlockHeight)
import Numeric.Natural (Natural)
import Streaming.Prelude qualified as S
import Pact.Core.ChainData qualified as Pact (ChainId(..))
import Pact.Core.Command.Types (Command, CommandResult(..), PactResult(..), _cmdHash)
import Pact.Core.DefPacts.Types (DefPactExec(..), NestedDefPactExec(..), Provenance(..), Yield(..))
import Pact.Core.Hash (Hash(..))
import Pact.Core.PactValue (ObjectData(..), PactValue(..))
import Pact.Core.SPV (ContProof(..), SPVSupport(..))
import Pact.Core.StableEncoding (encodeStable)

pactSPV :: BlockHeaderDb -> BlockHeader -> SPVSupport
pactSPV bdb bh = SPVSupport
    { _spvSupport = \proofType proof -> verifySPV bdb bh proofType proof
    , _spvVerifyContinuation = \contProof -> verifyCont bdb bh contProof
    }

-- | Attempt to verify an SPV proof of a continuation given
--   a continuation payload object bytestring. On success, returns
--   the 'DefPactExec' associated with the proof.
verifyCont :: ()
    => BlockHeaderDb
    -> BlockHeader
    -> ContProof
    -> IO (Either Text DefPactExec)
verifyCont bdb bh (ContProof base64Proof) = runExceptT $ do
    oracle <- liftIO $ Oracle.createSpv bdb bh

    proofBytes <- case decodeB64UrlNoPaddingText (Text.decodeUtf8 base64Proof) of
        Left _ -> throwError "verifyCont: Invalid base64-encoded transaction output proof"
        Right bs -> return bs

    outputProof <- case Aeson.decodeStrict' @(TransactionOutputProof SHA512t_256) proofBytes of
        Nothing -> throwError "verifyCont: Cannot decode transaction output proof"
        Just u -> return u

    let cid = CW._chainId bdb

    when (view outputProofChainId outputProof /= cid) $
        throwError "verifyCont: cannot redeem continuation proof on wrong targget chain"

    -- ContProof verification is a 3-step process:
    --   1. Verify SPV TransactionOutput proof via Chainweb SPV API
    --   2. Decode tx outputs to 'CommandResult' 'Hash' _
    --   3. Extract continuation 'DefPactExec' from decoded result and return the cont exec object
    TransactionOutput proof <- catchAndDisplaySPVError $ liftIO $ verifyTransactionOutputProof oracle outputProof

    -- TODO: Do we care about the error type here?
    commandResult <- case Aeson.decodeStrict' @(CommandResult Hash Aeson.Value) proof of
        Nothing -> throwError "verifyCont: Unable to decode SPV transaction output"
        Just cr -> return cr

    case _crContinuation commandResult of
        Nothing -> throwError "verifyCont: No pact exec found in command result"
        Just defpactExec -> return defpactExec

-- | The given SPV support, except that a continuation proved from a block is
-- accepted only if 'crossChainYieldTo' accepts it for the chain @cid@. The
-- proof itself is verified first, exactly as before, so every error the
-- support gave before it still gives.
--
-- "Chainweb.Pact5.TransactionExec" runs continuations with it from
-- 'Chainweb.Version.StoaAuditFix' on; below the fork it is not used.
--
requireCrossChainYield :: CW.ChainId -> SPVSupport -> SPVSupport
requireCrossChainYield cid spv = spv
    { _spvVerifyContinuation = \contProof ->
        (>>= crossChainYieldTo cid) <$> _spvVerifyContinuation spv contProof
    }

-- | Whether a defpact proved from a block may continue on the chain @cid@.
--
-- A continuation runs the next step of the proved defpact and of every
-- defpact nested in it: the next step of a nested defpact runs wherever its
-- parent's next step runs, and resumes the nested defpact's own yield
-- ('_npeYield'). So each of them must have chosen @cid@.
--
-- The step a proof continues resumes the yield the proved step left
-- ('_peYield'). That yield has to be a cross-chain yield to @cid@: one made
-- with a target chain, @(yield obj target-chain)@, which records the target
-- chain, the module that made it and the chain it was made on. A yield made
-- without a target chain records none of that: it is for the next step on the
-- same chain, which continues from that chain's own record of the defpact,
-- not from a proof. So it is refused here, and so is a yield for another chain.
--
-- A proved step that left no yield of its own chose no chain to continue on,
-- unless it nests defpacts that did: a step whose only cross-chain work is a
-- nested defpact, such as a nested @coin.transfer-crosschain@, is continued
-- with a proof on that defpact's target chain. A step that left no yield and
-- nests nothing is refused.
--
-- Whatever the proved step's own yield, every defpact it nests must have
-- chosen @cid@ ('nestedContinuesOn'), or the step is refused: a cross-chain
-- yield to @cid@ is the choice of the defpact that made it, not of the
-- defpacts it nests.
--
crossChainYieldTo :: CW.ChainId -> DefPactExec -> Either Text DefPactExec
crossChainYieldTo cid pe = case _peYield pe of
    Nothing
        | Map.null nestedExecs ->
            Left "verifyCont: the proved step left no cross-chain yield for this chain"
        | otherwise -> nestedChoseThisChain
    Just (Yield _ (Just (Provenance target _)) (Just _))
        | target == thisChain -> nestedChoseThisChain
        | otherwise -> Left "verifyCont: the proved yield is for another chain"
    Just (Yield _ (Just _) Nothing) ->
        Left "verifyCont: the proved yield does not record its source chain"
    Just (Yield _ Nothing _) ->
        Left "verifyCont: the proved yield has no target chain"
  where
    thisChain = Pact.ChainId (CW.chainIdToText cid)
    nestedExecs = _peNestedDefPactExec pe
    nestedChoseThisChain
        | all (nestedContinuesOn thisChain) nestedExecs = Right pe
        | otherwise =
            Left "verifyCont: a defpact nested in the proved step left no cross-chain yield for this chain"

-- | Whether a defpact nested in a proved step chose the chain @target@: it
-- left a cross-chain yield to @target@, or it left no yield and nests at
-- least one defpact; and every defpact it nests chose @target@ too.
--
nestedContinuesOn :: Pact.ChainId -> NestedDefPactExec -> Bool
nestedContinuesOn target npe = choseTarget && all (nestedContinuesOn target) innerExecs
  where
    innerExecs = _npeNestedDefPactExec npe
    choseTarget = case _npeYield npe of
        Just y -> isCrossChainYieldTo target y
        Nothing -> not (Map.null innerExecs)

-- | Whether a yield was made with the target chain @target@, recording the
-- chain it was made on, as @(yield obj target-chain)@ records it.
--
isCrossChainYieldTo :: Pact.ChainId -> Yield -> Bool
isCrossChainYieldTo target = \case
    Yield _ (Just (Provenance t _)) (Just _) -> t == target
    _ -> False

verifySPV :: ()
    => BlockHeaderDb
    -> BlockHeader
    -> Text -- ^ ETH or TXOUT - defines the type of proof used in validation
    -> ObjectData PactValue
    -> IO (Either Text (ObjectData PactValue))
verifySPV bdb bh proofType proof = runExceptT $ do
    let cid = CW._chainId bdb

    case proofType of
        "ETH" -> do
            throwError "verifySPV: ETH proof type is not yet supported in Pact5."
        "TXOUT" -> do
            oracle <- liftIO $ Oracle.createSpv bdb bh

            outputProof <- case pactObjectOutputProof proof of
                Left err -> throwError err
                Right u -> return u

            when (view outputProofChainId outputProof /= cid) $
                throwError "verifySPV: cannot redeem spv proof on wrong target chain"

            -- SPV proof verification is a 3-step process:
            --   1. Verify SPV TransactionOutput proof via Chainweb SPV API
            --   2. Decode tx outputs to 'CommandResult' 'Hash' _
            --   3. Extract tx outputs as a pact object and return the object

            TransactionOutput rawCommandResult <- catchAndDisplaySPVError $ liftIO $ verifyTransactionOutputProof oracle outputProof

            commandResult <- case Aeson.decodeStrict' @(CommandResult Hash Aeson.Value) rawCommandResult of
                Nothing -> throwError "verifySPV: Unable to decode SPV transaction output"
                Just cr -> return cr

            case _crResult commandResult of
                PactResultErr _ -> do
                    throwError "verifySPV: Failed command result in tx output proof"
                PactResultOk pv -> do
                    case pv of
                        PObject o -> do
                            return (ObjectData o)
                        _ -> do
                            throwError "verifySPV: command result not an object"
        _ -> do
            throwError $ "Unsupported SPV type: " <> proofType

pactObjectOutputProof :: ObjectData PactValue -> Either Text (TransactionOutputProof SHA512t_256)
pactObjectOutputProof (ObjectData o) = do
    case Aeson.decodeStrict' @(TransactionOutputProof SHA512t_256) $ encodeStable o of
        Nothing -> Left "pactObjectOutputProof: Failed to decode proof object"
        Just outputProof -> Right outputProof

-- | A failed proof check is reported as "spv verification failed: " and the
-- reason. The text is part of the on-chain result of a transaction that fails
-- on the proof, so it stays byte for byte.
catchAndDisplaySPVError :: ExceptT Text IO a -> ExceptT Text IO a
catchAndDisplaySPVError eio = catch eio $ \case
    SpvExceptionVerificationFailed m -> throwError ("spv verification failed: " <> m)
    spvErr -> throwM spvErr

-- | Find the index of a transaction, identified by its command hash, within
-- the block at the given height.
--
-- This moved here verbatim from the Pact-4 SPV module when that engine was
-- removed. It is engine-agnostic: on-chain transaction bytes are the JSON of
-- a @Command Text@ under both engines, and the command hash it compares is the
-- same digest, so the @\/spv@ endpoint is unaffected by the move.
getTxIdx
    :: HasCallStack
    => CanReadablePayloadCas tbl
    => BlockHeaderDb
    -> PayloadDb tbl
    -> BlockHeight
    -> Hash
    -> IO (Either Text Int)
getTxIdx bdb pdb bh th = do
    -- get BlockPayloadHash
    m <- maxEntry bdb
    ph <- seekAncestor bdb m (int bh) >>= \case
        Just x -> return $ Right $! view blockPayloadHash x
        Nothing -> return $ Left "unable to find payload associated with transaction hash"

    case ph of
      (Left !s) -> return $ Left s
      (Right !a) -> do
        -- get payload
        Just payload <- lookupPayloadWithHeight pdb (Just bh) a

        -- Find transaction index
        r <- S.each (_payloadWithOutputsTransactions payload)
          & S.map fst
          & S.mapM toTxHash
          & sindex (== th)

        r & note "unable to find transaction at the given block height"
          & fmap int
          & return
  where
    toPactTx :: MonadThrow m => Transaction -> m (Command Text)
    toPactTx (Transaction b) = decodeStrictOrThrow' b

    toTxHash :: MonadThrow m => Transaction -> m Hash
    toTxHash = fmap _cmdHash . toPactTx

    sfind :: Monad m => (a -> Bool) -> S.Stream (S.Of a) m () -> m (Maybe a)
    sfind p = S.head_ . S.dropWhile (not . p)

    sindex :: Monad m => (a -> Bool) -> S.Stream (S.Of a) m () -> m (Maybe Natural)
    sindex p s = S.zip (S.each [0..]) s & sfind (p . snd) & fmap (fmap fst)
