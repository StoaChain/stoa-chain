{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.NumberBounds
-- Copyright: Copyright © 2026 StoaChain
-- License: MIT
--
-- The work of building the numbers of a transaction, from their written form
-- alone, before any of them is built.
--
-- Turning the JSON numbers of a transaction payload, and the digit strings
-- that are read as numbers, into Pact values costs time that grows with the
-- size of the number they describe, not with the size of their text: an
-- exponent of @1e100000000@ describes a hundred million digits. That work is
-- estimated here, in nanoseconds on the reference machine, from the written
-- form (the coefficient and exponent of each number, the lengths of the digit
-- strings, the digit runs of the code), summed over the whole transaction,
-- including the JSON that travels inside a continuation proof and inside the
-- proof strings of verifiers. At the gas calibration of 2.5 µs per gas, it is
-- a gas amount ('numberWorkGas').
--
-- * At every height, a transaction whose number work exceeds the gas of a
--   whole block ('maxNumberWorkGas') is refused before anything is built
--   ('checkAbsurdNumbers'). No transaction of the chain's history comes near it.
-- * A node admits (from @/send@, @/local@ and other nodes) a transaction whose
--   numbers written in exponent notation (@1e-8@) together cost no more than
--   the free allowance ('numberGasAllowance'), at any height
--   ('checkAdmissionNumbers'): exponent notation is cheap to write and can
--   describe any amount of work, plain digits cost their own bytes.
-- * A node admits one request (a @/send@ or @/local/batch@ batch, a mempool
--   insert from another node) whose transactions' number work together is at
--   most 'maxNumberWorkGas' ('checkRequestNumbers').
-- * From the 'Chainweb.Version.StoaAuditFix' fork on, a transaction whose size
--   gas and number gas (the work beyond the free allowance,
--   'chargedNumberGas') exceed its gas limit is refused; see
--   "Chainweb.Pact5.TransactionExec". The number gas is not charged.
--
-- * The size gas of a payload is known from its length before it is parsed
--   ('sizeGasLowerBound'). At every height, a payload whose size gas passes
--   the gas of a whole block is refused before it is parsed
--   ('checkAbsurdPayload'); at admission, and in a block from the fork on, one
--   whose size gas and number gas pass its own gas limit ('checkPayloadGas').
--
-- Admission is node policy and never decides whether a block is valid.
--
module Chainweb.Pact.NumberBounds
( NumberWork(..)
, nsPerGas
, maxNumberWorkGas
, numberGasAllowance
, numberWorkGas
, chargedNumberGas
, payloadNumberWork
, exponentNotationWork
, commandNumberWork
, checkAbsurdNumbers
, checkAdmissionNumbers
, checkRequestNumbers
, payloadRequestWork
, sizeGasLowerBound
, checkAbsurdPayload
, checkPayloadGas
, checkCommandGas
) where

import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Key as AK
import qualified Data.Aeson.KeyMap as AKM
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.Char (isDigit)
import Data.Foldable (toList)
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Ratio ((%))
import Data.Scientific (Scientific, base10Exponent, coefficient, toBoundedInteger)
import Data.Int (Int64)
import Text.Read (readMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T
import Data.Word (Word8)
import GHC.Num (integerLog2)

import Chainweb.Utils (decodeB64UrlNoPaddingText)

-- | The estimated work of building numbers, in nanoseconds on the reference
-- machine.
--
newtype NumberWork = NumberWork { _numberWorkNs :: Integer }
    deriving (Show, Eq, Ord)

instance Semigroup NumberWork where
    NumberWork a <> NumberWork b = NumberWork (a + b)

instance Monoid NumberWork where
    mempty = NumberWork 0

-- | The gas calibration: 2.5 µs of work per gas.
--
nsPerGas :: Integer
nsPerGas = 2500

-- | The most number work a transaction, or one request, may carry: the gas of
-- a whole block (2,000,000 gas, five seconds of work).
--
maxNumberWorkGas :: Integer
maxNumberWorkGas = 2_000_000

-- | The number work a transaction carries free of charge. Every transaction of
-- the chain's history but its single largest module deployment fits in it
-- (the largest needs about 2,340 gas, the 99.9th percentile about 220), and so
-- do integers of a few thousand digits, which cost from 180 to 420 gas each.
--
numberGasAllowance :: Integer
numberGasAllowance = 1_000

-- | The gas the number work is worth, rounded up.
--
numberWorkGas :: NumberWork -> Integer
numberWorkGas (NumberWork ns) = (ns + nsPerGas - 1) `div` nsPerGas

-- | The gas the number work counts toward a gas limit, from the fork on: the work beyond the
-- free allowance.
--
chargedNumberGas :: NumberWork -> Integer
chargedNumberGas w = max 0 (numberWorkGas w - numberGasAllowance)

-- -------------------------------------------------------------------------- --
-- Checks

-- | Refuse a transaction payload whose number work exceeds 'maxNumberWorkGas'.
-- Text that is not JSON passes, for the decoder to report.
--
checkAbsurdNumbers :: ByteString -> Either String ()
checkAbsurdNumbers = maybe (Right ()) absurdWork . payloadNumberWork

absurdWork :: NumberWork -> Either String ()
absurdWork w
    | g > maxNumberWorkGas = Left $ "the numbers of this transaction need " <> show g
        <> " gas to build, beyond the " <> show maxNumberWorkGas <> " gas of a whole block"
    | otherwise = Right ()
  where
    g = numberWorkGas w

-- | The admission check of a transaction payload, at any height: its numbers
-- written in exponent notation cost no more than the free allowance together,
-- and its number work is not absurd ('checkAbsurdNumbers'). The numbers are
-- looked at before the payload is decoded into Pact values.
--
checkAdmissionNumbers :: ByteString -> Either String ()
checkAdmissionNumbers bs =
    -- decoding to a JSON value builds no power of ten; text that is not JSON
    -- is left to the decoder, so that it reports it as before
    case analysePayload bs of
        Nothing -> Right ()
        Just (total, expo) -> freeExponents expo >> absurdWork total
  where
    freeExponents w
        | g > numberGasAllowance = Left $ "the numbers written in exponent notation in this transaction need "
            <> show g <> " gas to build, beyond the " <> show numberGasAllowance
            <> " gas they may take free of charge; write them with plain digits"
        | otherwise = Right ()
      where
        g = numberWorkGas w

-- | The admission check of one request: the number work of its transactions,
-- together, is at most 'maxNumberWorkGas'.
--
checkRequestNumbers :: [NumberWork] -> Either String ()
checkRequestNumbers ws
    | g > maxNumberWorkGas = Left $ "the numbers of the transactions of this request need " <> show g
        <> " gas to build, beyond the " <> show maxNumberWorkGas <> " gas one request may take"
    | otherwise = Right ()
  where
    g = numberWorkGas (mconcat ws)

-- -------------------------------------------------------------------------- --
-- Size gas, before the parse

-- | A lower bound of the size gas of a payload of the given length, its
-- continuation proof not counted, on every initial gas model of stoa: 0.01 gas
-- per byte, plus the size penalty @(s / 512) ^ 7@ of that.
--
sizeGasLowerBound :: Int -> Rational
sizeGasLowerBound raw = s + (s / 512) ^ (7 :: Int)
  where
    s = toInteger (max 0 raw) % 100

-- | What the gas checks before the parse read of a payload: the length of its
-- text less its continuation proof, its gas limit (when it is an integer), and
-- its number work.
--
preParse :: ByteString -> Maybe (Int, Maybe Integer, NumberWork)
preParse bs = do
    v <- Aeson.decodeStrict' bs
    let proofLen = case obj "proof" =<< obj "cont" =<< obj "payload" v of
            Just (Aeson.String p) -> B.length (T.encodeUtf8 p)
            _ -> 0
        work = foldMap (valueWork Nothing . snd) ((bs, v) : [ (raw, pv) | (pv, raw) <- embeddedProofs v ])
    return (B.length bs - proofLen, gasLimitOf =<< obj "gasLimit" =<< obj "meta" v, work)
  where
    obj k = \case
        Aeson.Object o -> AKM.lookup k o
        _ -> Nothing
    gasLimitOf = \case
        Aeson.Number n -> toInteger <$> (toBoundedInteger n :: Maybe Int64)
        Aeson.String s | T.length s <= 20 -> readMaybe (T.unpack s)
        Aeson.Object o | Just x <- AKM.lookup "int" o -> gasLimitOf x
        _ -> Nothing

-- | Refuse, at every height and before anything is parsed, a payload that no
-- block can pay for: number work or size gas beyond the gas of a whole block.
--
checkAbsurdPayload :: ByteString -> Either String ()
checkAbsurdPayload bs = case preParse bs of
    Nothing -> Right ()
    Just (raw, _, work) -> do
        absurdWork work
        let g = ceiling (sizeGasLowerBound raw) :: Integer
        if g > maxNumberWorkGas
            then Left $ "this transaction needs at least " <> show g <> " gas for its size, beyond the "
                <> show maxNumberWorkGas <> " gas of a whole block"
            else Right ()

-- | Refuse, before anything is parsed, a payload whose size gas (a lower bound)
-- and number gas beyond the free allowance exceed its gas limit. Payloads
-- whose gas limit is not an integer pass, for the checks after the parse.
--
checkPayloadGas :: ByteString -> Either String ()
checkPayloadGas bs = case preParse bs of
    Just (raw, Just limit, work)
        -- a negative gas limit is refused by its own check, with its own text
        | limit >= 0, needed > limit -> Left $ "this transaction needs at least " <> show needed
            <> " gas for its size and its numbers, beyond its gas limit of " <> show limit
      where
        needed = ceiling (sizeGasLowerBound raw) + chargedNumberGas work
    _ -> Right ()

-- | 'checkPayloadGas' for an encoded command (@{"hash": …, "sigs": …, "cmd": …}@).
--
checkCommandGas :: ByteString -> Either String ()
checkCommandGas bs = case Aeson.decodeStrict' bs of
    Just (Aeson.Object o) | Just (Aeson.String p) <- AKM.lookup "cmd" o -> checkPayloadGas (T.encodeUtf8 p)
    _ -> Right ()

-- | The work a request takes for one payload: its number work, and its parse,
-- at the parser's dearest measured rate (580 ns per byte, bracket-heavy code).
--
payloadRequestWork :: ByteString -> NumberWork
payloadRequestWork bs = fromMaybe mempty (payloadNumberWork bs) <> NumberWork (580 * toInteger (B.length bs))

-- -------------------------------------------------------------------------- --
-- The work model
--
-- Prices in nanoseconds, measured on the trunk build (aeson 2.2.5, scientific
-- 0.3.8.1, Data.Decimal, the Pact 5 lexer) on the reference machine, rounded
-- up:
--
-- * a power of ten for an exponent of @|e|@ (integers and rationals alike):
--   about 35 ns per digit of the power, up to 3e7 digits;
-- * a coefficient: about 130 ns per digit, and the removal of its trailing
--   zeros, which bounded and negative-exponent reads do: 20 ns per digit plus
--   a quadratic 0.001 ns per digit squared (counted for every number);
-- * an @{"int": "…"}@ string: about 330 ns per character;
-- * an @{"decimal": "…"}@ string, and another string that the decoder reads as
--   a number ('stringWork'): 300 ns per character plus 0.22 ns per character
--   squared;
-- * a number literal in the code: about 120 ns per digit.

numberWork :: Scientific -> NumberWork
numberWork n = coefficientWork (digits (coefficient n)) (toInteger (base10Exponent n))

coefficientWork :: Integer -> Integer -> NumberWork
coefficientWork d e = NumberWork $ 150 * d + (d * d) `div` 1000 + 35 * abs e

-- | The decimal digits of a coefficient, from its bit length (to within one).
digits :: Integer -> Integer
digits c
    | c == 0 = 1
    | otherwise = (toInteger (integerLog2 (abs c)) * 30103) `div` 100000 + 1

decimalStringWork :: Integer -> NumberWork
decimalStringWork l = NumberWork $ 300 * l + (22 * l * l) `div` 100

digitRuns :: Text -> [Integer]
digitRuns = map (toInteger . T.length) . filter (not . T.null) . T.split (not . isDigit)

-- | The work of a string that is read as a number when the payload is decoded:
-- an @{"int"}@ or @{"decimal"}@ string, a gas limit, gas price, time to live
-- or creation time written as a string, a @{"time"}@ string; and the number
-- literals of the code. Other strings are not numbers until the code reads
-- them, and the code pays for that.
--
stringWork :: Maybe Text -> Text -> NumberWork
stringWork key s = case key of
    Just "int" -> NumberWork (330 * len)
    Just "code" -> NumberWork (120 * sum (digitRuns s))
    Just k | k `elem` readAsDecimal -> decimalStringWork len
    _ -> mempty
  where
    len = toInteger (T.length s)
    readAsDecimal = ["decimal", "gasLimit", "gasPrice", "ttl", "creationTime", "time"]

-- | The number work of a transaction payload: every number and digit string of
-- its JSON, its code, and the JSON inside its continuation proof and its
-- verifier proofs. 'Nothing' for text that is not JSON.
--
payloadNumberWork :: ByteString -> Maybe NumberWork
payloadNumberWork = fmap fst . analysePayload

-- | The number work of a payload, all of it and that of its numbers written in
-- exponent notation. All of it is priced from the decoded value, that is from
-- the numbers as they are built; the numbers in exponent notation are found
-- in the text. The JSON inside proofs likewise.
--
analysePayload :: ByteString -> Maybe (NumberWork, NumberWork)
analysePayload bs = do
    v <- Aeson.decodeStrict' bs
    let parts = (bs, v) : [ (raw, pv) | (pv, raw) <- embeddedProofs v ]
    return (foldMap (valueWork Nothing . snd) parts, foldMap (exponentTokensWork . fst) parts)

-- | The number work of an encoded command (@{"hash": …, "sigs": …, "cmd": …}@,
-- as the mempool encodes it): that of its payload ('payloadRequestWork').
-- Anything else counts nothing.
--
commandNumberWork :: ByteString -> NumberWork
commandNumberWork bs = case Aeson.decodeStrict' bs of
    Just (Aeson.Object o)
        | Just (Aeson.String p) <- AKM.lookup "cmd" o
        -> payloadRequestWork (T.encodeUtf8 p)
    _ -> mempty

valueWork :: Maybe Text -> Aeson.Value -> NumberWork
valueWork key = \case
    Aeson.Number n -> numberWork n
    Aeson.String s -> stringWork key s
    Aeson.Array xs -> foldMap (valueWork Nothing) xs
    Aeson.Object o -> foldMap (\(k, x) -> valueWork (Just (AK.toText k)) x) (AKM.toList o)
    _ -> mempty

-- | The JSON a transaction carries inside a string, and the text of it: its
-- continuation proof (base64url) and the proof strings of its verifiers.
--
embeddedProofs :: Aeson.Value -> [(Aeson.Value, ByteString)]
embeddedProofs v = mapMaybe decodeJson (contProof <> verifierProofs)
  where
    obj k = \case
        Aeson.Object o -> AKM.lookup k o
        _ -> Nothing
    contProof = toList $ do
        Aeson.String p <- obj "proof" =<< obj "cont" =<< obj "payload" v
        decodeB64UrlNoPaddingText p
    verifierProofs = case obj "verifiers" v of
        Just (Aeson.Array vs) -> mapMaybe verifierProof (toList vs)
        _ -> []
    verifierProof x = do
        Aeson.String p <- obj "proof" x
        return (T.encodeUtf8 p)
    decodeJson raw = (\j -> (j, raw)) <$> Aeson.decodeStrict' raw

-- -------------------------------------------------------------------------- --
-- Numbers from the text

-- | The number work of the numbers written in exponent notation (@1e3@,
-- @12E5@, @1.5e-7@) in a transaction payload, its continuation proof and its
-- verifier proof strings.
--
exponentNotationWork :: ByteString -> NumberWork
exponentNotationWork bs = maybe (exponentTokensWork bs) snd (analysePayload bs)

-- | The work of the JSON number tokens of a text that are written in exponent
-- notation, outside strings, from the text alone. A token's coefficient is
-- its digits without leading zeros, its exponent the written one less the
-- digits after the point. An exponent of more than 15 digits is taken as more
-- work than any check allows. (This is for admission, which is node policy:
-- what a block is charged is priced from the numbers as they are built.)
--
exponentTokensWork :: ByteString -> NumberWork
exponentTokensWork = go mempty
  where
    go !x bs = case B.uncons bs of
        Nothing -> x
        Just (w, rest)
            | w == 34 -> go x (skipString rest)
            | w == 45 || isD w ->
                let (tok, rest') = B.span isNumChar bs
                in go (x <> tokenWork tok) rest'
            | otherwise -> go x rest
    -- what follows the closing quote of a string
    skipString s = case B.findIndex (\w -> w == 34 || w == 92) s of
        Nothing -> B.empty
        Just i
            | B.index s i == 92 -> skipString (B.drop (i + 2) s)
            | otherwise -> B.drop (i + 1) s
    isNumChar w = isD w || w == 45 || w == 43 || w == 46 || isE w
    isE w = w == 101 || w == 69
    tokenWork tok = case B.findIndex isE tok of
        Nothing -> mempty
        Just i -> tokenNumberWork (B.take i tok) (B.drop (i + 1) tok)

tokenNumberWork :: ByteString -> ByteString -> NumberWork
tokenNumberWork mant ex = coefficientWork d (written - toInteger (B.length frac))
  where
    (ip, fp) = B.break (== 46) (B.filter (/= 45) mant)
    frac = B.filter isD (B.drop 1 fp)
    d = max 1 (toInteger (B.length (B.dropWhile (== 48) (B.filter isD ip <> frac))))
    exDigits = B.filter isD ex
    negative = B.take 1 ex == "-"
    written
        | B.length exDigits > 15 = 10 ^ (30 :: Int)
        | otherwise = (if negative then negate else id) (B.foldl' (\acc w -> acc * 10 + toInteger (w - 48)) 0 exDigits)

isD :: Word8 -> Bool
isD w = w >= 48 && w <= 57
