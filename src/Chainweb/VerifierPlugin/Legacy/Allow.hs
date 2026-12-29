{-# language BangPatterns #-}
{-# language ScopedTypeVariables #-}
{-# language OverloadedStrings #-}
{-# language FlexibleContexts #-}

-- |
-- Module: Chainweb.VerifierPlugin.Legacy.Allow
-- Copyright: Copyright © 2026 Stoa
-- License: MIT
--
-- The @allow@ verifier plugin of the pre-'StoaAuditFix' pipeline:
-- @src/Chainweb/VerifierPlugin/Allow.hs@ as of v3.2.1-stoa.4, with only its
-- Pact 4 imports re-pointed at "Chainweb.VerifierPlugin.Legacy.Values". The
-- proof string is decoded with the Pact 4 capability decoder, as it was.
--
module Chainweb.VerifierPlugin.Legacy.Allow(plugin) where

import Control.Monad
import Control.Monad.Except
import Data.Aeson
import qualified Data.Set as Set
import qualified Data.Text.Encoding as Text

import Chainweb.VerifierPlugin.Legacy.Values
import Pact.Core.Errors (VerifierError(..))

import Chainweb.VerifierPlugin.Legacy.Plugin

-- This trivial verifier plugin takes as its "proof" a JSON-encoded capability,
-- and grants only that capability.
plugin :: VerifierPlugin
plugin = VerifierPlugin $ \_ proof caps gasRef -> do
    chargeGas gasRef 100
    decodedCap <- decodeArgToCap proof
    unless (caps == Set.singleton decodedCap) $
        throwError $ VerifierError "granted capability is not the one in the proof"
    where
    decodeArgToCap :: MonadError VerifierError m => PactValue -> m SigCapability
    decodeArgToCap (PLiteral (LString arg)) =
        case eitherDecodeStrict' (Text.encodeUtf8 arg) of
            Left _err -> throwError $ VerifierError $ "argument was not a JSON-encoded capability: " <> arg
            Right cap -> return cap
    decodeArgToCap _ =
        throwError $ VerifierError "expected string literal in verifier arguments"
