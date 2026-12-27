{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE TemplateHaskell #-}

module Ea.Genesis
( -- * Genesis tx data
  Genesis(..)
, ChainIdRange
, pattern ChainIdRange
, mkChainIdRange
, onlyChainId
, chainIdRangeTag

  -- * Testing Genesis Txs
, fastTimedCPM0
, fastTimedCPMN
, instantCPM0
, instantCPMN
, pact5InstantCPM0
, pact5InstantCPMN
, pact53TransitionCPM0
, pact53TransitionCPMN
, quirkedPact5InstantCPM0
, quirkedPact5InstantCPMN

  -- * Stoa Genesis Txs
, stoa0
, stoaN

  -- * Coin Contract genesis
, coinContractV1
, coinContractV2
, coinContractV2Install
, coinContractV3
, coinContractV4
, coinContractV5
, coinContractV6
, fungibleAssetV1
, fungibleAssetV2
, fungibleXChainV1
, gasPayer
) where


import Control.Lens
import Control.Monad

import Data.Text qualified as T
import Data.Word

import Chainweb.Graph
import Chainweb.Test.TestVersions
import Chainweb.Version
import Chainweb.Version.Stoa

-- ---------------------------------------------------------------------- --
-- Genesis Tx Data

-- A range of chain IDs [l,r]
data ChainIdRange
    = UnsafeChainIdRange !Word32 !Word32
    deriving (Eq, Ord)

{-# COMPLETE ChainIdRange #-}
pattern ChainIdRange :: Word32 -> Word32 -> ChainIdRange
pattern ChainIdRange l r <- UnsafeChainIdRange l r

mkChainIdRange :: Word32 -> Word32 -> ChainIdRange
mkChainIdRange l u
  | l <= u = UnsafeChainIdRange l u
  | otherwise = error "mkChainIdRange: chain IDs are not in order"

onlyChainId :: Word32 -> ChainIdRange
onlyChainId = join mkChainIdRange

chainIdRangeTag :: ChainIdRange -> String
chainIdRangeTag (ChainIdRange l u)
    | l == u = show l
    | otherwise = show l <> "to" <> show u

-- | Genesis transaction record
--
data Genesis = Genesis
    { _version :: ChainwebVersion
      -- ^ chainweb version (e.g. Testnet04)
    , _tag :: T.Text
      -- ^ Module name tag
    , _txChainIds :: ChainIdRange
      -- ^ chain id
    , _coinbase :: Maybe FilePath
      -- ^ filepath to coinbase yaml
    , _keysets :: Maybe FilePath
      -- ^ filepath to keyset yaml
    , _allocations :: Maybe FilePath
      -- ^ filepath to allocation yaml
    , _namespaces :: Maybe FilePath
      -- ^ filepath to namespace yaml
    , _coinContract :: [FilePath]
    } deriving (Eq, Ord)

makeLensesFor [("_" <> fn, fn) | fn <- ["txChainIds", "coinbase", "coinContract"]] ''Genesis

-- ---------------------------------------------------------------------- --
--  Coin Contract Essentials

coinContractV1 :: FilePath
coinContractV1 = "pact/coin-contract/v1/load-coin-contract.yaml"

fungibleAssetV1 :: FilePath
fungibleAssetV1 = "pact/coin-contract/v1/load-fungible-asset.yaml"

gasPayer :: FilePath
gasPayer = "pact/gas-payer/load-gas-payer.yaml"

coinContractV2 :: FilePath
coinContractV2 = "pact/coin-contract/v2/load-coin-contract-v2.yaml"

coinContractV2Install :: FilePath
coinContractV2Install = "pact/coin-contract/v2/install-coin-contract-v2.yaml"

coinContractV3 :: FilePath
coinContractV3 = "pact/coin-contract/v3/load-coin-contract-v3.yaml"

coinContractV4 :: FilePath
coinContractV4 = "pact/coin-contract/v4/load-coin-contract-v4.yaml"

coinContractV5 :: FilePath
coinContractV5 = "pact/coin-contract/v5/load-coin-contract-v5.yaml"

coinContractV6 :: FilePath
coinContractV6 = "pact/coin-contract/load-coin-contract.yaml"

installCoinContractV6 :: FilePath
installCoinContractV6 = "pact/coin-contract/install-coin-contract.yaml"

fungibleAssetV2 :: FilePath
fungibleAssetV2 = "pact/coin-contract/v2/load-fungible-asset-v2.yaml"

fungibleXChainV1 :: FilePath
fungibleXChainV1 = "pact/coin-contract/v4/load-fungible-xchain-v1.yaml"

devNs2 :: FilePath
devNs2 = "pact/genesis/ns-v2.yaml"

-- ---------------------------------------------------------------------- --
-- Stoa

stoa0 :: Genesis
stoa0 = Genesis
    { _version = Stoa
    , _tag = "Stoa"
    , _txChainIds = onlyChainId 0
    , _coinbase = Nothing
    , _keysets = Nothing
    , _allocations = Nothing
    , _namespaces = Nothing
    , _coinContract =
        [ "pact/genesis/stoa/stoa-genesis-1.yaml"
        , "pact/genesis/stoa/stoa-genesis-2.yaml"
        , "pact/genesis/stoa/stoa-genesis-3.yaml"
        , "pact/genesis/stoa/stoa-genesis-4-chain0.yaml"
        , "pact/genesis/stoa/stoa-genesis-5.yaml"
        ]
    }

stoaN :: Genesis
stoaN = stoa0
    & txChainIds .~ mkChainIdRange 1 9
    & coinContract .~
        [ "pact/genesis/stoa/stoa-genesis-1.yaml"
        , "pact/genesis/stoa/stoa-genesis-2.yaml"
        , "pact/genesis/stoa/stoa-genesis-3.yaml"
        , "pact/genesis/stoa/stoa-genesis-4-chains1-9.yaml"
        , "pact/genesis/stoa/stoa-genesis-5.yaml"
        ]

-- ---------------------------------------------------------------------- --
-- CPM test versions

instantCPM0 :: Genesis
instantCPM0 = Genesis
    { _version = instantCpmTestVersion petersenChainGraph
    , _tag = "InstantTimedCPM"
    , _txChainIds = onlyChainId 0
    , _coinbase = Just fast0Grants
    , _keysets = Just fastKeysets
    , _allocations = Just fastAllocations
    , _namespaces = Just devNs2
    , _coinContract = [fungibleAssetV1, fungibleXChainV1, fungibleAssetV2, installCoinContractV6, gasPayer]
    }

instantCPMN :: Genesis
instantCPMN = instantCPM0
  & txChainIds .~ mkChainIdRange 1 9
  & coinbase ?~ fastNGrants

pact5InstantCPM0 :: Genesis
pact5InstantCPM0 = Genesis
    { _version = pact5InstantCpmTestVersion petersenChainGraph
    , _tag = "Pact5InstantTimedCPM"
    , _txChainIds = onlyChainId 0
    , _coinbase = Just fast0Grants
    , _keysets = Just fastKeysets
    , _allocations = Just fastAllocations
    , _namespaces = Just devNs2
    , _coinContract = [fungibleAssetV1, fungibleXChainV1, fungibleAssetV2, installCoinContractV6, gasPayer]
    }

pact5InstantCPMN :: Genesis
pact5InstantCPMN = pact5InstantCPM0
  & txChainIds .~ mkChainIdRange 1 9
  & coinbase ?~ fastNGrants

pact53TransitionCPM0 :: Genesis
pact53TransitionCPM0 = Genesis
    { _version = pact53TransitionCpmTestVersion petersenChainGraph
    , _tag = "Pact53TransitionTimedCPM"
    , _txChainIds = onlyChainId 0
    , _coinbase = Just fast0Grants
    , _keysets = Just fastKeysets
    , _allocations = Just fastAllocations
    , _namespaces = Just devNs2
    , _coinContract = [fungibleAssetV1, fungibleXChainV1, fungibleAssetV2, installCoinContractV6, gasPayer]
    }

pact53TransitionCPMN :: Genesis
pact53TransitionCPMN = pact53TransitionCPM0
  & txChainIds .~ mkChainIdRange 1 9
  & coinbase ?~ fastNGrants

quirkedPact5InstantCPM0 :: Genesis
quirkedPact5InstantCPM0 = Genesis
    { _version = quirkedGasPact5InstantCpmTestVersion petersenChainGraph
    , _tag = "QuirkedGasPact5InstantTimedCPM"
    , _txChainIds = onlyChainId 0
    , _coinbase = Just fast0Grants
    , _keysets = Just fastKeysets
    , _allocations = Just fastAllocations
    , _namespaces = Just devNs2
    , _coinContract = [fungibleAssetV1, fungibleXChainV1, fungibleAssetV2, installCoinContractV6, gasPayer]
    }

quirkedPact5InstantCPMN :: Genesis
quirkedPact5InstantCPMN = quirkedPact5InstantCPM0
  & txChainIds .~ mkChainIdRange 1 9
  & coinbase ?~ fastNGrants

fastTimedCPM0 :: Genesis
fastTimedCPM0 = Genesis
    { _version = fastForkingCpmTestVersion petersenChainGraph
    , _tag = "FastTimedCPM"
    , _txChainIds = onlyChainId 0
    , _coinbase = Just fast0Grants
    , _keysets = Just fastKeysets
    , _allocations = Just fastAllocations
    , _namespaces = Just fastNs
    , _coinContract = [fungibleAssetV1, coinContractV1, gasPayer]
    }

fastTimedCPMN :: Genesis
fastTimedCPMN = fastTimedCPM0
    & txChainIds .~ mkChainIdRange 1 9
    & coinbase ?~ fastNGrants

fastNs :: FilePath
fastNs = "pact/genesis/ns-v1.yaml"

fastKeysets :: FilePath
fastKeysets = "pact/genesis/devnet/keysets.yaml"

fast0Grants :: FilePath
fast0Grants = "pact/genesis/devnet/grants0.yaml"

fastNGrants :: FilePath
fastNGrants = "pact/genesis/devnet/grantsN.yaml"

fastAllocations :: FilePath
fastAllocations = "pact/genesis/devnet/allocations.yaml"

