{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Utils.JsonNumbers
-- Copyright: Copyright © 2026 StoaChain
-- License: MIT
--
-- Bounds for the JSON numbers that a node reads into fixed-size integer types,
-- or into a 'Natural', from requests and from the replies of other nodes.
--
-- aeson reads such a number by first removing its trailing zeros, one
-- division at a time, and when the read fails it prints the whole number into
-- its error text. Both cost time that grows with the square of the length of
-- the number. Every value these types hold in practice has at most 20 digits,
-- so a number with more than 20 digits, or with a decimal exponent beyond 20,
-- is refused before aeson's own reader sees it, with a text that does not
-- print it. Every other value is read by aeson's own reader, exactly as before.
--
module Chainweb.Utils.JsonNumbers
( maxJsonNumberDigits
, maxJsonNumberExponent
, jsonNumberInBounds
, guardJsonNumber
, guardJsonNumbers
, parseGuardedJSON
) where

import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.Scientific (base10Exponent, coefficient)

-- | The largest number of coefficient digits of a JSON number that is read
-- into a fixed-size integer type or a 'Natural'.
--
maxJsonNumberDigits :: Int
maxJsonNumberDigits = 20

-- | The largest decimal exponent, in absolute value, of a JSON number that is
-- read into a fixed-size integer type or a 'Natural'.
--
maxJsonNumberExponent :: Int
maxJsonNumberExponent = 20

-- | Whether a JSON number is within the bounds. Checking it costs no more than
-- comparing two integers.
--
jsonNumberInBounds :: Value -> Bool
jsonNumberInBounds (Number n) =
    abs (toInteger (base10Exponent n)) <= toInteger maxJsonNumberExponent
    && abs (coefficient n) < 10 ^ maxJsonNumberDigits
jsonNumberInBounds _ = True

-- | Run a reader of a number type only on a value within the bounds. A number
-- beyond them is refused, under the given type name, with a text that does not
-- print it; any other value goes to the reader unchanged.
--
guardJsonNumber :: String -> (Value -> Parser a) -> Value -> Parser a
guardJsonNumber name p v
    | jsonNumberInBounds v = p v
    | otherwise = outOfBounds name
{-# INLINE guardJsonNumber #-}

-- | 'guardJsonNumber' for the elements of a JSON array of numbers, such as a
-- tuple of integers: every element must be within the bounds.
--
guardJsonNumbers :: String -> (Value -> Parser a) -> Value -> Parser a
guardJsonNumbers name p v = case v of
    Array a | not (all jsonNumberInBounds a) -> outOfBounds name
    _ -> guardJsonNumber name p v
{-# INLINE guardJsonNumbers #-}

outOfBounds :: String -> Parser a
outOfBounds name = fail $ "parsing " <> name <> " failed, the number has more than "
    <> show maxJsonNumberDigits <> " digits or a decimal exponent beyond "
    <> show maxJsonNumberExponent

-- | aeson's own reader of a type, behind 'guardJsonNumber'.
--
parseGuardedJSON :: FromJSON a => String -> Value -> Parser a
parseGuardedJSON name = guardJsonNumber name parseJSON
{-# INLINE parseGuardedJSON #-}
