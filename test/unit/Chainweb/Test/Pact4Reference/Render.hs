{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.Test.Pact4Reference.Render
-- License: MIT
-- Stability: experimental
--
-- The format of the Pact 4 reference files under @test/golden/pact4-reference/@
-- and the rendering of every outcome recorded in them.
--
-- Chainweb vendored two groups of types from Pact 4 so that it no longer
-- links the @pact@ package: the request side of the Pact REST command surface
-- ("Chainweb.Pact.RestAPI.Command") and the node's gas types
-- ("Chainweb.Pact.Gas"). Their observable behaviour has to stay Pact 4's. The
-- reference files record what Pact 4 itself did over a fixed corpus of
-- inputs; "Chainweb.Test.Pact4Reference.Wire" and
-- "Chainweb.Test.Pact4Reference.Gas" assert that the vendored types reproduce
-- every record.
--
-- The files were written by a generator that ran the Pact 4 types (pact
-- 4.13.2) and rendered their outcomes with THIS module. Both sides therefore
-- render through the same code, and a record can only match if the facts it
-- is built from are equal. The files are the reference: they must never be
-- regenerated from the vendored types. This module depends on nothing but
-- base, bytestring, text, aeson, Decimal and pact-json, so that the generator
-- can compile it as well.
--
-- Every line of a reference file is one JSON object with a @"kind"@, the
-- input (@"in"@: the input text, or @"inhex"@: the input bytes in hex when
-- they are not UTF-8), and @"out"@: the outcome. A failed decoding is
-- @{"err": <error text>}@, a successful one @{"ok": <facts>}@. The first line
-- is a header record (@"kind": "header"@) with the number of records of
-- every kind.
--
module Chainweb.Test.Pact4Reference.Render
( -- * Records
  Record(..)
, parseRecord
, readReferenceFile
, recordBytes

  -- * Outcomes
, outcome
, okOrErr
, bytesV
, stringV

  -- * Wire facts
, HashFacts(..)
, hashFactsV
, CmdFacts(..)
, cmdFactsV
, sendFactsV
, spvFactsV
, spv2FactsV
, requestKeysV

  -- * Gas facts
, decodeOutcome
, decimalRaw
, integerEncShow
, decimalEncShow
, integerArith
, decimalArith

  -- * Hex
, toHex
, fromHex
) where

import Control.Monad

import Data.Aeson ((.=))
import qualified Data.Aeson as A
import qualified Data.Aeson.KeyMap as AKM
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BL8
import Data.Char (digitToInt, intToDigit, isHexDigit)
import Data.Decimal (Decimal, DecimalRaw(..))
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T

import qualified Pact.JSON.Encode as J

-- -------------------------------------------------------------------------- --
-- Records

-- | One line of a reference file.
--
data Record = Record
    { recordKind :: !Text
    , recordInput :: !A.Value
        -- ^ the @"in"@ value ('A.Null' if there is none)
    , recordInputHex :: !(Maybe B.ByteString)
        -- ^ the decoded @"inhex"@ bytes
    , recordOut :: !A.Value
    , recordValue :: !A.Value
        -- ^ the whole record, for the header and for error messages
    }

parseRecord :: BL.ByteString -> Either String Record
parseRecord l = do
    v <- A.eitherDecode l
    case v of
        A.Object o -> do
            k <- case AKM.lookup "kind" o of
                Just (A.String k) -> Right k
                _ -> Left "record without a kind"
            hex <- case AKM.lookup "inhex" o of
                Just (A.String h) -> Just <$> fromHex (T.encodeUtf8 h)
                Just _ -> Left "inhex is not a string"
                Nothing -> Right Nothing
            return Record
                { recordKind = k
                , recordInput = maybe A.Null id (AKM.lookup "in" o)
                , recordInputHex = hex
                , recordOut = maybe A.Null id (AKM.lookup "out" o)
                , recordValue = v
                }
        _ -> Left "record is not an object"

-- | Read a reference file: the header record and the other records, in
-- order. Line endings are LF; a trailing CR is dropped (a CRLF checkout).
--
readReferenceFile :: FilePath -> IO (Record, [Record])
readReferenceFile fp = do
    ls <- filter (not . BL.null) . map dropCR . BL8.lines <$> BL.readFile fp
    rs <- forM (zip [1 :: Int ..] ls) $ \(n, l) -> case parseRecord l of
        Left e -> fail $ fp <> ":" <> show n <> ": " <> e
        Right r -> return r
    case rs of
        h : t | recordKind h == "header" -> return (h, t)
        _ -> fail $ fp <> ": no header record"
  where
    dropCR l
        | not (BL.null l) && BL8.last l == '\r' = BL.init l
        | otherwise = l

-- | The input bytes of a record: @"inhex"@, or the UTF-8 encoding of the
-- @"in"@ string.
--
recordBytes :: Record -> Either String BL.ByteString
recordBytes r = case (recordInputHex r, recordInput r) of
    (Just b, _) -> Right (BL.fromStrict b)
    (Nothing, A.String t) -> Right (BL.fromStrict (T.encodeUtf8 t))
    _ -> Left "record has no byte input"

-- -------------------------------------------------------------------------- --
-- Outcomes

-- | A decoding outcome: @{"err": e}@ or @{"ok": facts}@.
--
outcome :: Either String A.Value -> A.Value
outcome (Left e) = A.object ["err" .= e]
outcome (Right v) = A.object ["ok" .= v]

-- | Whether an outcome is a success.
--
okOrErr :: A.Value -> Maybe Bool
okOrErr (A.Object o)
    | AKM.member "ok" o = Just True
    | AKM.member "err" o = Just False
okOrErr _ = Nothing

-- | Encoded bytes (JSON produced by an encoder): as a string if they are
-- UTF-8, which they always are for the encoders here, otherwise as hex.
--
bytesV :: BL.ByteString -> A.Value
bytesV b = case T.decodeUtf8' (BL.toStrict b) of
    Right t -> A.String t
    Left _ -> A.object ["hex" .= T.decodeUtf8 (toHex (BL.toStrict b))]

stringV :: String -> A.Value
stringV = A.String . T.pack

-- -------------------------------------------------------------------------- --
-- Wire facts

-- | What the REST surface derives from a hash or a request key: its 'Show'
-- (which reaches error texts), its base64url text, its length in bytes, and
-- its JSON encoding.
--
data HashFacts = HashFacts !String !Text !Int !BL.ByteString

hashFactsV :: HashFacts -> A.Value
hashFactsV (HashFacts s t n e) = A.toJSON [stringV s, A.String t, A.toJSON n, bytesV e]

-- | What the REST surface derives from a decoded command: its re-encoding
-- (which is what the Pact 5 mempool carrier is read from), its hash, the
-- JSON of its request key, its payload, the outcome of verifying the hash
-- against the payload, the outcome of reading the re-encoding as a Pact 5
-- command (its 'Show' with the payload dropped), and its 'Show'.
--
data CmdFacts = CmdFacts
    { cfEncoding :: !BL.ByteString
    , cfHash :: !HashFacts
    , cfRequestKey :: !BL.ByteString
    , cfPayload :: !Text
    , cfVerify :: !(Either String ())
    , cfCarrier :: !(Either String String)
    , cfShow :: !String
    }

cmdFactsV :: CmdFacts -> A.Value
cmdFactsV c = A.object
    [ "enc" .= bytesV (cfEncoding c)
    , "hash" .= hashFactsV (cfHash c)
    , "rk" .= bytesV (cfRequestKey c)
    , "payload" .= cfPayload c
    , "verify" .= outcome (A.Null <$ cfVerify c)
    , "carrier" .= outcome (stringV <$> cfCarrier c)
    , "show" .= stringV (cfShow c)
    ]

-- | A @\/send@ body: its re-encoding, the bytes of the success response (the
-- request keys), and the facts of its commands.
--
sendFactsV :: BL.ByteString -> BL.ByteString -> [CmdFacts] -> A.Value
sendFactsV enc resp cmds = A.object
    [ "enc" .= bytesV enc
    , "resp" .= bytesV resp
    , "n" .= length cmds
    , "cmds" .= map cmdFactsV cmds
    ]

-- | A @\/spv@ body: its re-encoding, its request key, the 'Show' of the
-- proof's hash (which reaches error texts), and the target chain id.
--
spvFactsV :: BL.ByteString -> HashFacts -> String -> Text -> A.Value
spvFactsV enc rk proofHash target = A.object
    [ "enc" .= bytesV enc
    , "rk" .= hashFactsV rk
    , "proofHash" .= stringV proofHash
    , "target" .= target
    ]

-- | A @\/spv2@ body: its 'Show', its JSON, and its request key.
--
spv2FactsV :: String -> BL.ByteString -> HashFacts -> A.Value
spv2FactsV s json rk = A.object
    [ "show" .= stringV s
    , "json" .= bytesV json
    , "rk" .= hashFactsV rk
    ]

-- | The request keys of a @\/send@ response, from raw key bytes.
--
requestKeysV :: BL.ByteString -> A.Value
requestKeysV = bytesV

-- -------------------------------------------------------------------------- --
-- Gas facts

-- | Decode JSON bytes, rendering the value with the given function.
--
decodeOutcome :: forall a. A.FromJSON a => (a -> String) -> BL.ByteString -> A.Value
decodeOutcome raw bs = outcome (stringV . raw <$> A.eitherDecode @a bs)

-- | A 'Decimal' as its raw representation: places and mantissa. ('Decimal''s
-- own 'Eq' identifies @1.5@ and @1.50@.)
--
decimalRaw :: Decimal -> String
decimalRaw (Decimal p m) = show (p, m)

-- | The encodings and renderings of an integer as a @ParsedInteger@ and as a
-- @GasLimit@.
--
integerEncShow
    :: (J.Encode p, Show p, J.Encode l, Show l)
    => (Integer -> p) -> (Integer -> l) -> Integer -> A.Value
integerEncShow mkPI mkGL i = A.object
    [ "encPI" .= bytesV (J.encode p)
    , "encGL" .= bytesV (J.encode l)
    , "showPI" .= show p
    , "sp11PI" .= showsPrec 11 p ""
    , "showGL" .= show l
    , "sp11GL" .= showsPrec 11 l ""
    ]
  where
    p = mkPI i
    l = mkGL i

-- | The encodings and renderings of a decimal as a @ParsedDecimal@ and as a
-- @GasPrice@.
--
decimalEncShow
    :: (J.Encode p, Show p, J.Encode g, Show g)
    => (Decimal -> p) -> (Decimal -> g) -> Decimal -> A.Value
decimalEncShow mkPD mkGP d = A.object
    [ "encPD" .= bytesV (J.encode p)
    , "encGP" .= bytesV (J.encode g)
    , "showPD" .= show p
    , "sp11PD" .= showsPrec 11 p ""
    , "showGP" .= show g
    , "sp11GP" .= showsPrec 11 g ""
    ]
  where
    p = mkPD d
    g = mkGP d

-- | The arithmetic of a @ParsedInteger@ and of a @GasLimit@ on two integers,
-- including the conversions the node does at the engine boundary.
--
integerArith
    :: (Integral p, Integral l)
    => (Integer -> p) -> (p -> Integer)
    -> (Integer -> l) -> (l -> Integer)
    -> Integer -> Integer -> A.Value
integerArith mkPI rawPI mkGL rawGL a b = A.object $
    [ "PI + - *" .= map rI [pa + pb, pa - pb, pa * pb]
    , "GL + - *" .= map rL [la + lb, la - lb, la * lb]
    , "PI negate abs signum" .= map rI [negate pa, abs pa, signum pa]
    , "GL negate abs signum" .= map rL [negate la, abs la, signum la]
    , "fromInteger" .= [rI (fromInteger a), rL (fromInteger a)]
    , "toInteger toRational" .= [show (toInteger pa), show (toRational pa), show (toInteger la), show (toRational la)]
    , "compare == max min" .= [show (compare pa pb), show (pa == pb), rI (max pa pb), rI (min pa pb), show (compare la lb), show (la == lb)]
    , "succ pred" .= [rI (succ pa), rI (pred pa), rL (succ la), rL (pred la)]
    , "fromIntegral Word Double" .= [show (fromIntegral la :: Word), show (fromIntegral la :: Double)]
    , "enumFromTo" .= map rL (take 5 [la .. lb])
    ]
    ++
    [ "fromEnum toEnum" .= [show (fromEnum pa), show (fromEnum la), rI (toEnum (fromEnum pa)), rL (toEnum (fromEnum la))]
    | abs a < 2 ^ (62 :: Int)
    ]
    ++ (if b == 0 then [] else
    [ "PI div mod quot rem" .= map rI [div pa pb, mod pa pb, quot pa pb, rem pa pb]
    , "GL div mod quot rem" .= map rL [div la lb, mod la lb, quot la lb, rem la lb]
    , "PI quotRem" .= (\(x, y) -> [rI x, rI y]) (quotRem pa pb)
    , "GL divMod" .= (\(x, y) -> [rL x, rL y]) (divMod la lb)
    ])
  where
    pa = mkPI a
    pb = mkPI b
    la = mkGL a
    lb = mkGL b
    rI = show . rawPI
    rL = show . rawGL

-- | The arithmetic of a @ParsedDecimal@ and of a @GasPrice@ on two decimals
-- and a rational.
--
decimalArith
    :: (RealFrac p, RealFrac g)
    => (Decimal -> p) -> (p -> Decimal)
    -> (Decimal -> g) -> (g -> Decimal)
    -> Decimal -> Decimal -> Rational -> A.Value
decimalArith mkPD rawPD mkGP rawGP a b r = A.object $
    [ "PD + - *" .= map rD [pa + pb, pa - pb, pa * pb]
    , "GP + - *" .= map rG [ga + gb, ga - gb, ga * gb]
    , "PD negate abs signum" .= map rD [negate pa, abs pa, signum pa]
    , "GP negate abs signum" .= map rG [negate ga, abs ga, signum ga]
    , "compare == max min >=" .= [show (compare pa pb), show (pa == pb), rD (max pa pb), rD (min pa pb), show (compare ga gb), show (ga == gb), show (ga >= gb)]
    , "toRational" .= [show (toRational pa), show (toRational ga)]
    , "truncate round ceiling floor" .= map show
        [truncate pa :: Integer, round pa, ceiling pa, floor pa, truncate ga, round ga]
    , "properFraction" .= (\(n, f) -> [show (n :: Integer), rD f]) (properFraction pa)
    , "fromRational" .= [rD (fromRational r), rG (fromRational r)]
    ]
    ++ (if b == 0 then [] else
    [ "PD /" .= rD (pa / pb)
    , "GP /" .= rG (ga / gb)
    , "recip" .= [rD (recip pb), rG (recip gb)]
    ])
  where
    pa = mkPD a
    pb = mkPD b
    ga = mkGP a
    gb = mkGP b
    rD = decimalRaw . rawPD
    rG = decimalRaw . rawGP

-- -------------------------------------------------------------------------- --
-- Hex

toHex :: B.ByteString -> B.ByteString
toHex = B8.pack . concatMap byte . B.unpack
  where
    byte w = [intToDigit (fromIntegral (w `div` 16)), intToDigit (fromIntegral (w `mod` 16))]

fromHex :: B.ByteString -> Either String B.ByteString
fromHex h
    | odd (B.length h) = Left "odd number of hex digits"
    | not (B8.all isHexDigit h) = Left "not a hex digit"
    | otherwise = Right $ B.pack $ go (B8.unpack h)
  where
    go (x : y : t) = fromIntegral (digitToInt x * 16 + digitToInt y) : go t
    go _ = []
