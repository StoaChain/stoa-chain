{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Pact4Reference.Gas
-- License: MIT
-- Stability: experimental
--
-- The node's gas types against Pact 4.
--
-- "Chainweb.Pact.Gas" vendors Pact 4's 'W.ParsedInteger', 'W.ParsedDecimal',
-- 'W.GasLimit' and 'W.GasPrice'. They are visible outside the node: the node
-- configuration (@gasLimitOfBlock@, @minGasPrice@ and their command line
-- flags) is decoded with them, and their renderings reach @\/send@ error
-- texts. This test replays the Pact 4 reference file
-- @test/golden/pact4-reference/gas.jsonl@ (format: see
-- "Chainweb.Test.Pact4Reference.Render") against them: decoding, encoding,
-- 'Show' and arithmetic must give exactly the outcomes Pact 4 gave.
--
-- One difference is documented and allowed: a JSON object that is not a
-- Pact integer object, where a 'W.ParsedInteger' or a 'W.GasLimit' is
-- expected. Both reject it, but Pact 4 rendered the object as its own
-- @PactValue@ in the error text, so only the rejection is compared.
--
module Chainweb.Test.Pact4Reference.Gas
( tests
) where

import Control.Monad

import Data.Aeson ((.=))
import qualified Data.Aeson as A
import qualified Data.Aeson.KeyMap as AKM
import qualified Data.Aeson.Types as A
import Data.Decimal (Decimal, DecimalRaw(..))
import qualified Data.Map.Strict as M
import Data.Text (Text)
import qualified Data.Text as T
import Data.Word (Word8)

import Test.Tasty
import Test.Tasty.HUnit

import qualified Chainweb.Pact.Gas as W

import Chainweb.Test.Pact4Reference.Render

-- -------------------------------------------------------------------------- --

referenceFile :: FilePath
referenceFile = "test/golden/pact4-reference/gas.jsonl"

tests :: TestTree
tests = withResource (readReferenceFile referenceFile) (\_ -> return ()) $ \ref ->
    testGroup "Pact 4 reference: gas types"
        [ testCase "the reference file is complete" $ ref >>= checkHeader
        , testCase "decoding" $ ref >>= checkKind "dec" decOut decMatches
        , testCase "encoding and rendering of integers" $ ref >>= checkKind "int" intOut exactly
        , testCase "encoding and rendering of decimals" $ ref >>= checkKind "decimal" decimalOut exactly
        , testCase "integer arithmetic" $ ref >>= checkKind "iarith" iarithOut exactly
        , testCase "decimal arithmetic" $ ref >>= checkKind "darith" darithOut exactly
        ]

-- -------------------------------------------------------------------------- --
-- The vendored side

rawWI :: W.ParsedInteger -> Integer
rawWI (W.ParsedInteger i) = i

rawWD :: W.ParsedDecimal -> Decimal
rawWD (W.ParsedDecimal d) = d

rawWGL :: W.GasLimit -> Integer
rawWGL (W.GasLimit p) = rawWI p

rawWGP :: W.GasPrice -> Decimal
rawWGP (W.GasPrice p) = rawWD p

mkWGL :: Integer -> W.GasLimit
mkWGL = W.GasLimit . W.ParsedInteger

mkWGP :: Decimal -> W.GasPrice
mkWGP = W.GasPrice . W.ParsedDecimal

decOut :: Record -> Either String A.Value
decOut r = do
    bs <- recordBytes r
    return $ A.object
        [ "PI" .= decodeOutcome @W.ParsedInteger (show . rawWI) bs
        , "PD" .= decodeOutcome @W.ParsedDecimal (decimalRaw . rawWD) bs
        , "GL" .= decodeOutcome @W.GasLimit (show . rawWGL) bs
        , "GP" .= decodeOutcome @W.GasPrice (decimalRaw . rawWGP) bs
        ]

intOut :: Record -> Either String A.Value
intOut r = integerEncShow W.ParsedInteger mkWGL <$> integerInput (recordInput r)

decimalOut :: Record -> Either String A.Value
decimalOut r = decimalEncShow W.ParsedDecimal mkWGP <$> decimalInput (recordInput r)

iarithOut :: Record -> Either String A.Value
iarithOut r = do
    (a, b) <- A.parseEither (A.parseJSON @(A.Value, A.Value)) (recordInput r)
    integerArith W.ParsedInteger rawWI mkWGL rawWGL <$> integerInput a <*> integerInput b

darithOut :: Record -> Either String A.Value
darithOut r = do
    (a, b, q) <- A.parseEither (A.parseJSON @(A.Value, A.Value, String)) (recordInput r)
    rat <- maybe (Left ("not a rational: " <> q)) Right (readMaybe' q)
    decimalArith W.ParsedDecimal rawWD mkWGP rawWGP <$> decimalInput a <*> decimalInput b <*> pure rat

-- | An integer input: its decimal digits as a string.
--
integerInput :: A.Value -> Either String Integer
integerInput v = do
    s <- A.parseEither (A.parseJSON @String) v
    maybe (Left ("not an integer: " <> s)) Right (readMaybe' s)

-- | A decimal input: @[places, "mantissa"]@.
--
decimalInput :: A.Value -> Either String Decimal
decimalInput v = do
    (p, m) <- A.parseEither (A.parseJSON @(Word8, String)) v
    maybe (Left ("not a mantissa: " <> m)) (Right . Decimal p) (readMaybe' m)

readMaybe' :: Read a => String -> Maybe a
readMaybe' s = case reads s of
    [(x, "")] -> Just x
    _ -> Nothing

-- -------------------------------------------------------------------------- --
-- Checks

exactly :: Record -> A.Value -> A.Value -> Bool
exactly _ expected actual = expected == actual

-- | A decoding record matches if every outcome is Pact 4's, except for the
-- documented difference: where Pact 4 rejected a JSON object as a
-- 'W.ParsedInteger' or a 'W.GasLimit', the vendored type has to reject it
-- too, but its error text may differ.
--
decMatches :: Record -> A.Value -> A.Value -> Bool
decMatches r (A.Object expected) (A.Object actual) =
    AKM.keys expected == AKM.keys actual && all field (AKM.toList expected)
  where
    field (k, e) = case AKM.lookup k actual of
        Nothing -> False
        Just a -> e == a || (exempt k && okOrErr e == Just False && okOrErr a == Just False)
    exempt k = k `elem` ["PI", "GL"] && inputIsObject
    inputIsObject = case A.decode @A.Value =<< either (const Nothing) Just (recordBytes r) of
        Just (A.Object _) -> True
        _ -> False
decMatches _ _ _ = False

checkKind
    :: Text
    -> (Record -> Either String A.Value)
    -> (Record -> A.Value -> A.Value -> Bool)
    -> (Record, [Record])
    -> Assertion
checkKind kind f matches (_, rs) = do
    let mine = filter ((== kind) . recordKind) rs
        bad = [ (r, v) | r <- mine, let v = f r, either (const True) (not . matches r (recordOut r)) v ]
    assertBool ("no " <> T.unpack kind <> " records") (not (null mine))
    unless (null bad) $ assertFailure $
        show (length bad) <> " of " <> show (length mine) <> " " <> T.unpack kind
        <> " records differ from Pact 4, for example:\n"
        <> unlines (map describe (take 3 bad))
  where
    describe (r, v) = unlines
        [ "  input:    " <> cut (show (A.encode (inputValue r)))
        , "  pact 4:   " <> cut (show (A.encode (recordOut r)))
        , "  vendored: " <> cut (either id (show . A.encode) v)
        ]
    inputValue r = maybe (recordInput r) (const (A.String "(hex input)")) (recordInputHex r)
    cut s = if length s > 700 then take 700 s <> "..." else s

-- | The header's counts must be the file's, every kind must be there, and the
-- decodings must include accepted and rejected inputs for every type, so that
-- neither half of the check can pass vacuously.
--
checkHeader :: (Record, [Record]) -> Assertion
checkHeader (h, rs) = do
    counts <- either (assertFailure . ("header counts: " <>)) return $
        A.parseEither (A.withObject "header" (A..: "counts")) (recordValue h)
    let actual = M.fromListWith (+) [ (recordKind r, 1 :: Int) | r <- rs ]
    assertEqual "record counts" counts actual
    forM_ ["dec", "int", "decimal", "iarith", "darith"] $ \k ->
        assertBool ("no " <> T.unpack k <> " records") (M.member k actual)
    forM_ ["PI", "PD", "GL", "GP"] $ \t -> do
        let outs = [ okOrErr o | r <- rs, recordKind r == "dec", A.Object m <- [recordOut r], Just o <- [AKM.lookup t m] ]
        assertBool (show t <> ": no accepted input") (Just True `elem` outs)
        assertBool (show t <> ": no rejected input") (Just False `elem` outs)

