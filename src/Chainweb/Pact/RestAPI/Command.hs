{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DeriveTraversable #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.RestAPI.Command
-- Copyright: (C) 2016 Stuart Popejoy, Will Martino, (C) 2024 Kadena LLC
-- License: BSD-style (see the file LICENSE)
-- Stability: experimental
--
-- The request side of the Pact REST command surface (@\/send@, @\/local@,
-- @\/spv@ and @\/spv2@): the command envelope, its hash, its request key and
-- the @\/send@ batch.
--
-- These are vendored from Pact 4 (@Pact.Types.Command@, @Pact.Types.API@,
-- @Pact.Types.Hash@) so that this surface no longer depends on the @pact@
-- package. They exist to pin the wire format: their JSON instances reproduce
-- the Pact 4 ones exactly, i.e. the same inputs are accepted, decode to the
-- same values, re-encode to the same bytes, and fail with the same error
-- texts. Pact 5's own request types cannot stand in for them:
--
-- * Pact 5 decodes a 'Hash' with a different base64url decoding, rejects any
--   hash that is not 32 bytes long, and words its decoding errors differently.
--   Pact 4 accepts a hash of any length at this point; a malformed hash is
--   rejected later, with an error text of its own.
--
-- * Pact 4 derived the 'SubmitBatch' decoder generically, so its error texts
--   carry aeson's generic context, which names the Pact 4 type.
--
-- Where Pact 5 already is byte-identical it is used instead of a copy: the
-- signatures are Pact 5 'Pact5.UserSig's (whose decoder and encoder are the
-- Pact 4 ones verbatim), and the responses of these endpoints are Pact 5 types.
--
module Chainweb.Pact.RestAPI.Command
( -- * Hashes
  Hash(..)
, hashToText
, toPact5Hash

  -- * Request keys
, RequestKey(..)
, toPact5RequestKey
, fromPact5RequestKey

  -- * Commands
, Command(..)
, cmdToRequestKey
, fromPact5Command

  -- * The @\/send@ request
, SubmitBatch(..)
) where

import Control.DeepSeq (NFData)

import Data.Aeson
import Data.Aeson.Types (JSONPathElement(Key), Parser, prependFailure)
import qualified Data.ByteString as B
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.Hashable (Hashable)
import Data.List.NonEmpty (NonEmpty)
import Data.Text (Text)
import qualified Data.Text.Encoding as T

import GHC.Generics (Generic)

import qualified Pact.JSON.Encode as J

import qualified Pact.Core.Command.Types as Pact5
import qualified Pact.Core.Hash as Pact5

-- -------------------------------------------------------------------------- --
-- Hash

-- | A hash as it appears in a request: unpadded base64url, of any length.
--
-- Within Pact this is a blake2b-256 hash, but it is not validated as one when
-- a request is decoded.
--
newtype Hash = Hash { unHash :: ShortByteString }
    deriving stock (Eq, Ord, Generic)
    deriving newtype (Hashable, NFData)

instance Show Hash where
    show (Hash h) = show $ Pact5.encodeBase64UrlUnpadded $ fromShort h

hashToText :: Hash -> Text
hashToText (Hash h) = Pact5.toB64UrlUnpaddedText $ fromShort h

instance J.Encode Hash where
    build = J.build . hashToText
    {-# INLINABLE build #-}

instance FromJSON Hash where
    parseJSON = withText "Hash" $ \t ->
        case decodeBase64UrlUnpadded (T.encodeUtf8 t) of
            Right s -> return $ Hash $ toShort s
            Left e -> fail $ "Base64URL decode failed: " ++ e
    {-# INLINE parseJSON #-}

-- | Pact 4's decoding of unpadded base64url: pad the input with @=@ to a
-- multiple of four characters, then decode it with base64-bytestring.
--
-- base64-bytestring's decoder is reached through "Pact.Core.Hash" on purpose.
-- Inside chainweb, "Data.ByteString.Base64.URL" resolves to the
-- base64-bytestring-kadena fork, which decodes non-canonical input that
-- base64-bytestring rejects.
--
decodeBase64UrlUnpadded :: B.ByteString -> Either String B.ByteString
decodeBase64UrlUnpadded = Pact5.decodeBase64UrlUnpadded . pad
  where
    pad t = let s = B.length t `mod` 4 in t <> B.replicate ((4 - s) `mod` 4) equalWord8
    equalWord8 = 0x3d -- '='

toPact5Hash :: Hash -> Pact5.Hash
toPact5Hash (Hash h) = Pact5.Hash h

-- -------------------------------------------------------------------------- --
-- Request Key

newtype RequestKey = RequestKey { unRequestKey :: Hash }
    deriving stock (Eq, Ord, Generic)
    deriving newtype (Hashable, NFData, FromJSON, J.Encode)

instance Show RequestKey where
    show (RequestKey rk) = show rk

toPact5RequestKey :: RequestKey -> Pact5.RequestKey
toPact5RequestKey (RequestKey h) = Pact5.RequestKey (toPact5Hash h)

fromPact5RequestKey :: Pact5.RequestKey -> RequestKey
fromPact5RequestKey (Pact5.RequestKey (Pact5.Hash h)) = RequestKey (Hash h)

-- -------------------------------------------------------------------------- --
-- Command

-- | The signed, hashed envelope of a Pact command, as submitted in a request.
--
-- The payload is kept as the submitted text: the hash and the signatures are
-- over exactly those bytes.
--
data Command a = Command
    { _cmdPayload :: !a
    , _cmdSigs :: ![Pact5.UserSig]
    , _cmdHash :: !Hash
    }
    deriving stock (Eq, Show, Ord, Generic, Functor, Foldable, Traversable)

instance NFData a => NFData (Command a)

instance FromJSON a => FromJSON (Command a) where
    parseJSON = withObject "Command" $ \o ->
        Command <$> (o .: "cmd")
                <*> (o .: "sigs")
                <*> (o .: "hash")
    {-# INLINE parseJSON #-}

instance J.Encode a => J.Encode (Command a) where
    build o = J.object
        [ "hash" J..= _cmdHash o
        , "sigs" J..= J.Array (_cmdSigs o)
        , "cmd" J..= _cmdPayload o
        ]
    {-# INLINABLE build #-}

-- | The request key of a command is the hash that the command claims for
-- itself; this does not check it against the payload.
--
cmdToRequestKey :: Command a -> RequestKey
cmdToRequestKey = RequestKey . _cmdHash

fromPact5Command :: Pact5.Command a -> Command a
fromPact5Command (Pact5.Command p sigs (Pact5.Hash h)) = Command p sigs (Hash h)

-- -------------------------------------------------------------------------- --
-- Submit Batch

-- | The body of a @\/send@ request.
--
newtype SubmitBatch = SubmitBatch { _sbCmds :: NonEmpty (Command Text) }
    deriving stock (Eq, Show, Generic)

-- | Pact 4 derived this decoder generically (@lensyParseJSON 3@). This is
-- aeson's generic decoder for a single-field record written out by hand, with
-- the generic error context fixed to the one Pact 4's type produced, so that
-- the error texts that reach clients stay the same.
--
instance FromJSON SubmitBatch where
    parseJSON = withObject context $ \o -> do
        v <- prependFailure ("parsing " ++ context ++ " failed, ") (o .: "cmds" :: Parser Value)
        SubmitBatch <$> (parseJSON v <?> Key "cmds")
      where
        context = "Pact.Types.API.SubmitBatch(SubmitBatch)"

instance J.Encode SubmitBatch where
    build o = J.object [ "cmds" J..= J.Array (_sbCmds o) ]
    {-# INLINABLE build #-}
