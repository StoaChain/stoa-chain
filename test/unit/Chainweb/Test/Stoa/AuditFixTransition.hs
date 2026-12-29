{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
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
module Chainweb.Test.Stoa.AuditFixTransition
( tests
) where

import Chainweb.BlockHeader (BlockHeader, ParentHeader(..), blockHeight)
import Chainweb.BlockHeight
import Chainweb.Cut (Cut, _cutMap, _cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Mempool.Mempool (InsertType(..), MempoolBackend(..))
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Pact5.TransactionExec (ExecSite(..), execSiteFlags)
import Chainweb.Pact5.Types (TxContext(..))
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest hiding (tests)
import Chainweb.Test.Pact5.Utils (successfulTx)
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion)
import Chainweb.Test.Utils (TestPact5CommandResult)
import Chainweb.Time
import Chainweb.Utils (int, sshow)
import Chainweb.Version

import Control.Lens
import Control.Monad (forM_, replicateM_, when)
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource (runResourceT)

import Data.Aeson.Lens qualified as A
import Data.Decimal (Decimal)
import Data.HashMap.Strict qualified as HM
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Vector qualified as V

import Pact.Core.ChainData qualified as PCD
import Pact.Core.Command.Client (mkCommandWithDynKeys')
import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Environment (ExecutionFlag(..))
import Pact.Core.Errors (_boundedText, _peMsg)
import Pact.Core.Gas.Types (Gas(..), GasLimit(..))
import Pact.Core.Names (ModuleName(..))
import Pact.Core.PactValue
import Pact.JSON.Encode qualified as J

import PropertyMatchers ((?))
import PropertyMatchers qualified as P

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

-- | What the fork clears at its height: the engine's two Stoa disable flags on
-- every evaluation site, and 'FlagDisablePact54Fix' on @/local@ and
-- transactions.
switchedFlags :: ExecSite -> Set ExecutionFlag
switchedFlags site
    | site `elem` [ExecLocal, ExecCmd] = Set.insert FlagDisablePact54Fix stoaFlags
    | otherwise = stoaFlags
  where
    stoaFlags = Set.fromList [FlagDisableStoaYieldFix, FlagDisableStoaRowGasFix]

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

            step "flags: on every chain, the block at 19 ran with the switched flags, the block at 20 without"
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
                    assertEqual (show (cid, site) <> ": nothing else changes at the height")
                        flags19 (flags20 `Set.union` switchedFlags site)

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
pact54FixTest baseRdb = testCaseSteps "the Pact 5.4.1 fixes: as before in the block at 19, applied from the block at 20" $ \step ->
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
