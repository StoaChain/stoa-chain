{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}

-- |
-- Module: Chainweb.Chainweb.Configuration
-- Copyright: Copyright © 2021 Kadena LLC.
-- License: MIT
-- Maintainer: Lars Kuhtz <lars@kadena.io>
-- Stability: experimental
--
module Chainweb.Chainweb.Configuration
(
-- * Throttling Configuration
  ThrottlingConfig(..)
, throttlingRate
, throttlingPeerRate
, throttlingMempoolRate
, defaultThrottlingConfig

-- * Cut Configuration
, ChainDatabaseGcConfig(..)
, chainDatabaseGcToText
, chainDatabaseGcFromText

, CutConfig(..)
, cutPruneChainDatabase
, cutFetchTimeout
, cutInitialBlockHeightLimit
, cutFastForwardBlockHeightLimit
, defaultCutConfig
, pCutConfig

-- * Service API Configuration
, ServiceApiConfig(..)
, serviceApiConfigPort
, serviceApiConfigInterface
, defaultServiceApiConfig
, pServiceApiConfig

-- * Backup configuration
, BackupApiConfig(..)
, configBackupApi
, BackupConfig(..)
, defaultBackupConfig

-- * Chainweb Configuration
, ChainwebConfiguration(..)
, configChainwebVersion
, configCuts
, configMining
, configHeaderStream
, configReintroTxs
, configP2p
, configBlockGasLimit
, configMinGasPrice
, configThrottling
, configReorgLimit
, configFullHistoricPactState
, configBackup
, configServiceApi
, configOnlySyncPact
, configSyncPactChains
, configEnableLocalTimeout
, configReadLane
, defaultChainwebConfiguration
, pChainwebConfiguration
, validateChainwebConfiguration

) where

import Configuration.Utils hiding (Error, Lens', disabled)

import Control.Lens hiding ((.=), (<.>))
import Control.Monad
import Control.Monad.Catch (MonadThrow, throwM)
import Control.Monad.Except
import Control.Monad.Writer

import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Types as Aeson
import qualified Data.ByteString.Lazy.Char8 as BL8
import Data.Decimal (DecimalRaw(..))
import Data.Foldable
import qualified Data.HashMap.Strict as HM
import qualified Data.HashSet as HS
import Data.Maybe
import Data.Scientific (Scientific, isInteger, scientific)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T

import GHC.Generics hiding (from)

import Network.Wai.Handler.Warp hiding (Port)

import Numeric.Natural (Natural)

import qualified Pact.JSON.Encode as J

import Prelude hiding (log)

import System.Directory

-- internal modules

import Chainweb.BlockHeight
import Chainweb.Difficulty
import Chainweb.HostAddress
import qualified Chainweb.Mempool.Mempool as Mempool
import Chainweb.Mempool.P2pConfig
import Chainweb.Miner.Config
import Chainweb.Pact.Gas (ParsedDecimal(..), ParsedInteger(..))
import Chainweb.Pact.Service.ReadLane.Config
import Chainweb.Pact.Types (defaultReorgLimit, defaultModuleCacheLimit, defaultPreInsertCheckTimeout)
import Chainweb.Pact.Types (RewindLimit(..))
import Chainweb.Payload.RestAPI (PayloadBatchLimit(..), defaultServicePayloadBatchLimit)
import Chainweb.Utils
import Chainweb.Version
import Chainweb.Version.Registry
import Chainweb.Version.Stoa
import Chainweb.Time

import P2P.Node.Configuration
import Chainweb.Pact.Backend.DbCache (DbCacheLimitBytes)

-- -------------------------------------------------------------------------- --
-- Throttling Configuration

data ThrottlingConfig = ThrottlingConfig
    { _throttlingRate :: !Double
    , _throttlingPeerRate :: !Double
        -- ^ This should throttle aggressively. This endpoint does an expensive
        -- check of the client. And we want to keep bad actors out of the
        -- system. There should be no need for a client to call this endpoint on
        -- the same node more often than at most few times peer minute.
    , _throttlingMempoolRate :: !Double
    }
    deriving stock (Eq, Show)

makeLenses ''ThrottlingConfig

defaultThrottlingConfig :: ThrottlingConfig
defaultThrottlingConfig = ThrottlingConfig
    { _throttlingRate = 50 -- per second, in a 100 burst
    , _throttlingPeerRate = 11 -- per second, 1 for each p2p network
    , _throttlingMempoolRate = 20 -- one every seconds per mempool.
    }

instance ToJSON ThrottlingConfig where
    toJSON o = object
        [ "global" .= _throttlingRate o
        , "putPeer" .= _throttlingPeerRate o
        , "mempool" .= _throttlingMempoolRate o
        ]

instance FromJSON (ThrottlingConfig -> ThrottlingConfig) where
    parseJSON = withObject "ThrottlingConfig" $ \o -> id
        <$< throttlingRate ..: "global" % o
        <*< throttlingPeerRate ..: "putPeer" % o
        <*< throttlingMempoolRate ..: "mempool" % o

-- -------------------------------------------------------------------------- --
-- Cut Configuration

data ChainDatabaseGcConfig
    = GcNone
    | GcHeaders
    | GcHeadersChecked
    | GcFull
    deriving (Show, Eq, Ord, Enum, Bounded, Generic)

chainDatabaseGcToText :: ChainDatabaseGcConfig -> T.Text
chainDatabaseGcToText GcNone = "none"
chainDatabaseGcToText GcHeaders = "headers"
chainDatabaseGcToText GcHeadersChecked = "headers-checked"
chainDatabaseGcToText GcFull = "full"

chainDatabaseGcFromText :: MonadThrow m => T.Text -> m ChainDatabaseGcConfig
chainDatabaseGcFromText t = case T.toCaseFold t of
    "none" -> return GcNone
    "headers" -> return GcHeaders
    "headers-checked" -> return GcHeadersChecked
    "full" -> return GcFull
    x -> throwM $ TextFormatException $ "unknown value for database pruning configuration: " <> sshow x

instance HasTextRepresentation ChainDatabaseGcConfig where
    toText = chainDatabaseGcToText
    fromText = chainDatabaseGcFromText
    {-# INLINE toText #-}
    {-# INLINE fromText #-}

instance ToJSON ChainDatabaseGcConfig where
    toJSON = toJSON . chainDatabaseGcToText
    {-# INLINE toJSON #-}

instance FromJSON ChainDatabaseGcConfig where
    parseJSON v = parseJsonFromText "ChainDatabaseGcConfig" v <|> legacy v
      where
        legacy = withBool "ChainDatabaseGcConfig" $ \case
            True -> return GcHeaders
            False -> return GcNone
    {-# INLINE parseJSON #-}

data CutConfig = CutConfig
    { _cutPruneChainDatabase :: !ChainDatabaseGcConfig
    , _cutFetchTimeout :: !Int
    , _cutInitialBlockHeightLimit :: !(Maybe BlockHeight)
    , _cutFastForwardBlockHeightLimit :: !(Maybe BlockHeight)
    } deriving (Eq, Show)

makeLenses ''CutConfig

instance ToJSON CutConfig where
    toJSON o = object
        [ "pruneChainDatabase" .= _cutPruneChainDatabase o
        , "fetchTimeout" .= _cutFetchTimeout o
        , "initialBlockHeightLimit" .= _cutInitialBlockHeightLimit o
        , "fastForwardBlockHeightLimit" .= _cutFastForwardBlockHeightLimit o
        ]

instance FromJSON (CutConfig -> CutConfig) where
    parseJSON = withObject "CutConfig" $ \o -> id
        <$< cutPruneChainDatabase ..: "pruneChainDatabase" % o
        <*< cutFetchTimeout ..: "fetchTimeout" % o
        <*< cutInitialBlockHeightLimit ..: "initialBlockHeightLimit" % o
        <*< cutFastForwardBlockHeightLimit ..: "fastForwardBlockHeightLimit" % o

defaultCutConfig :: CutConfig
defaultCutConfig = CutConfig
    { _cutPruneChainDatabase = GcNone
    , _cutFetchTimeout = 3_000_000
    , _cutInitialBlockHeightLimit = Nothing
    , _cutFastForwardBlockHeightLimit = Nothing
    }

pCutConfig :: MParser CutConfig
pCutConfig = id
    <$< cutPruneChainDatabase .:: textOption
        % long "prune-chain-database"
        <> help
            ( "How to prune the chain database on startup."
            <> " This can take several hours."
            )
        <> metavar "none|headers|headers-checked|full"
    <*< cutFetchTimeout .:: option auto
        % long "cut-fetch-timeout"
        <> help "The timeout for processing new cuts in microseconds"
    <*< cutInitialBlockHeightLimit .:: fmap (Just . BlockHeight) . option auto
        % long "initial-block-height-limit"
        <> help "Reset initial cut to this block height."
        <> metavar "INT"
    <*< cutFastForwardBlockHeightLimit .:: fmap (Just . BlockHeight) . option auto
        % long "fast-forward-block-height-limit"
        <> help "When --only-sync-pact is given fast forward to this height. Ignored otherwise."
        <> metavar "INT"

-- -------------------------------------------------------------------------- --
-- Service API Configuration

data ServiceApiConfig = ServiceApiConfig
    { _serviceApiConfigPort :: !Port
        -- ^ The public host address for service APIs.
        -- A port number of 0 means that a free port is assigned by the system.
        --
        -- The default is 1917

    , _serviceApiConfigInterface :: !HostPreference
        -- ^ The network interface that the service APIs are bound to. Default is to
        -- bind to all available interfaces ('*').
    , _serviceApiConfigValidateSpec :: !Bool
        -- ^ Validate requests and responses against the latest OpenAPI specification.
        -- Disabled by default for performance reasons

    , _serviceApiPayloadBatchLimit :: PayloadBatchLimit
        -- ^ maximum size for payload batches on the service API. Default is
        -- 'Chainweb.Payload.RestAPI.defaultServicePayloadBatchLimit'.

    , _serviceApiReadRateLimit :: !Double
        -- ^ Requests per second that one client address may make to the read
        -- paths of the service API (bursts of up to four times as many); more
        -- are answered with HTTP 429 and @Retry-After@. 0 (the default) means
        -- no limit. Behind a reverse proxy all clients share the proxy's
        -- address, and so one limit.
    }
    deriving (Show, Eq, Generic)

makeLenses ''ServiceApiConfig

defaultServiceApiConfig :: ServiceApiConfig
defaultServiceApiConfig = ServiceApiConfig
    { _serviceApiConfigPort = 1848
    , _serviceApiConfigInterface = "*"
    , _serviceApiConfigValidateSpec = False
    , _serviceApiPayloadBatchLimit = defaultServicePayloadBatchLimit
    , _serviceApiReadRateLimit = 0
    }

instance ToJSON ServiceApiConfig where
    toJSON o = object
        [ "port" .= _serviceApiConfigPort o
        , "interface" .= hostPreferenceToText (_serviceApiConfigInterface o)
        , "validateSpec" .= _serviceApiConfigValidateSpec o
        , "payloadBatchLimit" .= _serviceApiPayloadBatchLimit o
        , "readRateLimit" .= _serviceApiReadRateLimit o
        ]

instance FromJSON (ServiceApiConfig -> ServiceApiConfig) where
    parseJSON = withObject "ServiceApiConfig" $ \o -> id
        <$< serviceApiConfigPort ..: "port" % o
        <*< setProperty serviceApiConfigInterface "interface" (parseJsonFromText "interface") o
        <*< serviceApiConfigValidateSpec ..: "validateSpec" % o
        <*< serviceApiPayloadBatchLimit ..: "payloadBatchLimit" % o
        <*< serviceApiReadRateLimit ..: "readRateLimit" % o

pServiceApiConfig :: MParser ServiceApiConfig
pServiceApiConfig = id
    <$< serviceApiConfigPort .:: pPort service
    <*< serviceApiConfigInterface .:: textOption
        % prefixLong service "interface"
        <> suffixHelp service "interface that the service Rest API binds to (see HostPreference documentation for details)"
    -- serviceApiBackups isn't supported on the command line
    <*< serviceApiPayloadBatchLimit .:: fmap PayloadBatchLimit . option auto
        % prefixLong service "payload-batch-limit"
        <> suffixHelp service "upper limit for the size of payload batches on the service API"
    <*< serviceApiConfigValidateSpec .:: enableDisableFlag
        % prefixLong service "validate-spec"
        <> internal -- hidden option, for expert use
    <*< serviceApiReadRateLimit .:: option auto
        % prefixLong service "read-rate-limit"
        <> suffixHelp service "requests per second one client address may make to the read paths of the service API, more get 429 with Retry-After (0: no limit)"
  where
    service = Just "service"

-- -------------------------------------------------------------------------- --
-- Backup configuration

data BackupApiConfig = BackupApiConfig
    deriving (Show, Eq, Generic)

defaultBackupApiConfig :: BackupApiConfig
defaultBackupApiConfig = BackupApiConfig

data BackupConfig = BackupConfig
    { _configBackupApi :: !(EnableConfig BackupApiConfig)
    , _configBackupDirectory :: !(Maybe FilePath)
    -- ^ Should be a path in the same partition as the database directory to
    --   avoid the slow path of the rocksdb checkpoint mechanism.
    }
    deriving (Show, Eq, Generic)

defaultBackupConfig :: BackupConfig
defaultBackupConfig = BackupConfig
    { _configBackupApi = EnableConfig False defaultBackupApiConfig
    , _configBackupDirectory = Nothing
    }

makeLenses ''BackupApiConfig
makeLenses ''BackupConfig

instance ToJSON BackupApiConfig where
    toJSON _cfg = toJSON $ object [ ]

instance FromJSON (BackupApiConfig -> BackupApiConfig) where
    parseJSON = withObject "BackupApiConfig" $ \_ -> return id

pBackupApiConfig :: MParser BackupApiConfig
pBackupApiConfig = pure id

instance ToJSON BackupConfig where
    toJSON cfg = object
        [ "api" .= _configBackupApi cfg
        , "directory" .= _configBackupDirectory cfg
        ]

instance FromJSON (BackupConfig -> BackupConfig) where
    parseJSON = withObject "BackupConfig" $ \o -> id
        <$< configBackupApi %.: "api" % o
        <*< configBackupDirectory ..: "directory" % o

pBackupConfig :: MParser BackupConfig
pBackupConfig = id
    <$< configBackupApi %:: pEnableConfig "backup-api" pBackupApiConfig
    <*< configBackupDirectory .:: fmap Just % textOption
        % prefixLong backup "directory"
        <> suffixHelp backup "Directory in which backups will be placed when using the backup API endpoint"
  where
    backup = Just "backup"

-- -------------------------------------------------------------------------- --
-- Chainweb Configuration

data ChainwebConfiguration = ChainwebConfiguration
    { _configChainwebVersion :: !ChainwebVersion
    , _configCuts :: !CutConfig
    , _configMining :: !MiningConfig
    , _configHeaderStream :: !Bool
    , _configReintroTxs :: !Bool
    , _configP2p :: !P2pConfiguration
    , _configThrottling :: !ThrottlingConfig
    , _configMempoolP2p :: !(EnableConfig MempoolP2pConfig)
    , _configBlockGasLimit :: !Mempool.GasLimit
    , _configLogGas :: !Bool
    , _configMinGasPrice :: !Mempool.GasPrice
    , _configPactQueueSize :: !Natural
    , _configReorgLimit :: !RewindLimit
    , _configPreInsertCheckTimeout :: !Micros
    , _configAllowReadsInLocal :: !Bool
    , _configFullHistoricPactState :: !Bool
    , _configBackup :: !BackupConfig
    , _configServiceApi :: !ServiceApiConfig
    , _configReadOnlyReplay :: !Bool
        -- ^ do a read-only replay using the cut db params for the block heights
    , _configOnlySyncPact :: !Bool
        -- ^ exit after synchronizing pact dbs to the latest cut
    , _configSyncPactChains :: !(Maybe [ChainId])
        -- ^ the only chains to be synchronized on startup to the latest cut.
        --   if unset, all chains will be synchronized.
    , _configModuleCacheLimit :: !DbCacheLimitBytes
        -- ^ module cache size limit in bytes
    , _configEnableLocalTimeout :: !Bool
    , _configReadLane :: !ReadLaneConfig
        -- ^ the /local read lane: read-only readers that serve /local next to,
        -- not on, the Pact service worker of each chain
    } deriving (Show, Eq, Generic)

makeLenses ''ChainwebConfiguration

instance HasChainwebVersion ChainwebConfiguration where
    _chainwebVersion = _configChainwebVersion
    {-# INLINE _chainwebVersion #-}

validateChainwebConfiguration :: ConfigValidation ChainwebConfiguration []
validateChainwebConfiguration c = do
    validateMinerConfig (_configChainwebVersion c) (_configMining c)
    validateBackupConfig (_configBackup c)
    validateReadLaneConfig (_configReadLane c)
    validateServiceApiConfig (_configServiceApi c)
    unless (c ^. chainwebVersion . versionDefaults . disablePeerValidation) $
        validateP2pConfiguration (_configP2p c)
    validateChainwebVersion (_configChainwebVersion c)

validateChainwebVersion :: ConfigValidation ChainwebVersion []
validateChainwebVersion v = do
    unless (isDevelopment || elem v knownVersions) $
        throwError $ T.unwords
            [ "Specifying version properties is only legal with chainweb-version"
            , "set to recap-development or development, but version is set to"
            , sshow (_versionName v)
            ]
    where
    isDevelopment = _versionCode v `elem` [_versionCode dv | dv <- [stoa]]

validateReadLaneConfig :: ConfigValidation ReadLaneConfig []
validateReadLaneConfig c = do
    unless (_readLaneMaxWait c > 0) $
        throwError "readLane.maxWait (--read-lane-max-wait) must be a positive number of microseconds"
    unless (_readLaneRetryAfter c > 0) $
        throwError "readLane.retryAfter (--read-lane-retry-after) must be a positive number of seconds"
    unless (_readLanePauseEvery c == 0 || _readLanePauseEvery c >= 50_000) $
        throwError "readLane.pauseEvery (--read-lane-pause-every) must be 0 (never) or at least 50000 microseconds"

validateServiceApiConfig :: ConfigValidation ServiceApiConfig []
validateServiceApiConfig c =
    unless (_serviceApiReadRateLimit c >= 0) $
        throwError "serviceApi.readRateLimit (--service-read-rate-limit) must not be negative"

validateBackupConfig :: ConfigValidation BackupConfig []
validateBackupConfig c =
    for_ (_configBackupDirectory c) $ \dir -> do
        liftIO $ createDirectoryIfMissing True dir
        perms <- liftIO (getPermissions dir)
        unless (writable perms) $
            throwError $ "Backup directory " <> T.pack dir <> " is not writable"

defaultChainwebConfiguration :: ChainwebVersion -> ChainwebConfiguration
defaultChainwebConfiguration v = ChainwebConfiguration
    { _configChainwebVersion = v
    , _configCuts = defaultCutConfig
    , _configMining = defaultMining
    , _configHeaderStream = False
    , _configReintroTxs = True
    , _configP2p = defaultP2pConfiguration
    , _configThrottling = defaultThrottlingConfig
    , _configMempoolP2p = defaultEnableConfig defaultMempoolP2pConfig
    , _configBlockGasLimit = 1_600_000
    , _configLogGas = False
    , _configMinGasPrice = 1e-8
    , _configPactQueueSize = 2000
    , _configReorgLimit = defaultReorgLimit
    , _configPreInsertCheckTimeout = defaultPreInsertCheckTimeout
    , _configAllowReadsInLocal = False
    , _configFullHistoricPactState = True
    , _configServiceApi = defaultServiceApiConfig
    , _configOnlySyncPact = False
    , _configReadOnlyReplay = False
    , _configSyncPactChains = Nothing
    , _configBackup = defaultBackupConfig
    , _configModuleCacheLimit = defaultModuleCacheLimit
    , _configEnableLocalTimeout = False
    , _configReadLane = defaultReadLaneConfig
    }

instance ToJSON ChainwebConfiguration where
    toJSON o = object
        [ "chainwebVersion" .= _versionName (_configChainwebVersion o)
        , "cuts" .= _configCuts o
        , "mining" .= _configMining o
        , "headerStream" .= _configHeaderStream o
        , "reintroTxs" .= _configReintroTxs o
        , "p2p" .= _configP2p o
        , "throttling" .= _configThrottling o
        , "mempoolP2p" .= _configMempoolP2p o
        , "gasLimitOfBlock" .= J.toJsonViaEncode (_configBlockGasLimit o)
        , "logGas" .= _configLogGas o
        , "minGasPrice" .= J.toJsonViaEncode (_configMinGasPrice o)
        , "pactQueueSize" .= _configPactQueueSize o
        , "reorgLimit" .= _configReorgLimit o
        , "preInsertCheckTimeout" .= _configPreInsertCheckTimeout o
        , "allowReadsInLocal" .= _configAllowReadsInLocal o
        , "fullHistoricPactState" .= _configFullHistoricPactState o
        , "serviceApi" .= _configServiceApi o
        , "onlySyncPact" .= _configOnlySyncPact o
        , "readOnlyReplay" .= _configReadOnlyReplay o
        , "syncPactChains" .= _configSyncPactChains o
        , "backup" .= _configBackup o
        , "moduleCacheLimit" .= _configModuleCacheLimit o
        , "enableLocalTimeout" .= _configEnableLocalTimeout o
        , "readLane" .= _configReadLane o
        ]

instance FromJSON ChainwebConfiguration where
    parseJSON = fmap ($ defaultChainwebConfiguration Stoa) . parseJSON

instance FromJSON (ChainwebConfiguration -> ChainwebConfiguration) where
    parseJSON = withObject "ChainwebConfiguration" $ \o -> id
        <$< setProperty configChainwebVersion "chainwebVersion"
            (findKnownVersion <=< parseJSON) o
        <*< configCuts %.: "cuts" % o
        <*< configMining %.: "mining" % o
        <*< configHeaderStream ..: "headerStream" % o
        <*< configReintroTxs ..: "reintroTxs" % o
        <*< configP2p %.: "p2p" % o
        <*< configThrottling %.: "throttling" % o
        <*< configMempoolP2p %.: "mempoolP2p" % o
        <*< setProperty configBlockGasLimit "gasLimitOfBlock" parseBlockGasLimit o
        <*< configLogGas ..: "logGas" % o
        <*< setProperty configMinGasPrice "minGasPrice" parseMinGasPrice o
        <*< configPactQueueSize ..: "pactQueueSize" % o
        <*< configReorgLimit ..: "reorgLimit" % o
        <*< configAllowReadsInLocal ..: "allowReadsInLocal" % o
        <*< configPreInsertCheckTimeout ..: "preInsertCheckTimeout" % o
        <*< configFullHistoricPactState ..: "fullHistoricPactState" % o
        <*< configServiceApi %.: "serviceApi" % o
        <*< configOnlySyncPact ..: "onlySyncPact" % o
        <*< configReadOnlyReplay ..: "readOnlyReplay" % o
        <*< configSyncPactChains ..: "syncPactChains" % o
        <*< configBackup %.: "backup" % o
        <*< configModuleCacheLimit ..: "moduleCacheLimit" % o
        <*< configEnableLocalTimeout ..: "enableLocalTimeout" % o
        <*< configReadLane %.: "readLane" % o

pChainwebConfiguration :: MParser ChainwebConfiguration
pChainwebConfiguration = id
    <$< configChainwebVersion %:: parseVersion
    <*< configHeaderStream .:: boolOption_
        % long "header-stream"
        <> help "whether to enable an endpoint for streaming block updates"
    <*< configReintroTxs .:: enableDisableFlag
        % long "tx-reintro"
        <> help "whether to enable transaction reintroduction from losing forks"
    <*< configP2p %:: pP2pConfiguration
    <*< configMempoolP2p %::
        pEnableConfig "mempool-p2p" pMempoolP2pConfig
    <*< configBlockGasLimit .:: option (gasSettingReader parseBlockGasLimit)
        % long "block-gas-limit"
        <> help "the sum of all transaction gas fees in a block must not exceed this number"
    <*< configLogGas .:: boolOption_
        % long "log-gas"
        <> help "log gas consumed by Pact commands"
    <*< configMinGasPrice .:: option (gasSettingReader parseMinGasPrice)
        % long "min-gas-price"
        <> help "the gas price of an individual transaction in a block must not be beneath this number"
    <*< configPactQueueSize .:: jsonOption
        % long "pact-queue-size"
        <> help "max size of pact internal queue"
    <*< configReorgLimit .:: jsonOption
        % long "reorg-limit"
        <> help "Max allowed reorg depth.\
                \ Consult https://github.com/kadena-io/chainweb-node/blob/master/docs/RecoveringFromDeepForks.md for\
                \ more information. "
    <*< configPreInsertCheckTimeout .:: jsonOption
        % long "pre-insert-check-timeout"
        <> help "Max allowed time in microseconds for the transactions validation in the PreInsertCheck command."
    <*< configAllowReadsInLocal .:: boolOption_
        % long "allowReadsInLocal"
        <> help "Enable direct database reads of smart contract tables in local queries."
    <*< configFullHistoricPactState .:: boolOption_
        % long "full-historic-pact-state"
        <> help "Write full historic Pact state; only enable for custodial or archival nodes."
    <*< configCuts %:: pCutConfig
    <*< configServiceApi %:: pServiceApiConfig
    <*< configMining %:: pMiningConfig
    <*< configOnlySyncPact .:: boolOption_
        % long "only-sync-pact"
        <> help "Terminate after synchronizing the pact databases to the latest cut"
    <*< configReadOnlyReplay .:: boolOption_
        % long "read-only-replay"
        <> help "Replay the block history non-destructively"
    <*< configSyncPactChains .:: fmap Just % jsonOption
        % long "sync-pact-chains"
        <> help "The only Pact databases to synchronize. If empty or unset, all chains will be synchronized."
        <> metavar "JSON list of chain ids"
    <*< configBackup %:: pBackupConfig
    <*< configModuleCacheLimit .:: option auto
        % long "module-cache-limit"
        <> help "Maximum size of the per-chain checkpointer module cache in bytes"
        <> metavar "INT"
    <*< configEnableLocalTimeout .:: option auto
        % long "enable-local-timeout"
        <> help "Enable timeout support on /local endpoints"
    <*< configReadLane %:: pReadLaneConfig

-- | The gas settings of the node configuration: the minimum gas price
-- (@minGasPrice@, @--min-gas-price@) and the block gas limit
-- (@gasLimitOfBlock@, @--block-gas-limit@). Both are JSON, in a configuration
-- file and on the command line.
--
-- The node's decoders for them, 'Mempool.GasPrice' and 'Mempool.GasLimit',
-- read a JSON string the way Pact 4 read number strings: only a prefix of the
-- string has to be a number, and that number has no exponent. For a setting
-- that misreads without a word: @"1e-8"@ would be a minimum gas price of 1, and
-- @"1e6"@ a block gas limit of 1, with which the node mines only empty blocks.
-- So a JSON string is checked first:
--
-- * If it is exactly a JSON number that the setting can take (any number for
--   the gas price, an integer for the gas limit), it is read as that number:
--   @"1e-8"@ is 1e-8, @"1e6"@ is 1,000,000.
--
-- * If it is not, but Pact 4 reads a number from its beginning, it is
--   rejected: @"12abc"@ (Pact 4: 12), @"1."@ (Pact 4: 1), and as a gas limit
--   @"1e-3"@ (Pact 4: 1).
--
-- Every other value, and every string on which the two readings agree, is
-- decoded exactly as before, with the same errors.
--
parseGasSetting
    :: FromJSON a
    => String
        -- ^ the setting, for the error message
    -> (String, String)
        -- ^ what it must be, with and without the article, for the error
        -- message, e.g. @("a number", "number")@
    -> String
        -- ^ an example, for the error message
    -> (Scientific -> Bool)
        -- ^ the JSON numbers the setting can take
    -> (Aeson.Value -> Maybe Scientific)
        -- ^ the number that Pact 4 reads from the value, if any
    -> Aeson.Value
    -> Aeson.Parser a
parseGasSetting settingName (aKind, kind) example takes pact4 v = case v of
    Aeson.String s -> case (exactNumber s, pact4 v) of
        (Just n, Just p) | takes n && n == p -> parseJSON v
        (Just n, _) | takes n -> parseJSON (Aeson.Number n)
        (_, Nothing) -> parseJSON v
        (_, Just _) -> fail $ "Failure parsing the " <> settingName <> ": " <> show s
            <> " is not " <> aKind <> " (give a JSON " <> kind <> ", such as "
            <> example <> ", or a JSON string that is exactly one)"
    _ -> parseJSON v
  where
    exactNumber s
        | T.strip s /= s = Nothing
        | otherwise = case Aeson.decodeStrict' (T.encodeUtf8 s) of
            Just (Aeson.Number n) -> Just n
            _ -> Nothing

-- | The minimum gas price; see 'parseGasSetting'.
--
parseMinGasPrice :: Aeson.Value -> Aeson.Parser Mempool.GasPrice
parseMinGasPrice = parseGasSetting "minimum gas price" ("a number", "number") "1e-8"
    (const True)
    (fmap (\(ParsedDecimal (Decimal places m)) -> scientific m (negate (fromIntegral places)))
        . Aeson.parseMaybe (parseJSON @ParsedDecimal))

-- | The block gas limit; see 'parseGasSetting'.
--
parseBlockGasLimit :: Aeson.Value -> Aeson.Parser Mempool.GasLimit
parseBlockGasLimit = parseGasSetting "block gas limit" ("an integer", "integer") "2000000"
    isInteger
    (fmap (\(ParsedInteger i) -> fromInteger i) . Aeson.parseMaybe (parseJSON @ParsedInteger))

-- | The command line option of a gas setting: JSON, like a 'jsonOption', read
-- with 'parseGasSetting'.
--
gasSettingReader :: (Aeson.Value -> Aeson.Parser a) -> ReadM a
gasSettingReader p = eitherReader $ \arg ->
    Aeson.eitherDecode' (BL8.pack arg) >>= Aeson.parseEither p

parseVersion :: MParser ChainwebVersion
parseVersion = constructVersion
    <$> optional
        (option (findKnownVersion =<< textReader)
            % long "chainweb-version"
            <> short 'v'
            <> help "the chainweb version that this node is using"
        )
    <*> optional (textOption @Fork (long "fork-upper-bound" <> help "(development mode only) the latest fork the node will enable"))
    <*> optional (BlockDelay <$> textOption (long "block-delay" <> help "(development mode only) the block delay in seconds per block"))
    <*> switch (long "disable-pow" <> help "(development mode only) disable proof of work check")
    where
    constructVersion cliVersion fub bd disablePow' oldVersion = winningVersion
        & versionBlockDelay .~ fromMaybe (_versionBlockDelay winningVersion) bd
        & versionForks %~ HM.filterWithKey (\fork _ -> fork <= fromMaybe maxBound fub)
        & versionUpgrades .~
            maybe (_versionUpgrades winningVersion) (\fub' ->
                OnChains $ HM.mapWithKey
                    (\cid _ ->
                        let currentUpgrades =  winningVersion ^?! versionUpgrades . atChain cid
                        in case winningVersion ^?! versionForks . at fub' . _Just . atChain cid of
                            ForkNever -> error "Chainweb.Chainweb.Configuration.parseVersion: the fork upper bound never occurs in this version."
                            ForkAtBlockHeight fubHeight -> HM.filterWithKey (\bh _ -> bh <= fubHeight) currentUpgrades
                            ForkAtGenesis -> winningVersion ^?! versionUpgrades . atChain cid
                            ForkAtForkNumber _ -> currentUpgrades -- For now, version upgrades were only allowed at block heights
                    )
                    (HS.toMap (chainIds winningVersion))
            ) fub
        & versionCheats . disablePow .~ disablePow'
        where
        winningVersion = fromMaybe oldVersion cliVersion
