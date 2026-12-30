{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Test.Stoa.CodeParseGas
-- License: MIT
-- Stability: experimental
--
-- The gas for the parse of a transaction's code ("Chainweb.Pact.CodeParseGas"),
-- on the real @stoa@ version:
--
--   1. the shape count, against vectors from the reference model the prices
--      were fitted with;
--   2. below the 'StoaAuditFix' height the initial gas is the size gas it
--      always was, for every code; from the first block at the height on,
--      code beyond the free allowance pays its parse, and code within it
--      (every transaction of the chain's history) pays exactly as before;
--   3. the parse rule ('parseGasRule') that a node checks on the code text,
--      before the parse: none below the fork; from it, the initial gas with
--      the parse must be within the gas limit;
--   4. the gas known from the text before the parse is the gas of the parsed
--      transaction;
--   5. no other version charges the parse.
--
module Chainweb.Test.Stoa.CodeParseGas
( tests
) where

import Control.Lens
import Data.Text (Text)
import Data.ByteString.Short qualified as SB
import Data.Text qualified as T

import Chainweb.BlockHeight
import Chainweb.ChainId
import Chainweb.Graph (petersenChainGraph)
import Chainweb.Pact.CodeParseGas
import Chainweb.Pact5.Transaction qualified as Pact5
import Chainweb.Pact5.TransactionExec (initialGasOf, initialGasOfUnparsed, parseGasRule)
import Chainweb.Test.Pact5.CmdBuilder
import Chainweb.Test.TestVersions (instantCpmTestVersion)
import Chainweb.Version
import Chainweb.Version.Stoa (stoa)

import Pact.Core.Command.Types (_cmdPayload)
import Pact.Core.Gas.Types (Gas(..), GasLimit(..))

import Test.Tasty
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "Stoa code parse gas"
    [ testGroup "shape vectors" [ shapeCase c b t | (c, b, t) <- shapeVectors ]
    , testCase "the shape count reads every byte once (a 400 kB text)" $ do
        let c = T.replicate 50_000 "(+ 1 2) "
        codeShapeText c @?= CodeShape 400_000 250_000
    , testCase "the measured prices and the allowance (a contract: change them only with new measurements)" $ do
        (nsPerByte, nsPerToken, codeGasAllowance) @?= (120, 2_100, 1_000)
        codeParseGas (CodeShape 1_000 100) @?= 132
        codeParseGas (CodeShape 400_000 250_000) @?= 229_200
        chargedCodeGas (CodeShape 400_000 250_000) @?= 228_200
    , testCase "the free allowance is a floor: code within it is charged nothing" $ do
        chargedCodeGas (CodeShape 0 0) @?= 0
        let atAllowance = CodeShape (fromInteger ((codeGasAllowance * 2_500) `div` nsPerByte)) 0
        chargedCodeGas atAllowance @?= 0
        assertBool "one more byte of tokens is charged"
            (chargedCodeGas (CodeShape (_csBytes atAllowance) 10) > 0)
    , testCase "below the fork, the initial gas is the size gas, for every code" belowFork
    , testCase "from the fork block, code beyond the allowance pays its parse" atFork
    , testCase "an ordinary transaction pays exactly as before at and above the fork" ordinaryTx
    , testCase "the parse rule: none below the fork, the gas limit from it" rule
    , testCase "the gas from the text is the gas of the parsed transaction" textIsParsed
    , testCase "no other version charges the parse" otherVersions
    ]

shapeCase :: Text -> Int -> Int -> TestTree
shapeCase c b t = testCase (show c) $ codeShapeText c @?= CodeShape b t

-- | From the reference model (harness e13/bench/vectors.py).
shapeVectors :: [(Text, Int, Int)]
shapeVectors =
    [ ("", 0, 0)
    , ("1", 1, 1)
    , ("(+ 1 2)", 7, 5)
    , ("[[]]", 4, 4)
    , ("\"a b; c\"", 8, 1)
    , ("; comment (((\n1", 15, 1)
    , ("1 ;x", 4, 1)
    , ("a.b.c", 5, 5)
    , ("{ 'a := b }", 11, 6)
    , ("\"esc \\\" still\" x", 16, 2)
    , ("\"unterminated ( (", 17, 1)
    , ("1.5", 3, 3)
    , ("\x3b1 \x3b2", 5, 2)
    , ("free.coin.transfer", 18, 5)
    , ("(defun f:integer (a:integer) 1)", 31, 12)
    , ("\\\"", 2, 2)
    , ("\"\\\\\" x", 6, 2)
    , ("a\tb\rc\nd", 7, 4)
    , ("(,)", 3, 3)
    , ("-12 true 'sym", 13, 3)
    ]

-- -------------------------------------------------------------------------- --
-- Transactions

cid0 :: ChainId
cid0 = unsafeChainId 0

-- | The block height of 'StoaAuditFix' on stoa.
forkHeight :: BlockHeight
forkHeight = case stoa ^? versionForks . ix StoaAuditFix . atChain cid0 of
    Just (ForkAtBlockHeight h) -> h
    other -> error ("StoaAuditFix on stoa is not a block height: " <> show other)

-- | Code that is all short calls: the parser's dearest shape, about four
-- times the free allowance.
denseCode :: Text
denseCode = T.replicate n "(+ 1 2) "
  where
    n = fromInteger ((4 * codeGasAllowance * 2_500) `div` (8 * nsPerByte + 5 * nsPerToken)) + 1

denseCharge :: Integer
denseCharge = chargedCodeGas (codeShapeText denseCode)

builder :: Text -> Gas -> CmdBuilder
builder code gl = defaultCmd cid0
    & cbRPC .~ mkExec' code
    & cbGasLimit .~ GasLimit gl

parsedTx :: ChainwebVersion -> Text -> Gas -> IO Pact5.Transaction
parsedTx v code gl = buildCwCmd v (builder code gl)

unparsedTx :: ChainwebVersion -> Text -> Gas -> IO Pact5.UnparsedTransaction
unparsedTx v code gl = buildCwCmdNoParse v (builder code gl)

-- | The initial gas of a transaction in the block at height @h@ (whose parent
-- is at @h - 1@, the height 'initialGasOf' takes).
gasInBlock :: ChainwebVersion -> BlockHeight -> Pact5.Transaction -> Integer
gasInBlock v h tx = toInteger (_gas (initialGasOf v cid0 (h - 1) 0 tx))

lowHeights, highHeights :: [BlockHeight]
lowHeights = [1, 2, 516_500, 600_000, forkHeight - 1]
highHeights = [forkHeight, forkHeight + 1, forkHeight + 1_000_000]

-- | The code turned into a comment, byte for byte (its first character
-- replaced by @;@; the codes here have no line break): a payload of the same
-- size, whose code costs almost nothing to read (within the allowance).
twin :: Text -> Text
twin c = ";" <> T.drop 1 c

-- | The initial gas of the code in the block at @h@, less that of its twin:
-- what the code's shape adds, all else (size, signatures, the initial gas
-- model of the height) being equal.
shapeGasInBlock :: BlockHeight -> Text -> IO Integer
shapeGasInBlock h c = do
    tx <- parsedTx stoa c (Gas 2_000_000)
    tw <- parsedTx stoa (twin c) (Gas 2_000_000)
    assertEqual "the twin payload has the same size"
        (SB.length (view Pact5.payloadBytes (_cmdPayload tx)))
        (SB.length (view Pact5.payloadBytes (_cmdPayload tw)))
    return (gasInBlock stoa h tx - gasInBlock stoa h tw)

belowFork :: IO ()
belowFork = do
    assertBool "the dense code is beyond the allowance" (denseCharge > 0)
    mapM_ (\h -> shapeGasInBlock h denseCode >>= assertEqual ("block " <> show h) 0) lowHeights

atFork :: IO ()
atFork = mapM_ (\h -> shapeGasInBlock h denseCode >>= assertEqual ("block " <> show h) denseCharge) highHeights

ordinaryTx :: IO ()
ordinaryTx = do
    let ordinary =
            [ "(coin.transfer \"k:abc\" \"k:def\" 1.0)"
            , "(+ 1 2)"
            , T.replicate 100 "(coin.details \"k:abc\") "
            ]
    mapM_ (\c -> do
        assertEqual "within the allowance" 0 (chargedCodeGas (codeShapeText c))
        mapM_ (\h -> shapeGasInBlock h c >>= assertEqual (show (T.take 20 c) <> " at block " <> show h) 0) (lowHeights <> highHeights)
        ) ordinary

rule :: IO ()
rule = do
    tx <- parsedTx stoa denseCode (Gas 2_000_000)
    let needed = gasInBlock stoa forkHeight tx
        size = gasInBlock stoa (forkHeight - 1) tx
    -- a gas limit that pays the size, not the parse
    short <- unparsedTx stoa denseCode (Gas (fromInteger size))
    enough <- unparsedTx stoa denseCode (Gas (fromInteger needed))
    mapM_ (\h -> parseGasRule stoa cid0 h short @?= Nothing) lowHeights
    mapM_ (\h -> assertBool ("refused at block " <> show h) (parseGasRule stoa cid0 h short /= Nothing)) highHeights
    mapM_ (\h -> parseGasRule stoa cid0 h enough @?= Nothing) highHeights

textIsParsed :: IO ()
textIsParsed = mapM_ (\c -> do
    p <- parsedTx stoa c (Gas 2_000_000)
    u <- unparsedTx stoa c (Gas 2_000_000)
    mapM_ (\h -> initialGasOfUnparsed stoa cid0 (h - 1) 0 u @?= initialGasOf stoa cid0 (h - 1) 0 p)
        (lowHeights <> highHeights)
    ) [denseCode, "1"]

otherVersions :: IO ()
otherVersions = do
    let v = instantCpmTestVersion petersenChainGraph
    tx <- parsedTx v denseCode (Gas 2_000_000)
    let size = gasInBlock v 1 tx
    mapM_ (\h -> assertEqual ("block " <> show h) size (gasInBlock v h tx)) (lowHeights <> highHeights)
