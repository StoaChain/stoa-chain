{-# language LambdaCase #-}
{-# language NumericUnderscores #-}
{-# language OverloadedStrings #-}
{-# language PatternSynonyms #-}
{-# language QuasiQuotes #-}
{-# language ViewPatterns #-}

-- | Stoa chain version definition.

module Chainweb.Version.Stoa(stoa, pattern Stoa) where

import qualified Data.Set as Set

import Chainweb.BlockCreationTime
import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.Difficulty
import Chainweb.Graph
import Chainweb.HostAddress
import Chainweb.Time
import Chainweb.Utils
import Chainweb.Utils.Rule
import Chainweb.Version
import Chainweb.Pact5.InitialGasModel

import Pact.Core.Names (VerifierName(..))

import qualified Chainweb.BlockHeader.Genesis.Stoa0Payload as S0
import qualified Chainweb.BlockHeader.Genesis.Stoa1to9Payload as SN

pattern Stoa :: ChainwebVersion
pattern Stoa <- ((== stoa) -> True) where
    Stoa = stoa

stoa :: ChainwebVersion
stoa = ChainwebVersion
    { _versionCode = ChainwebVersionCode 0x0000_000A
    , _versionName = ChainwebVersionName "stoa"
    -- This fork table is EXHAUSTIVE: it names every Fork constructor and has
    -- no wildcard, so under -Wall -Werror a constructor that is not listed
    -- here (one appended to the enum, or one a future upstream port brings
    -- in) is a build error instead of a silent default. Keep it that way: do
    -- not add a `_ ->` case. A defaulted fork is unsafe both ways. At genesis
    -- (ForkAtGenesis is `minBound`) a consensus-changing guard reads as
    -- always-true and retroactively rewrites our entire history, and a guard
    -- built on `atNotGenesis` throws, which stops the chain at its first
    -- block. Every new fork needs an explicit decision here: 'ForkNever' if
    -- it stays off, or a block height ahead of the live tip.
    , _versionForks = tabulateHashMap $ \case
        -- At genesis: in force since StoaChain's first block.
        SlowEpoch -> AllChains ForkAtGenesis
        Vuln797Fix -> AllChains ForkAtGenesis
        CoinV2 -> AllChains ForkAtGenesis
        PactBackCompat_v16 -> AllChains ForkAtGenesis
        ModuleNameFix -> AllChains ForkAtGenesis
        SkipTxTimingValidation -> AllChains ForkAtGenesis
        OldTargetGuard -> AllChains ForkAtGenesis
        SkipFeatureFlagValidation -> AllChains ForkAtGenesis
        ModuleNameFix2 -> AllChains ForkAtGenesis
        OldDAGuard -> AllChains ForkAtGenesis
        PactEvents -> AllChains ForkAtGenesis
        SPVBridge -> AllChains ForkAtGenesis
        Pact4Coin3 -> AllChains ForkAtGenesis
        EnforceKeysetFormats -> AllChains ForkAtGenesis
        Pact42 -> AllChains ForkAtGenesis
        CheckTxHash -> AllChains ForkAtGenesis
        Chainweb213Pact -> AllChains ForkAtGenesis
        Chainweb214Pact -> AllChains ForkAtGenesis
        Chainweb215Pact -> AllChains ForkAtGenesis
        Pact44NewTrans -> AllChains ForkAtGenesis
        Chainweb216Pact -> AllChains ForkAtGenesis
        Chainweb217Pact -> AllChains ForkAtGenesis
        Chainweb218Pact -> AllChains ForkAtGenesis
        Chainweb219Pact -> AllChains ForkAtGenesis
        Chainweb220Pact -> AllChains ForkAtGenesis
        Chainweb221Pact -> AllChains ForkAtGenesis
        Chainweb222Pact -> AllChains ForkAtGenesis
        Chainweb223Pact -> AllChains ForkAtGenesis
        Chainweb224Pact -> AllChains ForkAtGenesis
        Chainweb225Pact -> AllChains ForkAtGenesis
        Pact5Fork -> AllChains ForkAtGenesis
        Chainweb228Pact -> AllChains ForkAtGenesis
        Chainweb230Pact -> AllChains ForkAtGenesis
        Chainweb231Pact -> AllChains ForkAtGenesis
        Chainweb31 -> AllChains ForkAtGenesis

        -- Chainweb32 gates the Pact 5.4.1 security fixes: issue #1 (identity
        -- forgery -- a WebAuthn signer with a forged `addr` impersonating any
        -- ED25519 keyset holder) and issue #2 (capability theft via
        -- compose-capability across module boundaries).
        --
        -- ACTIVATION HEIGHT 516,500, brought forward 2026-08-26 from the
        -- original 525,000 to close issue #2 (capability theft via
        -- compose-capability) sooner. Chain tip was 516,149 at 20:25 UTC, so
        -- this is 351 blocks -- about 3 hours at our 30 s block delay. Every
        -- node must be on v3.2.1-stoa.2 before this height or it will stall.
        --
        -- The height MUST stay ahead of the live tip. A fork height in the
        -- past is not "activate immediately" -- it retroactively rewrites the
        -- rules for blocks that already exist, so replay recomputes their gas,
        -- their payload hashes move, and the node rejects our own history.
        -- Same failure as gating at genesis, smaller window.
        --
        -- Must NOT be at genesis: ForkAtGenesis is minBound, so the guard
        -- would read as always-true and retroactively apply 5.4.1 semantics
        -- to our whole history, breaking replay.
        Chainweb32 -> AllChains (ForkAtBlockHeight $ BlockHeight 516_500)

        -- StoaMinGasPrice gates the "Yin engine": the protocol minimum gas
        -- price becomes a function of time rather than a constant, and is
        -- enforced at CONSENSUS rather than only at mempool admission. From
        -- this height a transaction is rejected unless
        --   gasPrice >= stoaMinGasPriceAnu(its own creationTime)
        -- See "Chainweb.Version.Stoa.GasFloor" for the formula and the four
        -- constants, which are mirrored on-chain by coin.UC_MinimumGasPriceANU.
        --
        -- ACTIVATION HEIGHT 600,000, chosen 2026-09-07 when the tip was
        -- 549,940 -- about 50,060 blocks, or 17.8 days at our observed
        -- 30.77 s block time. The binding constraint on this height is not
        -- node upgrades but WALLET upgrades: everything before the fork is
        -- backward compatible, but from this height any client still pricing
        -- at the legacy static 1e-8 is rejected. Chrome extension and mobile
        -- both need store review and user adoption inside that window.
        --
        -- Every node must be on v3.2.1-stoa.3 before this height or it will
        -- stall, exactly as with Chainweb32 above.
        --
        -- The height MUST stay ahead of the live tip, and MUST NOT be at
        -- genesis -- see the note above the fork table. Moving it further out
        -- is safe at any time before it is reached; moving it earlier is safe
        -- only while it stays ahead of the tip.
        StoaMinGasPrice -> AllChains (ForkAtBlockHeight $ BlockHeight 600_000)
        Pact6Fork -> AllChains ForkNever

        -- StoaAuditFix turns on a bundle of consensus fixes at a single
        -- height, so that there is one tested boundary instead of several.
        --
        -- ACTIVATION HEIGHT: NOT SET YET. `_H_AUDIT` (in 'stoaAuditFixHeight',
        -- at the end of this module) is a typed hole, so this
        -- module does not compile until the height is chosen, and no build of
        -- it can ship with a made-up height. The fork's unit test
        -- ("Chainweb.Test.Stoa.AuditFixFork") holds the same hole: set both
        -- to the same value, and record here the date and the tip the height
        -- was chosen at, as above.
        --
        -- The height MUST stay ahead of the live tip, and MUST NOT be at
        -- genesis -- see the note above the fork table.
        StoaAuditFix -> AllChains (ForkAtBlockHeight stoaAuditFixHeight)
    , _versionUpgrades = AllChains mempty
    , _versionGraphs = Bottom (minBound, petersenChainGraph)
    , _versionBlockDelay = BlockDelay 30_000_000
    , _versionWindow = WindowWidth 120
    , _versionHeaderBaseSizeBytes = 318 - 110
    , _versionBootstraps = domainAddr2PeerInfo
        [ unsafeHostAddressFromText "node1.stoachain.com:1789"
        , unsafeHostAddressFromText "node2.stoachain.com:1789"
        ]
    , _versionGenesis = VersionGenesis
        { _genesisBlockTarget = AllChains $ HashTarget (maxBound `div` 100_000)
        , _genesisTime = AllChains $ BlockCreationTime [timeMicrosQQ| 2026-02-23T18:00:00.000000 |]
        , _genesisBlockPayload = onChains $ concat
            [ [(unsafeChainId 0, S0.payloadBlock)]
            , [(unsafeChainId i, SN.payloadBlock) | i <- [1..9]]
            ]
        }

    -- Hard cap at 2M gas per block (GAS-01)
    , _versionMaxBlockGasLimit = Bottom (minBound, Just 2_000_000)
    -- pre31GasModel for all history: StoaChain has always billed with the
    -- original formula, and changing it retroactively would recompute gas
    -- for every past transaction, move payload hashes and break replay.
    --
    -- post32GasModel activates at 516,500, the SAME height as Chainweb32,
    -- so one fork turns on every remaining fix at once. It closes issue #3
    -- (unmetered signature size), #4 (unmetered verification CPU) and #7
    -- (unmetered SPV continuation-proof size, via proofSizeFactor).
    --
    -- These two heights must never diverge. Splitting them would create a
    -- window where Pact runs 5.4.1 semantics while gas is still billed by the
    -- old model, or vice versa -- a second consensus boundary nobody tested.
    , _versionInitialGasModel = AllChains $
        (ForkAtBlockHeight (BlockHeight 516_500), post32GasModel) `Above`
        Bottom (minBound, pre31GasModel)
    , _versionSpvProofRootValidWindow = Bottom (minBound, Nothing)
    , _versionCheats = VersionCheats
        { _disablePow = False
        , _fakeFirstEpochStart = True
        , _disablePact = False
        }
    , _versionDefaults = VersionDefaults
        { _disablePeerValidation = True
        , _disableMempoolSync = False
        }
    -- From StoaAuditFix on, signed_list is the only enabled verifier. Two of
    -- the v3.2.1 set are no longer enabled there: hyperlane_v3_message,
    -- because Stoa does not bridge to Ethereum, and allow, a verifier meant
    -- for tests that Stoa has no use for. A transaction that names either is
    -- refused as naming a verifier that does not exist. Below the fork the
    -- v3.2.1 set stays, so every block below it validates as before; the
    -- plugin code stays too, because it still runs for those blocks.
    , _versionVerifierPluginNames = AllChains $
        (ForkAtBlockHeight stoaAuditFixHeight, Set.fromList $ map VerifierName ["signed_list"])
        `Above`
        Bottom (minBound, Set.fromList $ map VerifierName ["hyperlane_v3_message", "allow", "signed_list"])
    -- Stoa's coinbase ignores the reward it is passed and mints by its own
    -- schedule (coin.URC_Emissions). Every coin module ever deployed on stoa
    -- has that coinbase, so the value passed changes no output. A governed
    -- coin upgrade must keep ignoring it.
    , _versionMinerReward = 0.0
    , _versionForkNumber = 0
    -- Fork-vote epoch: 120 * 119 casting blocks + 120 counting = 14,400
    -- blocks. At our 30 s block delay that is exactly 5 days, matching
    -- every upstream version. Reproduces the pre-wave-4 hardcoded
    -- forkEpochLength = 120 * 120 bit-for-bit.
    , _versionForkVoteCastingLength = 120 * 119
    }

-- | The block height at which 'StoaAuditFix' activates, on every chain.
--
-- ACTIVATION HEIGHT: NOT SET YET (see the note at 'StoaAuditFix' in the fork
-- table). It is one binding so that the fork and the verifier rule that
-- changes with it cannot drift apart.
stoaAuditFixHeight :: BlockHeight
stoaAuditFixHeight = BlockHeight _H_AUDIT
