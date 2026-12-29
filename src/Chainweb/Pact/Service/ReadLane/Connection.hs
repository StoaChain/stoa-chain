{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Chainweb.Pact.Service.ReadLane.Connection
-- License: MIT
-- Stability: experimental
--
-- Read-only SQLite connections for the @/local@ read lane.
--
-- A read-lane connection is a connection of its own to the chain's Pact
-- database file. It is opened with @SQLITE_OPEN_READONLY@ and
-- @PRAGMA query_only = ON@, so SQLite refuses any write through it. It never
-- shares, reconfigures or writes through the block path's connection: the
-- block path keeps its own connection with
-- 'Chainweb.Pact.Backend.Utils.chainwebPragmas' (WAL, @synchronous = NORMAL@).
--
-- Only per-connection settings are applied to a read-lane connection.
-- Database-wide settings (@journal_mode@, @page_size@, @auto_vacuum@) and the
-- writer's durability setting (@synchronous@) are never set here.
--
-- In WAL mode a reader on another connection never blocks the writer and the
-- writer never blocks the reader; every read transaction sees one committed
-- snapshot. In any other journal mode a reader's lock would hold up the
-- writer's commit, so the read lane refuses to run unless the database is in
-- WAL mode ('connectionJournalMode').
--
module Chainweb.Pact.Service.ReadLane.Connection
( openReadOnlySQLiteConnection
, closeReadOnlySQLiteConnection
, readOnlyPragmas
, ReadOnlyStatus(..)
, readOnlyStatus
, connectionJournalMode
, connectionPragmaText
, connectionPragmaInt
, rollbackOpenTransaction
, interruptConnection
) where

import Control.Exception.Safe
import Control.Monad

import Data.Bits ((.|.))
import qualified Data.ByteString as BS
import Data.Int
import Data.String
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T

import Database.SQLite3.Bindings.Types (CDatabase)
import Database.SQLite3.Direct (Database(..), Utf8(..), getAutoCommit, interrupt)

import Foreign.C.String (CString)
import Foreign.C.Types (CInt(..))
import Foreign.Ptr (Ptr)

-- internal modules

import Chainweb.Pact.Backend.SQLite.DirectV2
import Chainweb.Pact.Backend.SQLite.Types
import Chainweb.Pact.Backend.Types (SQLiteEnv)
import Chainweb.Pact.Types (internalError)
import Chainweb.Utils (sshow)

foreign import ccall unsafe "sqlite3_db_readonly"
    c_sqlite3_db_readonly :: Ptr CDatabase -> CString -> IO CInt

-- | Per-connection settings of a read-lane connection.
--
-- * @query_only = ON@: SQLite refuses @CREATE@, @DELETE@, @DROP@, @INSERT@ and
--   @UPDATE@ on this connection, on top of the read-only open flag.
-- * @temp_store = MEMORY@: temporary results (sorting) stay in memory, as on
--   the block path's connection.
-- * @busy_timeout = 5000@: in the rare cases where a WAL reader can be told
--   the database is busy (recovery after a crash, the last connection closing)
--   the read waits up to five seconds instead of failing.
--
readOnlyPragmas :: [Pragma]
readOnlyPragmas =
    [ "query_only = ON"
    , "temp_store = MEMORY"
    , "busy_timeout = 5000"
    ]

-- | Open a read-only connection to an existing SQLite database file.
--
-- The file must exist: unlike the block path's connection the read lane never
-- creates a database.
--
openReadOnlySQLiteConnection :: FilePath -> IO SQLiteEnv
openReadOnlySQLiteConnection file =
    open_v2 (fromString file) (sqliteOpenReadOnly .|. sqliteOpenFullMutex) Nothing >>= \case
        Left (err, msg) -> internalError
            $ "openReadOnlySQLiteConnection: can't open " <> T.pack file
            <> " read-only: " <> sshow err <> ": " <> sshow msg
        Right db -> do
            runPragmas db readOnlyPragmas `onException` close_v2 db
            st <- readOnlyStatus db `onException` close_v2 db
            unless (_roOpenedReadOnly st && _roQueryOnly st) $ do
                _ <- close_v2 db
                internalError $ "openReadOnlySQLiteConnection: connection to "
                    <> T.pack file <> " is not read-only: " <> sshow st
            return db
  where
    sqliteOpenReadOnly = SQLiteFlag 0x00000001
    sqliteOpenFullMutex = SQLiteFlag 0x00010000

closeReadOnlySQLiteConnection :: SQLiteEnv -> IO ()
closeReadOnlySQLiteConnection = void . close_v2

data ReadOnlyStatus = ReadOnlyStatus
    { _roOpenedReadOnly :: !Bool
        -- ^ @sqlite3_db_readonly(db, "main")@: the database file is open
        -- read-only
    , _roQueryOnly :: !Bool
        -- ^ @PRAGMA query_only@ is on
    }
    deriving (Eq, Show)

readOnlyStatus :: SQLiteEnv -> IO ReadOnlyStatus
readOnlyStatus db@(Database p) = do
    ro <- BS.useAsCString "main" $ \name -> c_sqlite3_db_readonly p name
    qo <- connectionPragmaInt db "query_only"
    return $ ReadOnlyStatus (ro == 1) (qo == 1)

-- | The journal mode of the database, as a connection sees it (for example
-- @"wal"@). Reading it never changes it.
--
connectionJournalMode :: SQLiteEnv -> IO Text
connectionJournalMode db = T.toLower <$> connectionPragmaText db "journal_mode"

-- | Read a pragma whose value is text, e.g. @journal_mode@ or @locking_mode@.
--
connectionPragmaText :: SQLiteEnv -> String -> IO Text
connectionPragmaText db name = qry_ db (fromString ("PRAGMA " <> name)) [RText] >>= \case
    [[SText (Utf8 t)]] -> return (T.decodeUtf8 t)
    r -> internalError $ "connectionPragmaText " <> T.pack name <> ": unexpected result " <> sshow r

-- | Read a pragma whose value is an integer, e.g. @synchronous@ or
-- @query_only@.
--
connectionPragmaInt :: SQLiteEnv -> String -> IO Int64
connectionPragmaInt db name = qry_ db (fromString ("PRAGMA " <> name)) [RInt] >>= \case
    [[SInt i]] -> return i
    r -> internalError $ "connectionPragmaInt " <> T.pack name <> ": unexpected result " <> sshow r

-- | Make sure the connection is not inside a transaction.
--
-- Every read of the lane opens and closes its own transaction. If a read left
-- one open (it never should), the connection would keep reading an old
-- snapshot and would keep the writer from resetting the WAL. This rolls such
-- a transaction back. Returns whether one was open.
--
rollbackOpenTransaction :: SQLiteEnv -> IO Bool
rollbackOpenTransaction db = getAutoCommit db >>= \case
    True -> return False
    False -> do
        exec_ db "ROLLBACK"
        return True

-- | Interrupt the SQL statement that the connection runs right now
-- (@sqlite3_interrupt@): it stops soon and fails with @SQLITE_INTERRUPT@. On
-- a connection that runs no statement it does nothing, also to statements
-- started later.
--
interruptConnection :: SQLiteEnv -> IO ()
interruptConnection = interrupt
