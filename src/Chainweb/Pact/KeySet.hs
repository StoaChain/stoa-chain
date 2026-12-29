{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.KeySet
-- Copyright: Copyright © 2024 Kadena LLC.
-- License: MIT
-- Stability: experimental
--
-- A chainweb-local keyset type, vendored from the Pact-4 @Pact.Types.KeySet@
-- so that Chainweb no longer depends on the @pact@ (Pact 4) package for the
-- miner keyset.
--
-- This type is deliberately byte-for-byte compatible with the Pact-4 keyset on
-- the encodings that Chainweb relies upon:
--
--   * 'J.Encode' 'PublicKeyText' is the bare key text (matching Pact 4).
--   * 'J.Encode' 'KeySet' is @{"pred":..,"keys":..}@ in that field order
--     (matching Pact 4's @J.Encode KeySet@), which is what the coinbase
--     conversion in "Chainweb.Pact5.Templates" serialises.
--   * The consensus-critical @J.Encode@ / @FromJSON@ of 'Chainweb.Miner.Pact.Miner'
--     (which is embedded in the chain Merkle tree and the genesis payloads)
--     writes these fields directly.
--
-- Pact 4 stored the predicate as a 'Pact.Types.Names.Name', but its 'J.Encode'
-- is @renderCompactString@, which for the bare-name predicates used by miners
-- (@"keys-all"@, @"<"@, ...) is exactly the predicate text. Storing the
-- predicate as plain 'Text' therefore produces byte-identical output, and the
-- genesis @noMiner@ keyset (@{"predicate":"<","public-keys":[]}@) round-trips
-- trivially.
--
module Chainweb.Pact.KeySet
( PublicKeyText(..)
, KeySet(..)
, mkKeySet
, ed25519HexFormat
) where

import Control.DeepSeq (NFData)

import Data.Aeson (FromJSON(..), withText)
import Data.Char (isDigit, ord)
import Data.Set (Set)
import qualified Data.Set as S
import Data.String (IsString)
import Data.Text (Text)
import qualified Data.Text as T

import GHC.Generics (Generic)

import qualified Pact.JSON.Encode as J

-- -------------------------------------------------------------------------- --
-- PublicKeyText

-- | Public key in UTF8 encoded textual format.
--
newtype PublicKeyText = PublicKeyText { _pubKey :: Text }
    deriving stock (Generic, Show)
    deriving newtype (Eq, Ord, IsString, NFData)

instance FromJSON PublicKeyText where
    parseJSON = withText "PublicKey" (return . PublicKeyText)

instance J.Encode PublicKeyText where
    build = J.build . _pubKey
    {-# INLINE build #-}

-- -------------------------------------------------------------------------- --
-- KeySet

-- | A keyset pairs a set of keys with a predicate (stored as plain text; see
-- the module header for why this is byte-compatible with Pact 4's @Name@
-- predicate for the bare-name predicates used by miners).
--
data KeySet = KeySet
    { _ksKeys :: !(Set PublicKeyText)
    , _ksPredFun :: !Text
    } deriving stock (Eq, Ord, Show, Generic)

instance NFData KeySet

-- | Matches the Pact-4 @J.Encode KeySet@ ({"pred":..,"keys":..}) byte-for-byte.
instance J.Encode KeySet where
    build o = J.object
        [ "pred" J..= _ksPredFun o
        , "keys" J..= J.Array (_ksKeys o)
        ]
    {-# INLINABLE build #-}

-- | Smart constructor for a simple list of keys and a bare-name predicate.
--
mkKeySet :: [PublicKeyText] -> Text -> KeySet
mkKeySet pks p = KeySet (S.fromList pks) p

-- -------------------------------------------------------------------------- --
-- Key formats

-- | Current "Kadena" ED-25519 key format: 64-length lower-case hex.
--
ed25519HexFormat :: PublicKeyText -> Bool
ed25519HexFormat (PublicKeyText k) =
    T.length k == 64 && T.all isHexDigitLower k

-- | Lower-case hex numbers. (Adapted from @GHC.Unicode#isHexDigit@; identical
-- to Pact 4's @isHexDigitLower@.)
--
isHexDigitLower :: Char -> Bool
isHexDigitLower c =
    isDigit c || (fromIntegral (ord c - ord 'a') :: Word) <= 5
