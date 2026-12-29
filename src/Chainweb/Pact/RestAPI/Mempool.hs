{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.RestAPI.Mempool
-- License: MIT
-- Stability: experimental
--
-- The requests and responses of the Service API's view of the mempool of a
-- chain, under @\/chainweb\/0.0\/\<version\>\/chain\/\<chain\>\/pact\/api\/v1\/mempool\/@.
-- Each chain has a mempool of its own; these describe the mempool of the chain
-- in the path, on this node.
--
-- * @POST .../mempool/member@: a 'MempoolMemberRequest', answered with a
--   'MempoolMemberResponse'. For each request key, whether the mempool holds
--   the transaction, has put it on its badlist, or neither.
--
-- * @GET .../mempool/status@, answered with a 'MempoolStatus': how many
--   transactions the mempool holds, and how many it can hold.
--
module Chainweb.Pact.RestAPI.Mempool
( -- * @\/mempool\/member@
  MempoolMemberRequest(..)
, MempoolMembership(..)
, mempoolMembershipText
, MempoolMemberResponse(..)

  -- * @\/mempool\/status@
, MempoolStatus(..)
) where

import Control.DeepSeq (NFData)

import Data.Aeson
import qualified Data.HashMap.Strict as HM
import Data.List.NonEmpty (NonEmpty)
import Data.Text (Text)

import GHC.Generics (Generic)

import qualified Pact.JSON.Encode as J

import Pact.Core.Command.Types (RequestKey, requestKeyToB64Text)

-- -------------------------------------------------------------------------- --
-- @/mempool/member@

-- | The request of @\/mempool\/member@: @{"requestKeys": [\<request key\>, ...]}@,
-- at least one key. Its JSON is that of a @\/poll@ request, and it is decoded
-- the same way: a request key that is not an unpadded base64url encoding of 32
-- bytes is refused.
--
newtype MempoolMemberRequest = MempoolMemberRequest (NonEmpty RequestKey)
    deriving (Show, Eq, Generic)

instance FromJSON MempoolMemberRequest where
    parseJSON = withObject "MempoolMemberRequest" $ \o ->
        MempoolMemberRequest <$> o .: "requestKeys"

instance J.Encode MempoolMemberRequest where
    build (MempoolMemberRequest rks) = J.object [ "requestKeys" J..= J.Array rks ]

-- | What the mempool knows of a transaction.
--
data MempoolMembership
    = MempoolPending
        -- ^ @"pending"@: the mempool holds the transaction, for a block. It
        -- drops it when the node has validated a block that includes it, and
        -- when it cleans up after the transaction's time to live has run out.
    | MempoolBadlisted
        -- ^ @"badlisted"@: the mempool dropped the transaction because it
        -- failed while this node built a block (its gas could not be bought,
        -- for instance), and refuses it while it remembers that (at most two
        -- days). Only a node that builds blocks puts transactions on its
        -- badlist.
    | MempoolUnknown
        -- ^ @"unknown"@: neither. The node never received the transaction,
        -- or it is in a block (@\/poll@ finds it), or its time to live ran
        -- out (@\/poll@ says so for a while), or the mempool had no room for
        -- it.
    deriving (Show, Eq, Ord, Enum, Bounded, Generic)

instance NFData MempoolMembership

mempoolMembershipText :: MempoolMembership -> Text
mempoolMembershipText = \case
    MempoolPending -> "pending"
    MempoolBadlisted -> "badlisted"
    MempoolUnknown -> "unknown"

instance J.Encode MempoolMembership where
    build = J.build . mempoolMembershipText

instance FromJSON MempoolMembership where
    parseJSON = withText "MempoolMembership" $ \case
        "pending" -> return MempoolPending
        "badlisted" -> return MempoolBadlisted
        "unknown" -> return MempoolUnknown
        t -> fail $ "unknown mempool membership: " <> show t

-- | The response of @\/mempool\/member@: an object with one property per
-- request key of the request, named by the key, whose value is its
-- 'MempoolMembership':
--
-- > {"<request key>": "pending" | "badlisted" | "unknown", ...}
--
-- The node writes the keys in the order of the request, each once. Decoding
-- does not keep that order (a client should not rely on the order of the
-- properties of a JSON object).
--
newtype MempoolMemberResponse = MempoolMemberResponse [(RequestKey, MempoolMembership)]
    deriving (Show, Eq, Generic)

instance J.Encode MempoolMemberResponse where
    build (MempoolMemberResponse rs) = J.object
        [ requestKeyToB64Text rk J..= m | (rk, m) <- rs ]

instance FromJSON MempoolMemberResponse where
    parseJSON v = MempoolMemberResponse . HM.toList <$> parseJSON v

-- -------------------------------------------------------------------------- --
-- @/mempool/status@

-- | The response of @\/mempool\/status@:
--
-- > {"pending": <number of transactions>, "capacity": <number of transactions>}
--
data MempoolStatus = MempoolStatus
    { _mempoolStatusPending :: !Int
        -- ^ The number of transactions that the mempool holds: those that
        -- @\/mempool\/member@ calls 'MempoolPending'.
    , _mempoolStatusCapacity :: !Int
        -- ^ The most transactions it holds.
    }
    deriving (Show, Eq, Generic)

instance J.Encode MempoolStatus where
    build s = J.object
        [ "pending" J..= J.Aeson (_mempoolStatusPending s)
        , "capacity" J..= J.Aeson (_mempoolStatusCapacity s)
        ]

instance FromJSON MempoolStatus where
    parseJSON = withObject "MempoolStatus" $ \o -> MempoolStatus
        <$> o .: "pending"
        <*> o .: "capacity"
