{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE NumericUnderscores #-}

-- |
-- Module: Chainweb.Pact.CodeParseGas
-- Copyright: Copyright © 2026 StoaChain
-- License: MIT
--
-- The work of reading the Pact code of a transaction -- lexing, parsing and
-- desugaring it -- estimated from the code text alone, before it is parsed.
--
-- The code of a transaction is lexed and parsed when its payload is decoded,
-- and the first top-level form is desugared when it is evaluated, before any
-- gas is counted. The size gas of a payload (0.01 gas a byte, at the gas
-- calibration of 2.5 µs per gas: 25 ns a byte) pays for less than that work
-- on most code: it is about 16 ns a byte for comments and whitespace, and 600
-- to 800 ns a byte for code that is all brackets, calls and short atoms. The
-- work is estimated here from the shape of the text ('codeShape': its bytes
-- and its tokens), in nanoseconds on the reference machine, and is a gas
-- amount at 2.5 µs per gas ('codeParseGas').
--
-- From the 'Chainweb.Version.StoaAuditFix' fork on, the gas beyond the free
-- allowance ('codeGasAllowance') is charged with the initial gas of the
-- transaction ('chargedCodeGas'; see "Chainweb.Pact5.TransactionExec").
-- Below the fork nothing is charged, so every block of the chain's history
-- runs as it did. Ordinary transactions -- transfers, calls, everything but
-- large code -- are within the allowance and pay exactly what they paid
-- before.
--
module Chainweb.Pact.CodeParseGas
( CodeShape(..)
, codeShape
, codeShapeText
, nsPerByte
, nsPerToken
, codeParseWorkNs
, codeParseGas
, codeGasAllowance
, chargedCodeGas
) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Unsafe as BU
import Data.Text (Text)
import qualified Data.Text.Encoding as T
import Data.Word (Word8)

-- | The shape of a code text that its parse costs: its length in bytes and
-- the number of its tokens.
--
data CodeShape = CodeShape
    { _csBytes :: !Int
    , _csTokens :: !Int
    } deriving (Show, Eq)

-- | The shape of a code text, from one pass over its UTF-8 bytes:
--
-- * a byte 0x20, 0x09, 0x0A or 0x0D ends an atom;
-- * @;@ starts a comment that runs to the next 0x0A, and ends an atom;
-- * @"@ is one token, a string: it runs to the next @"@ that a backslash does
--   not escape (a backslash takes the byte after it with it), or to the end of
--   the text; it ends an atom;
-- * each of @( ) [ ] { } , : .@ is one token by itself, and ends an atom;
-- * any other byte is part of an atom (a symbol, a number, a keyword), and the
--   first byte of an atom is one token.
--
-- It counts the tokens the lexer makes, or more (@:=@ counts two, @1.5@
-- three), never fewer by much; counting more only prices the parse higher.
--
codeShape :: ByteString -> CodeShape
codeShape bs = go 0 stNoAtom 0
  where
    !n = B.length bs
    go !i !st !toks
        | i >= n = CodeShape n toks
        | otherwise =
            let !b = BU.unsafeIndex bs i
            in case st of
                0 -> normal i b False toks
                1 -> normal i b True toks
                2 | b == 0x5C -> go (i + 1) stStringEscape toks
                  | b == 0x22 -> go (i + 1) stNoAtom toks
                  | otherwise -> go (i + 1) stString toks
                3 -> go (i + 1) stString toks
                _ | b == 0x0A -> go (i + 1) stNoAtom toks
                  | otherwise -> go (i + 1) stComment toks
    normal !i !b !inAtom !toks
        | isSpace b = go (i + 1) stNoAtom toks
        | b == 0x3B = go (i + 1) stComment toks
        | b == 0x22 = go (i + 1) stString (toks + 1)
        | isDelimiter b = go (i + 1) stNoAtom (toks + 1)
        | inAtom = go (i + 1) stAtom toks
        | otherwise = go (i + 1) stAtom (toks + 1)

stNoAtom, stAtom, stString, stStringEscape, stComment :: Int
stNoAtom = 0
stAtom = 1
stString = 2
stStringEscape = 3
stComment = 4

isSpace :: Word8 -> Bool
isSpace b = b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
{-# INLINE isSpace #-}

-- | @( ) [ ] { } , : .@
isDelimiter :: Word8 -> Bool
isDelimiter b = b == 0x28 || b == 0x29 || b == 0x5B || b == 0x5D || b == 0x7B || b == 0x7D
    || b == 0x2C || b == 0x3A || b == 0x2E
{-# INLINE isDelimiter #-}

-- | 'codeShape' of the UTF-8 encoding of a code text.
--
codeShapeText :: Text -> CodeShape
codeShapeText = codeShape . T.encodeUtf8

-- | The work of a byte of code, in nanoseconds on the reference machine:
-- 100 ns for the parse and 20 ns for the desugaring.
--
-- Both prices were fitted on 39 code shapes from 1 kB to 400 kB (the largest
-- payload a block can hold): with them the estimate is at least 1.2 times the
-- least measured time of every shape from 4 kB on, parse and desugaring
-- together, and about 1.7 to 2 times that of real module code.
--
nsPerByte :: Integer
nsPerByte = 120

-- | The work of a token, in nanoseconds on the reference machine: 1,500 ns
-- for the parse and 600 ns for the desugaring.
--
nsPerToken :: Integer
nsPerToken = 2_100

-- | The estimated work of reading code of a given shape, in nanoseconds on the
-- reference machine.
--
codeParseWorkNs :: CodeShape -> Integer
codeParseWorkNs (CodeShape b t) = nsPerByte * toInteger b + nsPerToken * toInteger t

-- | The gas reading code of a given shape is worth, at 2.5 µs per gas,
-- rounded up.
--
codeParseGas :: CodeShape -> Integer
codeParseGas s = (codeParseWorkNs s + nsPerGas - 1) `div` nsPerGas
  where
    nsPerGas = 2_500

-- | The gas of reading its code that a transaction carries free of charge:
-- 2.5 ms of work. Every ordinary transaction of the chain's history is within
-- it (95% of them need at most 637 gas, half of them 42); the code that goes
-- beyond it is module code of a few kilobytes and more.
--
codeGasAllowance :: Integer
codeGasAllowance = 1_000

-- | The gas charged for reading code of a given shape, from the fork on: its
-- gas beyond the free allowance.
--
chargedCodeGas :: CodeShape -> Integer
chargedCodeGas s = max 0 (codeParseGas s - codeGasAllowance)
