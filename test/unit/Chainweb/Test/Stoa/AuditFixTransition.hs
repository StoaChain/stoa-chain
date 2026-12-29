{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.AuditFixTransition
-- License: MIT
-- Stability: experimental
--
-- Mines an in-process network ACROSS the 'StoaAuditFix' activation height of
-- 'auditFixTransitionCpmTestVersion' (block height 20 on every chain) and
-- shows that what the fork switches changes in exactly the block at that
-- height: not a block early, not a block late, and on real blocks.
--
-- This is the smoke test of the transition version, and the pattern for the
-- fork's per-fix transition tests: set up below the height, mine across it,
-- compare. "Chainweb.Test.Stoa.AuditFixFork" checks the flag decision on
-- synthetic contexts; this checks it on the headers and the transaction
-- results of the blocks the network actually mined.
--
-- The behaviour it watches: below the fork every evaluation runs with the
-- engine's 'FlagDisableStoaRowGasFix', so a row write does not pay for
-- re-encoding the row; from the fork on it does. Two transactions go into each
-- of the blocks at 18, 19 and 20, identical in every block but for the name of
-- an account: one creates a coin account (a row write of a fixed size), the
-- other writes nothing of its own. Below the height each pays the same in both
-- blocks. In the block at the height both pay more -- every transaction does,
-- because buying gas writes the payer's coin account and that write counts in
-- the transaction's own gas -- and the account creation, one row write more,
-- rises by more.
--
module Chainweb.Test.Stoa.AuditFixTransition
( tests
) where

import Chainweb.BlockHeader (BlockHeader, ParentHeader(..), blockHeight)
import Chainweb.BlockHeight
import Chainweb.Cut (Cut, _cutMap, _cutMaxHeight)
import Chainweb.CutDB (cut)
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Miner.Pact (noMiner)
import Chainweb.Pact5.TransactionExec (ExecSite(..), execSiteFlags)
import Chainweb.Pact5.Types (TxContext(..))
import Chainweb.Storage.Table.RocksDB (RocksDb)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.Pact5.CutFixture qualified as CutFixture
import Chainweb.Test.Pact5.RemotePactTest hiding (tests)
import Chainweb.Test.Pact5.Utils (successfulTx)
import Chainweb.Test.TestVersions (auditFixTransitionCpmTestVersion)
import Chainweb.Test.Utils (TestPact5CommandResult)
import Chainweb.Utils (int)
import Chainweb.Version

import Control.Lens
import Control.Monad (forM_, replicateM_, when)
import Control.Monad.IO.Class
import Control.Monad.Trans.Resource (runResourceT)

import Data.Aeson.Lens qualified as A
import Data.HashMap.Strict qualified as HM
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)

import Pact.Core.Command.Types hiding (ChainId)
import Pact.Core.Environment (ExecutionFlag(..))
import Pact.Core.Gas.Types (Gas)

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

-- | What the fork clears at its height, on every evaluation site: the engine's
-- two Stoa disable flags.
switchedFlags :: ExecSite -> Set ExecutionFlag
switchedFlags _ = Set.fromList [FlagDisableStoaYieldFix, FlagDisableStoaRowGasFix]

allSites :: [ExecSite]
allSites = [minBound .. maxBound]

-- | The context in which the block on top of @parent@ executes.
ctxOnTopOf :: BlockHeader -> TxContext
ctxOnTopOf parent = TxContext
    { _tcParentHeader = ParentHeader parent
    , _tcMiner = noMiner
    }

-- | Mined in the block at height @h@, as @/poll@ reports it.
minedAt :: BlockHeight -> P.Prop TestPact5CommandResult
minedAt h = P.fun _crMetaData
    ? P.match (_Just . A._Object . at "blockHeight" . _Just . A._Number)
    ? P.equals (fromIntegral h)

-- | Mined in the block at height @h@, and succeeded.
okAt :: BlockHeight -> P.Prop (Maybe TestPact5CommandResult)
okAt h = P.match _Just ? P.checkAll [successfulTx, minedAt h]

gasOf :: Maybe TestPact5CommandResult -> IO Gas
gasOf = maybe (assertFailure "no command result") (pure . _crGas)

gasInt :: Gas -> Int
gasInt = fromEnum

tests :: RocksDb -> TestTree
tests baseRdb = testGroup "StoaAuditFix transition (test version)"
    [ testCaseSteps "the fork switches in exactly the block at its height" $ \step ->
        runResourceT $ do
            fx <- mkFixture v baseRdb
            liftIO $ do
                let latestCut :: IO Cut
                    latestCut = do
                        cf <- CutFixture.cutFixture fx
                        cf ^. CutFixture.fixtureCutDb . cut
                    -- Mine until the newest block on every chain is at h.
                    mineTo :: BlockHeight -> IO ()
                    mineTo h = do
                        cur <- _cutMaxHeight <$> latestCut
                        when (cur > h) $
                            assertFailure ("already at " <> show cur <> ", past " <> show h)
                        replicateM_ (int (h - cur)) (CutFixture.advanceAllChains_ fx)
                    -- One row write of a fixed size: the account names have
                    -- the same length, and the guard is the same keyset.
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
                    -- Send a row write and a no-write transaction, mine one
                    -- block on every chain, and return the new cut and the
                    -- two results.
                    mineBatch :: Text -> IO (Cut, [Maybe TestPact5CommandResult])
                    mineBatch suffix = do
                        create <- createAccountTx ("t1-row-" <> suffix)
                        noWrite <- noWriteTx
                        let txs = [create, noWrite]
                        send fx v chain0 txs
                        CutFixture.advanceAllChains_ fx
                        c <- latestCut
                        rs <- poll fx v chain0 (cmdToRequestKey <$> txs)
                        return (c, rs)

                step "the version has StoaAuditFix at block height 20 on every chain"
                forM_ (chainIds v) $ \cid ->
                    assertEqual (show cid)
                        (Just (ForkAtBlockHeight forkHeight))
                        (v ^? versionForks . at StoaAuditFix . _Just . atChain cid)

                step "mine until the newest blocks are at 17"
                mineTo (forkHeight - 3)
                c17 <- latestCut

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
                -- At the height every transaction pays more, because buying
                -- gas writes the payer's coin account (and that write is
                -- metered in the transaction's own gas) ...
                assertBool ("no write: more gas at 20 than at 19; " <> gasNumbers)
                    (noWrite20 > noWrite19)
                -- ... and a transaction that writes one more row pays more
                -- still.
                assertBool ("row write: a larger rise than the no-write transaction; " <> gasNumbers)
                    (gasInt create20 - gasInt create19 > gasInt noWrite20 - gasInt noWrite19)

                step "flags: on every chain, the block at 19 ran with the disable flags, the block at 20 without"
                forM_ (HM.toList (_cutMap c18)) $ \(cid, hdr18) -> do
                    let hdr19 = _cutMap c19 HM.! cid
                    assertEqual (show cid <> ": parent of the block at 19")
                        (forkHeight - 2) (view blockHeight hdr18)
                    assertEqual (show cid <> ": parent of the block at 20")
                        (forkHeight - 1) (view blockHeight hdr19)
                    forM_ allSites $ \site -> do
                        let flags19 = execSiteFlags site (ctxOnTopOf hdr18)
                            flags20 = execSiteFlags site (ctxOnTopOf hdr19)
                        assertBool (show (cid, site) <> ": block at 19 carries the disable flags")
                            (switchedFlags site `Set.isSubsetOf` flags19)
                        assertBool (show (cid, site) <> ": block at 20 carries none of them")
                            (Set.disjoint (switchedFlags site) flags20)
                        assertEqual (show (cid, site) <> ": nothing else changes at the height")
                            flags19 (flags20 `Set.union` switchedFlags site)

                step "and the newest blocks are where the test says they are"
                assertEqual "cut at 17" (forkHeight - 3) (_cutMaxHeight c17)
                assertEqual "cut at 20" forkHeight (_cutMaxHeight c20)
    ]
