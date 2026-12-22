{-# LANGUAGE OverloadedStrings #-}

-- | Tokens of SumSpec v1 (see the "Lexical" section of spec/grammar.ebnf).
--
-- Every token parser skips the whitespace and @--@ comments after it,
-- so the parser only has to skip what comes before the first token.
module SumSpec.Lexer
  ( Parser
  , failAt
  , spaceConsumer
  , symbol
  , keyword
  , equals
  , inputColon
  , slash
  , upperName
  , typeName
  , lowerName
  , eventDefName
  , qualifiedEvent
  , dispatchOp
  , valueName
  , listLengthName
  , naming
  , annotationDecl
  , annotation
  , scanArguments
  , numberLiteral
  , stringLiteral
  , compareOp
  , additiveOp
  , timesOp
  , versionNumber
  , parens
  , brackets
  , braces
  ) where

import Control.Monad (void)
import Data.Char (isAsciiLower, isAsciiUpper, isDigit, isSpace)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Void (Void)
import SumSpec.Syntax
  ( Annotation (..)
  , ArithOp (..)
  , CompareOp (..)
  , Literal (..)
  , Name (..)
  )
import SumSpec.Version (LanguageVersion (..))
import Text.Megaparsec
import Text.Megaparsec.Char (char, digitChar, space1)
import Text.Megaparsec.Char.Lexer qualified as L

type Parser = Parsec Void Text

-- | Fails with this message at another offset, earlier or later, without
-- moving there. Moving (with 'setOffset') would put the offset out of
-- step with the input, which shifts every position the parser reads
-- after recovering from the error.
failAt :: Int -> String -> Parser a
failAt offset message = parseError (FancyError offset (Set.singleton (ErrorFail message)))

-- | Skips whitespace and line comments.
spaceConsumer :: Parser ()
spaceConsumer = L.space space1 (L.skipLineComment "--") empty

lexeme :: Parser a -> Parser a
lexeme = L.lexeme spaceConsumer

symbol :: Text -> Parser Text
symbol = L.symbol spaceConsumer

-- | An input list starts with a single colon. Leave @::@ for a transition.
inputColon :: Parser ()
inputColon = lexeme (try (char ':' *> notFollowedBy (char ':'))) <?> "':' before event inputs"

-- | @/@ between shared paths, never the start of @//@, which starts a
-- guard.
slash :: Parser ()
slash = lexeme (try (char '/' *> notFollowedBy (char '/'))) <?> "'/'"

-- | A word of the language, such as @by@ in @[T by K]@. It isn't reserved:
-- it's read as a word only where the grammar expects it, and not when a
-- letter or digit follows (@byX@).
keyword :: Text -> Parser ()
keyword word = lexeme (try (chunk word *> notFollowedBy (satisfy isIdentChar)))

-- | The @=@ of a type definition. Tokens are matched longest first, and
-- @=>@ is another token, so @=@ isn't followed by @>@.
equals :: Parser ()
equals = lexeme (try (char '=' *> notFollowedBy (char '>'))) <?> "'='"

-- | A type or variant name: @UPPER@.
upperName :: Parser Name
upperName = identifier isAsciiUpper <?> "type or variant name"

-- | A type name: @UPPER@, or @QUPPER@, a type of a base spec written with
-- its qualifier (@core.Todos@), one token.
typeName :: Parser Name
typeName =
  lexeme (try (qualified isAsciiUpper) <|> rawIdentifier isAsciiUpper)
    <?> "type or variant name"

-- | A plain event name: @LOWER@, not followed by a @.@.
lowerName :: Parser Name
lowerName = unqualified <?> "event name"

-- | The name of an event definition: @LOWER@, or @QLOWER@ for a reaction
-- to an event of a base spec (@core.clearCompleted@).
eventDefName :: Parser Name
eventDefName = lexeme (try (qualified isAsciiLower) <|> rawUnqualified) <?> "event name"

-- | An event named after @>>@: @Right@ an event of a base spec, @QLOWER@
-- (@core.clearCompleted@), or @Left@ a plain @LOWER@, which the parser
-- reports at its start.
qualifiedEvent :: Parser (Either Name Name)
qualifiedEvent =
  lexeme
    ( do
        Name pos q <- rawIdentifier isAsciiLower
        choice
          [ (\(Name _ e) -> Right (Name pos (q <> "." <> e)))
              <$> (char '.' *> rawIdentifier isAsciiLower)
          , pure (Left (Name pos q))
          ]
    )
    <?> "event of a base spec, such as core.e"

-- | A name for a value in a pattern: @LOWER@, not followed by a @.@ (that
-- is a qualified name).
valueName :: Parser Name
valueName = unqualified <?> "value name"

-- | The binding in @xs.len@, with no whitespace around the dot.
listLengthName :: Parser Name
listLengthName = try $ do
  name <- rawIdentifier isAsciiLower
  _ <- char '.'
  keyword "len"
  pure name

-- | @LOWER.X@ with no space around the @.@: the qualifier and a name whose
-- first letter satisfies the test, as one name at the qualifier's position.
qualified :: (Char -> Bool) -> Parser Name
qualified isFirst = do
  Name pos q <- rawIdentifier isAsciiLower
  _ <- char '.'
  Name _ local <- rawIdentifier isFirst
  pure (Name pos (q <> "." <> local))

unqualified :: Parser Name
unqualified = lexeme rawUnqualified

rawUnqualified :: Parser Name
rawUnqualified = try (rawIdentifier isAsciiLower <* notFollowedBy (char '.'))

-- | @>>@, before the event a transition fires.
dispatchOp :: Parser ()
dispatchOp = void (symbol ">>")

-- | @#x@, naming the value of the pattern before it. One token: no space
-- between the @#@ and the name.
naming :: Parser Name
naming = lexeme (char '#' *> (rawIdentifier isAsciiLower <?> "name right after #"))

-- | @\@name@, as declared in @__annotations@: one token, no space between
-- the @\@@ and the name. The name is kept without the @\@@, at the
-- position of the @\@@.
annotationDecl :: Parser Name
annotationDecl = lexeme rawAnnotationName

rawAnnotationName :: Parser Name
rawAnnotationName = do
  pos <- getSourcePos
  _ <- char '@'
  Name _ text <- rawIdentifier isAsciiLower <?> "annotation name right after @"
  pure (Name pos text)

-- | @\@name args@: an annotation and its arguments, which are opaque text
-- (see 'scanArguments'). This is the one place where a line break matters.
annotation :: Parser Annotation
annotation = do
  name <- rawAnnotationName
  start <- getOffset
  rest <- getInput
  case scanArguments (T.unpack rest) of
    Left (at, message) ->
      failAt (start + at) (message <> " in the arguments of @" <> T.unpack (nameText name))
    Right (used, args) -> do
      _ <- takeP Nothing used
      spaceConsumer
      pure (Annotation name (T.pack args))

-- | Reads the arguments of an annotation: the characters up to the end of
-- the line, a @--@ comment, or one of @\@ = | * ::@ or a closing bracket,
-- outside brackets. Brackets nest and may span lines, and a string is one
-- unit. Gives how many characters it read and the arguments, with comments
-- dropped and each run of whitespace made one space; or the offset and
-- message of an error. A bracket left open is reported at the outermost
-- one, where the arguments began to run on.
scanArguments :: String -> Either (Int, String) (Int, String)
scanArguments = go 0 [] [] False
  where
    -- n: characters read; stack: the open brackets, innermost first, as
    -- (closer, opener, offset); out: the arguments so far, reversed;
    -- space: whitespace was read since the last character kept.
    go
      :: Int
      -> [(Char, Char, Int)]
      -> String
      -> Bool
      -> String
      -> Either (Int, String) (Int, String)
    go n stack out space input = case input of
      []
        | (_, opener, at) : _ <- reverse stack -> Left (at, "unclosed " <> [opener])
        | otherwise -> done
      '-' : '-' : rest
        | null stack -> done
        | otherwise ->
            let (comment, rest') = break (== '\n') rest
            in  go (n + 2 + length comment) stack out True rest'
      c : rest
        | c == '\n', null stack -> done
        | isSpace c -> go (n + 1) stack out True rest
      ':' : ':' : _ | null stack -> done
      c : _ | null stack, c `elem` ("@|*=)]}" :: String) -> done
      '"' : rest ->
        let (text, rest') = break (\x -> x == '"' || x == '\n') rest
        in  case rest' of
              '"' : rest'' ->
                go (n + 2 + length text) stack (keep ('"' : text <> "\"")) False rest''
              _ -> Left (n, "unclosed string")
      c : rest
        | Just closer <- lookup c [('(', ')'), ('[', ']'), ('{', '}')] ->
            go (n + 1) ((closer, c, n) : stack) (keep [c]) False rest
      c : rest
        | c `elem` (")]}" :: String) -> case stack of
            (closer, _, _) : outer
              | c == closer -> go (n + 1) outer (keep [c]) False rest
            (closer, opener, _) : _ ->
              Left (n, "expected " <> [closer] <> " to close " <> [opener])
            [] -> done
      c : rest -> go (n + 1) stack (keep [c]) False rest
      where
        done = Right (n, reverse out)
        keep chars = reverse chars <> (if space && not (null out) then ' ' : out else out)

identifier :: (Char -> Bool) -> Parser Name
identifier = lexeme . rawIdentifier

rawIdentifier :: (Char -> Bool) -> Parser Name
rawIdentifier isFirst = do
  pos <- getSourcePos
  first <- satisfy isFirst
  rest <- takeWhileP Nothing isIdentChar
  pure (Name pos (T.cons first rest))

isIdentChar :: Char -> Bool
isIdentChar c = isAsciiUpper c || isAsciiLower c || isDigit c

-- | A language version, @major.minor@, written as one token (@1.0@).
versionNumber :: Parser LanguageVersion
versionNumber =
  lexeme (LanguageVersion <$> L.decimal <* char '.' <*> L.decimal)
    <?> "version number such as 1.0"

-- | An integer (@15@, @-1@) or a decimal (@1.5@): the @-@ touches the digits,
-- and a decimal has digits after the dot.
numberLiteral :: Parser (SourcePos, Literal)
numberLiteral = lexeme $ do
  pos <- getSourcePos
  sign <- maybe "" T.singleton <$> optional (try (char '-' <* lookAhead digitChar))
  whole <- takeWhile1P (Just "digit") isDigit
  fraction <- optional (try (char '.' *> takeWhile1P (Just "digit") isDigit))
  pure . (,) pos $ case fraction of
    Nothing -> LitInt (read (T.unpack (sign <> whole)))
    Just digits -> LitDecimal (sign <> whole <> "." <> digits)

-- | @"text"@: no escapes, so no quote or line break inside.
stringLiteral :: Parser (SourcePos, Literal)
stringLiteral = lexeme $ do
  pos <- getSourcePos
  _ <- char '"'
  text <- takeWhileP Nothing (\c -> c /= '"' && c /= '\n')
  _ <- char '"' <?> "closing quote"
  pure (pos, LitText text)

-- | @==@, @!=@, @<=@, @>=@, @<@ or @>@, longest first.
compareOp :: Parser CompareOp
compareOp =
  lexeme
    ( choice
        [ OpLe <$ chunk "<="
        , OpGe <$ chunk ">="
        , OpEq <$ chunk "=="
        , OpNe <$ chunk "!="
        , OpLt <$ char '<'
        , OpGt <$ try (char '>' <* notFollowedBy (char '>'))
        ]
    )
    <?> "comparison operator"

-- | @+@ or @-@ between two values, with its position. A @-@ is never the
-- start of @->@ (or of @--@, which the space before it already skipped).
additiveOp :: Parser (SourcePos, ArithOp)
additiveOp =
  lexeme
    ( (,)
        <$> getSourcePos
        <*> choice
          [ OpAdd <$ char '+'
          , OpSub <$ try (char '-' <* notFollowedBy (char '>' <|> char '-'))
          ]
    )
    <?> "\"+\" or \"-\""

-- | @*@ between two values, inside parentheses, with its position.
timesOp :: Parser (SourcePos, ArithOp)
timesOp = lexeme ((,) <$> getSourcePos <*> (OpMul <$ char '*')) <?> "\"*\""

parens, brackets, braces :: Parser a -> Parser a
parens = between (symbol "(") (symbol ")")
brackets = between (symbol "[") (symbol "]")
braces = between (symbol "{") (symbol "}")
