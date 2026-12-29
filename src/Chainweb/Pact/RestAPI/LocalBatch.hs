{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.RestAPI.LocalBatch
-- License: MIT
-- Stability: experimental
--
-- @POST .../pact/api/v1/local/batch@: several @/local@ calls in one request.
--
-- The request is the envelope of @/send@, @{"cmds": [...]}@
-- ('Chainweb.Pact.RestAPI.Command.SubmitBatch'). The query parameters of
-- @/local@ (@preflight@, @signatureVerification@, @rewindDepth@, @height@) apply
-- to every command of the batch, and every command reads at the same block: the
-- one that @height@, or else @rewindDepth@, gives when the first command runs.
--
-- The answer is @{"results": [...]}@ ('LocalBatchResult'): one result per
-- command, in the order of the commands, never reordered. Each result is what
-- @/local@ answers for that command. A command that fails is a result, not a
-- failure of the batch: where @/local@ answers HTTP 400 with a text (a command
-- it cannot read or verify, failed metadata, an execution error), the batch
-- carries that text as the result
-- @{"preflightValidationFailures": [text]}@, and the batch still answers 200.
--
-- A batch is answered with 400 only when its envelope is not
-- @{"cmds": [...]}@ with at least one command; with 413 when the gas limits
-- of its commands add up to more than the node allows ('batchGasExceeded'),
-- and then none of its commands runs; and, like @/local@, with 429 when the
-- chain's @/local@ read lane is saturated.
--
module Chainweb.Pact.RestAPI.LocalBatch
( LocalBatchResult(..)
, BatchGasExceeded(..)
, batchGasExceededBody
) where

import Data.Aeson
import qualified Data.ByteString.Lazy as BL

import Numeric.Natural

import qualified Pact.JSON.Encode as J

-- internal modules

import Chainweb.Pact.Types (LocalResult)

-- -------------------------------------------------------------------------- --
-- Results

-- | The answer to @/local/batch@: the result of every command, in the order of
-- the commands.
--
newtype LocalBatchResult = LocalBatchResult { _localBatchResults :: [LocalResult] }
    deriving stock (Show)

instance J.Encode LocalBatchResult where
    build (LocalBatchResult rs) = J.object [ "results" J..= J.Array rs ]
    {-# INLINE build #-}

instance FromJSON LocalBatchResult where
    parseJSON = withObject "LocalBatchResult" $ \o -> LocalBatchResult <$> o .: "results"

-- -------------------------------------------------------------------------- --
-- Gas budget

-- | A batch whose commands declare more gas, in sum, than the node allows one
-- batch.
--
data BatchGasExceeded = BatchGasExceeded
    { _bgeSummedGasLimit :: !Integer
        -- ^ the sum of the gas limits that the commands declare
    , _bgeMaxBatchGasLimit :: !Natural
        -- ^ the most the node allows one batch
    }
    deriving stock (Eq, Show)

-- | The body of the 413 answer:
--
-- > {"error": "batch gas budget exceeded", "summedGasLimit": 48000000, "maxBatchGasLimit": 20000000}
--
batchGasExceededBody :: BatchGasExceeded -> BL.ByteString
batchGasExceededBody (BatchGasExceeded summed cap) = encode $ object
    [ "error" .= ("batch gas budget exceeded" :: String)
    , "summedGasLimit" .= summed
    , "maxBatchGasLimit" .= cap
    ]
