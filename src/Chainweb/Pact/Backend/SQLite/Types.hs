{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      :  Chainweb.Pact.Backend.SQLite.Types
-- Copyright   :  (C) 2016 Stuart Popejoy, (C) 2024 Kadena LLC
-- License     :  BSD-style (see the file LICENSE)
--
-- Low-level typed-statement SQLite binding for the chainweb checkpointer,
-- compaction and pact-state tooling.
--
-- Vendored from pact-4's @Pact.Types.SQLite@ (same SQL strings, same
-- @direct-sqlite@ FFI, hence value-preserving by construction) so that chainweb
-- no longer depends on the @pact@ package for this binding. Pact-5's
-- @Pact.Core.Persistence.SQLite@ only exposes a high-level @withSqlitePactDb@
-- abstraction and provides no equivalent generic typed-statement binding, so the
-- binding lives here in chainweb over the lower layer it already owns
-- (@Chainweb.Pact.Backend.SQLite.DirectV2@ / @.V2@ over @Database.SQLite3.Direct@).
--
-- The unused @SQLiteConfig@ record and the original module's @Arbitrary@ / JSON
-- instances are intentionally omitted; everything retained is a verbatim copy.
--
module Chainweb.Pact.Backend.SQLite.Types
  ( SType(..), RType(..)
  , bindParams
  , prepStmt
  , qry
  , qry_
  , exec_
  , exec'
  , Pragma(..), runPragmas, fastNoJournalPragmas
  ) where

import Control.Monad
import Control.Monad.Catch

import qualified Data.ByteString as BS
import Data.Int
import Data.String

import Database.SQLite3.Direct as SQ3

newtype Pragma = Pragma String
    deriving (Eq, Show)
    deriving newtype (IsString)

-- | Statement input types
data SType = SInt Int64 | SDouble Double | SText Utf8 | SBlob BS.ByteString deriving (Eq,Show)
-- | Result types
data RType = RInt | RDouble | RText | RBlob deriving (Eq,Show)

dbError :: String -> IO a
dbError = throwM . userError . ("Database error: " ++)

bindParams :: Statement -> [SType] -> IO ()
bindParams stmt as =
    void $ liftEither
    (sequence <$> forM (zip as [1..]) ( \(a,i) -> do
      case a of
        SInt n -> bindInt64 stmt i n
        SDouble n -> bindDouble stmt i n
        SText n -> bindText stmt i n
        SBlob n -> bindBlob stmt i n))
{-# INLINE bindParams #-}

liftEither :: Show a => IO (Either a b) -> IO b
liftEither a = do
  er <- a
  case er of
    (Left e) -> dbError (show e)
    (Right r) -> return r
{-# INLINE liftEither #-}

prepStmt :: Database -> Utf8 -> IO Statement
prepStmt c q = do
    r <- prepare c q
    case r of
      Left e -> dbError (show e)
      Right Nothing -> dbError "Statement prep failed"
      Right (Just s) -> return s

-- | Prepare/execute query with params
qry :: Database -> Utf8 -> [SType] -> [RType] -> IO [[SType]]
qry e q as rts = bracket (prepStmt e q) finalize $ \stmt -> do
  bindParams stmt as
  reverse <$> stepStmt stmt rts
{-# INLINE qry #-}

-- | Prepare/execute query with no params
qry_ :: Database -> Utf8 -> [RType] -> IO [[SType]]
qry_ e q rts = bracket (prepStmt e q) finalize $ \stmt ->
  reverse <$> stepStmt stmt rts
{-# INLINE qry_ #-}

stepStmt :: Statement -> [RType] -> IO [[SType]]
stepStmt stmt rts = do
  let acc rs Done = return rs
      acc rs Row = do
        as <- forM (zip rts [0..]) $ \(rt,ci) -> do
                      case rt of
                        RInt -> SInt <$> columnInt64 stmt ci
                        RDouble -> SDouble <$> columnDouble stmt ci
                        RText -> SText <$> columnText stmt ci
                        RBlob -> SBlob <$> columnBlob stmt ci
        sr <- liftEither $ step stmt
        acc (as:rs) sr
  sr <- liftEither $ step stmt
  acc [] sr
{-# INLINE stepStmt #-}

-- | Prepare/exec statement with no params
exec_ :: Database -> Utf8 -> IO ()
exec_ e q = liftEither $ SQ3.exec e q
{-# INLINE exec_ #-}

-- | Prepare/exec statement with params
exec' :: Database -> Utf8 -> [SType] -> IO ()
exec' e q as = bracket (prepStmt e q) finalize $ \stmt -> do
    bindParams stmt as
    r <- step stmt
    void $ liftEither (return r)
{-# INLINE exec' #-}

runPragmas :: Database -> [Pragma] -> IO ()
runPragmas c = mapM_ (\(Pragma s) -> exec_ c (fromString ("PRAGMA " ++ s)))

fastNoJournalPragmas :: [Pragma]
fastNoJournalPragmas = [
  "synchronous = OFF",
  "journal_mode = MEMORY",
  "locking_mode = EXCLUSIVE",
  "temp_store = MEMORY"
  ]
