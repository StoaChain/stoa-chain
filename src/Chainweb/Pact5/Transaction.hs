{-# language BangPatterns #-}
{-# language DeriveAnyClass #-}
{-# language DeriveFunctor #-}
{-# language DeriveGeneric #-}
{-# language DerivingStrategies #-}
{-# language FlexibleContexts #-}
{-# language FlexibleInstances #-}
{-# language ImportQualifiedPost #-}
{-# language LambdaCase #-}
{-# language OverloadedStrings #-}
{-# language PackageImports #-}
{-# language ScopedTypeVariables #-}
{-# language TypeApplications #-}

module Chainweb.Pact5.Transaction
  ( Transaction
  , UnparsedTransaction
  , unparseTransaction
  , HashableTrans(..)
  , PayloadWithText
  , payloadBytes
  , payloadObj
  , payloadCodec
  , rawCommandCodec
  , unparsedCommand
  , mkPayloadWithTextUnparsed
  , parseCommand
  , parseUnparsedTransaction
  , cmdGasLimit
  , cmdGasPrice
  , cmdTimeToLive
  , cmdCreationTime
  ) where

import "aeson" Data.Aeson qualified as Aeson
import "base" Data.Function
import "base" GHC.Generics (Generic)
import "bytestring" Data.ByteString.Char8 (ByteString)
import "bytestring" Data.ByteString.Char8 qualified as B
import "bytestring" Data.ByteString.Short qualified as SB
import "deepseq" Control.DeepSeq
import "hashable" Data.Hashable
import "lens" Control.Lens
import "pact-json" Pact.JSON.Encode qualified as J
import "pact-json" Pact.JSON.Encode (Encode(..))
import "pact-tng" Pact.Core.ChainData
import "pact-tng" Pact.Core.Command.Types
import "pact-tng" Pact.Core.Errors
import "pact-tng" Pact.Core.Gas.Types (GasPrice)
import "pact-tng" Pact.Core.Hash (Hash(..))
import "pact-tng" Pact.Core.Info
import "pact-tng" Pact.Core.Pretty qualified as Pact5
import "text" Data.Text (Text)
import "text" Data.Text qualified as T
import "text" Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Chainweb.Pact.NumberBounds (checkAbsurdPayload, checkAdmissionNumbers, checkPayloadGas)
import Chainweb.Utils
import Chainweb.Utils.Serialization

type Transaction = Command (PayloadWithText PublicMeta ParsedCode)

-- | Pact 5 commands with the code left unparsed, as used in the mempool.
--
-- This is the wire envelope the mempool gossips. Both its JSON encoding
-- ('rawCommandCodec') and the transaction identity it carries ('_cmdHash')
-- are byte-identical to the Pact-4 carrier this replaces.
type UnparsedTransaction = Command (PayloadWithText PublicMeta Text)

-- | Throw away the parsed representation of the Pact code.
unparseTransaction :: Transaction -> UnparsedTransaction
unparseTransaction cmd = cmd <&> fmap _pcCode

data PayloadWithText meta code = UnsafePayloadWithText
    { _payloadBytes :: !SB.ShortByteString
    , _payloadObj :: !(Payload meta code)
    }
    deriving stock (Show, Generic)
    deriving stock (Functor)
    deriving anyclass (NFData)

instance Eq (PayloadWithText meta code) where
    (==) = (==) `on` _payloadBytes

instance (J.Encode meta, J.Encode code) => J.Encode (PayloadWithText meta code) where
    build p = J.object
      [ "payloadBytes" J..= J.encodeText (decodeUtf8 $ SB.fromShort $ _payloadBytes p)
      , "payloadObject" J..= _payloadObj p
      ]

payloadBytes :: Getter (PayloadWithText meta code) SB.ShortByteString
payloadBytes = to _payloadBytes
{-# inline conlike payloadBytes #-}

payloadObj :: Getter (PayloadWithText meta code) (Payload meta code)
payloadObj = to _payloadObj
{-# inline conlike payloadObj #-}

-- | Hashable newtype of Transaction.
--
-- Hashes on the first 8 bytes of the command hash, exactly as the Pact-4
-- carrier did. The command hash itself is unchanged, so mempool bucketing is
-- preserved across the carrier swap.
newtype HashableTrans a = HashableTrans { unHashable :: Command a }
    deriving (Eq, Functor, Ord)

instance Hashable (HashableTrans (PayloadWithText meta code)) where
    hashWithSalt s (HashableTrans t) = hashWithSalt s hashCode
      where
        hc = unHash (_cmdHash t)
        decHC = runGetEitherS getWord64le
        !hashCode = either error id $ decHC (B.take 8 $ SB.fromShort hc)
    {-# INLINE hashWithSalt #-}

-- | A codec for the transaction type used in the mempool.
--
rawCommandCodec :: Codec UnparsedTransaction
rawCommandCodec = Codec enc dec
    where
    enc cmd = J.encodeStrict $ J.text . decodeUtf8 . SB.fromShort . _payloadBytes <$> cmd
    -- admission to the mempool: a payload whose size and numbers cannot fit its
    -- gas limit is refused before it is parsed ("Chainweb.Pact.NumberBounds")
    dec bs = do
        cmd <- Aeson.eitherDecodeStrict' bs
        checkPayloadGas (encodeUtf8 (_cmdPayload cmd))
        unparsedCommand cmd

-- | Wrap a signed command whose payload is still raw JSON text in the mempool
-- carrier, keeping the original payload bytes verbatim so that the command
-- hash still describes them.
unparsedCommand :: Command Text -> Either String UnparsedTransaction
unparsedCommand cmd = do
    let p = encodeUtf8 $ _cmdPayload cmd
    -- admission: the numbers of the payload are checked before it is decoded
    -- (exponent notation within the free allowance, no absurd work); see
    -- "Chainweb.Pact.NumberBounds"
    checkAdmissionNumbers p
    payloadObject <- Aeson.eitherDecodeStrict' @(Payload (StableEncoding PublicMeta) Text) p
    let payloadWithText = UnsafePayloadWithText
            { _payloadBytes = SB.toShort p
            , _payloadObj = over pMeta _stableEncoding payloadObject
            }
    return $ payloadWithText <$ cmd

-- | Build the unparsed carrier from a payload object by re-encoding it.
--
-- Unlike 'unparsedCommand', which keeps the bytes it was given, this derives
-- the payload bytes from the object, so it is for code that mutates the
-- payload before serialising it -- genesis payload generation in @cwtools/ea@.
-- The encoding is Pact 5's 'StableEncoding', whose field order matches the
-- Pact-4 encoding this replaces.
mkPayloadWithTextUnparsed :: Payload PublicMeta Text -> PayloadWithText PublicMeta Text
mkPayloadWithTextUnparsed p = UnsafePayloadWithText
    { _payloadBytes = SB.toShort $ J.encodeStrict $ over pMeta StableEncoding p
    , _payloadObj = p
    }

-- | Access the gas limit/supply of a public chain command payload
cmdGasLimit :: Lens' (Command (Payload PublicMeta c)) GasLimit
cmdGasLimit = cmdPayload . pMeta . pmGasLimit
{-# INLINE cmdGasLimit #-}

-- | Get the gas price of a public chain command payload
cmdGasPrice :: Lens' (Command (Payload PublicMeta c)) GasPrice
cmdGasPrice = cmdPayload . pMeta . pmGasPrice
{-# INLINE cmdGasPrice #-}

cmdTimeToLive :: Lens' (Command (Payload PublicMeta c)) TTLSeconds
cmdTimeToLive = cmdPayload . pMeta . pmTTL
{-# INLINE cmdTimeToLive #-}

cmdCreationTime :: Lens' (Command (Payload PublicMeta c)) TxCreationTime
cmdCreationTime = cmdPayload . pMeta . pmCreationTime
{-# INLINE cmdCreationTime #-}

-- | A codec for Pact5's (Command PayloadWithText) transactions.
--
payloadCodec
    :: Codec (Command (PayloadWithText PublicMeta ParsedCode))
payloadCodec = Codec enc dec
    where
    enc c = J.encodeStrict $ fmap (decodeUtf8 . encodePayload) c
    dec bs = case Aeson.decodeStrict' bs of
        -- Note: this can only ever emit a `ParseError`, which by default are quite small.
        -- Still, `pretty` instances are scary, but this cannot make it into block outputs so this should
        -- be okay
        Just (cmd :: Command Text) -> over _Left Pact5.renderCompactString $ parseCommand cmd
        Nothing -> Left "decode PayloadWithText failed"

parseCommand :: Command Text -> Either (PactError SpanInfo) Transaction
parseCommand cmd = do
    let cmd' = fmap encodeUtf8 cmd
    let code = SB.toShort (_cmdPayload cmd')
    -- what no block can pay for (number work, size) is refused before the
    -- payload is decoded or parsed; see "Chainweb.Pact.NumberBounds"
    either (\e -> Left (PEParseError (ParsingError (T.pack e)) (SpanInfo 0 0 0 0))) return
        $ checkAbsurdPayload (_cmdPayload cmd')
    parsedCmd <- over (_Right . cmdPayload . pMeta) _stableEncoding $ unsafeParseCommand cmd'
    return (parsedCmd & cmdPayload %~ \obj -> UnsafePayloadWithText { _payloadBytes = code, _payloadObj = obj })

-- | Parse the Pact code of a command that came off the mempool wire.
parseUnparsedTransaction :: UnparsedTransaction -> Either (PactError SpanInfo) Transaction
parseUnparsedTransaction cmd =
    parseCommand (decodeUtf8 . SB.fromShort . _payloadBytes <$> cmd)

encodePayload :: PayloadWithText meta code -> ByteString
encodePayload = SB.fromShort . _payloadBytes

-- decodePayload
--     :: ByteString
--     -> Either String PayloadWithText
-- decodePayload bs = case Aeson.decodeStrict' bs of
--     Just (payload :: Payload (StableEncoding PublicMeta) Text) -> do
--         p <- traverse parseCode $
--             over pMeta _stableEncoding payload
--         return $! PayloadWithText (SB.toShort bs) p
--     Nothing -> Left "decoding Payload failed"
