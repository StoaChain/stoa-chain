{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Stoa.AuditFixTransition
-- License: MIT
-- Stability: experimental
--
-- Mines in-process networks ACROSS the 'StoaAuditFix' activation height of
-- 'auditFixTransitionCpmTestVersion' (block height 20 on every chain) and
-- shows, through real transactions in real blocks, what changes at the
-- height: the old behaviour below it, the new one from the block at the
-- height on. "Chainweb.Test.Stoa.AuditFixFork" checks the flag decisions on
-- synthetic contexts; this checks them on the blocks the network mines.
--
-- Each test sets up below the height, mines across it, and compares.
--
-- * The smoke test of the transition version itself. Below the fork every
--   evaluation runs with the engine's 'FlagDisableStoaRowGasFix', so a row
--   write does not pay for re-encoding the row; from the fork on it does. Two
--   transactions go into each of the blocks at 18, 19 and 20, identical in
--   every block but for the name of an account: one creates a coin account (a
--   row write of a fixed size), the other writes nothing of its own. Below the
--   height each pays the same in both blocks. In the block at the height both
--   pay more -- every transaction does, because buying gas writes the payer's
--   coin account and that write counts in the transaction's own gas -- and the
--   account creation, one row write more, rises by more. The flags computed
--   from the real mined headers flip between the blocks at 19 and 20.
--
-- * The Pact 5.4.1 fixes ('FlagDisablePact54Fix' cleared from the height on):
--   a signer whose address names a key it does not hold, and capabilities
--   composed across module boundaries, behave as before in the block at 19
--   and are refused in the block at 20; the honest forms of the same things
--   keep working, and pay what they paid before.
--
-- * Code without a Pact expression (empty, blank, comments only): admitted
--   below the height; from it refused at admission, left out by the block
--   producer, and a block that carries it fails validation. And an evaluation
--   that produced no output has no result below the height (as before) and
--   the unit result from it.
--
-- * The retired natives ('FlagDisableRetiredNatives' set from the height on):
--   a transaction calling @hyperlane-message-id@ succeeds in the block at 19
--   and fails in the blocks at 20 and 21, with the fixed error of an unknown
--   name; a transaction calling @hash-keccak256@, kept, succeeds throughout.
--
-- * The duplicate Poseidon name, retired by the same flag: a transaction
--   calling @poseidon-hash-hack-a-chain@ succeeds in the block at 19 and
--   fails in the blocks at 20 and 21 with exactly the error of an unknown
--   name; a transaction calling @hash-poseidon@, the same function under its
--   canonical name, gives the same value in the blocks at 19, 20 and 21.
--
-- * The work charges ('FlagDisableStoaWorkGasFix' cleared from the height
--   on): three transactions go into each of the blocks at 19, 20 and 21, a
--   control that does no work, a small @int-to-str@ and a large one. Every
--   transaction pays a little more from the block at 20 (the row-gas fix
--   meters buying gas), the same for all three, so each is compared with the
--   control of its own block: the small one keeps its distance to the
--   control, and the large one moves away by exactly its work charge, then
--   stays there in the block at 21.
--
-- * The argument checks ('FlagDisableStoaArgCheckFix' cleared from the
--   height on): an index of 2^64 acts like 0 in the block at 19 and is refused
--   in the blocks at 20 and 21. The shift and make-list range refusal is
--   behind no flag: an out-of-range distance or count is refused in all
--   three blocks.
--
-- * What a failed and caught branch leaves behind ('FlagDisableStoaTryEventsFix'
--   cleared from the height on). The same twelve transactions go into each of
--   the blocks at 19, 20 and 21: a coin transfer of more than the sender
--   holds inside try, the same as a condition of enforce-one, the same after
--   a real transfer, a rotation of another account's guard inside try, a
--   module's events in successful, caught, default and nested branches, a
--   defpact step that catches a failure, a coin cross-chain transfer inside
--   try, a defpact started before a caught failure, a failing defpact inside
--   nested try, a defpact step that sets a cross-chain yield and then fails
--   inside try, a control and a plain transfer. In the block at 19 the
--   events and the defpact state of the failed branches are in the results;
--   from the block at 20 on they are not, and what each transaction did is.
--   The values, the balances, the guard and the gas are the same in every
--   block.
-- * The parse of the code ("Chainweb.Pact.CodeParseGas"): a control and a
--   transaction whose code is dear to parse go into each of the blocks at 19,
--   20 and 21. From the block at 20 the parse-heavy one moves away from the
--   control by exactly its parse charge. A gas limit that pays its size but
--   not its parse is admitted for the block at 19, refused at admission (on
--   the code text, before the parse) for the block at 22, and a block that
--   carries such a transaction fails validation.
--
module Chainweb.Test.Stoa.AuditFixTransition
( tests
) where

import Chainweb.BlockHeader (BlockHeader, ParentHeader(..), blockHeight, blockPayloadHash, genesisBlockHeader)
import Chainweb.BlockHeader.Internal qualified as BH
import Chainweb.BlockHeight
import Chainweb.Cut (Cut, _cutMap, _cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Logger (genericLogger)
import Chainweb.Mempool.Mempool (InsertError(..), InsertType(..), MempoolBackend(..))
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact.PactService (initialPayloadState, withPactService)
import Chainweb.Pact.PactService.Checkpointer (readFrom, SomeBlockM(..))
import Chainweb.Pact.Service.BlockValidation (pactPreInsertCheck, validateBlock)
import Chainweb.Pact.Types (testPactServiceConfig, throwIfNoHistory)
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Pact.CodeParseGas (chargedCodeGas, codeGasAllowance, codeShapeText, nsPerByte, nsPerToken)
import Chainweb.Pact5.TransactionExec (ExecSite(..), applyCmd, execSiteFlags, initialGasOf)
import Chainweb.Pact5.Types (TxContext(..), pactTransaction)
import Chainweb.Payload
    ( CheckablePayload(..), PayloadWithOutputs_(..), Transaction(..), TransactionOutput(..)
    , newPayloadWithOutputs, payloadWithOutputsToPayloadData
    )
import Chainweb.Payload.PayloadStore (lookupPayloadWithHeight)
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Cut.TestBlockDb (TestBlockDb(..), mkTestBlockDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest hiding (tests)
import Chainweb.Test.Pact5.Utils (coinModuleName, event, getTestLogLevel, successfulTx)
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion)
import Chainweb.Test.Utils (TestPact5CommandResult, withTempSQLiteResource)
import Chainweb.Time
import Chainweb.Utils (T2(..), int, sshow)
import Chainweb.Version
import Chainweb.WebBlockHeaderDB (getWebBlockHeaderDb)

import Control.Exception (ErrorCall, SomeException, evaluate, try)
import Control.Lens
import Control.Monad (forM_, replicateM_, void, when)
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource (runResourceT)

import Data.Aeson.Lens qualified as A
import Data.Decimal (Decimal)
import Data.Either (isLeft)
import Data.HashMap.Strict qualified as HM
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V

import Pact.Core.Capabilities (PactEvent)
import Pact.Core.ChainData qualified as PCD
import Pact.Core.Command.Client (mkCommandWithDynKeys')
import Pact.Core.Command.RPC (PactRPC)
import Pact.Core.DefPacts.Types (DefPactExec(..), Yield(..))
import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Environment (ExecutionFlag(..))
import Pact.Core.Errors (_boundedText, _peMsg)
import Pact.Core.Gas.Types (Gas(..), GasLimit(..))
import Pact.Core.Names (ModuleName(..), NamespaceName(..))
import Pact.Core.PactValue
import Pact.Core.SPV (noSPVSupport)
import Pact.JSON.Encode qualified as J

import PropertyMatchers ((?))
import PropertyMatchers qualified as P

import Servant.Client (responseBody)

import Test.Tasty
import Test.Tasty.HUnit

-- | 'StoaAuditFix' at block height 20 on every chain; see
-- 'auditFixTransitionCpmTestVersion'.
v :: ChainwebVersion
v = auditFixTransitionCpmTestVersion petersenChainGraph

chain0 :: ChainId
chain0 = unsafeChainId 0

-- | The activation height of the transition version.
forkHeight :: BlockHeight
forkHeight = BlockHeight 20

-- | What the fork clears at its height: the engine's five Stoa disable flags on
-- every evaluation site, and 'FlagDisablePact54Fix' on @/local@ and
-- transactions.
switchedFlags :: ExecSite -> Set ExecutionFlag
switchedFlags site
    | site `elem` [ExecLocal, ExecCmd] = Set.insert FlagDisablePact54Fix stoaFlags
    | otherwise = stoaFlags
  where
    stoaFlags = Set.fromList [FlagDisableStoaYieldFix, FlagDisableStoaRowGasFix, FlagDisableStoaWorkGasFix, FlagDisableStoaArgCheckFix, FlagDisableStoaTryEventsFix]

-- | What the fork adds at its height, on every evaluation site: the flag that
-- retires natives.
addedFlags :: Set ExecutionFlag
addedFlags = Set.singleton FlagDisableRetiredNatives

allSites :: [ExecSite]
allSites = [minBound .. maxBound]

-- | The context in which the block on top of @parent@ executes.
ctxOnTopOf :: BlockHeader -> TxContext
ctxOnTopOf parent = TxContext
    { _tcParentHeader = ParentHeader parent
    , _tcMiner = noMiner
    }

-- -------------------------------------------------------------------------- --
-- Fixture helpers

latestCut :: Fixture -> IO Cut
latestCut fx = do
    cf <- CutFixture.cutFixture fx
    cf ^. CutFixture.fixtureCutDb . cut

-- | Mine until the newest block on every chain is at @h@.
mineTo :: Fixture -> BlockHeight -> IO ()
mineTo fx h = do
    cur <- _cutMaxHeight <$> latestCut fx
    when (cur > h) $
        assertFailure ("already at " <> show cur <> ", past " <> show h)
    replicateM_ (int (h - cur)) (CutFixture.advanceAllChains_ fx)

-- | Put commands into chain 0's mempool WITHOUT the admission checks, the way
-- another node's mempool may hold them. Block building and block validation
-- are then the only checks they meet, which is what a consensus rule is
-- about.
insertUnchecked :: Fixture -> [Command Text] -> IO ()
insertUnchecked fx cmds = do
    cf <- CutFixture.cutFixture fx
    let mempool = cf ^?! CutFixture.fixtureMempools . atChain chain0
    txs <- traverse (either (assertFailure . ("unparsedCommand: " <>)) pure . Pact5.unparsedCommand) cmds
    mempoolInsert mempool UncheckedInsert (V.fromList txs)

-- | Mine one block on every chain and poll chain 0 for the commands.
mineAndPoll :: Fixture -> [Command Text] -> IO [Maybe TestPact5CommandResult]
mineAndPoll fx cmds = do
    CutFixture.advanceAllChains_ fx
    poll fx v chain0 (cmdToRequestKey <$> cmds)

-- | Send through @/send@, mine one block on every chain, poll.
sendMineAndPoll :: Fixture -> [Command Text] -> IO [Maybe TestPact5CommandResult]
sendMineAndPoll fx cmds = do
    send fx v chain0 cmds
    mineAndPoll fx cmds

-- | The admission check chain 0 runs on these commands now (the pact half of
-- the mempool's pre-insert check: the same validation as a block's, plus
-- buying gas), without inserting them. It validates for the block on top of
-- the newest one.
admission :: Fixture -> [Command Text] -> IO [Maybe InsertError]
admission fx cmds = do
    cf <- CutFixture.cutFixture fx
    let pactQueue = cf ^?! CutFixture.fixturePactQueues . atChain chain0
    txs <- traverse (either (assertFailure . ("unparsedCommand: " <>)) pure . Pact5.unparsedCommand) cmds
    V.toList <$> pactPreInsertCheck (V.fromList txs) pactQueue

-- | Validate the newest block of chain 0 again, but with these commands as
-- its transactions: the verdict of block validation on a block that carries
-- them, at that block's height. A refused block throws; the test logger
-- fails on the error log that follows, which stops the pact service of chain
-- 0 in this fixture, so this has to be the LAST step of a test.
validateAsNewestBlock :: Fixture -> [Command Text] -> IO (Either SomeException ())
validateAsNewestBlock fx cmds = do
    cf <- CutFixture.cutFixture fx
    c <- latestCut fx
    let hdr = _cutMap c HM.! chain0
        pactQueue = cf ^?! CutFixture.fixturePactQueues . atChain chain0
    pwo <- lookupPayloadWithHeight (cf ^. CutFixture.fixturePayloadDb) (Just (view blockHeight hdr)) (view blockPayloadHash hdr)
        >>= maybe (assertFailure "the newest payload is not in the payload db") pure
    let crafted = newPayloadWithOutputs (_payloadWithOutputsMiner pwo) (_payloadWithOutputsCoinbase pwo)
            (V.fromList [ (Transaction (J.encodeStrict cmd), TransactionOutput mempty) | cmd <- cmds ])
    try (void (validateBlock hdr (CheckablePayload (payloadWithOutputsToPayloadData crafted)) pactQueue))

-- | Like 'buildTextCmd', but the payload keeps every signer's '_siAddress'
-- ('buildTextCmd' goes through 'mkCommandWithDynKeys', which always writes
-- 'Nothing' there), carries the given network id, and the nonce defaults to
-- a fixed text: set one per command.
buildTextCmdWith :: Maybe PCD.NetworkId -> CmdBuilder -> IO (Command Text)
buildTextCmdWith nid cb = do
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
            (fromMaybe "t1-nonce" (_cbNonce cb))
            (StableEncoding pm)
            (_csSigner <$> _cbSigners cb)
            Nothing
            nid
    fmap T.decodeUtf8 <$> mkCommandWithDynKeys' kps (J.encodeStrict payload)

-- | The network id of the test version, as 'buildTextCmd' writes it.
ownNetworkId :: PCD.NetworkId
ownNetworkId = PCD.NetworkId (sshow v)

-- | Mined in the block at height @h@, as @/poll@ reports it.
minedAt :: BlockHeight -> P.Prop TestPact5CommandResult
minedAt h = P.fun _crMetaData
    ? P.match (_Just . A._Object . at "blockHeight" . _Just . A._Number)
    ? P.equals (fromIntegral h)

-- | Mined in the block at height @h@, and succeeded.
okAt :: BlockHeight -> P.Prop (Maybe TestPact5CommandResult)
okAt h = P.match _Just ? P.checkAll [successfulTx, minedAt h]

-- | Not in any block: @/poll@ has no result for it, or only the note that
-- the node left it out (badlisted), which carries no block metadata.
notMined :: P.Prop (Maybe TestPact5CommandResult)
notMined = \case
    Nothing -> pure ()
    Just cr -> assertBool ("in a block: " <> show cr) (isNothing (_crMetaData cr))

-- | The request keys of the transactions in the block just mined on chain 0.
blockRequestKeys :: (Cut, ChainMap (V.Vector TestPact5CommandResult)) -> [RequestKey]
blockRequestKeys (_, results) = V.toList (_crReqKey <$> (results ^?! atChain chain0))

-- | Mined in the block at height @h@, and failed with a message containing
-- @msg@.
failedAt :: BlockHeight -> Text -> P.Prop (Maybe TestPact5CommandResult)
failedAt h msg = P.match _Just ? P.checkAll
    [ P.fun _crResult ? P.match _PactResultErr ? P.fun _peMsg ? P.fun _boundedText ? textContains msg
    , minedAt h
    ]

gasOf :: Maybe TestPact5CommandResult -> IO Gas
gasOf = maybe (assertFailure "no command result") (pure . _crGas)

gasInt :: Gas -> Int
gasInt = fromEnum

coinCap :: Text -> [PactValue] -> CapToken QualifiedName PactValue
coinCap n = CapToken (QualifiedName n (ModuleName "coin" Nothing))

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "StoaAuditFix transition (test version)"
    [ smokeTest baseRdb
    , pact54FixTest baseRdb
    , emptyCodeTest baseRdb
    , emptyOutputTest baseRdb
    , networkIdTest baseRdb
    , retiredNativesTest baseRdb
    , retiredPoseidonNameTest baseRdb
    , workGasTest baseRdb
    , argCheckTest baseRdb
    , tryEventsTest baseRdb
    , parseGasTest baseRdb
    ]

-- -------------------------------------------------------------------------- --
-- The transition version itself

smokeTest :: RocksDb -> TestTree
smokeTest baseRdb = testCaseSteps "the fork switches in exactly the block at its height" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let -- One row write of a fixed size: the account names have the
                -- same length, and the guard is the same keyset.
                createAccountTx :: Text -> IO (Command Text)
                createAccountTx name = buildTextCmd v
                    $ set cbRPC (mkExec
                        ("(coin.create-account \"" <> name <> "\" (read-keyset \"ks\"))")
                        (mkKeySetData "ks" [sender00]))
                    $ defaultCmd chain0
                -- Writes nothing.
                noWriteTx :: IO (Command Text)
                noWriteTx = buildTextCmd v
                    $ set cbRPC (mkExec' "(+ 1 2)")
                    $ defaultCmd chain0
                -- Send a row write and a no-write transaction, mine one block
                -- on every chain, and return the new cut and the two results.
                mineBatch :: Text -> IO (Cut, [Maybe TestPact5CommandResult])
                mineBatch suffix = do
                    create <- createAccountTx ("t1-row-" <> suffix)
                    noWrite <- noWriteTx
                    rs <- sendMineAndPoll fx [create, noWrite]
                    c <- latestCut fx
                    return (c, rs)

            step "the version has StoaAuditFix at block height 20 on every chain"
            forM_ (chainIds v) $ \cid ->
                assertEqual (show cid)
                    (Just (ForkAtBlockHeight forkHeight))
                    (v ^? versionForks . at StoaAuditFix . _Just . atChain cid)

            step "mine until the newest blocks are at 17"
            mineTo fx (forkHeight - 3)
            c17 <- latestCut fx

            step "the same two transactions in the blocks at 18 and 19 (below the height) and at 20 (the height)"
            (c18, rs18) <- mineBatch "0"
            (c19, rs19) <- mineBatch "1"
            (c20, rs20) <- mineBatch "2"

            rs18 & P.list [okAt (forkHeight - 2), okAt (forkHeight - 2)]
            rs19 & P.list [okAt (forkHeight - 1), okAt (forkHeight - 1)]
            rs20 & P.list [okAt forkHeight, okAt forkHeight]

            step "gas: from the block at the height on, every row write pays for its re-encoding"
            [create18, noWrite18] <- traverse gasOf rs18
            [create19, noWrite19] <- traverse gasOf rs19
            [create20, noWrite20] <- traverse gasOf rs20
            let gasNumbers = "row write 18/19/20: " <> show (create18, create19, create20)
                    <> "; no write 18/19/20: " <> show (noWrite18, noWrite19, noWrite20)
            step gasNumbers
            -- Below the height the same transactions pay the same.
            assertEqual "row write, 18 and 19" create18 create19
            assertEqual "no write, 18 and 19" noWrite18 noWrite19
            -- At the height every transaction pays more, because buying gas
            -- writes the payer's coin account (and that write is metered in
            -- the transaction's own gas) ...
            assertBool ("no write: more gas at 20 than at 19; " <> gasNumbers)
                (noWrite20 > noWrite19)
            -- ... and a transaction that writes one more row pays more still.
            assertBool ("row write: a larger rise than the no-write transaction; " <> gasNumbers)
                (gasInt create20 - gasInt create19 > gasInt noWrite20 - gasInt noWrite19)

            step "flags: on every chain, the block at 19 ran with the switched flags, the block at 20 without them and with the retired-natives flag"
            forM_ (HM.toList (_cutMap c18)) $ \(cid, hdr18) -> do
                let hdr19 = _cutMap c19 HM.! cid
                assertEqual (show cid <> ": parent of the block at 19")
                    (forkHeight - 2) (view blockHeight hdr18)
                assertEqual (show cid <> ": parent of the block at 20")
                    (forkHeight - 1) (view blockHeight hdr19)
                forM_ allSites $ \site -> do
                    let flags19 = execSiteFlags site (ctxOnTopOf hdr18)
                        flags20 = execSiteFlags site (ctxOnTopOf hdr19)
                    assertBool (show (cid, site) <> ": block at 19 carries the switched flags")
                        (switchedFlags site `Set.isSubsetOf` flags19)
                    assertBool (show (cid, site) <> ": block at 20 carries none of them")
                        (Set.disjoint (switchedFlags site) flags20)
                    assertBool (show (cid, site) <> ": block at 19 does not carry the retired-natives flag")
                        (Set.disjoint addedFlags flags19)
                    assertBool (show (cid, site) <> ": block at 20 carries it")
                        (addedFlags `Set.isSubsetOf` flags20)
                    assertEqual (show (cid, site) <> ": nothing else changes at the height")
                        flags19 ((flags20 `Set.difference` addedFlags) `Set.union` switchedFlags site)

            step "and the newest blocks are where the test says they are"
            assertEqual "cut at 17" (forkHeight - 3) (_cutMaxHeight c17)
            assertEqual "cut at 20" forkHeight (_cutMaxHeight c20)

-- -------------------------------------------------------------------------- --
-- The Pact 5.4.1 fixes

-- | sender00, signing for gas and for exactly one coin transfer to @receiver@.
transferSigner :: Text -> Decimal -> CmdSigner
transferSigner receiver amount = mkEd25519Signer' sender00
    [ coinCap "GAS" []
    , coinCap "TRANSFER" [PString "sender00", PString receiver, PDecimal amount]
    ]

-- | Two modules. @t1-outer@'s defcap composes a capability declared in
-- @t1-inner@; @t1-inner@ also composes its own capability, the control. The
-- shape of upstream Pact's @compose-caps-bug.repl@.
deployComposeCode :: Text
deployComposeCode = T.unlines
    [ "(namespace 'free)"
    , "(module t1-inner G"
    , "  (defcap G () true)"
    , "  (defcap INNER () true)"
    , "  (defcap LOCAL-OUTER () (compose-capability (INNER)))"
    , "  (defun guarded:string () (require-capability (INNER)) \"inner\")"
    , "  (defun local-call:string () (with-capability (LOCAL-OUTER) (guarded))))"
    , "(module t1-outer G"
    , "  (defcap G () true)"
    , "  (defcap OUTER () (compose-capability (free.t1-inner.INNER)))"
    , "  (defun call:string () (with-capability (OUTER) (free.t1-inner.guarded))))"
    ]

-- | Two more modules, for the shapes in which a capability guards value
-- rather than a plain function:
--
-- * @t1-vault.GATE@: an argument-less capability with body @true@ that a
--   function requires before it acts;
-- * @t1-vault.VAULT@: an argument-less capability with body @true@ whose
--   capability guard guards a real coin account.
--
-- @t1-other@ composes both from outside their module. @t1-vault@ itself pays
-- out of its account by acquiring its OWN capability and installing the
-- managed capability @coin.TRANSFER@ of another module -- once through a
-- module reference, once directly. That is the honest pattern and must keep
-- working on both sides of the height.
--
-- The deployment also creates the vault's coin account and returns its name.
deployVaultCode :: Text
deployVaultCode = T.unlines
    [ "(namespace 'free)"
    , "(module t1-vault G"
    , "  (defcap G () true)"
    , "  (defcap GATE () true)"
    , "  (defcap VAULT () true)"
    , "  (defun gated:string () (require-capability (GATE)) \"gated\")"
    , "  (defun vault-guard:guard () (create-capability-guard (VAULT)))"
    , "  (defun vault-account:string () (create-principal (vault-guard)))"
    , "  (defun pay-out:string (receiver:string amount:decimal)"
    , "    (let ((ref-coin:module{fungible-v2} coin))"
    , "      (with-capability (VAULT)"
    , "        (install-capability (ref-coin::TRANSFER (vault-account) receiver amount))"
    , "        (ref-coin::transfer (vault-account) receiver amount))))"
    , "  (defun pay-out-direct:string (receiver:string amount:decimal)"
    , "    (with-capability (VAULT)"
    , "      (install-capability (coin.TRANSFER (vault-account) receiver amount))"
    , "      (coin.transfer (vault-account) receiver amount))))"
    , "(module t1-other G"
    , "  (defcap G () true)"
    , "  (defcap OTHER-GATE () (compose-capability (free.t1-vault.GATE)))"
    , "  (defcap OTHER-VAULT () (compose-capability (free.t1-vault.VAULT)))"
    , "  (defun use-gate:string () (with-capability (OTHER-GATE) (free.t1-vault.gated)))"
    , "  (defun pay-from-vault:string (receiver:string amount:decimal)"
    , "    (with-capability (OTHER-VAULT)"
    , "      (install-capability (coin.TRANSFER (free.t1-vault.vault-account) receiver amount))"
    , "      (coin.transfer (free.t1-vault.vault-account) receiver amount))))"
    , "(coin.create-account (free.t1-vault.vault-account) (free.t1-vault.vault-guard))"
    , "(free.t1-vault.vault-account)"
    ]

pact54FixTest :: RocksDb -> TestTree
pact54FixTest baseRdb = testCaseSteps "the Pact 5.4.1 fixes: as before in the block at 19 and applied from the block at 20" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let payer = mkEd25519Signer' sender00 []
                -- A WebAuthn signer whose addr names sender01's ED25519 key,
                -- a key it does not hold.
                addrSigner = mkWebAuthnSigner' sender02WebAuthn []
                    & csSigner . siAddress ?~ fst sender01
                enforceKs ks =
                    mkExec "(enforce-keyset (read-keyset \"ks\"))" (mkKeySetData "ks" ks)
                -- Satisfies sender01's keyset through the addr alone. Goes
                -- into the mempool unchecked (see 'insertUnchecked').
                addrTx nonce = buildTextCmdWith (Just ownNetworkId)
                    $ set cbNonce (Just nonce)
                    $ set cbSigners [addrSigner, payer]
                    $ set cbRPC (enforceKs [sender01])
                    $ defaultCmd chain0
                -- The key holder itself.
                ownerTx nonce = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbSigners [mkEd25519Signer' sender01 [], payer]
                    $ set cbRPC (enforceKs [sender01])
                    $ defaultCmd chain0
                -- An honest WebAuthn signer satisfying its own keyset. Built
                -- with the same helper, so the signer's key text is
                -- byte-identical to the key text in the keyset.
                webAuthnTx = buildTextCmdWith (Just ownNetworkId)
                    $ set cbNonce (Just "pst-webauthn")
                    $ set cbSigners [mkWebAuthnSigner' sender02WebAuthnPrefixed [], payer]
                    $ set cbRPC (enforceKs [sender02WebAuthnPrefixed])
                    $ defaultCmd chain0
                -- Signed by sender00, for gas only: no user account is
                -- debited by these.
                callTx code = buildTextCmd v
                    $ set cbRPC (mkExec' code)
                    $ defaultCmd chain0
                -- A plain transfer out of sender00's own account, signed with
                -- exactly the capabilities it needs. The amount is given
                -- twice: as Pact source text and as the decimal in the signed
                -- capability.
                userTransferTx receiver amountText amount = buildTextCmd v
                    $ set cbSigners [transferSigner receiver amount]
                    $ set cbRPC (mkExec' ("(coin.transfer \"sender00\" \"" <> receiver <> "\" " <> amountText <> ")"))
                    $ defaultCmd chain0
                -- The fixture builds blocks of at most 100,000 gas (by gas
                -- LIMIT), so a deployment goes into a block of its own.
                deployTx code = buildTextCmd v
                    $ set cbGasLimit (GasLimit (Gas 99_000))
                    $ set cbRPC (mkExec' code)
                    $ defaultCmd chain0
                keysetFailure = "Keyset failure"
                moduleAdminMissing = "has not been acquired"

            step "deploy the two composition modules"
            deploy1 <- deployTx deployComposeCode
            sendMineAndPoll fx [deploy1] >>= P.list [P.match _Just successfulTx]

            step "deploy the vault modules and create the vault"
            deploy2 <- deployTx deployVaultCode
            deployRes <- sendMineAndPoll fx [deploy2]
            vault <- case deployRes of
                [Just cr] | PactResultOk (PString acct) <- _crResult cr -> pure acct
                _ -> assertFailure ("vault deployment failed: " <> show deployRes)

            step "fund the vault with 100.0"
            fund <- userTransferTx vault "100.0" 100.0
            sendMineAndPoll fx [fund] >>= P.list [P.match _Just successfulTx]

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            -- In the block at 19, below the height: the old behaviour, exactly.
            step "the block at 19: the old behaviour is kept"
            pre1 <- addrTx "pre-addr"
            pre2 <- callTx "(free.t1-outer.call)"
            pre3 <- ownerTx "pre-owner"
            pre4 <- callTx "(free.t1-other.use-gate)"
            pre5 <- callTx "(free.t1-other.pay-from-vault \"sender01\" 1.0)"
            pre6 <- callTx "(free.t1-vault.pay-out \"sender01\" 1.0)"
            pre7 <- callTx "(free.t1-vault.pay-out-direct \"sender01\" 1.0)"
            preControl <- callTx "(+ 1 2)"
            insertUnchecked fx [pre1]
            send fx v chain0 [pre2, pre3, pre4, pre5, pre6, pre7, preControl]
            preRes <- mineAndPoll fx [pre1, pre2, pre3, pre4, pre5, pre6, pre7, preControl]
            preRes & P.list (replicate 8 (okAt (forkHeight - 1)))

            -- In the block at 20, the height: the same shapes are now
            -- refused. They are still mined -- the change is at execution,
            -- not at admission.
            step "the block at 20: the signer's addr and the composed foreign capabilities no longer count"
            pst1 <- addrTx "pst-addr"
            pst2 <- callTx "(free.t1-outer.call)"
            pst3 <- callTx "(free.t1-other.use-gate)"
            pst4 <- callTx "(free.t1-other.pay-from-vault \"sender01\" 1.0)"
            insertUnchecked fx [pst1]
            send fx v chain0 [pst2, pst3, pst4]
            mineAndPoll fx [pst1, pst2, pst3, pst4] >>= P.list
                [ failedAt forkHeight keysetFailure
                , failedAt forkHeight moduleAdminMissing
                , failedAt forkHeight moduleAdminMissing
                , failedAt forkHeight moduleAdminMissing
                ]

            step "the block at 21: honest signers, same-module composition and installing another module's managed capability still work"
            pst5 <- ownerTx "pst-owner"
            pst6 <- webAuthnTx
            pst7 <- callTx "(free.t1-inner.local-call)"
            pst8 <- callTx "(free.t1-vault.pay-out \"sender01\" 1.0)"
            pst9 <- callTx "(free.t1-vault.pay-out-direct \"sender01\" 1.0)"
            pst10 <- userTransferTx "sender01" "1.0" 1.0
            pstControl <- callTx "(+ 1 2)"
            postRes <- sendMineAndPoll fx [pst5, pst6, pst7, pst8, pst9, pst10, pstControl]
            postRes & P.list (replicate 7 (okAt (forkHeight + 1)))

            -- 100.0, less 1.0 taken through the composed capability and 2.0
            -- paid out below the height, less 2.0 paid out after it: the
            -- refused attempt at 20 moved nothing.
            step "the vault lost nothing in the block at 20"
            balanceTx <- callTx $
                "(enforce (= (coin.get-balance \"" <> vault <> "\") 95.0) \"vault balance\")"
            sendMineAndPoll fx [balanceTx] >>= P.list [P.match _Just successfulTx]

            -- Same code, same signers, equal-length nonces. Every transaction
            -- pays a little more from the height on (the fork also meters the
            -- payer's row write, see the smoke test), and the honest key
            -- holder's transaction must rise by exactly that and no more.
            step "the key holder pays what it paid before, plus only the fork-wide change"
            ownerPre <- gasOf (preRes !! 2)
            controlPre <- gasOf (preRes !! 7)
            ownerPost <- gasOf (postRes !! 0)
            controlPost <- gasOf (postRes !! 6)
            let gasNumbers = "owner " <> show (ownerPre, ownerPost) <> ", control " <> show (controlPre, controlPost)
            step gasNumbers
            assertEqual ("rise of the key holder's transaction vs. the control's; " <> gasNumbers)
                (gasInt controlPost - gasInt controlPre)
                (gasInt ownerPost - gasInt ownerPre)

-- -------------------------------------------------------------------------- --
-- Code without a Pact expression

-- | Code that parses to no Pact expression at all.
emptyCodes :: [Text]
emptyCodes = ["", "   ", ";; a comment and nothing else"]

-- | The text of 'InsertErrorEmptyCode'.
emptyCodeError :: Text
emptyCodeError = "Transaction code is empty"

emptyCodeTx :: Text -> Text -> IO (Command Text)
emptyCodeTx nonce code = buildTextCmd v
    $ set cbNonce (Just nonce)
    $ set cbRPC (mkExec' code)
    $ defaultCmd chain0

-- | Below the height such a transaction is only shown to pass admission: if
-- it were mined there, producing that block would not finish (that is the
-- behaviour the fork removes, see 'emptyOutputTest'), and this fixture would
-- stop with it.
emptyCodeTest :: RocksDb -> TestTree
emptyCodeTest baseRdb = testCaseSteps "code without a Pact expression: admitted below the height and refused from it" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let batch prefix = sequence
                    [ emptyCodeTx (prefix <> sshow i) code | (i, code) <- zip [0 :: Int ..] emptyCodes ]

            step "the newest blocks at 18: a node admits them for the block at 19"
            mineTo fx (forkHeight - 2)
            preBatch <- batch "pre-empty-"
            admission fx preBatch >>= P.list (Nothing <$ emptyCodes & map P.equals)

            step "the newest blocks at 19: a node refuses them for the block at 20, the height"
            mineTo fx (forkHeight - 1)
            postBatch <- batch "pst-empty-"
            admission fx postBatch >>= P.list (Just InsertErrorEmptyCode <$ emptyCodes & map P.equals)

            step "/send refuses them"
            forM_ postBatch $ \tx ->
                send fx v chain0 [tx]
                    & P.throws ? P.match _FailureResponse ? P.fun responseBody ? textContains emptyCodeError

            step "an ordinary transaction is admitted and mined in the block at 20"
            ordinary <- buildTextCmd v (defaultCmd chain0)
            sendMineAndPoll fx [ordinary] >>= P.list [okAt forkHeight]

            step "inserted without the admission checks, the block producer leaves them out of the block at 21"
            unchecked <- batch "unc-empty-"
            insertUnchecked fx unchecked
            control <- buildTextCmd v (defaultCmd chain0)
            send fx v chain0 [control]
            mined <- CutFixture.advanceAllChains fx
            assertEqual "the transactions of the block at 21 on chain 0"
                [cmdToRequestKey control] (blockRequestKeys mined)
            poll fx v chain0 (cmdToRequestKey <$> (control : unchecked))
                >>= P.list (okAt (forkHeight + 1) : (notMined <$ emptyCodes))

            -- Last: this stops the pact service of chain 0 in this fixture.
            step "block validation refuses a block that carries one"
            carried <- emptyCodeTx "blk-empty-0" ""
            validateAsNewestBlock fx [carried] >>= \case
                Right () -> assertFailure "a block carrying code without a Pact expression was accepted"
                Left e -> sshow e & textContains emptyCodeError

-- -------------------------------------------------------------------------- --
-- Network id

-- | A transaction made for another network (here @mainnet01@), or for no
-- network, next to one made for this network. The mempool refuses the first
-- two at @/send@ on both sides of the height (its pure pre-insert check, which
-- is admission policy), so they reach a block only through a mempool that
-- holds them unchecked -- 'insertUnchecked' -- as another node's may.
networkIdTest :: RocksDb -> TestTree
networkIdTest baseRdb = testCaseSteps "a transaction for another network: accepted in a block below the height and refused from it" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let txFor nonce nid = buildTextCmdWith nid
                    $ set cbNonce (Just nonce)
                    $ set cbRPC (mkExec' "(+ 1 2)")
                    $ defaultCmd chain0
                otherNetwork = Just (PCD.NetworkId "mainnet01")
                ownName = getChainwebVersionName (_versionName v)
                metadataMismatch = "conflicts with this endpoint"

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            step "/send refuses the other network's transaction and the one without a network id (admission policy)"
            forM_ [("snd-other", otherNetwork), ("snd-none", Nothing)] $ \(nonce, nid) -> do
                tx <- txFor nonce nid
                send fx v chain0 [tx]
                    & P.throws ? P.match _FailureResponse ? P.fun responseBody ? textContains metadataMismatch

            step "the block at 19: all three pass the validation of a block and are mined"
            preOther <- txFor "pre-other" otherNetwork
            preNone <- txFor "pre-none" Nothing
            preOwn <- txFor "pre-own" (Just ownNetworkId)
            admission fx [preOther, preNone, preOwn] >>= P.list (replicate 3 (P.equals Nothing))
            insertUnchecked fx [preOther, preNone]
            send fx v chain0 [preOwn]
            mineAndPoll fx [preOther, preNone, preOwn] >>= P.list (replicate 3 (okAt (forkHeight - 1)))

            step "the block at 20: the validation of a block refuses the first two"
            pstOther <- txFor "pst-other" otherNetwork
            pstNone <- txFor "pst-none" Nothing
            pstOwn <- txFor "pst-own" (Just ownNetworkId)
            admission fx [pstOther, pstNone, pstOwn] >>= P.list
                [ P.equals (Just (InsertErrorWrongNetwork ownName "mainnet01"))
                , P.equals (Just (InsertErrorWrongNetwork ownName "(none)"))
                , P.equals Nothing
                ]
            insertUnchecked fx [pstOther, pstNone]
            send fx v chain0 [pstOwn]
            mined <- CutFixture.advanceAllChains fx
            assertEqual "the transactions of the block at 20 on chain 0"
                [cmdToRequestKey pstOwn] (blockRequestKeys mined)
            poll fx v chain0 (cmdToRequestKey <$> [pstOther, pstNone, pstOwn])
                >>= P.list [notMined, notMined, okAt forkHeight]

            -- Last: this stops the pact service of chain 0 in this fixture.
            step "block validation refuses a block that carries one"
            carried <- txFor "blk-other" otherNetwork
            validateAsNewestBlock fx [carried] >>= \case
                Right () -> assertFailure "a block carrying another network's transaction was accepted"
                Left e -> sshow e & textContains "Wrong network"

-- -------------------------------------------------------------------------- --
-- The retired natives

-- | A call to @hyperlane-message-id@ (the example of upstream Pact's
-- @hyperlane.repl@) and its result.
hyperlaneMessageIdCall :: Text
hyperlaneMessageIdCall = T.concat
    [ "(hyperlane-message-id {\"destinationDomain\": 1,\"nonce\": 325,\"originDomain\": 626"
    , ",\"recipient\": \"AAAAAAAAAADpgrOqkM0BOY-FQnNzkDXuYlsVcf50GRU\""
    , ",\"sender\": \"AAAAAAAAAAAAAAAAf6k4W-ECrD6sKXSD3WIz1is-FJY\""
    , ",\"messageBody\": \"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHsABHsicHJlZCI6ICJrZXlzLWFsbCIsICJrZXlzIjpbImRhMWEzMzliZDgyZDJjMmU5MTgwNjI2YTAwZGMwNDMyNzVkZWIzYWJhYmIyN2I1NzM4YWJmNmI5ZGNlZThkYjYiXX0\""
    , ",\"version\": 1})"
    ]

hyperlaneMessageId :: Text
hyperlaneMessageId = "9lxextceVw0b18kUdfwSze-3Iw7OE-Z5Kq9I8HTDKGE"

-- | The on-chain error of a call to a retired native: with the native gone,
-- the bare name is read as a module reference, and there is no such module.
retiredNativeError :: Text
retiredNativeError = "Cannot find module:  hyperlane-message-id"

retiredNativesTest :: RocksDb -> TestTree
retiredNativesTest baseRdb = testCaseSteps "the retired natives: hyperlane-message-id works in the block at 19 and fails from the block at 20" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let callTx :: Text -> Text -> IO (Command Text)
                callTx nonce code = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbRPC (mkExec' code)
                    $ defaultCmd chain0
                -- A hash native that stays: the control.
                keccakCall = "(hash-keccak256 [\"aGVsbG8\"])"
                okWith h value = P.match _Just ? P.checkAll
                    [ P.fun _crResult ? P.match _PactResultOk ? P.equals value
                    , minedAt h
                    ]

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            step "the block at 19: hyperlane-message-id resolves and runs"
            hyp19 <- callTx "pre-hyp" hyperlaneMessageIdCall
            ctl19 <- callTx "pre-kec" keccakCall
            sendMineAndPoll fx [hyp19, ctl19] >>= P.list
                [ okWith (forkHeight - 1) (PString hyperlaneMessageId)
                , okAt (forkHeight - 1)
                ]

            step "the block at 20: it no longer resolves, and the control still runs"
            hyp20 <- callTx "pst-hyp" hyperlaneMessageIdCall
            ctl20 <- callTx "pst-kec" keccakCall
            sendMineAndPoll fx [hyp20, ctl20] >>= P.list
                [ failedAt forkHeight retiredNativeError
                , okAt forkHeight
                ]

            step "the block at 21: and so it stays"
            hyp21 <- callTx "pst-hyp-2" hyperlaneMessageIdCall
            sendMineAndPoll fx [hyp21] >>= P.list [failedAt (forkHeight + 1) retiredNativeError]

-- | The same Poseidon hash under its two names, on the same inputs.
poseidonHackACall, hashPoseidonCall :: Text
poseidonHackACall = "(poseidon-hash-hack-a-chain 1 2 3)"
hashPoseidonCall = "(hash-poseidon 1 2 3)"

-- | Their value: the vector of upstream Pact's @poseidon-hash.repl@ for 1 2 3.
poseidonDigest :: Integer
poseidonDigest = 6542985608222806190361240322586112750744169038454362455181422643027100751666

-- | The whole on-chain error of a call to the retired duplicate name.
poseidonHackAError :: Text
poseidonHackAError = "Cannot find module:  poseidon-hash-hack-a-chain"

retiredPoseidonNameTest :: RocksDb -> TestTree
retiredPoseidonNameTest baseRdb = testCaseSteps "the duplicate Poseidon name: poseidon-hash-hack-a-chain works in the block at 19 and fails from the block at 20 while hash-poseidon gives the same value" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let callTx :: Text -> Text -> IO (Command Text)
                callTx nonce code = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbRPC (mkExec' code)
                    $ defaultCmd chain0
                digestAt h = P.match _Just ? P.checkAll
                    [ P.fun _crResult ? P.match _PactResultOk ? P.equals (PInteger poseidonDigest)
                    , minedAt h
                    ]
                -- Failed with exactly this message (not just one containing it).
                refusedAt h = P.match _Just ? P.checkAll
                    [ P.fun _crResult ? P.match _PactResultErr ? P.fun _peMsg ? P.fun _boundedText
                        ? P.equals poseidonHackAError
                    , minedAt h
                    ]

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            step "the block at 19: both names resolve and give the same value"
            hack19 <- callTx "pre-pos-hack" poseidonHackACall
            canon19 <- callTx "pre-pos" hashPoseidonCall
            sendMineAndPoll fx [hack19, canon19] >>= P.list
                [ digestAt (forkHeight - 1)
                , digestAt (forkHeight - 1)
                ]

            step "the block at 20: the duplicate name is refused; hash-poseidon gives the same value"
            hack20 <- callTx "pst-pos-hack" poseidonHackACall
            canon20 <- callTx "pst-pos" hashPoseidonCall
            sendMineAndPoll fx [hack20, canon20] >>= P.list
                [ refusedAt forkHeight
                , digestAt forkHeight
                ]

            step "the block at 21: and so it stays"
            hack21 <- callTx "pst-pos-hack-2" poseidonHackACall
            canon21 <- callTx "pst-pos-2" hashPoseidonCall
            sendMineAndPoll fx [hack21, canon21] >>= P.list
                [ refusedAt (forkHeight + 1)
                , digestAt (forkHeight + 1)
                ]

-- | A large @int-to-str@: a 54397-bit number in base 16 is 13600 characters
-- over 850 limbs, so from the fork on it also pays 13600 * (850 - 100) =
-- 10,200,000 milligas, exactly 10,200 gas ("Pact.Core.Gas.TableGasModel",
-- 'Pact.Core.Gas.TableGasModel.intToStrWorkGas').
bigIntToStrCall, smallIntToStrCall, controlCall :: Text
bigIntToStrCall = "(typeof (int-to-str 16 (^ 2 54396)))"
-- | A 6001-bit number: 94 limbs, under the 100-limb threshold, so no work charge.
smallIntToStrCall = "(typeof (int-to-str 16 (^ 2 6000)))"
controlCall = "(typeof 1)"

bigIntToStrWorkGas :: Int
bigIntToStrWorkGas = 10_200

workGasTest :: RocksDb -> TestTree
workGasTest baseRdb = testCaseSteps "the work charges: a large int-to-str pays its work from the block at 20, a small one pays the same in every block" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let callTx :: Text -> Text -> IO (Command Text)
                callTx nonce code = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbRPC (mkExec' code)
                    $ set cbGasLimit (GasLimit (Gas 30_000))
                    $ defaultCmd chain0
                -- The control, the small and the large call, in one block at h:
                -- their gas, each after checking it succeeded in that block.
                block :: Text -> BlockHeight -> IO (Int, Int, Int)
                block tag h = do
                    ctl <- callTx ("wg-ctl-" <> tag) controlCall
                    sml <- callTx ("wg-sml-" <> tag) smallIntToStrCall
                    big <- callTx ("wg-big-" <> tag) bigIntToStrCall
                    rs <- sendMineAndPoll fx [ctl, sml, big]
                    P.list [okAt h, okAt h, okAt h] rs
                    [gc, gs, gb] <- traverse (fmap gasInt . gasOf) rs
                    pure (gc, gs, gb)

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            step "the blocks at 19, 20 and 21"
            (c19, s19, b19) <- block "19" (forkHeight - 1)
            (c20, s20, b20) <- block "20" forkHeight
            (c21, s21, b21) <- block "21" (forkHeight + 1)

            step "the small int-to-str keeps its distance to the control"
            assertEqual "small - control, block at 20 vs 19" (s19 - c19) (s20 - c20)
            assertEqual "small - control, block at 21 vs 19" (s19 - c19) (s21 - c21)

            step "the large int-to-str moves away by exactly its work charge, from the block at 20 on"
            assertEqual "large - control, block at 20 vs 19" (b19 - c19 + bigIntToStrWorkGas) (b20 - c20)
            assertEqual "large - control, block at 21 vs 20" (b20 - c20) (b21 - c21)

-- -------------------------------------------------------------------------- --
-- What a failed and caught branch leaves behind

-- | A module with an event capability and four defpacts: one whose first step
-- catches a failure that followed an event, one whose first step fails after
-- an event, one that starts cleanly, and one whose first step sets a
-- cross-chain yield and then fails.
deployTryEventsCode :: Text
deployTryEventsCode = T.unlines
    [ "(namespace 'free)"
    , "(module t9-tev G"
    , "  (defcap G () true)"
    , "  (defcap EV (n:integer) @event true)"
    , "  (defun emit-ok:string (n:integer) (with-capability (EV n) \"ok\"))"
    , "  (defun emit-fail:string (n:integer) (with-capability (EV n) (enforce false \"boom\")))"
    , "  (defpact dp:string ()"
    , "    (step (try \"caught\" (emit-fail 1)))"
    , "    (step (emit-ok 2)))"
    , "  (defpact fails:string ()"
    , "    (step (with-capability (EV 10) (enforce false \"boom\")))"
    , "    (step \"s1\"))"
    , "  (defpact starts:string ()"
    , "    (step (with-capability (EV 20) \"s0\"))"
    , "    (step \"s1\"))"
    , "  (defpact xyfails:string ()"
    , "    (step (let ((x 1)) (yield {\"v\": 1} \"1\") (enforce false \"boom\")))"
    , "    (step (resume {\"v\" := v} (format \"{}\" [v])))))"
    ]

-- | More than sender00 holds: a transfer of it fails, recoverably ("Insufficient
-- funds"), after the TRANSFER capability -- and its event -- was acquired.
phantomAmount :: Decimal
phantomAmount = 1_000_000_000

-- | That transfer, as Pact code.
phantomTransfer :: Text
phantomTransfer = "(coin.transfer \"sender00\" \"sender01\" 1000000000.0)"

coinTransferEvent :: Text -> Text -> Decimal -> P.Prop (PactEvent PactValue)
coinTransferEvent src dst amount =
    event (P.equals "TRANSFER") (P.equals [PString src, PString dst, PDecimal amount]) (P.equals coinModuleName)

tevEvent :: Integer -> P.Prop (PactEvent PactValue)
tevEvent n = event (P.equals "EV") (P.equals [PInteger n])
    (P.equals (ModuleName "t9-tev" (Just (NamespaceName "free"))))

-- | The gas payment, the last event of every transaction here: sender00 pays.
gasPaymentEvent :: P.Prop (PactEvent PactValue)
gasPaymentEvent = event (P.equals "TRANSFER") (P.fun (take 1) ? P.equals [PString "sender00"]) (P.equals coinModuleName)

-- | The defpact state a result carries: none, or one at step 0 without a
-- yield, or with a cross-chain yield.
noDefPact, defPactNoYield, defPactCrossChainYield :: P.Prop (Maybe DefPactExec)
noDefPact = P.equals Nothing
defPactNoYield = P.match _Just ? P.checkAll [P.fun _peStep ? P.equals 0, P.fun _peYield ? P.equals Nothing]
defPactCrossChainYield = P.match _Just ? P.checkAll
    [ P.fun _peStep ? P.equals 0
    , P.fun (fmap (isJust . _yProvenance) . _peYield) ? P.equals (Just True)
    ]

-- | How a transaction's gas is compared across the blocks: as a distance to
-- the control, for a transaction that only reads; or not at all, for one that
-- writes (a coin balance, or a defpact it records): the row-gas fix meters
-- such a write by the size of the row from the height on, and a balance that
-- moved can change that size, and so the rounded gas, by one.
data TevGas = VsControl | NoGasCheck

-- | One transaction of the test: what it is, its value, and its events and
-- defpact state below the height and from it on.
data TevTx = TevTx
    { tevName :: Text
    , tevSigners :: [CmdSigner]
    , tevRpc :: PactRPC Text
    , tevValue :: PactValue
    , tevLegacy :: ([P.Prop (PactEvent PactValue)], P.Prop (Maybe DefPactExec))
    , tevFixed :: ([P.Prop (PactEvent PactValue)], P.Prop (Maybe DefPactExec))
    , tevGas :: TevGas
    }

tryEventsTest :: RocksDb -> TestTree
tryEventsTest baseRdb = testCaseSteps "what a failed and caught branch leaves behind: kept in the block at 19 and gone from the block at 20" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let payer = [mkEd25519Signer' sender00 []]
                -- sender00 signs for gas and for one transfer of the amount
                -- to sender01
                transferOf amount = [transferSigner "sender01" amount]
                -- sender00 signs for gas and for rotating sender01's guard: it
                -- does not hold sender01's key
                rotateSigner = [mkEd25519Signer' sender00 [coinCap "GAS" [], coinCap "ROTATE" [PString "sender01"]]]
                -- sender00 signs for gas and for one cross-chain transfer to
                -- itself on chain 1
                crossChainSigner = [mkEd25519Signer' sender00
                    [ coinCap "GAS" []
                    , coinCap "TRANSFER_XCHAIN" [PString "sender00", PString "sender00", PDecimal phantomAmount, PString "1"]
                    ]]
                ks = mkKeySetData "ks" [sender00]
                tevTxs =
                    [ TevTx "try" (transferOf phantomAmount)
                        (mkExec' ("(try \"caught\" " <> phantomTransfer <> ")"))
                        (PString "caught")
                        ([coinTransferEvent "sender00" "sender01" phantomAmount], noDefPact)
                        ([], noDefPact) VsControl
                    , TevTx "one" (transferOf phantomAmount)
                        (mkExec' ("(enforce-one \"never\" [(= \"x\" " <> phantomTransfer <> ") true])"))
                        (PBool True)
                        ([coinTransferEvent "sender00" "sender01" phantomAmount], noDefPact)
                        ([], noDefPact) VsControl
                    , TevTx "bef" (transferOf (phantomAmount + 1))
                        (mkExec' ("(coin.transfer \"sender00\" \"sender01\" 1.0) (try \"caught\" " <> phantomTransfer <> ")"))
                        (PString "caught")
                        ([coinTransferEvent "sender00" "sender01" 1, coinTransferEvent "sender00" "sender01" phantomAmount], noDefPact)
                        ([coinTransferEvent "sender00" "sender01" 1], noDefPact) NoGasCheck
                    , TevTx "rot" rotateSigner
                        (mkExec "(try \"caught\" (coin.rotate \"sender01\" (read-keyset \"ks\")))" ks)
                        (PString "caught")
                        ([event (P.equals "ROTATE") (P.equals [PString "sender01"]) (P.equals coinModuleName)], noDefPact)
                        ([], noDefPact) VsControl
                    , TevTx "mod" payer
                        (mkExec' $ T.unwords
                            [ "(free.t9-tev.emit-ok 1)"
                            , "(try \"ok\" (free.t9-tev.emit-ok 2))"
                            , "(try (free.t9-tev.emit-ok 3) (free.t9-tev.emit-fail 4))"
                            , "(try \"o\" (try \"i\" (free.t9-tev.emit-fail 5)))"
                            ])
                        (PString "i")
                        ([tevEvent 1, tevEvent 2, tevEvent 4, tevEvent 3, tevEvent 5], noDefPact)
                        ([tevEvent 1, tevEvent 2, tevEvent 3], noDefPact) VsControl
                    , TevTx "dp" payer (mkExec' "(free.t9-tev.dp)")
                        (PString "caught")
                        ([tevEvent 1], defPactNoYield)
                        ([], defPactNoYield) NoGasCheck
                    , TevTx "xc" crossChainSigner
                        (mkExec "(try \"caught\" (coin.transfer-crosschain \"sender00\" \"sender00\" (read-keyset \"ks\") \"1\" 1000000000.0))" ks)
                        (PString "caught")
                        ([event (P.equals "TRANSFER_XCHAIN")
                            (P.equals [PString "sender00", PString "sender00", PDecimal phantomAmount, PString "1"])
                            (P.equals coinModuleName)], defPactNoYield)
                        ([], noDefPact) VsControl
                    , TevTx "dps" payer (mkExec' "(free.t9-tev.starts) (try \"c\" (free.t9-tev.emit-fail 30))")
                        (PString "c")
                        ([tevEvent 20, tevEvent 30], defPactNoYield)
                        ([tevEvent 20], defPactNoYield) NoGasCheck
                    , TevTx "nst" payer (mkExec' "(try \"o\" (let ((x 1)) (try \"i\" (free.t9-tev.fails)) (free.t9-tev.emit-ok 40)))")
                        (PString "ok")
                        ([tevEvent 10, tevEvent 40], defPactNoYield)
                        ([tevEvent 40], noDefPact) VsControl
                    , TevTx "xyf" payer (mkExec' "(try \"c\" (free.t9-tev.xyfails))")
                        (PString "c")
                        ([], defPactCrossChainYield)
                        ([], noDefPact) VsControl
                    , TevTx "ctl" payer (mkExec' "(+ 1 2)") (PInteger 3)
                        ([], noDefPact) ([], noDefPact) NoGasCheck
                    , TevTx "pln" (transferOf 1) (mkExec' "(coin.transfer \"sender00\" \"sender01\" 1.0)")
                        (PString "Write succeeded")
                        ([coinTransferEvent "sender00" "sender01" 1], noDefPact)
                        ([coinTransferEvent "sender00" "sender01" 1], noDefPact) NoGasCheck
                    ]
                tx :: Text -> [CmdSigner] -> PactRPC Text -> IO (Command Text)
                tx nonce signers rpc = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbSigners signers
                    $ set cbRPC rpc
                    $ set cbGasLimit (GasLimit (Gas 8_000))
                    $ defaultCmd chain0
                -- The twelve transactions of each of the blocks at 19, 20 and 21.
                batch :: Text -> IO [Command Text]
                batch tag = traverse (\t -> tx ("tev-" <> tevName t <> "-" <> tag) (tevSigners t) (tevRpc t)) tevTxs
                resultsAt h which = P.list
                    [ P.match _Just ? P.checkAll
                        [ P.fun _crResult ? P.match _PactResultOk ? P.equals (tevValue t)
                        , P.fun _crEvents ? P.list (fst (which t) <> [gasPaymentEvent])
                        , P.fun _crContinuation ? snd (which t)
                        , minedAt h
                        ]
                    | t <- tevTxs
                    ]
                -- sender01's balance and guard, in one block
                probes :: Text -> IO (PactValue, PactValue)
                probes tag = do
                    bal <- tx ("tev-bal-" <> tag) payer (mkExec' "(coin.get-balance \"sender01\")")
                    grd <- tx ("tev-grd-" <> tag) payer (mkExec' "(at \"guard\" (coin.details \"sender01\"))")
                    sendMineAndPoll fx [bal, grd] >>= \case
                        [Just b, Just g]
                            | PactResultOk bv <- _crResult b, PactResultOk gv <- _crResult g -> pure (bv, gv)
                        rs -> assertFailure ("the probes failed: " <> show rs)
                -- The gas of each transaction that is compared, as a distance to
                -- the control of its block.
                distances rs = do
                    gs <- traverse (fmap gasInt . gasOf) rs
                    control <- maybe (assertFailure "no result for the control") pure
                        (lookup "ctl" (zip (tevName <$> tevTxs) gs))
                    pure [ (tevName t, g - control)
                         | (t, g) <- zip tevTxs gs
                         , VsControl <- [tevGas t]
                         ]

            step "deploy the module"
            deploy <- buildTextCmd v
                $ set cbGasLimit (GasLimit (Gas 99_000))
                $ set cbRPC (mkExec' deployTryEventsCode)
                $ defaultCmd chain0
            sendMineAndPoll fx [deploy] >>= P.list [P.match _Just successfulTx]

            step "mine until the newest blocks are at 17; the block at 18: sender01's balance and guard"
            mineTo fx (forkHeight - 3)
            (bal18, grd18) <- probes "18"

            step "the block at 19: the events and the defpact state of the failed and caught branches are in the results"
            rs19 <- batch "19" >>= sendMineAndPoll fx
            rs19 & resultsAt (forkHeight - 1) tevLegacy

            step "the block at 20: they are not; what each transaction did is"
            rs20 <- batch "20" >>= sendMineAndPoll fx
            rs20 & resultsAt forkHeight tevFixed

            step "the block at 21: and so it stays"
            rs21 <- batch "21" >>= sendMineAndPoll fx
            rs21 & resultsAt (forkHeight + 1) tevFixed

            step "the block at 22: only the six real transfers of 1.0 moved, and sender01's guard did not change"
            (bal22, grd22) <- probes "22"
            case (bal18, bal22) of
                (PDecimal b18, PDecimal b22) -> assertEqual "sender01's balance, 22 vs 18" (b18 + 6) b22
                _ -> assertFailure ("balances: " <> show (bal18, bal22))
            assertEqual "sender01's guard, 22 vs 18" grd18 grd22

            step "gas: the fix changes none"
            d19 <- distances rs19
            d20 <- distances rs20
            d21 <- distances rs21
            step ("distances 19/20/21: " <> show (d19, d20, d21))
            assertEqual "block at 20 vs 19" d19 d20
            assertEqual "block at 21 vs 19" d19 d21

-- | 'applyCmd' on an evaluation that produced no output (the code above,
-- reaching it directly): below the height its result never returns -- it is
-- 'last' of no output, and forcing it fails, which is what stopped a block
-- producer -- and from the height on it is unit.
emptyOutputTest :: RocksDb -> TestTree
emptyOutputTest baseRdb = testCase "an evaluation without output: no result below the height and unit from it" $
    runResourceT $ do
        sql <- withTempSQLiteResource
        tdb <- mkTestBlockDb v baseRdb
        liftIO $ do
            bhdb <- getWebBlockHeaderDb (_bdbWebBlockHeaderDb tdb) chain0
            logLevel <- getTestLogLevel
            let logger = genericLogger logLevel T.putStrLn
                -- The context of the block at height h on chain 0. Only its
                -- version, chain and height are read by the decision.
                ctxAt h = TxContext
                    { _tcParentHeader = ParentHeader
                        (genesisBlockHeader v chain0 & BH.blockHeight .~ h - 1)
                    , _tcMiner = noMiner
                    }
                resultAt pactDb cmd h =
                    applyCmd logger Nothing pactDb (ctxAt h) (TxBlockIdx 0) noSPVSupport (Gas 1)
                        (view Pact5.payloadObj <$> cmd)
                    >>= \case
                        Left _ -> assertFailure "buying gas failed"
                        Right cr -> case _crResult cr of
                            PactResultOk value -> evaluate value
                            PactResultErr err -> assertFailure ("the evaluation failed: " <> show err)
            T2 () _ <- withPactService v chain0 logger Nothing bhdb (_bdbPayloadDb tdb) sql testPactServiceConfig $ do
                initialPayloadState v chain0
                throwIfNoHistory =<< readFrom (Just (ParentHeader (genesisBlockHeader v chain0)))
                    (SomeBlockM $ pactTransaction Nothing $ \pactDb -> do
                        belowCmd <- buildCwCmd v (set cbNonce (Just "below") $ set cbRPC (mkExec' "") $ defaultCmd chain0)
                        atCmd <- buildCwCmd v (set cbNonce (Just "at-ht") $ set cbRPC (mkExec' "") $ defaultCmd chain0)
                        r <- try @ErrorCall (resultAt pactDb belowCmd (forkHeight - 1))
                        assertBool "below the height the result never returns" (isLeft r)
                        resultAt pactDb atCmd forkHeight >>= assertEqual "at the height" PUnit
                    )
            return ()

-- | An index of 2^64: it acts like 0 below the height, and is refused from it.
argCheckCall :: Text
argCheckCall = "(at 18446744073709551616 [1 2 3])"

-- | A shift distance and a make-list count below the Int range, refused at
-- every height. Both wrap to small values, so they stay harmless on an engine
-- without the refusal too.
shiftRefusedCall, makeListRefusedCall :: Text
shiftRefusedCall = "(shift 1 -18446744073709551615)"
makeListRefusedCall = "(length (make-list -18446744073709551614 7))"

argCheckTest :: RocksDb -> TestTree
argCheckTest baseRdb = testCaseSteps "the argument checks: an index of 2^64 works in the block at 19 and is refused from 20; shift and make-list refuse out-of-range values in every block" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            let callTx :: Text -> Text -> IO (Command Text)
                callTx nonce code = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbRPC (mkExec' code)
                    $ set cbGasLimit (GasLimit (Gas 10_000))
                    $ defaultCmd chain0
                block :: Text -> IO [Maybe TestPact5CommandResult]
                block tag = do
                    idx <- callTx ("ac-at-" <> tag) argCheckCall
                    sh <- callTx ("ac-sh-" <> tag) shiftRefusedCall
                    ml <- callTx ("ac-ml-" <> tag) makeListRefusedCall
                    sendMineAndPoll fx [idx, sh, ml]
                refusedAt h =
                    [ failedAt h "shift distance out of range"
                    , failedAt h "make-list count out of range"
                    ]

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            step "the block at 19: the index acts like 0; shift and make-list are refused"
            block "19" >>= P.list (okAt (forkHeight - 1) : refusedAt (forkHeight - 1))

            step "the blocks at 20 and 21: the index is refused too"
            block "20" >>= P.list (failedAt forkHeight "Array index out of bounds" : refusedAt forkHeight)
            block "21" >>= P.list (failedAt (forkHeight + 1) "Array index out of bounds" : refusedAt (forkHeight + 1))

-- -------------------------------------------------------------------------- --
-- The parse of the code

-- | A list literal of one-digit integers in the branch of an @if@ that is
-- not taken: code that is dear to read (a token every two bytes) and that
-- evaluates exactly as the control does, sized to about four times the free
-- allowance ("Chainweb.Pact.CodeParseGas"). The tag only makes the codes of a
-- test differ.
parseHeavyCode :: Text -> Text
parseHeavyCode tag = "(if (= \"" <> tag <> "\" \"\") [" <> T.replicate n "1 " <> "] 1)"
  where
    n = fromInteger ((4 * codeGasAllowance * 2_500) `div` (2 * nsPerByte + nsPerToken)) + 1

-- | The control: the same code with a one-element list.
parseHeavyControl :: Text -> Text
parseHeavyControl tag = "(if (= \"" <> tag <> "\" \"\") [1] 1)"

parseHeavyCharge :: Int
parseHeavyCharge = fromInteger (chargedCodeGas (codeShapeText (parseHeavyCode "x")))

parseGasTest :: RocksDb -> TestTree
parseGasTest baseRdb = testCaseSteps "the parse of the code: parse-heavy code pays its parse from the block at 20, ordinary code pays the same in every block" $ \step ->
    runResourceT $ do
        fx <- mkFixture v baseRdb
        liftIO $ do
            assertBool "the parse-heavy code is beyond the free allowance" (parseHeavyCharge > 0)
            let callTx :: Text -> Text -> Gas -> IO (Command Text)
                callTx nonce code gl = buildTextCmd v
                    $ set cbNonce (Just nonce)
                    $ set cbRPC (mkExec' code)
                    $ set cbGasLimit (GasLimit gl)
                    $ defaultCmd chain0
                block :: Text -> BlockHeight -> IO (Int, Int)
                block tag h = do
                    ctl <- callTx ("pg-ctl-" <> tag) (parseHeavyControl "x") (Gas 30_000)
                    big <- callTx ("pg-big-" <> tag) (parseHeavyCode "x") (Gas 30_000)
                    rs <- sendMineAndPoll fx [ctl, big]
                    P.list [okAt h, okAt h] rs
                    [gc, gb] <- traverse (fmap gasInt . gasOf) rs
                    pure (gc, gb)

            step "mine until the newest blocks are at 18"
            mineTo fx (forkHeight - 2)

            step "a gas limit that pays the size but not the parse: admitted for the block at 19"
            -- a gas limit 50 above the size gas of the transaction, far below its
            -- size gas and its parse charge together
            sizeOnly <- do
                probe <- callTx "pg-probe" (parseHeavyCode "x") (Gas 30_000)
                tx <- either (assertFailure . show) pure (Pact5.parseCommand probe)
                pure (Gas (_gas (initialGasOf v chain0 (forkHeight - 2) 0 tx) + 50))
            assertBool "the short limit does not pay the parse" (parseHeavyCharge > 50)
            short18 <- callTx "pg-short-18" (parseHeavyCode "y") sizeOnly
            admission fx [short18] >>= P.list [P.equals Nothing]

            step "the blocks at 19, 20 and 21"
            (c19, b19) <- block "19" (forkHeight - 1)
            (c20, b20) <- block "20" forkHeight
            (c21, b21) <- block "21" (forkHeight + 1)

            step "the parse-heavy code moves away from the control by exactly its parse charge, from the block at 20 on"
            assertEqual "heavy - control, block at 20 vs 19" (b19 - c19 + parseHeavyCharge) (b20 - c20)
            assertEqual "heavy - control, block at 21 vs 20" (b20 - c20) (b21 - c21)

            step "the same short gas limit: refused at admission for the block at 22, before the parse"
            short21 <- callTx "pg-short-21" (parseHeavyCode "z") sizeOnly
            admission fx [short21] >>= \case
                [Just (InsertErrorOther m)] -> m & textContains "the parse of its code"
                other -> assertFailure ("admission: " <> show other)

            -- Last: this stops the pact service of chain 0 in this fixture.
            step "block validation refuses a block that carries it"
            carried <- callTx "pg-blk" (parseHeavyCode "w") sizeOnly
            validateAsNewestBlock fx [carried] >>= \case
                Right () -> assertFailure "a block carrying a transaction whose gas limit does not pay its parse was accepted"
                Left _ -> pure ()
