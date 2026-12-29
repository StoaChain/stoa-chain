{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ViewPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}

-- |
-- Module: Chainweb.VerifierPlugin.Legacy.Hyperlane.Message
-- Copyright: Copyright © 2026 Stoa
-- License: MIT
--
-- Part of the pre-'StoaAuditFix' verifier pipeline: @src/Chainweb/VerifierPlugin/Hyperlane/Message.hs@ as of
-- v3.2.1-stoa.4, with only its Pact 4 imports re-pointed at
-- "Chainweb.VerifierPlugin.Legacy.Values" and its plugin interface at
-- "Chainweb.VerifierPlugin.Legacy.Plugin".
--
-- Original: Copyright © 2024 Kadena LLC.
--
-- Verifier plugin for Hyperlane Message.
-- Verifies the message using the provided metadata.
--
module Chainweb.VerifierPlugin.Legacy.Hyperlane.Message (plugin) where

import Chainweb.Version.Guards
import Chainweb.VerifierPlugin.Legacy.Plugin
import qualified Chainweb.VerifierPlugin.Legacy.Hyperlane.Message.After225 as After225
import qualified Chainweb.VerifierPlugin.Legacy.Hyperlane.Message.Before225 as Before225

plugin :: VerifierPlugin
plugin = VerifierPlugin $ \(v, cid, bh) proof caps gasRef ->
  if chainweb225Pact v cid bh
  then After225.runPlugin proof caps gasRef
  else Before225.runPlugin proof caps gasRef
