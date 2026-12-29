{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeOperators #-}

-- |
-- Module: Chainweb.Pact.RestAPI
-- Copyright: Copyright © 2018 - 2020 Kadena LLC.
-- License: MIT
-- Maintainer: Emily Pillmore <emily@kadena.io>, Mark Nichols <mark@kadena.io>
-- Stability: experimental
--
-- This module defines the API for the main Pact service
-- and its spv continuation proof endpoints.
--
module Chainweb.Pact.RestAPI
(
-- * Pact V1 Api
  PactApi
, pactApi

-- ** Pact APIs for Individual commands
, PactLocalApi
, pactLocalApi
, PactListenApi
, pactListenApi
, PactSendApi
, pactSendApi
, PactLocalWithQueryApi
, pactLocalWithQueryApi
, PactLocalBatchApi
, pactLocalBatchApi
, PactPollWithQueryApi
, pactPollWithQueryApi
-- * Pact Spv Api
, PactSpvApi
, pactSpvApi

-- * Pact Spv Api Version 2
, PactSpv2Api
, pactSpv2Api

-- * Pact Mempool Api
, PactMempoolApi
, pactMempoolApi
, PactMempoolMemberApi
, pactMempoolMemberApi
, PactMempoolStatusApi
, pactMempoolStatusApi

-- * Pact Service Api
, PactServiceApi
, pactServiceApi

-- * Some Pact Service Api
, somePactServiceApi
, somePactServiceApis
) where


import Data.Text (Text)

import Pact.Core.Command.Server.Servant (PactJson)

import Servant

-- internal modules

import Chainweb.BlockHeight (BlockHeight)
import Chainweb.ChainId
import Chainweb.Pact.RestAPI.Command (Command, SubmitBatch)
import Chainweb.Pact.RestAPI.LocalBatch (LocalBatchResult)
import Chainweb.Pact.RestAPI.Mempool
import Chainweb.Pact.RestAPI.SPV
import Chainweb.Pact.Types
import Chainweb.RestAPI.Utils
import Chainweb.SPV.PayloadProof
import Chainweb.Version
import qualified Pact.Core.Command.Server as Pact5
import qualified Pact.Core.Command.Types as Pact5
import qualified Pact.Core.Errors as Pact5

-- -------------------------------------------------------------------------- --
-- @POST /chainweb/<ApiVersion>/<ChainwebVersion>/chain/<ChainId>/pact/@

-- TODO unify with Pact versioning
type PactApi_
    = "pact"
    :> "api"
    :> "v1"
    :> ( ApiSend
       :<|> PactPollWithQueryApi_
       :<|> ApiListen
       :<|> PactLocalWithQueryApi_
       :<|> PactLocalBatchApi_
       )

type PactApi (v :: ChainwebVersionT) (c :: ChainIdT)
    = 'ChainwebEndpoint v :> ChainEndpoint c :> Reassoc PactApi_

pactApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactApi v c)
pactApi = Proxy

-- -------------------------------------------------------------------------- --
-- Individual Pact V1 Endpoints

type PactV1ApiEndpoint (v :: ChainwebVersionT) (c :: ChainIdT) api
    = 'ChainwebEndpoint v
    :> ChainEndpoint c
    :> "pact"
    :> "api"
    :> "v1"
    :> api

type PactLocalApi v c = PactV1ApiEndpoint v c ApiLocal
type PactSendApi v c = PactV1ApiEndpoint v c ApiSend
type PactListenApi v c = PactV1ApiEndpoint v c ApiListen

-- | The request is decoded exactly as Pact 4 decoded it (see
-- "Chainweb.Pact.RestAPI.Command"); the response encoding of Pact 5's
-- 'Pact5.RequestKeys' is the Pact 4 one.
--
type ApiSend = ("send" :> ReqBody '[PactJson] SubmitBatch :> Post '[PactJson] Pact5.RequestKeys)

-- | @\/local@ without query parameters. Only a client is derived from this;
-- the server serves 'PactLocalWithQueryApi_' on this route.
--
type ApiLocal = ("local" :> ReqBody '[PactJson] (Command Text) :> Post '[PactJson] (Pact5.CommandResult Pact5.Hash Pact5.PactOnChainError))

type ApiListen = ("listen" :> ReqBody '[PactJson] Pact5.ListenRequest :> Post '[PactJson] Pact5.ListenResponse)

pactLocalApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactLocalApi v c)
pactLocalApi = Proxy

pactSendApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactSendApi v c)
pactSendApi = Proxy

pactListenApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactListenApi v c)
pactListenApi = Proxy

-- -------------------------------------------------------------------------- --
-- POST Queries for Pact Local Pre-flight

-- | @?height=@: read at the block of that height (see 'LocalReadAt'); it takes
-- precedence over @?rewindDepth=@.
--
type PactLocalWithQueryApi_
    = "local"
    :> QueryParam "preflight" LocalPreflightSimulation
    :> QueryParam "signatureVerification" LocalSignatureVerification
    :> QueryParam "rewindDepth" RewindDepth
    :> QueryParam "height" BlockHeight
    :> ReqBody '[PactJson] (Command Text)
    :> Post '[PactJson] LocalResult

type PactLocalWithQueryApi v c = PactV1ApiEndpoint v c PactLocalWithQueryApi_

pactLocalWithQueryApi
  :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
  . Proxy (PactLocalWithQueryApi v c)
pactLocalWithQueryApi = Proxy

-- -------------------------------------------------------------------------- --
-- POST Pact Local Batch

-- | @\/local\/batch@: several @\/local@ calls in one request, answered in the
-- order of the commands (see "Chainweb.Pact.RestAPI.LocalBatch"), all read at
-- the same block: the block that @?height=@ or @?rewindDepth=@ gives when the
-- first of them runs.
--
type PactLocalBatchApi_
    = "local"
    :> "batch"
    :> QueryParam "preflight" LocalPreflightSimulation
    :> QueryParam "signatureVerification" LocalSignatureVerification
    :> QueryParam "rewindDepth" RewindDepth
    :> QueryParam "height" BlockHeight
    :> ReqBody '[PactJson] SubmitBatch
    :> Post '[PactJson] LocalBatchResult

type PactLocalBatchApi v c = PactV1ApiEndpoint v c PactLocalBatchApi_

pactLocalBatchApi
  :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
  . Proxy (PactLocalBatchApi v c)
pactLocalBatchApi = Proxy

-- -------------------------------------------------------------------------- --
-- POST Queries for Pact Poll

type PactPollWithQueryApi_
    = "poll"
    :> QueryParam "confirmationDepth" ConfirmationDepth
    :> ReqBody '[PactJson] Pact5.PollRequest
    :> Post '[PactJson] Pact5.PollResponse

type PactPollWithQueryApi v c = PactV1ApiEndpoint v c PactPollWithQueryApi_

pactPollWithQueryApi
  :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
  . Proxy (PactPollWithQueryApi v c)
pactPollWithQueryApi = Proxy

-- -------------------------------------------------------------------------- --
-- POST Pact Spv Transaction Proof

type PactSpvApi_
    = "pact"
    :> "spv"
    :> ReqBody '[PactJson] SpvRequest
    :> Post '[JSON] TransactionOutputProofB64

type PactSpvApi (v :: ChainwebVersionT) (c :: ChainIdT)
    = 'ChainwebEndpoint v :> ChainEndpoint c :> PactSpvApi_

pactSpvApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactSpvApi v c)
pactSpvApi = Proxy

-- -------------------------------------------------------------------------- --
-- POST Query for Pact SPV Proof

--  | The chain endpoint is the target chain of the proof, i.e. the chain where
--  the root of the proof is located.
--
type PactSpv2Api_
    = "pact"
    :> "spv2"
    :> ReqBody '[JSON] Spv2Request
    :> Post '[JSON] SomePayloadProof

type PactSpv2Api (v :: ChainwebVersionT) (c :: ChainIdT)
    = 'ChainwebEndpoint v :> ChainEndpoint c :> PactSpv2Api_

pactSpv2Api
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactSpv2Api v c)
pactSpv2Api = Proxy

-- -------------------------------------------------------------------------- --
-- The mempool of the chain (see "Chainweb.Pact.RestAPI.Mempool")

type PactMempoolApi_
    = "pact"
    :> "api"
    :> "v1"
    :> "mempool"
    :> ( ApiMempoolMember
       :<|> ApiMempoolStatus
       )

-- | @POST .../pact/api/v1/mempool/member@
--
type ApiMempoolMember
    = "member"
    :> ReqBody '[PactJson] MempoolMemberRequest
    :> Post '[PactJson] MempoolMemberResponse

-- | @GET .../pact/api/v1/mempool/status@
--
type ApiMempoolStatus
    = "status"
    :> Get '[PactJson] MempoolStatus

type PactMempoolApi (v :: ChainwebVersionT) (c :: ChainIdT)
    = 'ChainwebEndpoint v :> ChainEndpoint c :> Reassoc PactMempoolApi_

pactMempoolApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactMempoolApi v c)
pactMempoolApi = Proxy

type PactMempoolMemberApi v c = PactV1ApiEndpoint v c ("mempool" :> ApiMempoolMember)

pactMempoolMemberApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactMempoolMemberApi v c)
pactMempoolMemberApi = Proxy

type PactMempoolStatusApi v c = PactV1ApiEndpoint v c ("mempool" :> ApiMempoolStatus)

pactMempoolStatusApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactMempoolStatusApi v c)
pactMempoolStatusApi = Proxy

-- -------------------------------------------------------------------------- --
-- PactService Api

type PactServiceApi v c
    = PactApi v c
    :<|> PactSpvApi v c
    :<|> PactSpv2Api v c
    :<|> PactMempoolApi v c

pactServiceApi
    :: forall (v :: ChainwebVersionT) (c :: ChainIdT)
    . Proxy (PactServiceApi v c)
pactServiceApi = Proxy

-- -------------------------------------------------------------------------- --
-- Some Cut Api

somePactServiceApi :: ChainwebVersion -> ChainId -> SomeApi
somePactServiceApi
    (FromSingChainwebVersion (SChainwebVersion :: Sing v))
    (FromSingChainId (SChainId :: Sing c))
    = SomeApi $ pactServiceApi @v @c

somePactServiceApis :: ChainwebVersion -> [ChainId] -> SomeApi
somePactServiceApis v = mconcat . fmap (somePactServiceApi v)
