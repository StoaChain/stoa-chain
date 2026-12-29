{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- |
-- Module: Chainweb.SPV.VerifyProof
-- Copyright: Copyright © 2018 - 2020 Kadena LLC.
-- License: MIT
-- Maintainer: Lars Kuhtz <lars@kadena.io>
-- Stability: experimental
--
-- Verification of Merkle proofs in the Chainweb Merkle tree.
--
module Chainweb.SPV.VerifyProof
(
    -- * Transaction Proofs
    runTransactionProof
    , verifyTransactionProof

    -- * Transaction Output Proofs
    , runTransactionOutputProof
    , verifyTransactionOutputProof
) where

import Chainweb.BlockHash
import Chainweb.Crypto.MerkleLog
import Chainweb.MerkleLogHash
import Chainweb.Payload
import Chainweb.SPV
import Chainweb.BlockHeaderDB.HeaderOracle (HeaderOracle)
import Chainweb.BlockHeaderDB.HeaderOracle qualified as Oracle
import Chainweb.Utils
import Control.Monad.Catch
import Crypto.Hash.Algorithms
import Data.MerkleLog
import Data.Text (Text)
import Prelude hiding (lookup)

-- -------------------------------------------------------------------------- --
-- Transaction Proofs

-- | Runs a transaction proof. Returns the block hash on the target chain for
--   which inclusion is proven.
--
runTransactionProof :: TransactionProof SHA512t_256 -> BlockHash
runTransactionProof (TransactionProof _ p) = BlockHash $ MerkleLogHash $ runMerkleProof p

-- | Verifies the proof against the current state of consensus. The result
-- confirms that the subject of the proof occurs in the history of the winning
-- fork of the target chain.
--
verifyTransactionProof
    :: HeaderOracle
    -> TransactionProof SHA512t_256
    -> IO Transaction
verifyTransactionProof oracle proof@(TransactionProof _cid p) = do
    let h = runTransactionProof proof
    whenM ((== Oracle.OutOfBounds) <$> Oracle.query oracle h) forkedError
    proofSubject p

-- -------------------------------------------------------------------------- --
-- Output Proofs

-- | Runs a transaction output proof. Returns the block hash on the target chain for
--   which inclusion is proven.
--
runTransactionOutputProof :: TransactionOutputProof SHA512t_256 -> BlockHash
runTransactionOutputProof (TransactionOutputProof _ p) = BlockHash $ MerkleLogHash $ runMerkleProof p

-- | Verifies the proof for the given block hash. The result confirms that the
--   subject of the proof occurs in the history of the target chain before the
--   given block hash.
--
--   Throws 'TreeDbKeyNotFound' if the given block hash doesn't exist on target
--   the chain or when the given BlockHeaderDb is not for the target chain.
--
verifyTransactionOutputProof
    :: HeaderOracle
    -> TransactionOutputProof SHA512t_256
    -> IO TransactionOutput
verifyTransactionOutputProof oracle proof@(TransactionOutputProof _cid p) = do
    let h = runTransactionOutputProof proof
    whenM ((== Oracle.OutOfBounds) <$> Oracle.query oracle h) forkedError
    proofSubject p

-- | The proof's target header is not in the chain, or is outside the bounds
-- of the oracle. The message is part of the on-chain result of a transaction
-- that fails on such a proof ("spv verification failed: " in front, from
-- "Chainweb.Pact5.SPV"), so it stays byte for byte.
forkedError :: IO a
forkedError = throwM $ SpvExceptionVerificationFailed errMsg
    where
        errMsg :: Text
        errMsg = "target header is not in the chain or is out of bounds"
