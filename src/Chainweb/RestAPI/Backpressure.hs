{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module: Chainweb.RestAPI.Backpressure
-- License: MIT
-- Stability: experimental
--
-- Backpressure for the Service API: a saturated node answers HTTP 429 with a
-- @Retry-After@ header, so that it gets louder under load instead of only
-- slower (and clients know when to come back instead of retrying at once).
--
-- * 'readLaneBusyMiddleware' answers a @/local@ that the read lane did not
--   admit ('ReadLaneBusy': every reader busy and the queue full, or the call
--   waited too long) with 429. It sits right around the Service API's servant
--   application, inside the CORS, time and version middlewares, so a 429 gets
--   the same headers as any other response.
--
-- * 'serviceReadThrottle' is an optional per-client-address token bucket on the
--   Service API's read paths ('isServiceReadRequest'), the same mechanism as
--   the P2P API's throttles, but with a @Retry-After@ on its 429. It is off
--   unless a rate is configured: behind a reverse proxy every client has the
--   proxy's address and would share one bucket.
--
-- The body of every such 429 is
--
-- > { "error": "rate limited", "reason": "...", "retryAfterSeconds": 1 }
--
module Chainweb.RestAPI.Backpressure
( -- * Read lane
  readLaneBusyMiddleware

  -- * Per-address throttle of read paths
, ServiceReadThrottle
, mkServiceReadThrottle
, serviceReadThrottleMiddleware
, isServiceReadRequest

  -- * Responses
, tooManyRequestsResponse
, retryAfterHeader
) where

import Control.Exception.Safe

import Data.Aeson
import qualified Data.ByteString.Char8 as B8
import Data.IORef
import Data.Text (Text)
import Data.Word (Word64)

import Network.HTTP.Types
import Network.Wai
import Network.Wai.Middleware.Throttle

import System.Clock (TimeSpec(..))

-- internal modules

import Chainweb.Pact.Service.ReadLane (ReadLaneBusy(..), Rejection(..))
import Chainweb.Time (Seconds(..))

-- -------------------------------------------------------------------------- --
-- Responses

retryAfterHeader :: HeaderName
retryAfterHeader = "Retry-After"

-- | HTTP 429 with @Retry-After@ (in seconds, at least 1) and a JSON body.
--
tooManyRequestsResponse :: ResponseHeaders -> Seconds -> Text -> Response
tooManyRequestsResponse extraHeaders retryAfter reason = responseLBS status429
    ([ (hContentType, "application/json;charset=utf-8")
     , (retryAfterHeader, B8.pack (show secs))
     ] <> extraHeaders)
    (encode $ object
        [ "error" .= ("rate limited" :: Text)
        , "reason" .= reason
        , "retryAfterSeconds" .= secs
        ])
  where
    Seconds s = retryAfter
    secs = max 1 s

-- -------------------------------------------------------------------------- --
-- Read lane

-- | Answer a request whose handler failed with 'ReadLaneBusy' with HTTP 429 and
-- @Retry-After@. Every other request and every other exception passes through
-- unchanged.
--
readLaneBusyMiddleware :: Middleware
readLaneBusyMiddleware app req respond = do
    responded <- newIORef False
    let respond' r = writeIORef responded True >> respond r
    app req respond' `catch` \(e :: ReadLaneBusy) -> readIORef responded >>= \case
        -- a response is already on its way; nothing to replace
        True -> throwIO e
        False -> respond $ tooManyRequestsResponse [] (_readLaneBusyRetryAfter e) (reason e)
  where
    reason e = case _readLaneBusyReason e of
        GateFull -> "local execution queue is full"
        GateTimeout -> "local execution queue wait timed out"

-- -------------------------------------------------------------------------- --
-- Per-address throttle of read paths

newtype ServiceReadThrottle = ServiceReadThrottle (Throttle Address)

-- | A per-client-address token bucket for the Service API's read paths:
-- @rate@ requests per second, bursts of up to @4 * rate@ (as on the P2P API).
-- 'Nothing' if the rate is not positive: the throttle is off.
--
mkServiceReadThrottle :: Double -> IO (Maybe ServiceReadThrottle)
mkServiceReadThrottle rate
    | not (rate > 0) = return Nothing
    | otherwise = Just . ServiceReadThrottle <$> initThrottler
        (defaultThrottleSettings (TimeSpec 30 0))
            { throttleSettingsRate = rate
            , throttleSettingsPeriod = 1_000_000
            , throttleSettingsBurst = 4 * ceiling rate
            , throttleSettingsIsThrottled = isServiceReadRequest
            , throttleSettingsOnThrottled = onThrottled
            }
  where
    -- the argument is the wait in microseconds until the bucket has a token.
    -- This response does not pass through the CORS middleware, hence the
    -- header that it would have added (any origin is allowed).
    onThrottled :: Word64 -> Response
    onThrottled waitMicros = tooManyRequestsResponse
        [("Access-Control-Allow-Origin", "*")]
        (Seconds (ceiling (fromIntegral waitMicros / 1_000_000 :: Double)))
        "per-client rate limit"

serviceReadThrottleMiddleware :: Maybe ServiceReadThrottle -> Middleware
serviceReadThrottleMiddleware Nothing = id
serviceReadThrottleMiddleware (Just (ServiceReadThrottle t)) = throttle t

-- | The Service API's read paths: every request under @/chainweb/0.0/<version>/@
-- except Pact @/send@ (a write; its overflow is the mempool's business) and the
-- mining API (the miner's own traffic). @/info@ and @/health-check@ are not
-- throttled.
--
isServiceReadRequest :: Request -> Bool
isServiceReadRequest req = case pathInfo req of
    ("chainweb" : "0.0" : _ : rest)
        | "mining" `elem` rest -> False
        | "pact" `elem` rest, lastMay rest == Just "send" -> False
        | otherwise -> requestMethod req `elem` [methodGet, methodPost]
    _ -> False
  where
    lastMay = foldl (\_ x -> Just x) Nothing
