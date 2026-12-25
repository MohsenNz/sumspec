{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Parser for SumSpec v1. Each parser follows the rule of the same name
-- in spec/grammar.ebnf.
module SumSpec.Parser
  ( parseSpec
  , DeclarationBlock (..)
  , parseDeclarationBlock
  , parseSpecLocated
  , parseSpecPartial
  , specBlockSpans
  , BlockSpan (..)
  , ParseError
  , renderParseError
  , scanArguments
  ) where

import Control.Monad (unless, void, when)
import Data.Bifunctor qualified as B
import Data.Functor (($>))
import Data.List (elemIndex, intercalate)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Maybe (fromMaybe, isJust)
import Data.Semigroup (sconcat)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Void (Void)
import SumSpec.Lexer
import SumSpec.Syntax
import SumSpec.Version
import Text.Megaparsec hiding (ParseError)
import Text.Megaparsec qualified as M
import Text.Megaparsec.Char (char)

type ParseError = ParseErrorBundle Text Void

-- | Parses a whole spec. The file path is used only in error messages.
-- The error holds every parse error found (see 'parseSpecPartial').
parseSpec :: FilePath -> Text -> Either ParseError Spec
parseSpec file source = do
  (parsed, errors) <- parseSpecPartial file source
  maybe (Right parsed) Left errors

-- | Parses a spec and goes on after an error in a definition: it skips to
-- the next line that starts a definition (see 'skipDefinition') and reads
-- on. Gives the definitions that parsed and every error, or only the
-- error when the version header or the header blocks don't parse.
parseSpecPartial :: FilePath -> Text -> Either ParseError (Spec, Maybe ParseError)
parseSpecPartial file source = fst <$> parseLocated file source

-- | Start offsets of the header blocks and definitions, in source order.
-- The optional version and leading comments precede the first offset.
parseSpecLocated :: FilePath -> Text -> Either ParseError (Spec, [Int])
parseSpecLocated file source = do
  ((parsed, errors), blocks) <- parseLocated file source
  maybe (Right (parsed, map fst blocks)) Left errors

type LocatedBlock = (Int, BlockSpan)

parseLocated
  :: FilePath -> Text -> Either ParseError ((Spec, Maybe ParseError), [LocatedBlock])
parseLocated file source =
  case parse (spaceConsumer *> spec) file source of
    Left err -> Left err
    Right ((parsed, []), blocks) -> Right ((parsed, Nothing), blocks)
    Right ((parsed, e : es), blocks) -> Right ((parsed, Just (ParseErrorBundle (e :| es) posState)), blocks)
  where
    posState =
      PosState
        { pstateInput = source
        , pstateOffset = 0
        , pstateSourcePos = initialPos file
        , pstateTabWidth = defaultTabWidth
        , pstateLinePrefix = ""
        }

-- | Renders an error with its line, column and the offending source line.
renderParseError :: ParseError -> String
renderParseError = errorBundlePretty

-- | A header block or definition's inclusive, one-based line span.
data BlockSpan = BlockSpan
  { blockStartLine :: Int
  , blockEndLine :: Int
  , blockIsImports :: Bool
  }

-- | Spans of the header blocks and definitions that parsed, in source order.
specBlockSpans :: FilePath -> Text -> [BlockSpan]
specBlockSpans file = either (const []) (map snd . snd) . parse (spaceConsumer *> spec) file

withBlock :: Parser a -> Parser (a, LocatedBlock)
withBlock parser = do
  offset <- getOffset
  start <- unPos . sourceLine <$> getSourcePos
  (source, result) <- match parser
  -- The last token consumes trailing whitespace and comments. Leave those
  -- lines outside the fold so they can introduce the next definition.
  let
    trailing line = T.null line || "--" `T.isPrefixOf` line
    end =
      start + length (dropWhile (trailing . T.stripStart) (reverse (T.lines source))) - 1
  pure (result, (offset, BlockSpan start end False))

-- Blocks and definitions share one ordered stream. Keep the last section
-- while recovering from malformed definitions, so the editor can still
-- use later definitions and their original locations.
spec :: Parser ((Spec, [M.ParseError Text Void]), [LocatedBlock])
spec = do
  version <- optional versionHeader
  go [] (initial version) Nothing
  where
    initial version =
      Spec
        { specVersion = version
        , specModule = False
        , specUses = []
        , specImports = []
        , specAtomics = []
        , specEvents = []
        , specAnnotations = Nothing
        , specInputs = Nothing
        , specPatterns = Nothing
        , specGuards = Nothing
        , specPathDefs = Nothing
        , specConsts = Nothing
        , specDefinitions = []
        }
    go seen current previous = do
      saved <- getParserState
      let offset = stateOffset saved
      nextBlock <- optional (withBlock (headerBlock current))
      case nextBlock of
        Just ((section, updated), (start, info)) -> do
          when (section `elem` seen) $ failAt offset (section <> " is written twice")
          checkSection current offset seen section
          let block = (start, info {blockIsImports = section `elem` ["__imports", "__uses"]})
          B.second (block :) <$> go (section : seen) updated Nothing
        Nothing -> do
          case filter (`notElem` seen) ("__atomics" : ["__events" | not (specModule current)]) of
            [] -> pure ()
            missing ->
              failAt
                offset
                ("missing " <> intercalate " and " missing <> ": the header blocks come first")
          next <-
            withRecovery
              (\err -> Left <$> recover previous offset err)
              (Right <$> ((Nothing <$ eof) <|> (Just <$> withBlock definition)))
          case next of
            Right Nothing -> pure ((current {specDefinitions = reverse (specDefinitions current)}, []), [])
            Right (Just (d, block)) -> do
              let section = case d of
                    DefInit {} -> "__init"
                    DefEvent {} -> "event definitions"
                    _ -> "type definitions"
              checkSection current offset seen section
              let
                updated = current {specDefinitions = d : specDefinitions current}
                seen' = if section `elem` seen then seen else section : seen
              B.second (block :) <$> go seen' updated (Just saved)
            Left err -> B.first (B.second (err :)) <$> go seen current Nothing
    checkSection current offset seen section
      | specModule current
      , section
          `elem` ["__imports", "__events", "__init", "__inputs", "__paths", "event definitions"] =
          failAt offset (section <> " cannot appear in a stateless module")
      | otherwise = checkOrder offset seen section
    -- An error at the very start of a definition has lost the hints of
    -- the one before it ('withRecovery' catches it before they are
    -- added), so it would not say what could have continued that
    -- definition. Parse the previous definition again, followed by this
    -- one, to get the error with them.
    recover previous start err = do
      here <- getParserState
      full <- case previous of
        Just state | errorOffset err == start -> do
          setParserState state
          result <- observing (definition *> optional definition *> eof)
          setParserState here
          pure (either id (const err) result)
        _ -> pure err
      full <$ skipDefinition start

-- | Skips to the next line that starts a definition: one whose first
-- character is not a space and doesn't start a comment. Every example
-- starts its definitions in the first column and indents the lines that
-- continue them. Moves on by a line at least, unless the error is at the
-- start of a line past the definition's start, which may be the next
-- definition.
skipDefinition :: Int -> Parser ()
skipDefinition start = do
  offset <- getOffset
  column <- unPos . sourceColumn <$> getSourcePos
  when (offset == start || column /= 1) skipLine
  skipMany (notFollowedBy (boundary <|> eof) *> skipLine)
  where
    skipLine = takeWhileP Nothing (/= '\n') *> void (optional (char '\n'))
    boundary = void (satisfy (\c -> c /= ' ' && c /= '\t' && c /= '\n' && c /= '\r' && c /= '-'))

-- version_header = "__version" , VERSION ;
--
-- A version this sumspec doesn't implement stops parsing here, so the
-- error names the version instead of some later syntax it can't read.
versionHeader :: Parser LanguageVersion
versionHeader = do
  _ <- symbol "__version"
  offset <- getOffset
  version <- versionNumber
  unless (isSupported version) $
    failAt offset $
      "this spec is for SumSpec "
        <> renderVersion version
        <> ", but this sumspec supports "
        <> supported
  pure version
  where
    supported
      | defaultVersion == latestVersion = renderVersion latestVersion
      | otherwise = renderVersion defaultVersion <> " to " <> renderVersion latestVersion

-- Check adjacent sections, including when optional sections were skipped.
checkOrder :: Int -> [String] -> String -> Parser ()
checkOrder offset (previous : _) current
  | elemIndex current order < elemIndex previous order =
      failAt offset (current <> " must come before " <> previous)
  where
    order =
      [ "__module"
      , "__uses"
      , "__imports"
      , "__annotations"
      , "__atomics"
      , "__events"
      , "__init"
      , "type definitions"
      , "__inputs"
      , "__consts"
      , "__paths"
      , "__patterns"
      , "__guards"
      , "event definitions"
      ]
checkOrder _ _ _ = pure ()

headerBlock :: Spec -> Parser (String, Spec)
headerBlock current =
  choice
    [ hidden (header "__module" (keyword "__module") (const current {specModule = True}))
    , hidden (header "__uses" (importsBlock "__uses") (\i -> current {specUses = i}))
    , header "__imports" (importsBlock "__imports") (\i -> current {specImports = i})
    , header "__annotations" annotationsBlock (\a -> current {specAnnotations = Just a})
    , header "__atomics" atomicsBlock (\a -> current {specAtomics = a})
    , header "__events" eventsBlock (\e -> current {specEvents = e})
    , group "__inputs" typeDef (\ts -> current {specInputs = Just ts})
    , group "__consts" constDef (\cs -> current {specConsts = Just cs})
    , group "__paths" pathDef (\ps -> current {specPathDefs = Just ps})
    , hidden (group "__guards" guardDef (\gs -> current {specGuards = Just gs}))
    , group "__patterns" patternDef (\ps -> current {specPatterns = Just ps})
    , hidden $ do
        start <- getOffset
        keyword "__version"
        failAt start "__version must be the first declaration"
    ]
  where
    header name parser set = (name,) . set <$> parser
    group name entry = header name (declarations (T.pack name) entry)

-- The block bounds delimit both the preceding type and its last entry in the outline.
declarations :: Text -> Parser a -> Parser ((SourcePos, SourcePos), [a])
declarations word entry = do
  start <- getSourcePos
  keyword word
  braces $ do
    entries <- many entry
    end <- getSourcePos
    pure ((start, end), entries)

-- Keep the source slices for the formatter, including trailing comments.
data DeclarationBlock = DeclarationBlock Text [(Text, Definition)] Text

parseDeclarationBlock :: FilePath -> Text -> Either ParseError DeclarationBlock
parseDeclarationBlock = parse $ do
  (opening, entry) <-
    match $
      (keyword "__inputs" *> symbol "{" $> (DefType <$> typeDef))
        <|> (keyword "__guards" *> symbol "{" $> (DefGuard <$> guardDef))
        <|> (keyword "__patterns" *> symbol "{" $> (DefPattern <$> patternDef))
        <|> (keyword "__paths" *> symbol "{" $> (DefPath <$> pathDef))
        <|> (keyword "__consts" *> symbol "{" $> (DefConst <$> constDef))
  entries <- many (match entry)
  (closing, _) <- match (symbol "}")
  pure (DeclarationBlock opening entries closing)

-- imports_block = "__imports" , "{" , { import } , "}" ;
importsBlock :: Text -> Parser [Import]
importsBlock word = keyword word *> braces (many importEntry)

-- import = LOWER , STRING ;
importEntry :: Parser Import
importEntry = do
  name <- lowerName <?> "qualifier, such as core"
  (pos, file) <- stringLiteral <?> "file name in quotes"
  case file of
    LitText t -> pure (Import name pos t)
    _ -> empty

-- atomics_block = "__atomics" , "{" , { atomic } , "}" ;
atomicsBlock :: Parser [Atomic]
atomicsBlock = symbol "__atomics" *> braces (many atomic)

-- atomic = UPPER , [ "=" , primitive ] ;
atomic :: Parser Atomic
atomic = Atomic <$> upperName <*> optional (equals *> primitive)

-- primitive = "__int" | "__float" | "__text" ;
primitive :: Parser Primitive
primitive =
  choice [p <$ keyword (primitiveWord p) | p <- [minBound .. maxBound]]
    <?> "a primitive type (__int, __float or __text)"

-- events_block = "__events" , "{" , { LOWER } , "}" ;
eventsBlock :: Parser [Name]
eventsBlock = symbol "__events" *> braces (many lowerName)

-- annotations_block = "__annotations" , "{" , { ANNOTATION } , "}" ;
annotationsBlock :: Parser [Name]
annotationsBlock = symbol "__annotations" *> braces (many annotationDecl)

-- definition = init_state | type_def | event_def ;
definition :: Parser Definition
definition =
  choice
    [ uncurry DefInit <$> initState
    , DefEvent <$> eventDef
    , DefType <$> typeDef
    , hidden $ do
        start <- getOffset
        old <-
          choice [word <$ keyword (T.pack word) | word <- ["__pattern", "__path", "__const"]]
        failAt
          start
          ("move this declaration into the " <> old <> "s { ... } header and remove " <> old)
    ]

-- init_state = "__init" , "::" , pattern ;
initState :: Parser (Name, Pattern)
initState = do
  pos <- getSourcePos
  keyword "__init"
  _ <- symbol "::"
  (,) (Name pos "__init") <$> pattern

-- pattern_def = UPPER ,
--               [ "(" , LOWER , { "," , LOWER } , ")" ] , "=" ,
--               type_pattern ;
patternDef :: Parser PatternDef
patternDef = do
  name <- upperName
  params <- option [] (parens (sepBy1 (valueName <?> "parameter name") (symbol ",")))
  equals
  PatternDef name params <$> typePattern

-- path_def = UPPER , "=" , path , { "/" , path } ;
pathDef :: Parser PathDef
pathDef = do
  name <- upperName
  equals
  PathDef name <$> ((:|) <$> path <*> many (slash *> path))

-- type_path = type_step , { "/" , type_step } ;
typePath :: Parser (NonEmpty TypeStep)
typePath = (:|) <$> typeStep <*> many (slash *> typeStep)

-- type_step = type_name , [ "[" , projection_key , "]" ] , { "." , UPPER } ;
typeStep :: Parser TypeStep
typeStep = TypeStep <$> typeName <*> optional (brackets projectionKey) <*> variantSuffix

-- projection_key = path , { "/" , path } ;
projectionKey :: Parser ProjectionKey
projectionKey = do
  first <- path
  rest <- many (slash *> path)
  pure $ case (first, rest) of
    (n :| [], []) -> SiblingKey n
    _ -> BaseStateKey (first :| rest)

-- const_def = UPPER , "=" , type_name ,
--             ( "(" , literal , ")" | "." , UPPER ) ;
constDef :: Parser ConstDef
constDef = do
  name <- upperName
  equals
  ConstDef name <$> typeName <*> constValue
  where
    constValue =
      choice
        [ uncurry ConstLiteral <$> parens (numberLiteral <|> stringLiteral)
        , ConstVariant <$> (symbol "." *> upperName)
        ]

-- type_def = UPPER , [ "__from" , type_path ] , [ default ] ,
--            { annotation } , "=" , type_body ;
--
-- The default and the annotations of a newtype or a list may also follow
-- its body; they belong to the type either way. A type has one default.
typeDef :: Parser TypeDef
typeDef = do
  name <- upperName
  from <- optional (keyword "__from" *> typePath)
  before <- optional defaultValue
  notes <- many annotation
  equals
  offset <- getOffset
  (body, after, notes') <- typeBodyExpr
  dflt <- case (before, after) of
    (Just _, Just _) ->
      failAt offset $
        "a type has one default, and "
          <> T.unpack (nameText name)
          <> " has one after its name and one after its body; keep one"
    _ -> pure (before <|> after)
  pure (TypeDef name dflt (notes <> notes') body from)

-- default = "__default" , ( literal | type_name , { "." , UPPER } ) ;
defaultValue :: Parser Default
defaultValue = do
  pos <- getSourcePos
  keyword "__default"
  Default (Name pos "__default")
    <$> choice
      [ uncurry DefaultLiteral <$> (numberLiteral <|> stringLiteral)
      , DefaultName <$> ((:|) <$> typeName <*> many (symbol "." *> upperName))
      ]
    <?> "default value: a literal, a variant or a constant"

-- type_body = sum | product | type_term , [ default ] , { annotation } ;
--
-- A type definition's body: a newtype or a list may take its default
-- after it. A default after the first term of a sum or a product is
-- reported: it belongs after the type's name.
typeBodyExpr :: Parser (TypeExpr, Maybe Default, [Annotation])
typeBodyExpr = do
  offset <- getOffset
  first <- typeTerm
  dflt <- optional defaultValue
  case dflt of
    Nothing -> (\(body, notes) -> (body, Nothing, notes)) <$> typeExprAfter first
    Just _ -> do
      notes <- many annotation
      more <- optional (lookAhead (symbol "|" <|> symbol "*"))
      case more of
        Just _ ->
          failAt offset $
            "a default goes after the type's name in a sum or a product "
              <> "(T __default V = ...), or after the body of a newtype"
        Nothing -> pure (TypeTerm first, dflt, notes)

-- type_expr = sum | product | type_term , { annotation } ;
--
-- The three forms share their first token, so the parser reads the first
-- term and its annotations, and then decides from what follows them. The
-- annotations after a single term are returned: they belong to what the
-- term defines.
typeExpr :: Parser (TypeExpr, [Annotation])
typeExpr = typeTerm >>= typeExprAfter

-- | A type expression after its first term.
typeExprAfter :: TypeTerm -> Parser (TypeExpr, [Annotation])
typeExprAfter first = do
  notes <- many annotation
  let alone = pure (TypeTerm first, notes)
  case first of
    TermName name | Just _ <- nameQualifier name -> productAfter (Factor first notes) <|> alone
    TermName name ->
      choice
        [ sumAfter (Variant name Nothing notes)
        , productAfter (Factor first notes)
        , if null notes then sumWithPayload name else empty
        , alone
        ]
    TermList _ _ -> productAfter (Factor first notes) <|> alone
  where
    sumWithPayload name = do
      (p, inner) <- payload
      notes <- many annotation
      sumAfter (Variant name (Just p) (inner <> notes))
    sumAfter v = (,[]) . TypeSum . (v :) <$> moreVariants
    productAfter f = (,[]) . TypeProduct . (f :) <$> some (symbol "*" *> factor)
    moreVariants =
      some (symbol "|" *> variant)
        <?> "\"|\" (a sum needs at least two variants)"

-- variant = UPPER , [ payload ] , { annotation } ;
--
-- The annotations of a payload written as one term in parentheses,
-- V (T @a), belong to the variant too.
variant :: Parser Variant
variant = do
  name <- upperName
  p <- optional payload
  notes <- many annotation
  pure $ case p of
    Just (body, inner) -> Variant name (Just body) (inner <> notes)
    Nothing -> Variant name Nothing notes

-- factor = type_term , { annotation } ;
factor :: Parser Factor
factor = Factor <$> typeTerm <*> many annotation

-- payload = type_term | "(" , type_expr , ")" ;
--
-- A bare UPPER followed by "=", or by annotations and then "=", or by
-- "__from" or "__default", starts the next type definition, so it is
-- never taken as a payload. A payload in parentheses gives the
-- annotations after a single term inside them.
payload :: Parser (TypeExpr, [Annotation])
payload =
  choice
    [ parens typeExpr
    , (,[]) . TypeTerm . uncurry TermList <$> listTerm
    , (,[]) . TypeTerm . TermName
        <$> try
          ( typeName
              <* notFollowedBy
                (keyword "__from" <|> keyword "__default" <|> (many annotation *> equals))
          )
    ]

-- type_term = type_name | "[" , type_term , [ "by" , type_name ] , "]" ;
-- type_name = UPPER | QUPPER ;
typeTerm :: Parser TypeTerm
typeTerm = TermName <$> typeName <|> uncurry TermList <$> listTerm

-- The bracketed alternative of type_term: the element type, and the key
-- type of a keyed list.
listTerm :: Parser (TypeTerm, Maybe Name)
listTerm = brackets ((,) <$> typeTerm <*> optional (keyword "by" *> typeName))

-- event_def = ( LOWER | QLOWER ) , [ inputs ] , transition , { transition } ;
eventDef :: Parser Event
eventDef =
  Event
    <$> eventDefName
    <*> option [] inputs
    <*> ((:|) <$> transition <*> many transition)

-- transition = "::" , ( shared , { "/" , shared } , branch , { branch }
--                     | pattern , ( target | guard_branch , { guard_branch } ,
--                                     [ fallback , target ] ) ) ;
--
-- A shared path starts like a pattern; the "/" or "=>" after it tells
-- them apart.
transition :: Parser Transition
transition = do
  _ <- symbol "::"
  paths <- option [] (try (sepBy1 shared slash <* lookAhead (symbol "=>")))
  case paths of
    [] -> Transition [] <$> branchRest (pure <$> one) one
    _ -> Transition paths . sconcat <$> ((:|) <$> branch <*> many branch)
  where
    one = (:| []) <$> pattern

-- branch = "=>" , arguments , { "=>" , arguments } , ( shared_target | shared_guard_branch ,
--                               { shared_guard_branch } , [ fallback , shared_target ] ) ;
branch :: Parser (NonEmpty Branch)
branch = symbol "=>" *> branchRest sources arguments
  where
    sources = (:|) <$> arguments <*> many (symbol "=>" *> arguments)

-- A branch after its "=>", or a transition without shared paths, whose
-- sides are read by the given parser.
branchRest
  :: Parser (NonEmpty (NonEmpty Pattern))
  -> Parser (NonEmpty Pattern)
  -> Parser (NonEmpty Branch)
branchRest sources side = do
  groupPos <- getSourcePos
  from <- sources
  let
    target g site = do
      to <- symbol "->" *> side
      d <- optional dispatch
      notes <- many annotation
      pure (Branch from g to notes d site)
    guarded (offset, pos, condition) = do
      let site = GuardBranch groupPos pos (not (isJust condition))
      (offset,) <$> target condition (Just site)
  optional guard >>= \case
    Nothing -> pure <$> target Nothing Nothing
    Just (offset, _, Nothing) ->
      failAt offset "otherwise requires a preceding explicit guard in this group"
    Just first -> do
      (_, firstBranch) <- guarded first
      rest <- many (guard >>= guarded)
      case dropWhile (isJust . branchGuard . snd) rest of
        _ : (offset, next) : _
          | Nothing <- branchGuard next ->
              failAt offset "a guard group can have only one otherwise"
          | otherwise -> failAt offset "otherwise must be the last branch in its guard group"
        _ -> pure $ case rest of
          [] -> pure firstBranch {branchGroup = Nothing}
          _ -> firstBranch :| map snd rest

-- dispatch = DISPATCH , QLOWER , [ "(" , arguments , { "," , arguments } , ")" ] ;
--
-- A plain event name is reported: a dispatch fires a base's event.
dispatch :: Parser Dispatch
dispatch = do
  dispatchOp
  offset <- getOffset
  event <- either (local offset) pure =<< qualifiedEvent
  Dispatch event <$> option [] (parens (sepBy1 arguments (symbol ",")))
  where
    local offset n =
      failAt offset $
        "a dispatch fires an event of a base spec, written with its qualifier, "
          <> "such as core."
          <> T.unpack (nameText n)

-- The fallback word is contextual: `otherwise == 1` can still read a
-- value named otherwise.
guard :: Parser (Int, SourcePos, Maybe Guard)
guard = do
  pos <- getSourcePos
  _ <- symbol "//"
  offset <- getOffset
  condition <-
    (Nothing <$ try (keyword "otherwise" <* lookAhead (symbol "->")))
      <|> Just
      <$> predicate
  pure (offset, pos, condition)

guardDef :: Parser GuardDef
guardDef = do
  offset <- getOffset
  n <- lowerName
  when (nameText n `elem` ["and", "or", "not", "in", "otherwise"]) $
    failAt offset (T.unpack (nameText n) <> " is reserved in guards")
  params <- parens (guardName `sepBy` symbol ",")
  equals
  GuardDef n params <$> predicate

-- Look ahead through the opening parenthesis only. In particular,
-- xs.len and qualified constants remain ordinary comparison operands.
guardCall :: Parser Guard
guardCall = do
  n <- try (eventDefName <* lookAhead (symbol "("))
  GuardCall n <$> parens (operand `sepBy` symbol ",")

-- predicate = conjunction , { "or" , conjunction } ;
predicate :: Parser Guard
predicate = operands GuardOr conjunction "or"

-- conjunction = negation , { "and" , negation } ;
conjunction :: Parser Guard
conjunction = operands GuardAnd negation "and"

-- negation = "not" , negation | "(" , predicate , ")" | comparison
--          | membership | type_pattern | list_update ;
negation :: Parser Guard
negation =
  choice
    [ GuardNot <$> (keyword "not" *> negation)
    , parens predicate
    , hidden guardCall
    , comparisonOrPattern
    ]

-- comparison = operand , CMP , operand ;
-- membership = operand , "in" , LOWER ;
-- operand = LOWER | list_length | literal | path ;
--
-- A condition starting with a name or a literal is known from its first
-- token. One starting with a path is a pattern unless an operator or "in"
-- follows the bare path, which is then a variant or a constant.
comparisonOrPattern :: Parser Guard
comparisonOrPattern =
  choice
    [ afterOperand . uncurry OperandLiteral =<< literal
    , afterOperand =<< namedOperand
    , do
        p <- listUpdate <|> typePattern
        case p of
          PatternPath names [] ->
            fromMaybe (GuardPattern p) <$> optional (afterOperand (OperandVariant names))
          _ -> pure (GuardPattern p)
    ]
  where
    literal = numberLiteral <|> stringLiteral
    afterOperand left =
      choice
        [ GuardIn left <$> (keyword "in" *> guardName)
        , (`GuardCompare` left) <$> compareOp <*> operand
        ]

operand :: Parser Operand
operand =
  choice
    [ uncurry OperandLiteral <$> (numberLiteral <|> stringLiteral)
    , namedOperand
    , OperandVariant <$> path
    ]
    <?> "a value, a literal or a variant"

namedOperand :: Parser Operand
namedOperand =
  guardNameStart *> (OperandLength <$> listLengthName <|> OperandName <$> valueName)

-- A LOWER in a condition: the words of a guard are not value names there.
guardName :: Parser Name
guardName = guardNameStart *> valueName

guardNameStart :: Parser ()
guardNameStart = notFollowedBy (choice (map keyword ["not", "and", "or", "in"]))

-- One operand, or two or more joined by a word, as one guard.
operands :: (NonEmpty Guard -> Guard) -> Parser Guard -> Text -> Parser Guard
operands join item word = do
  first <- item
  rest <- many (keyword word *> item)
  pure $ case rest of
    [] -> first
    _ -> join (first :| rest)

-- shared = path , [ element_key ] ;
shared :: Parser Shared
shared = Shared <$> path <*> optional elementKey

-- arguments = arg_term , { ( "+" | "-" ) , arg_term } ;
-- arg_term  = pattern , { "*" , pattern } ;
--
-- Without "+" or "-", the patterns of the one arg_term are the
-- arguments, joined by "*": factors of a product, or, under a head that
-- holds one value, a multiplication (the checker tells them apart by the
-- head). With "+" or "-", they are one computed value, and every pattern
-- in it must be a value: a name, a literal, a constant or "(arith)".
arguments :: Parser (NonEmpty Pattern)
arguments = do
  first <- argTerm
  rest <- many ((,) <$> additiveOp <*> argTerm)
  case rest of
    [] -> pure (fmap snd (fst first :| map (\(_, o, p) -> (o, p)) (snd first)))
    _ -> do
      e <- termExpr first
      es <- traverse (\(op, t) -> (op,) <$> termExpr t) rest
      pure (PatternExpr (joinOps e es) :| [])
  where
    argTerm = do
      o <- getOffset
      p <- pattern
      more <- many ((,,) <$> (fst <$> timesOp) <*> getOffset <*> pattern)
      pure ((o, p), more)
    termExpr ((o, p), more) = do
      e <- value o p
      es <- traverse (\(pos, o', p') -> (,) (pos, OpMul) <$> value o' p') more
      pure (joinOps e es)
    value o = \case
      PatternName n -> pure (ExprName n)
      PatternPath (c :| []) [] -> pure (ExprConst c)
      PatternExpr e -> pure e
      _ ->
        failAt o $
          "only a name, a literal, a constant or a value in parentheses goes in a "
            <> "computed value, not a type pattern, a naming or a prime"

-- inputs = ".\" , input , { "," , input } , "." , binding , { "," , binding } ;
inputs :: Parser [Pattern]
inputs = do
  _ <- symbol ".\\"
  patterns <- sepBy1 (input <?> "input type") (symbol ",")
  rest <- getInput
  when (":" `T.isPrefixOf` rest && not ("::" `T.isPrefixOf` rest)) $
    fail "separate inputs from bindings with '.'"
  when ("::" `T.isPrefixOf` rest) $
    fail "missing input bindings; write '.' followed by a name or '_' for each input"
  _ <- symbol "."
  bindings <- sepBy1 (binding <?> "input name or '_'") (symbol ",")
  unless (length patterns == length bindings) $
    fail "give exactly one binding per input; use '_' for an unused value"
  pure (zipWith bindInput patterns bindings)
  where
    binding = Nothing <$ symbol "_" <|> Just <$> valueName
    bindInput p = maybe p (PatternNamed p)

input :: Parser Pattern
input = do
  p <- listUpdate <|> typePattern
  rest <- getInput
  when ("#" `T.isPrefixOf` rest) $
    fail "bind the whole input after '.'; use #name only inside an input pattern"
  pure p

-- pattern = ( list_update | type_pattern | LOWER | literal | "[" , "]" | "(" , arith , ")" ) ,
--           { "'" } , [ NAMING ] | list_binding ;
--
-- A lone name in parentheses is a 'PatternName', and a lone constant a
-- 'PatternPath', as without them.
pattern :: Parser Pattern
pattern = do
  base <-
    choice
      [ listUpdate
      , try (PatternEmptyList <$> getSourcePos <* brackets (pure ()))
      , exprPattern <$> (literalAtom <|> parens arithFull)
      , typePattern
      , PatternName <$> valueName
      ]
  primes <- many (getSourcePos <* symbol "'")
  withNaming (foldl (flip PatternPrimed) base primes)
  where
    exprPattern = \case
      ExprName n -> PatternName n
      ExprConst c -> PatternPath (c :| []) []
      e -> PatternExpr e

-- list_update = ( "+" | "-" ) , path , element_key ,
--               [ "(" , ( NAMING | arguments ) , ")" ] ;
listUpdate :: Parser Pattern
listUpdate = do
  (pos, op) <- try $ do
    pos <- getSourcePos
    op <- (InsertElement <$ symbol "+") <|> (DeleteElement <$ symbol "-")
    _ <- lookAhead path
    pure (pos, op)
  p <- typePattern
  case p of
    PatternElement {} -> pure (PatternListUpdate op pos p)
    _ -> fail "a list update requires an element path such as L[k]"

-- arith_atom = LOWER | literal | UPPER | "(" , arith , ")" ;
arithAtom :: Parser Expr
arithAtom =
  choice
    [ literalAtom
    , ExprName <$> valueName
    , ExprConst <$> typeName
    , parens arithFull
    ]
    <?> "a value, a literal, a constant or \"(\""

literalAtom :: Parser Expr
literalAtom = uncurry ExprLit <$> (numberLiteral <|> stringLiteral) <?> "literal"

-- arith = arith_product , { ( "+" | "-" ) , arith_product } ;
arithFull :: Parser Expr
arithFull = joinOps <$> arithMul <*> many ((,) <$> additiveOp <*> arithMul)

-- arith_product = arith_atom , { "*" , arith_atom } ;
arithMul :: Parser Expr
arithMul = joinOps <$> arithAtom <*> many ((,) <$> timesOp <*> arithAtom)

-- Joins operands left to right: a - b - c is (a - b) - c.
joinOps :: Expr -> [((SourcePos, ArithOp), Expr)] -> Expr
joinOps = foldl (\left ((pos, op), right) -> ExprBin op pos left right)

-- type_pattern = path , "." , "{" , alternatives , "}"
--              | path , [ element_key ] ,
--                [ "(" , ( NAMING | arguments , { "," , arguments } ) , ")" ]
--              | "[" , type_term , "]" ;
typePattern :: Parser Pattern
typePattern =
  choice
    [ uncurry PatternList <$> listTerm
    , do
        names <- path
        choice
          -- A dot before a lowercase name or _ starts the input bindings.
          [ PatternAlts names
              <$> (try (symbol "." <* lookAhead (char '{')) *> braces alternatives)
          , do
              key <- optional elementKey
              offset <- getOffset
              groups <- option ([] :| []) argumentGroups
              case (key, groups) of
                (Nothing, args :| []) -> pure (PatternPath names args)
                (Just k, args :| []) -> pure (PatternElement names k args)
                (Nothing, _) -> pure (PatternApply names groups)
                (Just _, _) ->
                  failAt offset $
                    "an element takes its arguments joined by \"*\"; "
                      <> "a comma separates the arguments of a named pattern"
          ]
    ]

-- "(" , ( NAMING | arguments , { "," , arguments } ) , ")"
--
-- The groups of arguments, separated by commas: one without a comma.
argumentGroups :: Parser (NonEmpty [Pattern])
argumentGroups = parens (bound <|> NE.fromList <$> sepBy1 (NE.toList <$> arguments) (symbol ","))
  where
    bound = pure . pure . PatternBound <$> naming

-- alternatives = alternative , "|" , alternative , { "|" , alternative } ;
alternatives :: Parser (NonEmpty Pattern)
alternatives = do
  first <- alternative
  _ <- symbol "|" <?> "\"|\" (alternatives need at least two variants)"
  (first :|) <$> sepBy1 alternative (symbol "|")

-- alternative = path , [ "." , "{" , alternatives , "}"
--                      | "(" , ( NAMING | arguments ,
--                                { "," , arguments } ) , ")" ] ;
alternative :: Parser Pattern
alternative = do
  names <- path
  choice
    [ PatternAlts names <$> (symbol "." *> braces alternatives)
    , do
        groups <- option ([] :| []) argumentGroups
        pure $ case groups of
          args :| [] -> PatternPath names args
          _ -> PatternApply names groups
    ]

-- element_key = "[" , ( LOWER | "each" , [ NAMING ] , [ "in" , LOWER ] ) , "]" ;
--
-- @each@ is read as a word first, so @[each]@ is never a value named
-- @each@; a parse error names one character, as for any name.
elementKey :: Parser ElementKey
elementKey = brackets $ do
  x <- valueName <?> "\"each\" or value name"
  if nameText x == "each"
    then
      KeyEach (namePos x)
        <$> optional naming
        <*> optional (keyword "in" *> valueName)
    else pure (KeyOne x)

-- A naming after a pattern, including the key test in list_binding.
withNaming :: Pattern -> Parser Pattern
withNaming p =
  optional naming >>= \case
    Nothing -> pure p
    Just name -> case p of
      PatternPath names@(_ :| []) [] -> do
        key <- optional (brackets (notFollowedBy (keyword "each") *> valueName))
        pure $ case key of
          Just k -> PatternNaming NameKeyedList (PatternElement names (KeyOne k) []) name
          Nothing -> PatternNamed p name
      _ -> pure (PatternNamed p name)

-- path = type_name , { "." , UPPER } ;
path :: Parser (NonEmpty Name)
path = (:|) <$> typeName <*> variantSuffix

variantSuffix :: Parser [Name]
variantSuffix = many (try (symbol "." *> upperName))
