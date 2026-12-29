{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

{-# OPTIONS_GHC -fno-warn-orphans #-}

-- |
-- Module: Chainweb.Test.Orphans.Pact
-- Copyright: Copyright © 2021 Kadena LLC.
-- License: MIT
-- Maintainer: Lars Kuhtz <lars@kadena.io>
-- Stability: experimental
--
-- Orphan Arbitrary instances and generators for Pact 5 types
--
module Chainweb.Test.Orphans.Pact
( arbitraryJsonValue
, arbitraryCommandResultWithEvents
, arbitraryMaybe
, arbitraryPactIdentifier
) where

import qualified Data.Aeson as A
import qualified Data.Aeson.Key as A (fromText)
import qualified Data.ByteString as B
import qualified Data.ByteString.Short as BS
import Data.Decimal (Decimal, DecimalRaw(..))
import qualified Data.Text as T
import qualified Data.Vector as V
import Data.Word

import Pact.Core.Capabilities (PactEvent)
import Pact.Core.Command.Types (CommandResult(..), PactResult(..), RequestKey(..))
import Pact.Core.Errors (PactOnChainError)
import Pact.Core.Gas.Types (Gas(..))
import Pact.Core.Hash (Hash(..), ModuleHash(..))
import Pact.Core.Literal (Literal(..))
import Pact.Core.Names (ModuleName(..), NamespaceName(..))
import Pact.Core.PactValue (PactValue(..))
import Pact.Core.Persistence.Types (TxId(..))

import Test.QuickCheck
import Test.QuickCheck.Instances ()

-- -------------------------------------------------------------------------- --
-- Pact 5 types

-- | Any decimal: any number of decimal places (0 to 255), any mantissa.
--
instance Arbitrary Decimal where
    arbitrary = Decimal <$> arbitrary <*> arbitrary

-- | A 32-byte hash, like every Pact hash.
--
instance Arbitrary Hash where
    arbitrary = Hash . BS.toShort . B.pack <$> vectorOf 32 arbitrary

instance Arbitrary ModuleHash where
    arbitrary = ModuleHash <$> arbitrary

instance Arbitrary RequestKey where
    arbitrary = RequestKey <$> arbitrary

-- | Module names that Pact reads back from their text: identifiers made of
-- letters and digits, with an optional namespace.
--
instance Arbitrary ModuleName where
    arbitrary = ModuleName
        <$> arbitraryPactIdentifier
        <*> arbitraryMaybe (NamespaceName <$> arbitraryPactIdentifier)

-- | A Pact identifier: a letter followed by letters and digits.
--
arbitraryPactIdentifier :: Gen T.Text
arbitraryPactIdentifier = T.pack <$> ((:) <$> elements letters <*> listOf (elements (letters <> digits)))
  where
    letters = ['a'..'z'] <> ['A'..'Z']
    digits = ['0'..'9']

-- -------------------------------------------------------------------------- --
-- JSON and command results

arbitraryJsonValue :: Gen A.Value
arbitraryJsonValue = go (3 :: Int)
  where
    go 0 = oneof
        [ pure A.Null
        , A.String <$> arbitrary
        , A.Number <$> arbitrary
        ]
    go i = oneof
        [ A.object <$> listOf ((,) <$> (A.fromText <$> arbitrary) <*> go (i - 1))
        , A.Array . V.fromList <$> listOf (go (i - 1))
        , pure A.Null
        , A.String <$> arbitrary
        , A.Number <$> arbitrary
        ]

-- | Generates only successful results without continuations.
--
arbitraryCommandResultWithEvents
    :: Gen (PactEvent PactValue)
    -> Gen (CommandResult Hash PactOnChainError)
arbitraryCommandResultWithEvents genEvent = CommandResult
    <$> arbitrary -- _crReqKey
    <*> arbitraryMaybe (TxId <$> arbitrary) -- _crTxId
    <*> (PactResultOk . PLiteral . LString <$> arbitrary) -- _crResult
    <*> (Gas . fromIntegral <$> arbitrary @Word32) -- _crGas
    <*> arbitraryMaybe arbitrary -- _crLogs
    <*> pure Nothing -- _crContinuation
    <*> arbitraryMaybe (resize 5 arbitraryJsonValue) -- _crMetaData
    <*> resize 10 (listOf genEvent) -- _crEvents

arbitraryMaybe :: Gen a -> Gen (Maybe a)
arbitraryMaybe gen = arbitrary >>= mapM (const @_ @() gen)
