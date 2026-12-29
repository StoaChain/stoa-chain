{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Pact.Gas
-- Copyright: (C) 2016 Stuart Popejoy, (C) 2024 Kadena LLC
-- License: BSD-style (see the file LICENSE)
-- Stability: experimental
--
-- The node's own gas limit and gas price types: the block gas limit of the
-- Pact service and the node configuration (@gasLimitOfBlock@,
-- @--block-gas-limit@), the mempool's per-transaction gas limit and gas price,
-- and the minimum gas price (@minGasPrice@, @--min-gas-price@).
--
-- These are vendored from Pact 4 (@Pact.Parse@ for 'ParsedInteger' and
-- 'ParsedDecimal', @Pact.Types.Gas@ for 'GasLimit' and 'GasPrice') so that
-- Chainweb no longer depends on the @pact@ package for them. Pact 5 has
-- nothing to re-point to: @pact-tng@ defines a @ParsedInteger@ in
-- @Pact.Core.StableEncoding@ but does not export it (it also lacks the numeric
-- instances and decodes strings differently), and it has no @ParsedDecimal@.
--
-- The values are visible outside the node, so every instance reproduces the
-- Pact 4 one:
--
-- * 'Show': derived for 'ParsedInteger' (@ParsedInteger 1600000@, which is
--   part of the @\/send@ error text for a transaction whose gas limit exceeds
--   the block gas limit), the bare number for 'ParsedDecimal', 'GasLimit' and
--   'GasPrice'.
--
-- * 'J.Encode': the bare JSON number (the node configuration's
--   @gasLimitOfBlock@ and @minGasPrice@).
--
-- * 'FromJSON': the same inputs are accepted, with the same values, and are
--   rejected with the same error texts, including Pact 4's number-literal
--   syntax for JSON strings ('parsePactNumber'). The one exception is the
--   error text for a JSON object that is not a Pact integer object
--   (@{"int": ...}@) where a 'ParsedInteger' is expected: Pact 4 rendered the
--   offending value through its own @PactValue@ type, which is not available
--   here. Such an object is still rejected; only the wording of the error
--   differs.
--
-- * The arithmetic is that of 'Integer' and 'Decimal', by newtype deriving.
--
-- Converting to and from the engine's own gas types happens at the engine
-- boundary (the Pact service's block engine and validation), not here.
--
module Chainweb.Pact.Gas
( -- * Numbers as Pact 4 parses them
  ParsedInteger(..)
, ParsedDecimal(..)

  -- * Gas limit and gas price
, GasLimit(..)
, GasPrice(..)
) where

import Control.Applicative ((<|>))
import Control.DeepSeq (NFData)

import Data.Aeson (FromJSON(..), Object, Value(..), (.:))
import Data.Aeson.Types (Parser)
import Data.Char (digitToInt, isDigit, isSpace)
import Data.Coerce (coerce)
import Data.Decimal (Decimal, DecimalRaw(..))
import Data.Scientific (Scientific)
import Data.Text (Text)
import qualified Data.Text as T

import GHC.Generics (Generic)

import Text.Read (readMaybe)

import qualified Pact.JSON.Encode as J

-- -------------------------------------------------------------------------- --
-- ParsedInteger

-- | An integer read from JSON the way Pact 4 reads @readInteger@ data and
-- public meta fields: a JSON number (rounded), a string in Pact's number
-- literal syntax, or a Pact integer object @{"int": ...}@.
--
newtype ParsedInteger = ParsedInteger Integer
    deriving stock (Show, Generic)
    deriving newtype (Eq, Ord, Num, Real, Enum, NFData)

-- | 'Integer''s methods, exactly what newtype deriving produces. Written out
-- only because the derived 'toInteger' (at @Integer -> Integer@) trips
-- @-Widentities@.
--
instance Integral ParsedInteger where
    quot = coerce (quot @Integer)
    rem = coerce (rem @Integer)
    div = coerce (div @Integer)
    mod = coerce (mod @Integer)
    quotRem = coerce (quotRem @Integer)
    divMod = coerce (divMod @Integer)
    toInteger = coerce
    {-# INLINE quot #-}
    {-# INLINE rem #-}
    {-# INLINE div #-}
    {-# INLINE mod #-}
    {-# INLINE quotRem #-}
    {-# INLINE divMod #-}
    {-# INLINE toInteger #-}

instance J.Encode ParsedInteger where
    build (ParsedInteger i) = J.build $ J.Aeson i
    {-# INLINE build #-}

instance FromJSON ParsedInteger where
    parseJSON (String s) =
        ParsedInteger <$> case parsePactNumber s of
            Just (PactInteger i) -> return i
            _ -> fail $ "Failure parsing integer string: " ++ show s
    parseJSON (Number n) = return $ ParsedInteger (round n)
    parseJSON v@(Object o) =
        (ParsedInteger <$> pactIntegerObject o)
        <|> fail ("Failure parsing integer PactValue object: " ++ show v)
    parseJSON v = fail $ "Failure parsing integer: " ++ show v

-- | Pact 4's integer object decoder (@integerCodec@): the @"int"@ field (any
-- other field is ignored) as a JSON number, rounded, or as a string that
-- 'read's as an 'Integer'.
--
-- An object is a Pact 4 integer exactly when this decoder accepts it: Pact 4
-- tries it first, and the alternatives it tries after it can only produce
-- other kinds of value.
--
pactIntegerObject :: Object -> Parser Integer
pactIntegerObject o = do
    s <- o .: "int"
    case s of
        Number n -> return (round n)
        String n -> case readMaybe (T.unpack n) of
            Just i -> return i
            Nothing -> fail $ "Invalid integer value: " ++ show s
        _ -> fail $ "Invalid integer value: " ++ show s

-- -------------------------------------------------------------------------- --
-- ParsedDecimal

-- | A decimal read from JSON the way Pact 4 reads @readDecimal@ data and the
-- gas price: a JSON number, or a string in Pact's number literal syntax.
--
newtype ParsedDecimal = ParsedDecimal Decimal
    deriving stock (Generic)
    deriving newtype (Eq, Ord, Num, Real, Fractional, RealFrac, NFData)

instance Show ParsedDecimal where
    show (ParsedDecimal d) = show d

instance J.Encode ParsedDecimal where
    build (ParsedDecimal d) = J.build $ J.Aeson @Scientific $ fromRational $ toRational d
    {-# INLINE build #-}

instance FromJSON ParsedDecimal where
    parseJSON (String s) =
        ParsedDecimal <$> case parsePactNumber s of
            Just (PactDecimal d) -> return d
            Just (PactInteger i) -> return (fromIntegral i)
            _ -> fail $ "Failure parsing decimal string: " ++ show s
    parseJSON (Number n) = return $ ParsedDecimal (fromRational $ toRational n)
    parseJSON v = fail $ "Failure parsing decimal: " ++ show v

-- -------------------------------------------------------------------------- --
-- Pact 4's number literal syntax

-- | The two literals Pact 4's number parser produces.
--
data PactNumber
    = PactInteger !Integer
    | PactDecimal !Decimal

-- | What Pact 4 makes of a JSON string where it expects a number:
-- @pactAttoParseOnly (unPactParser number)@, i.e. @Pact.Parse.number@ on the
-- Attoparsec backend.
--
-- That is an optional @-@, one or more ASCII digits, and optionally a @.@
-- followed by one or more ASCII digits. As in Pact 4:
--
-- * Only a prefix of the string has to be a number; whatever follows it is
--   ignored, while leading white space is not allowed.
--
-- * The @.@ is a Pact token, so white space and @;@ line comments after it are
--   skipped before the fractional digits.
--
-- * Without fractional digits after the @.@ the number is the integer before
--   it.
--
-- * More than 255 fractional digits is not a number.
--
parsePactNumber :: Text -> Maybe PactNumber
parsePactNumber s0
    | T.null intDigits = Nothing
    | otherwise = case fraction rest of
        Nothing -> Just $! PactInteger (sign (digitsToInteger 0 intDigits))
        Just fracDigits
            | precision > 255 -> Nothing
            | otherwise -> Just $! PactDecimal $ Decimal
                (fromIntegral precision)
                (sign (digitsToInteger (digitsToInteger 0 intDigits) fracDigits))
          where
            precision = T.length fracDigits
  where
    (sign, unsigned) = case T.uncons s0 of
        Just ('-', r) -> (negate, r)
        _ -> (id, s0)

    (intDigits, rest) = T.span isDigit unsigned

    fraction :: Text -> Maybe Text
    fraction t = case T.uncons t of
        Just ('.', r)
            | ds <- T.takeWhile isDigit (skipPactWhiteSpace r)
            , not (T.null ds) -> Just ds
        _ -> Nothing

    digitsToInteger :: Integer -> Text -> Integer
    digitsToInteger = T.foldl' (\x d -> 10 * x + toInteger (digitToInt d))

-- | Pact 4's token white space: any 'isSpace' character, and @;@ line
-- comments up to (not including) the end of the line.
--
skipPactWhiteSpace :: Text -> Text
skipPactWhiteSpace t = case T.uncons t of
    Just (c, r)
        | isSpace c -> skipPactWhiteSpace r
        | c == ';' -> skipPactWhiteSpace (T.dropWhile (/= '\n') r)
    _ -> t

-- -------------------------------------------------------------------------- --
-- GasLimit

-- | A gas limit: the block gas limit of the Pact service, the mempool's
-- per-transaction gas limit, and the node configuration's @gasLimitOfBlock@.
--
newtype GasLimit = GasLimit ParsedInteger
    deriving stock (Generic)
    deriving newtype (Eq, Ord, Num, Real, Integral, Enum, NFData, J.Encode)

instance Show GasLimit where
    show (GasLimit (ParsedInteger i)) = show i

instance FromJSON GasLimit where
    parseJSON = fmap GasLimit . parseGT0

-- -------------------------------------------------------------------------- --
-- GasPrice

-- | A gas price: the mempool's per-transaction gas price and the node
-- configuration's @minGasPrice@.
--
newtype GasPrice = GasPrice ParsedDecimal
    deriving stock (Generic)
    deriving newtype (Eq, Ord, Num, Real, Fractional, RealFrac, NFData, J.Encode)

instance Show GasPrice where
    show (GasPrice (ParsedDecimal d)) = show d

instance FromJSON GasPrice where
    parseJSON = fmap GasPrice . parseGT0

-- -------------------------------------------------------------------------- --
-- Utils

parseGT0 :: (FromJSON a, Num a, Ord a) => Value -> Parser a
parseGT0 v = parseJSON v >>= \a ->
    if a >= 0 then return a else
        fail "value must be greater than 0"
{-# INLINABLE parseGT0 #-}
