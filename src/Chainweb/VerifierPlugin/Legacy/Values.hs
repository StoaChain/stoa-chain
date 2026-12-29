{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DeriveTraversable #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- |
-- Module: Chainweb.VerifierPlugin.Legacy.Values
-- Copyright: Copyright © 2026 Stoa
-- License: MIT
--
-- The value layer of the pre-'StoaAuditFix' verifier pipeline.
--
-- Up to v3.2.1-stoa.4 the verifier plugins were typed on the Pact 4 value
-- types, and every proof and capability argument reached them through a JSON
-- round trip: encoded by Pact 5 ('Pact.Core.StableEncoding.encodeStable') and
-- decoded by Pact 4's 'FromJSON' instances. Everything a plugin observes below
-- the fork is therefore a property of those Pact 4 types: which JSON shapes
-- decode at all, which constructor a shape decodes to, how values compare
-- ('Eq', 'Ord'), and how they render ('Show', which reaches error messages and
-- hence transaction outputs).
--
-- This module re-implements exactly that slice of Pact 4 (the @pact@ package
-- at @kda-community/pact\@ef859d8@, the pin of the v3.2.1-stoa.4 fleet), so
-- that the legacy pipeline needs no Pact 4 package. Each definition is a copy
-- of its Pact 4 original, trimmed to what the verifier pipeline can reach:
--
--   * data declarations keep their constructor names, record field names and
--     strictness, because the derived 'Show' prints the first two and the
--     strictness decides what is forced when;
--
--   * 'FromJSON' instances keep their structure, including the generic
--     (@lensyParseJSON@) ones, and run on the same @aeson@ library;
--
--   * hand-written 'Eq', 'Ord' and 'Show' instances are copied verbatim.
--
-- Only two things differ from the original, and neither is observable:
-- error-message texts inside 'fail' (every caller discards them), and the
-- 'Name' constructors for dynamic and fully qualified names, which no JSON
-- decoder produces.
--
-- __Do not "improve" this module.__ Its behaviour is consensus for every block
-- below 'Chainweb.Version.StoaAuditFix'. Any change must be shown not to move
-- the outputs of the verifier differential against a v3.2.1-stoa.4 build.
--
module Chainweb.VerifierPlugin.Legacy.Values
( -- * Values
  PactValue(..)
, _PLiteral
, Literal(..)
, ObjectMap(..)
, objectMapToListWith
, FieldKey(..)

  -- * Guards
, Guard(..)
, PactGuard(..)
, PactId(..)
, KeySet(..)
, KeySetName(..)
, PublicKeyText(..)
, ModuleGuard(..)
, UserGuard(..)
, CapabilityGuard(..)

  -- * Names and module references
, NamespaceName(..)
, ModuleName(..)
, QualifiedName(..)
, BareName(..)
, Name(..)
, ModRef(..)
, Info(..)
, Code(..)
, Parsed(..)
, noInfo

  -- * Capabilities, verifiers and gas
, SigCapability(..)
, VerifierName(..)
, Verifier(..)
, ParsedVerifierProof(..)
, Gas(..)
) where

import Control.Applicative
import Control.Lens (Prism', prism')

import Data.Aeson hiding (Object, (<?>))
import qualified Data.Aeson as A
import qualified Data.Aeson.KeyMap as A
import Data.Aeson.Types (Parser)
import qualified Data.Attoparsec.Text as AP
import Data.Char (toLower)
import Data.Decimal (Decimal)
import qualified Data.HashSet as HS
import Data.Int (Int64)
import Data.List (sort)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.String (IsString(..))
import Data.Text (Text, unpack)
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8)
import Data.Vector (Vector)
import qualified Data.Vector as V

import GHC.Generics (Generic, Rep)

import Pact.Time (UTCTime, parseTime)

import Text.Parser.Char (CharParsing, digit, letter, oneOf)
import Text.Parser.Combinators ((<?>), eof)
import Text.Parser.Token (IdentifierStyle(..), TokenParsing, dot, ident)
import Text.Parser.Token.Highlight (Highlight(ReservedIdentifier, Symbol))
import Text.Read (readMaybe)
import Text.Trifecta.Delta (Delta(..))

-- -------------------------------------------------------------------------- --
-- Generic JSON helpers (Pact.Types.Util)

lensyParseJSON
    :: (Generic a, GFromJSON Zero (Rep a)) => Int -> Value -> Parser a
lensyParseJSON n = genericParseJSON (lensyOptions n)

lensyOptions :: Int -> Options
lensyOptions n = defaultOptions { fieldLabelModifier = lensyConstructorToNiceJson n }

lensyConstructorToNiceJson :: Int -> String -> String
lensyConstructorToNiceJson n fieldName = firstToLower $ drop n fieldName
  where
    firstToLower (c:cs) = toLower c : cs
    firstToLower _ = error $ "lensyConstructorToNiceJson: bad arguments: " ++ show (n,fieldName)

-- -------------------------------------------------------------------------- --
-- Parser style (Pact.Types.Parser)

symbols :: CharParsing m => m Char
symbols = oneOf "%#+-_&$@<>=^?*!|/~"

style :: CharParsing m => IdentifierStyle m
style = IdentifierStyle "atom"
        (letter <|> symbols)
        (letter <|> digit <|> symbols)
        (HS.fromList ["true","false"])
        Symbol
        ReservedIdentifier

-- -------------------------------------------------------------------------- --
-- Info (Pact.Types.Info)

-- | Code location, length from parsing.
data Parsed = Parsed {
  _pDelta :: !Delta,
  _pLength :: !Int
  } deriving (Eq,Show,Ord,Generic)

newtype Code = Code { _unCode :: Text }
  deriving (Eq,Ord,Generic)
  deriving newtype (FromJSON)

instance Show Code where show = T.unpack . _unCode

-- | Pact 4's @renderCompactString@ applied to a 'Code': its @Pretty@ instance
-- truncates the code to 30 characters plus @"..."@, the text renderer joins
-- lines with @line@, and Pact's really-compact layout always takes the flat
-- alternative of a @line@, which is a single space.
renderCompactCode :: Code -> String
renderCompactCode (Code c) = T.unpack $ T.intercalate " " $ T.splitOn "\n" truncated
  where
    maxLen = 30
    truncated
        | T.compareLength c maxLen == GT = T.take maxLen c <> "..."
        | otherwise = c

-- | For parsed items, original code and parse info;
-- for runtime items, nothing
newtype Info = Info { _iInfo :: Maybe (Code,Parsed) }
  deriving (Eq,Ord,Generic)

instance Show Info where
    show (Info Nothing) = ""
    show (Info (Just (r,_d))) = renderCompactCode r

noInfo :: Info
noInfo = Info Nothing

instance FromJSON Info where
  parseJSON Null = pure $ Info Nothing
  parseJSON v = withObject "Info" go v
    where
      go o = Info . Just <$>
        ((,) <$> o .: "c" <*> (o .: "d" >>= withArray "Delta" doParsed))
      doParsed d = parsed $ case V.length d of
        6 -> Directed <$> (encodeUtf8 <$> col 1) <*> col 2 <*> col 3 <*> col 4 <*> col 5
        5 -> Lines <$> col 1 <*> col 2 <*> col 3 <*> col 4
        4 -> Tab <$> col 1 <*> col 2 <*> col 3
        3 -> Columns <$> col 1 <*> col 2
        _ -> fail "Delta: invalid JSON"
        where col :: FromJSON v => Int -> Parser v
              col i = parseJSON (d V.! i)
              parsed p = Parsed <$> p <*> col 0

-- -------------------------------------------------------------------------- --
-- Names (Pact.Types.Names)

newtype NamespaceName = NamespaceName { _namespaceName :: Text }
  deriving (Eq, Ord, Show, Generic)
  deriving newtype (FromJSON)

data ModuleName = ModuleName
  { _mnName      :: Text
  , _mnNamespace :: Maybe NamespaceName
  } deriving (Eq, Ord, Generic, Show)

instance FromJSON ModuleName where parseJSON = lensyParseJSON 3

data QualifiedName = QualifiedName
  { _qnQual :: ModuleName
  , _qnName :: Text
  , _qnInfo :: Info
  } deriving (Generic,Show)

instance Eq QualifiedName where
  (QualifiedName a b _c) == (QualifiedName d e _f) =
    a == d && b == e
instance Ord QualifiedName where
  (QualifiedName a b _c) `compare` (QualifiedName d e _f) =
    (a,b) `compare` (d,e)

instance FromJSON QualifiedName where
  parseJSON = withText "QualifiedName" $ \t -> case parseQualifiedName noInfo t of
    Left s  -> fail s
    Right n -> return n

qualifiedNameParser :: (TokenParsing m, Monad m) => Info -> m QualifiedName
qualifiedNameParser i = do
  a <- ident style
  b <- dot *> ident style
  c <- optional (dot *> ident style)
  case c of
    Nothing -> return (QualifiedName (ModuleName a Nothing) b i) <?> "qualified name"
    Just c' -> return (QualifiedName (ModuleName b (Just . NamespaceName $ a)) c' i) <?> "namespaced qualified name"

parseQualifiedName :: Info -> Text -> Either String QualifiedName
parseQualifiedName i = AP.parseOnly (qualifiedNameParser i <* eof)

data BareName = BareName
  { _bnName :: Text
  , _bnInfo :: Info
  } deriving (Generic,Eq,Show)

-- | A named reference from source.
--
-- Pact 4 also has constructors for dynamic and fully qualified names. No JSON
-- decoder produces either (the 'Name' parser yields a qualified or a bare
-- name), so they are left out; the instances below are Pact 4's, restricted to
-- the two remaining constructors.
data Name
  = QName QualifiedName
  | Name BareName
  deriving (Generic, Show)

instance FromJSON Name where
  parseJSON = withText "Name" $ \t -> case parseName noInfo t of
    Left s  -> fail s
    Right n -> return n

parseName :: Info -> Text -> Either String Name
parseName i = AP.parseOnly (nameParser i <* eof)

nameParser :: (TokenParsing m, Monad m) => Info -> m Name
nameParser i = (QName <$> qualifiedNameParser i <?> "qualifiedName") <|>
               (Name <$> bareNameParser <?> "bareName")
  where
    bareNameParser = BareName <$> ident style <*> pure i

instance Eq Name where
  (QName (QualifiedName a b _)) == (QName (QualifiedName c d _)) =
    (a,b) == (c,d)
  (Name (BareName a _)) == (Name (BareName b _)) =
    a == b
  _ == _ = False
instance Ord Name where
  (QName (QualifiedName a b _)) `compare` (QName (QualifiedName c d _)) =
    (a,b) `compare` (c,d)
  (Name (BareName a _)) `compare` (Name (BareName b _)) =
    a `compare` b
  Name {} `compare` _ = LT
  QName {} `compare` Name {} = GT

-- -------------------------------------------------------------------------- --
-- Literal (Pact.Types.Exp, Pact.Types.Codec)

data Literal =
    LString { _lString :: !Text } |
    LInteger { _lInteger :: !Integer } |
    LDecimal { _lDecimal :: !Decimal } |
    LBool { _lBool :: !Bool } |
    LTime { _lTime :: !UTCTime }
        deriving (Eq,Generic,Ord,Show)

instance FromJSON Literal where
  parseJSON n@Number{} = LDecimal <$> decodeDecimal n
  parseJSON (String s) = pure $ LString s
  parseJSON (Bool b) = pure $ LBool b
  parseJSON o@A.Object {} =
    (LInteger <$> decodeInteger o) <|>
    (LTime <$> decodeTime o) <|>
    (LDecimal <$> decodeDecimal o)
  parseJSON _t = fail "Literal parse failed"

-- | The decoder of Pact 4's @integerCodec@.
decodeInteger :: Value -> Parser Integer
decodeInteger = withObject "Integer" $ \o -> do
  s <- o .: field
  case s of
    Number n -> return (round n)
    String n -> case readMaybe (unpack n) of
      Just i -> return i
      Nothing -> fail $ "Invalid integer value: " ++ show s
    _ -> fail $ "Invalid integer value: " ++ show s
  where
    field = "int"

-- | The decoder of Pact 4's @decimalCodec@.
decodeDecimal :: Value -> Parser Decimal
decodeDecimal (Number n) = return $ fromRational $ toRational n
decodeDecimal (A.Object o) = o .: "decimal" >>= \s -> case readMaybe (unpack s) of
  Just d -> return d
  Nothing -> fail $ "Invalid decimal value: " ++ show s
decodeDecimal v = fail $ "Invalid decimal value: " ++ show v

-- | The decoder of Pact 4's @timeCodec@.
decodeTime :: Value -> Parser UTCTime
decodeTime = withObject "time" $ \o ->
  (o .: field >>= mkTime pactISO8601Format) <|>
  (o .: highprec >>= mkTime highPrecFormat)
  where
    mkTime :: String -> String -> Parser UTCTime
    mkTime fmt v = case parseTime fmt v of
      Just t -> return t
      Nothing -> fail $ "Invalid time value, expected " ++ fmt
    field = "time"
    highprec = "timep"

pactISO8601Format :: String
pactISO8601Format = "%Y-%m-%dT%H:%M:%SZ"

highPrecFormat :: String
highPrecFormat = "%Y-%m-%dT%H:%M:%S.%vZ"

-- -------------------------------------------------------------------------- --
-- Object maps (Pact.Types.Term)

-- | Label type for objects.
newtype FieldKey = FieldKey Text
  deriving (Show,Eq,Ord,Generic)
  deriving newtype (IsString)

-- | Simple dictionary for object values.
newtype ObjectMap v = ObjectMap { _objectMap :: M.Map FieldKey v }
  deriving (Eq,Ord,Show,Functor,Foldable,Traversable,Generic)

-- | O(n) conversion to list. Adapted from 'M.toAscList'
objectMapToListWith :: (FieldKey -> v -> r) -> ObjectMap v -> [r]
objectMapToListWith f (ObjectMap m) = M.foldrWithKey (\k x xs -> (f k x):xs) [] m

instance FromJSON v => FromJSON (ObjectMap v) where
  parseJSON v = flip (withObject "ObjectMap") v $ \_ ->
    ObjectMap . M.mapKeys FieldKey <$> parseJSON v
  {-# INLINE parseJSON #-}

-- -------------------------------------------------------------------------- --
-- Keysets (Pact.Types.KeySet)

-- | Public key in UTF8 encoded textual format
newtype PublicKeyText = PublicKeyText { _pubKey :: T.Text }
  deriving (Eq,Ord,Generic,Show)

instance FromJSON PublicKeyText where
  parseJSON = withText "PublicKey" (return . PublicKeyText)

-- | KeySet pairs keys with a predicate function name.
data KeySet = KeySet
  { _ksKeys :: !(Set PublicKeyText)
  , _ksPredFun :: !Name
  } deriving (Eq,Generic,Show,Ord)

-- | allow `{ "keys": [...], "pred": "..." }`, `{ "keys": [...] }`, and just `[...]`,
-- | the latter cases defaulting to "keys-all"
instance FromJSON KeySet where
    parseJSON v = withObject "KeySet" keyListPred v <|> keyListOnly
      where
        defPred = Name (BareName "keys-all" noInfo)

        keyListPred o = KeySet
          <$> o .: "keys"
          <*> (fromMaybe defPred <$> o .:? "pred")

        keyListOnly = KeySet
          <$> parseJSON v
          <*> pure defPred

data KeySetName
  = KeySetName
  { _ksnName :: Text
  , _ksnNamespace :: Maybe NamespaceName
  } deriving (Eq, Ord, Show, Generic)

instance FromJSON KeySetName where
  parseJSON v =
    newKs v <|> oldKs v
    where
    oldKs = withText "KeySetName" (pure . (`KeySetName` Nothing))
    newKs =
      withObject "KeySetName" $ \o -> KeySetName
        <$> o .: "ksn"
        <*> (fromMaybe Nothing <$> o .:? "ns")

-- -------------------------------------------------------------------------- --
-- Guards (Pact.Types.Term)

newtype PactId = PactId Text
  deriving (Eq,Ord,Show,Generic)
  deriving newtype (FromJSON)

data PactGuard = PactGuard
  { _pgPactId :: !PactId
  , _pgName :: !Text
  } deriving (Eq,Generic,Show,Ord)

instance FromJSON PactGuard where parseJSON = lensyParseJSON 3

data ModuleGuard = ModuleGuard
  { _mgModuleName :: !ModuleName
  , _mgName :: !Text
  } deriving (Eq,Generic,Show,Ord)

instance FromJSON ModuleGuard where parseJSON = lensyParseJSON 3

data UserGuard a = UserGuard
  { _ugFun :: !Name
  , _ugArgs :: ![a]
  } deriving (Eq,Generic,Show,Functor,Foldable,Traversable,Ord)

instance FromJSON a => FromJSON (UserGuard a) where parseJSON = lensyParseJSON 3

-- | Capture a capability to be required as a guard,
-- with option to be further constrained to a defpact execution context.
data CapabilityGuard n = CapabilityGuard
    { _cgName :: !QualifiedName
    , _cgArgs :: ![n]
    , _cgPactId :: !(Maybe PactId)
    }
  deriving (Eq,Show,Generic,Functor,Foldable,Traversable,Ord)

instance FromJSON a => FromJSON (CapabilityGuard a) where
  parseJSON = lensyParseJSON 1
  {-# INLINE parseJSON #-}

data Guard a
  = GPact !PactGuard
  | GKeySet !KeySet
  | GKeySetRef !KeySetName
  | GModule !ModuleGuard
  | GUser !(UserGuard a)
  | GCapability !(CapabilityGuard a)
  deriving (Eq,Show,Generic,Functor,Foldable,Traversable,Ord)

keyNamef :: A.Key
keyNamef = "keysetref"

-- | The JSON properties a guard is classified by. The derived 'Ord' (the
-- constructor order) is what the classification sorts by.
data GuardProperty
  = GuardArgs
  | GuardCgArgs
  | GuardCgName
  | GuardCgPactId
  | GuardFun
  | GuardKeys
  | GuardKeysetref
  | GuardKsn
  | GuardModuleName
  | GuardName
  | GuardNs
  | GuardPactId
  | GuardPred
  | GuardUnknown !String
  deriving (Show, Eq, Ord)

ungprop :: IsString a => Eq a => Show a => a -> GuardProperty
ungprop "args" = GuardArgs
ungprop "cgArgs" = GuardCgArgs
ungprop "cgName" = GuardCgName
ungprop "cgPactId" = GuardCgPactId
ungprop "fun" = GuardFun
ungprop "keys" = GuardKeys
ungprop "keysetref" = GuardKeysetref
ungprop "ksn" = GuardKsn
ungprop "moduleName" = GuardModuleName
ungprop "name" = GuardName
ungprop "ns" = GuardNs
ungprop "pactId" = GuardPactId
ungprop "pred" = GuardPred
ungprop t = GuardUnknown (show t)

-- | A guard is recognised only by its exact set of properties.
instance FromJSON a => FromJSON (Guard a) where
  parseJSON v = case props v of
    [GuardKeys, GuardPred] -> GKeySet <$> parseJSON v
    [GuardKeysetref] -> flip (withObject "KeySetRef") v $ \o ->
        GKeySetRef <$> o .: keyNamef
    [GuardName, GuardPactId] -> GPact <$> parseJSON v
    [GuardModuleName, GuardName] -> GModule <$> parseJSON v
    [GuardArgs, GuardFun] -> GUser <$> parseJSON v
    [GuardCgArgs, GuardCgName, GuardCgPactId] -> GCapability <$> parseJSON v
    -- Pact 4 also renders the value into this message; every caller discards
    -- the message.
    _ -> fail $ "unexpected properties for Guard: " <> show (props v)
   where
    props (A.Object o) = sort $ ungprop <$> A.keys o
    props _ = []
  {-# INLINEABLE parseJSON #-}

-- -------------------------------------------------------------------------- --
-- Module references (Pact.Types.Term)

-- | A reference to a module or interface.
data ModRef = ModRef
    { _modRefName :: !ModuleName
      -- ^ Fully-qualified module name.
    , _modRefSpec :: !(Maybe [ModuleName])
      -- ^ Specification: for modules, 'Just' implemented interfaces;
      -- for interfaces, 'Nothing'.
    , _modRefInfo :: !Info
    } deriving (Eq,Show,Generic)

instance FromJSON ModRef where parseJSON = lensyParseJSON 4

instance Ord ModRef where
  (ModRef a b _) `compare` (ModRef c d _) = (a,b) `compare` (c,d)

-- -------------------------------------------------------------------------- --
-- PactValue (Pact.Types.PactValue)

-- | Pact 4 compiles this type with @StrictData@; the fields are strict here.
data PactValue
  = PLiteral !Literal
  | PList !(Vector PactValue)
  | PObject !(ObjectMap PactValue)
  | PGuard !(Guard PactValue)
  | PModRef !ModRef
  deriving (Eq,Show,Generic,Ord)

-- | The decoder order is part of the semantics: a JSON object is tried as a
-- literal, then as a guard, then as a module reference, and is a plain object
-- only if all of those fail.
instance FromJSON PactValue where
  parseJSON v =
    (PLiteral <$> parseJSON v) <|>
    (PList <$> parseJSON v) <|>
    (PGuard <$> parseJSON v) <|>
    (PModRef <$> (parseNoInfo v <|> parseJSON v)) <|>
    (PObject <$> parseJSON v)
    where
      parseNoInfo = withObject "ModRef" $ \o -> ModRef
        <$> o .: "refName"
        <*> o .: "refSpec"
        <*> (fromMaybe noInfo <$> o .:? "refInfo")

_PLiteral :: Prism' PactValue Literal
_PLiteral = prism' PLiteral $ \case
    PLiteral l -> Just l
    _ -> Nothing

-- -------------------------------------------------------------------------- --
-- Capabilities and verifiers (Pact.Types.Capability, Pact.Types.Verifier)

data SigCapability = SigCapability
  { _scName :: !QualifiedName
  , _scArgs :: ![PactValue]
  } deriving (Eq,Show,Generic,Ord)

instance FromJSON SigCapability where
  parseJSON = withObject "SigCapability" $ \o -> SigCapability
    <$> o .: "name"
    <*> o .: "args"

newtype VerifierName = VerifierName Text
  deriving newtype (Eq, Show, Ord)
  deriving stock Generic

data Verifier prf = Verifier
  { _verifierName :: VerifierName
  , _verifierProof :: prf
  , _verifierCaps :: [SigCapability]
  }
  deriving (Eq, Show, Generic, Ord, Functor, Foldable, Traversable)

newtype ParsedVerifierProof = ParsedVerifierProof PactValue
  deriving newtype (Eq, Show, Ord)
  deriving stock Generic

-- -------------------------------------------------------------------------- --
-- Gas (Pact.Types.Term)

-- | Pact 4's gas: a signed 64-bit count.
newtype Gas = Gas Int64
  deriving (Eq,Ord,Generic)
  deriving newtype (Num,Real,Integral,Enum)

instance Show Gas where show (Gas g) = show g
