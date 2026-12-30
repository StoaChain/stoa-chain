{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

module Chainweb.Test.TestVersions
    ( barebonesTestVersion
    , fastForkingCpmTestVersion
    , timedConsensusVersion
    , pact5InstantCpmTestVersion
    , yinTransitionCpmTestVersion
    , auditFixTransitionCpmTestVersion
    , pact5CheckpointerTestVersion
    , pact5SlowCpmTestVersion
    ) where

import Control.Lens hiding (elements)
import qualified Data.HashMap.Strict as HM
import qualified Data.HashSet as HS
import qualified Data.List as List
import qualified Data.Set as Set
import qualified Chainweb.BlockHeader.Genesis.Pact5InstantTimedCPM0Payload as PIN0
import qualified Chainweb.BlockHeader.Genesis.Pact5InstantTimedCPM1to9Payload as PINN

import System.IO.Unsafe

-- internal modules

import Chainweb.BlockCreationTime
import Chainweb.BlockHeight
import Chainweb.Difficulty
import Chainweb.ForkState
import Chainweb.Graph
import Chainweb.HostAddress
import Chainweb.Pact5.InitialGasModel
import Chainweb.Pact.Utils
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Utils.Rule
import Chainweb.Version
import Chainweb.Version.Registry
import P2P.Peer


import Pact.Core.Names (VerifierName(..))

import qualified Chainweb.Pact.Transactions.CoinV5Transactions as CoinV5

testBootstrapPeerInfos :: PeerInfo
testBootstrapPeerInfos =
    PeerInfo
#if WITH_ED25519
        { _peerId = Just $ unsafeFromText "BMe2hSdSEGCzLwvoYXPuB1BqYEH5wiV5AvacutSGWmg"
#else
        { _peerId = Just $ unsafeFromText "9LkpIG95q5cs0YJg0d-xdR2YLeW_puv1PjS2kEfmEuQ"
#endif
            -- this is the fingerprint of the certificate and key that is stored
            -- in ./scripts/test-bootstrap-node.config". For programatic use of
            -- the same certificate is also available at
            -- "Chainweb.Test.P2P.Peer.BootstrapConfig". It is intended for
            -- testing purposes only.

        , _peerAddr = HostAddress
            { _hostAddressHost = localhost
            , _hostAddressPort = 1789
            }
        }

type VersionBuilder = ChainwebVersion -> ChainwebVersion

-- | Executes a `VersionBuilder` to build a `ChainwebVersion`, by taking its
-- fixed point. Additionally registers it in the global version registry.
buildTestVersion :: VersionBuilder -> ChainwebVersion
buildTestVersion f =
    unsafePerformIO (v <$ registerVersion v) & versionName .~ v ^. versionName
    where
    v = f v
{-# noinline buildTestVersion #-}

-- | All testing `ChainwebVersion`s *must* have unique names and *must* be
-- included in this list to be assigned a version code, and also registered via
-- `buildTestVersion` into the global version registry. Failure to do so will
-- result in runtime errors from `Chainweb.Version.Registry`.
testVersions :: [ChainwebVersionName]
testVersions = _versionName <$> concat
    [   [ fastForkingCpmTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
    ,   [ barebonesTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
    ,   [ timedConsensusVersion forkNum (knownChainGraph g1) (knownChainGraph g2)
        | g1 :: KnownGraph <- [minBound..maxBound]
        , g2 :: KnownGraph <- [minBound..maxBound]
        , forkNum :: ForkNumber <- [0..2]
        ]
    ,   [ pact5InstantCpmTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
    ,   [ pact5CheckpointerTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
    ,   [ pact5SlowCpmTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
        -- APPEND-ONLY below this point: a test version's `versionCode` is
        -- its index in this list, so inserting into the middle silently
        -- renumbers every version after it.
    ,   [ yinTransitionCpmTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
    ,   [ auditFixTransitionCpmTestVersion (knownChainGraph g)
        | g :: KnownGraph <- [minBound..maxBound]
        ]
    ]

-- | Details common to all test versions thus far.
-- Using this, a `ChainwebVersion`'s `versionCode` is set to the version's
-- index in `testVersions`, to ensure that all test versions have unique codes
-- in the global version registry in `Chainweb.Version.Registry`.
testVersionTemplate :: VersionBuilder
testVersionTemplate v = v
    & versionCode .~ ChainwebVersionCode (int (fromJuste $ List.elemIndex (_versionName v) testVersions) + 0x80000000)
    & versionHeaderBaseSizeBytes .~ 318 - 110
    & versionWindow .~ WindowWidth 120
    & versionMaxBlockGasLimit .~ Bottom (minBound, Just 2_000_000)
    & versionSpvProofRootValidWindow .~ Bottom (minBound, Just 20)
    & versionInitialGasModel .~ AllChains (Bottom (minBound, pre31GasModel))
    & versionBootstraps .~ [testBootstrapPeerInfos]
    & versionVerifierPluginNames .~ AllChains (Bottom (minBound, mempty))
    -- the reward the test coin module (Kadena's coin v6) credits per block
    & versionMinerReward .~ 0.4604266176
    & versionForkNumber .~ 0
    & versionForkVoteCastingLength .~ 20 -- very short. fork epoch is 140 blocks

-- | A test version without Pact or PoW, with only one chain graph.
barebonesTestVersion :: ChainGraph -> ChainwebVersion
barebonesTestVersion g = buildTestVersion $ \v ->
    testVersionTemplate v
        & versionWindow .~ WindowWidth 120
        & versionBlockDelay .~ BlockDelay 500_000
        & versionName .~ ChainwebVersionName ("test-" <> toText g)
        & versionGraphs .~ Bottom (minBound, g)
        & versionCheats .~ VersionCheats
            { _disablePow = True
            , _fakeFirstEpochStart = True
            , _disablePact = True
            }
        & versionDefaults .~ VersionDefaults
            { _disableMempoolSync = True
            , _disablePeerValidation = True
            }
        & versionGenesis .~ VersionGenesis
            { _genesisBlockPayload = AllChains emptyPayload
            , _genesisBlockTarget = AllChains maxTarget
            , _genesisTime = AllChains $ BlockCreationTime epoch
            }
        & versionForks .~
            ( HM.fromList [ (f, AllChains ForkAtGenesis) | f <- [minBound..maxBound] ]
                -- StoaChain-only consensus fork: never on in test versions.
                & at StoaAuditFix ?~ AllChains ForkNever
            )
        & versionUpgrades .~ AllChains HM.empty

-- | A test version without Pact or PoW, with a chain graph upgrade at block height 8.
timedConsensusVersion :: ForkNumber -> ChainGraph -> ChainGraph -> ChainwebVersion
timedConsensusVersion forkNum g1 g2 = buildTestVersion $ \v -> v
    & testVersionTemplate
    & versionName .~ ChainwebVersionName
        ("timedConsensus-fork" <> sshow forkNum <> "-" <> toText g1 <> "-" <> toText g2)
    & versionBlockDelay .~ BlockDelay 1_000_000
    & versionWindow .~ WindowWidth 120
    & versionForks .~ tabulateHashMap (\case
        -- pact is disabled, we don't care about pact forks
        -- StoaChain-only consensus fork: never on by default in test versions.
        StoaMinGasPrice -> AllChains ForkNever
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains ForkNever
        Chainweb225Pact -> AllChains ForkAtGenesis
        Chainweb32 -> AllChains ForkAtGenesis
    )
    & versionUpgrades .~ AllChains HM.empty
    & versionGraphs .~ (BlockHeight 8, g2) `Above` Bottom (minBound, g1)
    & versionCheats .~ VersionCheats
        { _disablePow = True
        , _fakeFirstEpochStart = True
        , _disablePact = True
        }
    & versionDefaults .~ VersionDefaults
        { _disableMempoolSync = True
        , _disablePeerValidation = True
        }
    & versionGenesis .~ VersionGenesis
        { _genesisBlockPayload = onChains $
            (unsafeChainId 0, PIN0.payloadBlock) :
            [(n, PINN.payloadBlock) | n <- HS.toList (unsafeChainId 0 `HS.delete` chainIds v)]
        , _genesisBlockTarget = AllChains maxTarget
        , _genesisTime = AllChains $ BlockCreationTime epoch
        }
    & versionForkNumber .~ forkNum

-- | A test version without Pact or PoW.
-- | Like 'pact5InstantCpmTestVersion', but with the StoaChain minimum gas price
-- fork ("Yin engine") ENABLED AT BLOCK HEIGHT 20, so that tests can mine ACROSS
-- the activation boundary. Every other fork is at genesis.
--
-- Two things make this work despite test versions having a 1970 genesis:
-- CutFixture mines with REAL block times, and it deliberately creates a first
-- block so that transactions are not rejected for being far ahead of a 1970
-- parent. The floor a transaction faces here is therefore the real present-day
-- floor -- currently around 11,570 ANU.
--
-- 'defaultCmd' pays 0.0001 STOA = 1e8 ANU, orders of magnitude above that, so
-- ordinary transactions are unaffected. A test has to price deliberately low
-- (0.00000001 STOA = 10,000 ANU, the legacy static minimum) to be rejected.
--
yinTransitionCpmTestVersion :: ChainGraph -> ChainwebVersion
yinTransitionCpmTestVersion g = buildTestVersion $ \v -> v
    & cpmTestVersion g
    & versionName .~ ChainwebVersionName ("yin-transition-CPM-" <> toText g)
    & versionInitialGasModel .~ AllChains ( (ForkAtBlockHeight 5, post32GasModel) `Above`
                                            (ForkAtBlockHeight 4, post31GasModel) `Above`
                                            Bottom (minBound, pre31GasModel))
    & versionForks .~ tabulateHashMap (\case
        StoaMinGasPrice -> AllChains (ForkAtBlockHeight (BlockHeight 20))
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains ForkNever
        Chainweb225Pact -> AllChains ForkAtGenesis
        Chainweb32 -> AllChains ForkAtGenesis
        )
    & versionGenesis .~ VersionGenesis
        { _genesisBlockPayload = onChains $
            (unsafeChainId 0, PIN0.payloadBlock) :
            [(n, PINN.payloadBlock) | n <- HS.toList (unsafeChainId 0 `HS.delete` graphChainIds g)]
        , _genesisBlockTarget = AllChains maxTarget
        , _genesisTime = AllChains $ BlockCreationTime epoch
        }
    & versionUpgrades .~ AllChains mempty
    & versionVerifierPluginNames .~ AllChains
        (Bottom
            ( minBound
            , Set.fromList $ map VerifierName ["allow", "hyperlane_v3_announcement", "hyperlane_v3_message","signed_list"]
            )
        )
    & versionSpvProofRootValidWindow .~
        ( (ForkAtBlockHeight $ BlockHeight 5, Nothing) `Above`
            Bottom (minBound, Just 20)
        )

-- | A Pact-5 CPM version for mining ACROSS 'StoaAuditFix', which sits at BLOCK
-- HEIGHT 20 on every chain. It is the one test version that turns the fork on
-- (every other one has it at 'ForkNever'), so that a test can send its setup
-- transactions below the height, mine across it, and show each fix off before
-- the height and on from it.
--
-- Shaped like stoa wherever a fix in the fork can depend on it:
--
-- * 'Chainweb32' at a block height, as on stoa. Its guard compares the
--   parent's fork NUMBER, and test versions keep fork number 0, so below
--   height 20 this version runs with stoa's execution flags.
-- * stoa's verifier rule: its three plugins below height 20, and only
--   signed_list from it.
-- * no SPV proof-root expiry, as on stoa.
-- * one flat gas model (stoa's current one), so gas is comparable across the
--   fork.
--
-- 'StoaMinGasPrice' and 'Pact6Fork' are off; every other fork is
-- at genesis.
auditFixTransitionCpmTestVersion :: ChainGraph -> ChainwebVersion
auditFixTransitionCpmTestVersion g = buildTestVersion $ \v -> v
    & cpmTestVersion g
    & versionName .~ ChainwebVersionName ("auditfix-transition-CPM-" <> toText g)
    & versionInitialGasModel .~ AllChains (Bottom (minBound, post32GasModel))
    & versionForks .~ tabulateHashMap (\case
        StoaMinGasPrice -> AllChains ForkNever
        Chainweb32 -> AllChains (ForkAtBlockHeight (BlockHeight 2))
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains (ForkAtBlockHeight (BlockHeight 20))
        Chainweb225Pact -> AllChains ForkAtGenesis
        )
    & versionGenesis .~ VersionGenesis
        { _genesisBlockPayload = onChains $
            (unsafeChainId 0, PIN0.payloadBlock) :
            [(n, PINN.payloadBlock) | n <- HS.toList (unsafeChainId 0 `HS.delete` graphChainIds g)]
        , _genesisBlockTarget = AllChains maxTarget
        , _genesisTime = AllChains $ BlockCreationTime epoch
        }
    & versionUpgrades .~ AllChains mempty
    -- stoa's verifier rule: allow and hyperlane_v3_message are not enabled
    -- from the fork on
    & versionVerifierPluginNames .~ AllChains
        ( (ForkAtBlockHeight (BlockHeight 20), Set.fromList $ map VerifierName ["signed_list"])
        `Above`
        Bottom
            ( minBound
            , Set.fromList $ map VerifierName ["hyperlane_v3_message", "allow", "signed_list"]
            )
        )
    & versionSpvProofRootValidWindow .~ Bottom (minBound, Nothing)

pact5CheckpointerTestVersion :: ChainGraph -> ChainwebVersion
pact5CheckpointerTestVersion g1 = buildTestVersion $ \v -> v
    & testVersionTemplate
    & versionName .~ ChainwebVersionName ("pact5-checkpointertest-" <> toText g1)
    & versionBlockDelay .~ BlockDelay 1_000_000
    & versionWindow .~ WindowWidth 120
    & versionForks .~ tabulateHashMap (\case
        -- pact is disabled, we don't care about pact forks
        -- StoaChain-only consensus fork: never on by default in test versions.
        StoaMinGasPrice -> AllChains ForkNever
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains ForkNever
        Chainweb225Pact -> AllChains ForkAtGenesis
        Chainweb32 -> AllChains ForkAtGenesis
    )
    & versionUpgrades .~ AllChains HM.empty
    & versionGraphs .~ Bottom (minBound, g1)
    & versionCheats .~ VersionCheats
        { _disablePow = True
        , _fakeFirstEpochStart = True
        , _disablePact = True
        }
    & versionDefaults .~ VersionDefaults
        { _disableMempoolSync = True
        , _disablePeerValidation = True
        }
    & versionGenesis .~ VersionGenesis
        { _genesisBlockPayload = onChains [ (n, emptyPayload) | n <- HS.toList (chainIds v) ]
        , _genesisBlockTarget = AllChains maxTarget
        , _genesisTime = AllChains $ BlockCreationTime epoch
        }

-- | A family of versions each with Pact enabled and PoW disabled.
cpmTestVersion :: ChainGraph -> VersionBuilder
cpmTestVersion g v = v
    & testVersionTemplate
    & versionWindow .~ WindowWidth 120
    & versionBlockDelay .~ BlockDelay (Micros 100_000)
    & versionGraphs .~ Bottom (minBound, g)
    & versionCheats .~ VersionCheats
        { _disablePow = True
        , _fakeFirstEpochStart = True
        , _disablePact = False
        }
    & versionDefaults .~ VersionDefaults
        { _disableMempoolSync = False
        , _disablePeerValidation = True
        }
    & versionGenesis .~ VersionGenesis
        { _genesisBlockPayload = onChains $
            (unsafeChainId 0, PIN0.payloadBlock) :
            [(n, PINN.payloadBlock) | n <- HS.toList (unsafeChainId 0 `HS.delete` chainIds v)]
        , _genesisBlockTarget = AllChains maxTarget
        , _genesisTime = AllChains $ BlockCreationTime epoch
        }
    & versionUpgrades .~ AllChains mempty

-- | CPM version (see `cpmTestVersion`) with every fork at genesis, except the
-- SPV bridge and the StoaChain forks, which are off.
fastForkingCpmTestVersion :: ChainGraph -> ChainwebVersion
fastForkingCpmTestVersion g = buildTestVersion $ \v -> v
    & cpmTestVersion g
    & versionName .~ ChainwebVersionName ("fastfork-CPM-" <> toText g)
    & versionForks .~ tabulateHashMap (\case
        -- StoaChain-only consensus forks: never on by default in test versions.
        StoaMinGasPrice -> AllChains ForkNever
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains ForkNever
        Chainweb225Pact -> AllChains ForkAtGenesis
        Chainweb32 -> AllChains ForkAtGenesis
        )

pact5InstantCpmTestVersion :: ChainGraph -> ChainwebVersion
pact5InstantCpmTestVersion g = buildTestVersion $ \v -> v
    & cpmTestVersion g
    & versionName .~ ChainwebVersionName ("instant-pact5-CPM-" <> toText g)
    -- Used to check gas for xChain --
    & versionInitialGasModel .~ AllChains ( (ForkAtBlockHeight 5, post32GasModel) `Above`
                                            (ForkAtBlockHeight 4, post31GasModel) `Above`
                                            Bottom (minBound, pre31GasModel))
    & versionForks .~ tabulateHashMap (\case

        -- StoaChain-only consensus fork: never on by default in test versions.
        StoaMinGasPrice -> AllChains ForkNever
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains ForkNever
        Chainweb225Pact -> AllChains ForkAtGenesis
        Chainweb32 -> AllChains ForkAtGenesis
        )
    & versionGenesis .~ VersionGenesis
        { _genesisBlockPayload = onChains $
            (unsafeChainId 0, PIN0.payloadBlock) :
            [(n, PINN.payloadBlock) | n <- HS.toList (unsafeChainId 0 `HS.delete` graphChainIds g)]
        , _genesisBlockTarget = AllChains maxTarget
        , _genesisTime = AllChains $ BlockCreationTime epoch
        }
    & versionUpgrades .~ AllChains mempty
    & versionVerifierPluginNames .~ AllChains
        (Bottom
            ( minBound
            , Set.fromList $ map VerifierName ["allow", "hyperlane_v3_announcement", "hyperlane_v3_message","signed_list"]
            )
        )
    & versionSpvProofRootValidWindow .~
        ( (ForkAtBlockHeight $ BlockHeight 5, Nothing) `Above`
            Bottom (minBound, Just 20)
        )

-- | CPM version (see `cpmTestVersion`) on the Pact 5 genesis, with one coin
-- upgrade transaction at block height 1 on every chain: it installs coin v5
-- over the genesis coin v6, so a test can see the upgrade machinery
-- ('Chainweb.Pact5.TransactionExec.applyUpgrades') change the coin module.
pact5SlowCpmTestVersion :: ChainGraph -> ChainwebVersion
pact5SlowCpmTestVersion g = buildTestVersion $ \v -> v
    & cpmTestVersion g
    & versionName .~ ChainwebVersionName ("pact5-slow-CPM-" <> toText g)
    & versionForks .~ tabulateHashMap (\case
        -- StoaChain-only consensus fork: never on by default in test versions.
        StoaMinGasPrice -> AllChains ForkNever
        Pact6Fork -> AllChains ForkNever
        StoaAuditFix -> AllChains ForkNever
        Chainweb225Pact -> AllChains ForkAtGenesis
        Chainweb32 -> AllChains ForkAtGenesis
        )
    & versionUpgrades .~ AllChains (HM.singleton (BlockHeight 1) (Pact5Upgrade CoinV5.transactions))
    & versionVerifierPluginNames .~ AllChains
        (Bottom
            ( minBound
            , Set.fromList $ map VerifierName ["allow", "hyperlane_v3_announcement", "hyperlane_v3_message"]
            )
        )
