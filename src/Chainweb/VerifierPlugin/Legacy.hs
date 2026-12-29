{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.VerifierPlugin.Legacy
-- Copyright: Copyright © 2026 Stoa
-- License: MIT
--
-- The verifier pipeline that runs below 'Chainweb.Version.StoaAuditFix'.
--
-- Up to v3.2.1-stoa.4 the verifier plugins were typed on Pact 4 values. The
-- transaction's verifiers, decoded by Pact 5, were therefore converted before
-- the plugins ran: every proof and every capability argument went through the
-- JSON round trip
--
-- @
--   C(v) = decode4 (encodeStable v)
-- @
--
-- (encoded by Pact 5, decoded by Pact 4), and the capability name was
-- converted structurally. The round trip is lossy in ways that reach the
-- result of a transaction: some Pact 5 values have no Pact 4 decoding, objects
-- are re-classified by their keys, times and decimals are re-rendered, and the
-- plugins compare and print Pact 4 values. Since 3.3.0 the plugins see Pact 5
-- values directly ("Chainweb.VerifierPlugin"), which is a different
-- behaviour, so it may only start at a fork height.
--
-- Below the fork every block must validate exactly as it did, so this module
-- keeps the v3.2.1-stoa.4 pipeline: the conversion ('convertVerifiers', the
-- body of v3.2.1-stoa.4's @runVerifiers@), the Pact-4-typed plugin interface
-- ("Chainweb.VerifierPlugin.Legacy.Plugin"), the v3.2.1-stoa.4 plugins
-- (@Chainweb.VerifierPlugin.Legacy.*@) and the Pact 4 value layer they run on
-- ("Chainweb.VerifierPlugin.Legacy.Values", which re-implements the slice of
-- Pact 4 involved, so no Pact 4 package is needed).
--
-- 'Chainweb.Pact5.TransactionExec.runVerifiers' selects this pipeline when
-- @'Chainweb.Version.Guards.stoaAuditFix'@ is false for the block being
-- executed, and the current one otherwise.
--
module Chainweb.VerifierPlugin.Legacy
( runLegacyVerifiers
, convertVerifiers
, verifiersAt
, allVerifierPlugins
) where

import Control.Lens
import Data.Coerce (coerce)
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Set qualified as Set

import Pact.Core.Capabilities (CapToken(..))
import Pact.Core.Errors (VerifierError(..))
import Pact.Core.Gas (Gas(..), MilliGas, milliGasToGas)
import Pact.Core.Names (ModuleName(..), NamespaceName(..), QualifiedName(..), VerifierName(..))
import Pact.Core.PactValue (PactValue)
import Pact.Core.SatWord (SatWord)
import Pact.Core.Signer (SigCapability(..))
import Pact.Core.StableEncoding (encodeStable)
import Pact.Core.Verifiers (ParsedVerifierProof(..), Verifier(..))
import Pact.JSON.Decode qualified as J

import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.ForkState
import Chainweb.Logger
import Chainweb.Utils
import Chainweb.Utils.Rule
import Chainweb.Version

import Chainweb.VerifierPlugin.Legacy.Allow qualified
import Chainweb.VerifierPlugin.Legacy.Hyperlane.Announcement qualified
import Chainweb.VerifierPlugin.Legacy.Hyperlane.Message qualified
import Chainweb.VerifierPlugin.Legacy.Plugin qualified as Pact4
import Chainweb.VerifierPlugin.Legacy.SignedList qualified
import Chainweb.VerifierPlugin.Legacy.Values qualified as Pact4

-- -------------------------------------------------------------------------- --
-- The pipeline

-- | Run the transaction's verifiers as v3.2.1-stoa.4 did.
--
-- The arguments are the ones v3.2.1-stoa.4's @runVerifiers@ worked from: the
-- block context the plugins see (version, chain, current block height), the
-- parent's fork number (for the enabled-plugin rule), the logger, the gas left
-- before the verifiers run, and the verifiers as Pact 5 decoded them. The
-- result is what its @runVerifierPlugins@ call returned, with the remaining gas
-- converted back exactly as it was; the caller charges the difference.
--
-- The gas is handed over in Pact 4's signed 64-bit 'Pact4.Gas' and back, as
-- it was, so the rendering of a gas-exhaustion message is unchanged.
runLegacyVerifiers
    :: Logger logger
    => (ChainwebVersion, ChainId, BlockHeight)
    -> ForkNumber
    -> logger
    -> MilliGas
    -> [Verifier ParsedVerifierProof]
    -> IO (Either VerifierError Gas)
runLegacyVerifiers ctx@(v, cid, bh) fn logger initGasRemaining txVerifiers = do
    verifierResult <- Pact4.runVerifierPlugins ctx logger
        (verifiersAt v cid fn bh)
        (Pact4.Gas $ fromIntegral @SatWord @Int64 $ _gas $ milliGasToGas $ initGasRemaining)
        (convertVerifiers txVerifiers)
    return $ case verifierResult of
        Left err -> Left err
        Right (Pact4.Gas pact4VerifierGasRemaining) ->
            Right (Gas (fromIntegral @Int64 @SatWord pact4VerifierGasRemaining))

-- | The Pact 5 to Pact 4 verifier conversion of v3.2.1-stoa.4's
-- @runVerifiers@, unchanged.
--
-- The conversion is lazy on purpose, exactly like the original. A value with
-- no Pact 4 decoding is not an error here: it is a thunk that throws when a
-- plugin first forces it, which the plugin runner reports as an uncaught
-- exception in the verifier. Making it strict would change which error a
-- transaction fails with.
convertVerifiers :: [Verifier ParsedVerifierProof] -> [Pact4.Verifier Pact4.ParsedVerifierProof]
convertVerifiers txVerifiers =
    [ Pact4.Verifier
      { Pact4._verifierName = case _verifierName pact5Verifier of
        VerifierName n -> Pact4.VerifierName n
      , Pact4._verifierProof =
          -- TODO: correct error handling here? we should probably charge the user
          Pact4.ParsedVerifierProof $ fromJuste $
            convertPactValue $ coerce @ParsedVerifierProof @PactValue $ _verifierProof pact5Verifier
      , Pact4._verifierCaps =
        [ Pact4.SigCapability (toQualifiedName n) (convertPactValue <$> args)
        | SigCapability (CapToken n args) <- _verifierCaps pact5Verifier
        ]
      }
      | pact5Verifier <- txVerifiers
      ]
  where
    toModuleName m =
        Pact4.ModuleName
                { Pact4._mnName = _mnName m
                , Pact4._mnNamespace = coerce <$> _mnNamespace m
                }
    toQualifiedName qn =
        Pact4.QualifiedName
            { Pact4._qnQual = toModuleName $ _qnModName qn
            , Pact4._qnName = _qnName qn
            , Pact4._qnInfo = Pact4.Info Nothing
            }

-- | Encode with Pact 5, decode with Pact 4, fail lazily.
--
-- In v3.2.1-stoa.4 this was a local binding without a signature, which GHC
-- generalised; the proof used it at @'Maybe' 'Pact4.PactValue'@ (under a
-- second 'fromJuste') and the capability arguments at 'Pact4.PactValue'. The
-- signature makes that polymorphism explicit; the uses are unchanged.
convertPactValue :: J.FromJSON a => PactValue -> a
convertPactValue pv = fromJuste $ J.decodeStrict $ encodeStable pv

-- -------------------------------------------------------------------------- --
-- Enabled plugins

-- | The verifier plugins enabled for a particular block: the rule of
-- 'Chainweb.Version.Utils.verifiersAt', applied to the legacy plugins.
verifiersAt :: ChainwebVersion -> ChainId -> ForkNumber -> BlockHeight -> Map Pact4.VerifierName Pact4.VerifierPlugin
verifiersAt v cid fn bh =
    M.restrictKeys allVerifierPlugins activeVerifierNames
    where
    activeVerifierNames
        = Set.map (\(VerifierName n) -> Pact4.VerifierName n)
        $ snd
        $ ruleZipperHere
        $ snd
        $ ruleSeek (\h _ -> searchKey >= h)
        $ _versionVerifierPluginNames v ^?! atChain cid
    searchKey = ForkAtBlockHeight bh `max` ForkAtForkNumber fn

-- | The legacy plugins, under the names v3.2.1-stoa.4 registered them with.
allVerifierPlugins :: Map Pact4.VerifierName Pact4.VerifierPlugin
allVerifierPlugins = M.fromList $ map (over _1 Pact4.VerifierName)
    [ ("allow", Chainweb.VerifierPlugin.Legacy.Allow.plugin)

    , ("hyperlane_v3_announcement", Chainweb.VerifierPlugin.Legacy.Hyperlane.Announcement.plugin)
    , ("hyperlane_v3_message", Chainweb.VerifierPlugin.Legacy.Hyperlane.Message.plugin)
    , ("signed_list", Chainweb.VerifierPlugin.Legacy.SignedList.plugin)
    ]
