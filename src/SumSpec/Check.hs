{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ViewPatterns #-}

-- | Type checker for SumSpec v1. It checks a parsed spec against the rules
-- listed at the end of spec/grammar.ebnf and reports every error it finds,
-- sorted by position, with the warnings among them.
module SumSpec.Check
  ( CheckError (..)
  , Severity (..)
  , checkSpec
  , checkSpecWith
  , Imported (..)
  , ImportResult (..)
  , importFailed
  , hasErrors
  , renderCheckErrors
  , TransitionView (..)
  , transitionViews
  , initialPattern
  ) where

import Control.Monad (foldM)
import Data.Char (digitToInt, isSpace)
import Data.Containers.ListUtils (nubOrdOn)
import Data.List (elemIndex, find, nub, sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe, mapMaybe, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Expand (Expansion (..), Origin (..), patternOrigin)
import SumSpec.Model
  ( Base (..)
  , BaseInfo (..)
  , EventInfo (..)
  , Model (..)
  , StepError (..)
  , TypeInfo (..)
  , TypeShape (..)
  , VariantInfo (..)
  , expandDependencies
  , isType
  , modelWith
  , projectionSource
  , projectionStepType
  , step
  , typeDefault
  , underlying
  , variantOwnerPath
  , variantPath
  )
import SumSpec.Pretty
  ( renderArith
  , renderKey
  , renderKeyBody
  , renderLiteral
  , renderValue
  )
import SumSpec.Syntax
import Text.Megaparsec (SourcePos (..), initialPos, sourcePosPretty, unPos)

data CheckError = CheckError
  { errorSeverity :: Severity
  , errorPos :: SourcePos
  , errorMessage :: Text
  }
  deriving stock (Eq, Show)

-- | An error makes a spec invalid. A warning points at a part of a valid
-- spec that is less precise than it could be.
data Severity = Error | Warning
  deriving stock (Eq, Show)

-- | Whether any of the reported problems is an error, not a warning.
hasErrors :: [CheckError] -> Bool
hasErrors = any ((== Error) . errorSeverity)

-- | Checks a spec and returns its errors and warnings sorted by position;
-- no errors means the spec is valid. The file path is used for errors
-- that have no place in the source, such as a missing @__init@. The source is
-- the text the spec was parsed from, for the warnings about spacing. A
-- transition with shared paths (@/@ and @=>@) is checked as its expanded
-- form, one transition per branch.
checkSpec :: FilePath -> Text -> Spec -> [CheckError]
checkSpec = checkSpecWith []

-- | An entry of a spec's @__uses@ or @__imports@, and what the loader found at its
-- file.
data Imported = Imported
  { importedDecl :: Import
  , importedResult :: ImportResult
  }

data ImportResult
  = -- | The file can't be read: its path as shown, and why.
    ImportUnreadable FilePath Text
  | -- | The file imports, directly or not, the spec importing it: the
    -- files on the way, from this import back to the importer.
    ImportCycle [FilePath]
  | -- | The file doesn't parse.
    ImportUnparsable FilePath
  | ImportWrongKind FilePath
  | -- | The dependency, whether it has errors, and the stateful files it reaches (its
    -- own included for a base), each as one canonical path and as shown.
    ImportLoaded Base Bool [(FilePath, FilePath)]

-- | An import that gives no base to check against: the spec is checked no
-- further than its imports.
importFailed :: Imported -> Bool
importFailed i = case importedResult i of
  ImportLoaded _ hasErrs _ -> hasErrs
  _ -> True

-- | 'checkSpec' for a spec with imports, given what the loader found at
-- each (see "SumSpec.Load"). When an import fails, only the imports and the
-- header blocks are checked: the rest would be checked against a base that
-- isn't there.
checkSpecWith :: [Imported] -> FilePath -> Text -> Spec -> [CheckError]
checkSpecWith imports file source raw
  | any importFailed imports =
      sortOn (position . errorPos) (checkImports raw imports <> checkHeaders raw)
  | otherwise =
      sortOn (position . errorPos) . nubOrdOn key . map fromBody $
        [errorAtPos pos message | (pos, message) <- expansionErrors expansion]
          <> filter ((`notElem` failed) . errorPos) checked
  where
    -- Every check reads the spec with its named patterns, and its bases',
    -- expanded. An error in a copy of a body is reported at the use,
    -- pointing into the body; a use that couldn't be expanded is reported
    -- once, by the expansion.
    expansion = expandDependencies bases raw
    spec = expansionSpec expansion
    failed = map fst (expansionErrors expansion)
    fromBody e = case patternOrigin expansion (errorPos e) of
      Just (Origin use label body) ->
        e
          { errorPos = use
          , errorMessage =
              errorMessage e
                <> " (in "
                <> label
                <> ", at "
                <> T.pack (show (unPos (sourceLine body)))
                <> ":"
                <> T.pack (show (unPos (sourceColumn body)))
                <> ")"
          }
      Nothing -> e
    checked =
      concat
        [ checkImports raw imports
        , checkLayer env inits rawEvents events
        , if specModule spec
            then
              [ errorAt (typeDefName d) "a stateless module cannot declare a projection"
              | d <- typeDefs
              , isJust (typeDefFrom d)
              ]
            else
              checkProjections
                env
                (map snd inits)
                [to | Flat _ _ _ to _ _ _ <- concatMap flatten events]
        , checkHeaders spec
        , checkAnnotations spec
        , concatMap
            (checkBoundHeads env)
            (map snd rawInits <> concatMap eventPatterns rawEvents)
        , checkAlternatives (map snd rawInits) rawEvents
        , if specModule spec then [] else checkInit file env inits
        , checkTypeDefs env typeDefs
        , case (inits, root) of
            ([_], Just r)
              | T.any (== '.') r || length (filter ((== r) . nameText) declarations) == 1 ->
                  checkStateTypes env r [typeDefName d | DefType d <- specDefinitions spec]
            _ -> []
        , checkConsts env consts
        , checkDefaults env typeDefs
        , checkEvents env spec events
        , concatMap checkWrittenKeys events
        , concatMap (checkSharedBindings env) events
        , checkTransitions env transitions
        , checkGuards env transitions
        , checkListPlaces typeDefs (map snd inits) transitions
        , warnListElements env root transitions
        , warnReachability env (map snd (take 1 inits)) transitions
        , warnOverlaps env transitions
        , warnPrimeSpaces
            source
            ( concatMap eventInputs rawEvents
                <> concat [[from, to] | Flat _ _ from to _ _ _ <- concatMap flatten rawEvents]
            )
        ]
    position pos = (unPos (sourceLine pos), unPos (sourceColumn pos))
    -- A shared path is part of both sides, so a problem in it is found
    -- twice; it is reported once.
    key e = (position (errorPos e), errorSeverity e == Error, errorMessage e)
    typeDefs = [d | DefType d <- allDefinitions spec]
    definedNames = map typeDefName typeDefs
    declarations = map atomicName (specAtomics spec) <> definedNames
    consts = [c | DefConst c <- allDefinitions spec]
    rawEvents = [e | DefEvent e <- specDefinitions spec]
    rawInits = [(k, p) | DefInit k p <- specDefinitions spec]
    -- Every check but the spacing warning reads @Head(#n)@ as @Head(T#n)@.
    events = map (elaborateEvent env) rawEvents
    transitions = concatMap flatten events
    inits = [(k, initialPattern env p) | (k, p) <- rawInits]
    -- The type of every state: the head type of the initial state.
    root = case inits of
      (_, p) : _ | isType env (patternKey p) -> Just (patternKey p)
      _ -> Nothing
    bases = [b | Imported _ (ImportLoaded b _ _) <- imports]
    env = modelWith bases spec

-- | Renders errors like parse errors: position, source line, caret and
-- message, with a blank line between errors.
renderCheckErrors :: Text -> [CheckError] -> String
renderCheckErrors source = unlines . map render
  where
    sourceLines = T.lines source
    render (CheckError severity pos message) =
      unlines
        [ sourcePosPretty pos <> ":"
        , gutter <> " |"
        , lineNumber <> " | " <> T.unpack line
        , gutter <> " | " <> replicate (unPos (sourceColumn pos) - 1) ' ' <> "^"
        , prefix <> T.unpack message
        ]
      where
        lineNumber = show (unPos (sourceLine pos))
        gutter = map (const ' ') lineNumber
        prefix = case severity of
          Error -> ""
          Warning -> "warning: "
        line = case drop (unPos (sourceLine pos) - 1) sourceLines of
          l : _ -> l
          [] -> ""

-- ---------- Layered specs ----------

-- | The imports: one per qualifier, and a file each can read, parse and
-- check. Only stateless modules may be reached through several imports.
checkImports :: Spec -> [Imported] -> [CheckError]
checkImports raw imports =
  [ errorAt n $
      nameText n
        <> " is imported twice (first on line "
        <> lineOf first
        <> "); give each import its own qualifier"
  | (n, first) <- repeats nameText (map (importName . importedDecl) imports)
  ]
    <> concatMap problem imports
    <> [ errorAtPos (importPathPos (importedDecl j)) $
           T.pack (shown j)
             <> " and "
             <> T.pack (shown i)
             <> " (line "
             <> lineOf (importName (importedDecl i))
             <> ") both reach "
             <> T.pack shared
             <> "; a spec reaches each file through one import"
       | (k, j) <- indexed
       , Just (i, shared) <-
           [listToMaybe [(i, f) | (k', i) <- indexed, k' < k, f <- common i j]]
       , qualifier i /= qualifier j -- reported above
       ]
  where
    indexed = zip [0 :: Int ..] imports
    qualifier = nameText . importName . importedDecl
    reached i = case importedResult i of
      ImportLoaded _ _ files -> files
      _ -> []
    common i j = [shown' | (f, shown') <- reached j, f `elem` map fst (reached i)]
    shown i = case importedResult i of
      ImportLoaded b _ _ -> baseFile b
      ImportUnreadable f _ -> f
      ImportUnparsable f -> f
      ImportWrongKind f -> f
      ImportCycle _ -> T.unpack (importPath (importedDecl i))
    problem (Imported decl result) =
      let
        at = errorAtPos (importPathPos decl)
        file = T.pack (shown (Imported decl result))
        check = "; run sumspec check " <> file
      in
        case result of
          ImportUnreadable _ why -> [at ("can't read " <> file <> ": " <> why)]
          ImportCycle files ->
            [ at $
                "importing "
                  <> importPath decl
                  <> " makes a cycle: "
                  <> T.intercalate " imports " (map T.pack files)
                  <> ( if decl `elem` specUses raw
                         then "; module dependencies must be acyclic"
                         else "; a base can't import a spec layered over it"
                     )
            ]
          ImportWrongKind _
            | decl `elem` specUses raw ->
                [at (file <> " is an application spec; use __imports for a base spec")]
            | otherwise -> [at (file <> " is a module; use __uses for a module")]
          ImportUnparsable _ -> [at (file <> " doesn't parse" <> check)]
          ImportLoaded _ True _ -> [at (file <> " has errors" <> check)]
          ImportLoaded _ False _ -> []

-- | A qualified name the base doesn't declare, or whose qualifier isn't
-- imported. The kind is what the name was taken for: a type, an event.
unknownQualified :: Model -> Name -> Text -> Text -> CheckError
unknownQualified env n q kind = case Map.lookup q (modelImports env <> modelModules env) of
  Nothing
    | kind /= "event"
    , not (Map.null (modelModules env)) ->
        errorAt
          n
          ( q
              <> " isn't imported, so "
              <> nameText n
              <> " is unknown. List the module in __uses or the base in __imports"
          )
  Nothing ->
    errorAt n $
      q
        <> " isn't imported, so "
        <> nameText n
        <> " is unknown; import the base spec that declares it: __imports { "
        <> q
        <> " \"file\" }"
  Just b ->
    errorAt n $
      T.pack (baseInfoFile b)
        <> " declares no "
        <> kind
        <> " "
        <> nameLocal (nameText n)

-- | The rules of a layer over its bases (see "Layered specs" in
-- sumspec.md): the root holds each base's root, nothing but the base's
-- events writes the base's state, reactions and dispatches name the
-- base's events, and a dispatch gives the input they take.
checkLayer :: Model -> [(Name, Pattern)] -> [Event] -> [Event] -> [CheckError]
checkLayer env inits rawEvents events =
  checkLayerRoot env inits
    <> concat [ownership True p | (_, p) <- inits]
    <> concat
      [ onBase to <> ownership False to
      | Flat _ _ _ to _ _ _ <- concatMap flatten events
      ]
    <> concatMap
      (checkReaction env)
      [e | e <- rawEvents, isJust (nameQualifier (eventName e))]
    <> concat
      [ checkDispatch env f d <> checkDispatchSource env f d
      | e <- events
      , isNothing (nameQualifier (eventName e))
      , (f, d) <- dispatches e
      ]
    <> warnDispatches env events
  where
    baseRoots = [r | BaseInfo _ (Just r) <- Map.elems (modelImports env)]
    isBaseRoot t = t `elem` map nameText baseRoots
    -- A transition is on a type of the layer: one on a base's type would
    -- apply inside the base's state.
    onBase to =
      [ errorAt h $
          nameText h
            <> " is part of "
            <> q
            <> "'s state, which only "
            <> q
            <> "'s events change; write the transition on this spec's state "
            <> "and fire one of them with >>"
      | let h = patternHead to
      , Just q <- [nameQualifier h]
      , Map.member q (modelImports env)
      , isType env (nameText h)
      , not (isBaseRoot (nameText h))
      ]
        <> [ errorAt
               h
               (nameText h <> " occurs only inside a base's state. Fire a base event to change it")
           | let h = patternHead to
           , isModuleName env h
           , Set.member (nameText h) baseTypes
           , Set.notMember (nameText h) localTypes
           , not (isBaseRoot (nameText h))
           ]
    baseTypes = stateClosure env [] (map nameText baseRoots)
    localTypes =
      stateClosure
        env
        (map nameText baseRoots)
        (map nameText (maybeToList (modelRoot env)))
    -- Nothing inside the base's root is written: the base's part keeps
    -- its value, or changes by the base's events.
    ownership inInit p =
      [ errorAt h $
          nameText h
            <> " is "
            <> q
            <> "'s state, "
            <> ( if inInit
                   then "which starts at " <> q <> "'s __init; leave it out of __init"
                   else
                     "which only "
                       <> q
                       <> "'s events change; leave it out of the target, "
                       <> "and fire one of them with >>"
               )
      | h <- patternHeads p
      , isBaseRoot (nameText h)
      , Just q <- [nameQualifier h]
      ]

-- | The heads of a pattern and of every pattern inside it.
patternHeads :: Pattern -> [Name]
patternHeads = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> patternHeads (PatternPath ns (concat gs))
  PatternPath (h :| _) args -> h : concatMap patternHeads args
  PatternElement (h :| _) _ args -> h : concatMap patternHeads args
  PatternListUpdate _ _ p -> patternHeads p
  PatternAlts (h :| _) alts -> h : concatMap patternHeads alts
  PatternNamed p _ -> patternHeads p
  PatternPrimed _ p -> patternHeads p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []

-- | A layer's root is a product with each base's root as a factor, and a
-- base's root is used nowhere else.
checkLayerRoot :: Model -> [(Name, Pattern)] -> [CheckError]
checkLayerRoot env inits =
  [ errorAt at $
      "the root "
        <> rootName
        <> " has no factor "
        <> nameText r
        <> "; a layer holds its base's state as a factor of its root: "
        <> rootName
        <> " = ... * "
        <> nameText r
  | Just (rootName, at, factors) <- [rootFactors]
  , r <- baseRoots
  , nameText r `notElem` factors
  ]
    <> [ errorAt n $
           nameText n
             <> " is the root of "
             <> T.pack (baseInfoFile b)
             <> ", so it is a factor of this spec's root only"
       | TypeDef d _ _ body _ <- Map.elems (modelTypeDefs env)
       , isNothing (nameQualifier d)
       , n <- termNames body
       , Just q <- [nameQualifier n]
       , Just b <- [Map.lookup q (modelImports env)]
       , Just r <- [baseInfoRoot b]
       , nameText n == nameText r
       , not (Just (nameText d) == fmap (\(x, _, _) -> x) rootFactors && isFactor n body)
       ]
  where
    baseRoots = [r | BaseInfo _ (Just r) <- Map.elems (modelImports env)]
    rootFactors = case inits of
      (_, p) : _
        | not (null baseRoots)
        , Just TypeDef {typeDefName = d, typeDefBody = body} <-
            Map.lookup (patternKey p) (modelTypeDefs env) ->
            Just
              (nameText d, d, [nameText n | TypeProduct fs <- [body], Factor (TermName n) _ <- fs])
      _ -> Nothing
    isFactor n = \case
      TypeProduct fs -> or [namePos m == namePos n | Factor (TermName m) _ <- fs]
      _ -> False

-- | Structural references include keys and every payload, even when no
-- transition ever enters the variant.
termNames :: TypeExpr -> [Name]
termNames = \case
  TypeSum vs -> concat [foldMap termNames p | Variant _ p _ <- vs]
  TypeProduct fs -> concatMap (termNamesIn . factorTerm) fs
  TypeTerm t -> termNamesIn t
  where
    termNamesIn = \case
      TermName n -> [n]
      TermList t key -> termNamesIn t <> maybeToList key

-- | Top-level types must be reachable from the root. Header types are exempt,
-- and an event input does not introduce a root.
checkStateTypes :: Model -> Text -> [Name] -> [CheckError]
checkStateTypes env root definedNames =
  [ errorAt n ("type " <> nameText n <> " is not part of the root state " <> root)
  | n <- definedNames
  , nameText n `Set.notMember` connected
  ]
  where
    connected = stateClosure env [] [root]

isModuleName :: Model -> Name -> Bool
isModuleName env n = maybe False (`Map.member` modelModules env) (nameQualifier n)

-- Stop at base roots when looking for state the layer itself can write.
stateClosure :: Model -> [Text] -> [Text] -> Set Text
stateClosure env boundaries = visit Set.empty
  where
    visit seen [] = seen
    visit seen (t : rest)
      | Set.member t seen || t `elem` boundaries = visit seen rest
      | otherwise =
          let children = map nameText (foldMap termNames (typeBody env t))
          in  visit (Set.insert t seen) (children <> rest)

-- | A reaction may omit the signature or repeat all input types in order.
checkReaction :: Model -> Event -> [CheckError]
checkReaction env (Event n inputs transitions) = case baseEvent env n of
  Left err -> [err]
  Right base ->
    ( case (eventInputs base, inputs) of
        (_, []) -> []
        ([], i : _) -> [errorAt (patternHead i) (nameText n <> " takes no input; leave it out")]
        (expected, actual)
          | length expected /= length actual ->
              [errorAt n (inputCount n expected <> "; write all inputs or leave them out")]
          | otherwise ->
              [ errorAt (patternHead i) $
                  "expected "
                    <> patternKey want
                    <> " here for "
                    <> nameText n
                    <> ", but got "
                    <> patternKey i
              | (want, i) <- zip expected actual
              , patternKey i /= patternKey want
              ]
    )
      <> [ errorAt (dispatchEvent d) $
             "a reaction fires nothing: it happens with "
               <> nameText n
               <> ", which fires it already"
         | Transition _ branches <- NE.toList transitions
         , Just d <- map branchDispatch (NE.toList branches)
         ]

-- | The event of a base a qualified name names.
baseEvent :: Model -> Name -> Either CheckError Event
baseEvent env n = case Map.lookup (nameText n) (modelBaseEvents env) of
  Just e -> Right (eventInfo e)
  Nothing -> case nameQualifier n of
    Just q -> Left (unknownQualified env n q "event")
    Nothing -> Left (errorAt n (nameText n <> " is an event of this spec, not of a base"))

-- | Each transition of an event that fires a base event, with the
-- dispatch, as 'flatten' gives it.
dispatches :: Event -> [(Flat, Dispatch)]
dispatches (Event n input transitions) =
  [ (f, d)
  | Transition paths branches <- NE.toList transitions
  , b <- NE.toList branches
  , Just d <- [branchDispatch b]
  , f <- flatten (Event n input (Transition paths (b :| []) :| []))
  ]

inputCount :: Name -> [Pattern] -> Text
inputCount n inputs =
  nameText n
    <> " takes "
    <> T.pack (show (length inputs))
    <> (if length inputs == 1 then " input" else " inputs")
    <> " ("
    <> T.intercalate ", " (map patternKey inputs)
    <> ")"

-- | Each comma starts a new input. A single input may also be constructed
-- from its factors, as in @>> core.rename(id * title)@.
checkDispatch :: Model -> Flat -> Dispatch -> [CheckError]
checkDispatch env f (Dispatch e groups) = case baseEvent env e of
  Left err -> [err]
  Right base -> case (eventInputs base, groups) of
    ([], []) -> []
    ([], _) ->
      [errorAt e (nameText e <> " takes no input; write >> " <> nameText e <> " alone")]
    (inputs, _)
      | length inputs /= length groups ->
          [ errorAt
              e
              ( inputCount e inputs
                  <> "; write >> "
                  <> nameText e
                  <> "(...) with one argument per input"
              )
          ]
      | otherwise -> concat (zipWith (checkDispatchArg (length inputs > 1)) inputs groups)
  where
    names = transitionNameMap env f
    checkDispatchArg True _ (_ :| (extra : _)) =
      [ errorAt
          (patternHead extra)
          "give one value per input; wrap product factors in their type"
      ]
    checkDispatchArg multiple i group =
      let
        args = NE.toList group
        want = patternKey i
        at = patternHead (NE.head group)
        argument = case args of
          [a] | multiple || given (bare a) -> a
          _ -> PatternPath (Name (namePos at) want :| []) args
        value = valueArg env (elaborate env argument)
      in
        [ errorAtPos pos "the input of a dispatch takes no prime (')"
        | PatternPrimed pos _ <- concatMap subPatterns args
        ]
          <> [ errorAt x $
                 "the input of a dispatch names no value; write a name the "
                   <> "transition gives, or a value"
             | PatternNamed _ x <- concatMap subPatterns args
             ]
          <> concatMap misplacedEmptyLists args
          <> concatMap misplacedListUpdates args
          <> case value of
            PatternExpr expr -> checkExpr env names want expr
            _ ->
              checkPattern env names value
                <> [ errorAt at $
                       nameText e <> " takes a " <> want <> ", but this gives a " <> got
                   | Just got <- [argKey env names value]
                   , isType env got || Map.member (nameText (patternHead value)) names
                   , got /= want
                   ]
    given = \case
      PatternName _ -> True
      PatternPath (h :| _) _ -> isType env (nameText h)
      PatternElement {} -> True
      PatternList {} -> True
      _ -> False

-- | A pattern and every pattern inside it.
subPatterns :: Pattern -> [Pattern]
subPatterns p =
  p : case p of
    PatternApply _ groups -> concatMap (concatMap subPatterns) groups
    PatternListUpdate _ _ q -> subPatterns q
    PatternPath _ args -> concatMap subPatterns args
    PatternElement _ _ args -> concatMap subPatterns args
    PatternAlts _ alts -> concatMap subPatterns alts
    PatternNamed q _ -> subPatterns q
    PatternPrimed _ q -> subPatterns q
    _ -> []

-- | A dispatching transition's source implies its event's sources: in
-- every state it applies to, some source of the event matches. Only
-- variants are read, as in the overlap check: the variants the source and
-- each clause of the guard require, each rooted at the type that heads
-- its path ('ownVariants'), include those of one of the event's sources;
-- where they leave a sum open that a source fixes, each of the sum's
-- variants leads to a source. The event's guards and input are taken to
-- hold. See "Dispatch" in sumspec.md.
checkDispatchSource :: Model -> Flat -> Dispatch -> [CheckError]
checkDispatchSource env (Flat _ _ from _ guard _ _) (Dispatch e _) =
  case baseEvent env e of
    Right base
      | let sources = [ownVariants s | Flat _ _ s _ _ _ _ <- flatten base]
      , not (null sources)
      , ((facts, _) : _) <- filter (not . covered sources) clauses ->
          case [s | s <- sources, not (excludes facts s)] of
            [] ->
              [ errorAt e $
                  nameText e
                    <> " can't happen in any state this source matches: each of "
                    <> "its sources picks other variants; fire it from a state "
                    <> "where it can happen"
              ]
            open@(_ : _) ->
              [ errorAt e $
                  nameText e
                    <> " may not happen in every state this source matches: "
                    <> (if length sources > 1 then "one of its sources needs " else "it needs ")
                    <> T.intercalate " and " (missing facts best)
                    <> "; add it to the source or to a guard"
              | best : _ <- [sortOn (Set.size . (`Set.difference` facts)) open]
              ]
    _ -> []
  where
    -- Each clause of the guard, as the variants it and the source
    -- require, and the patterns it forbids.
    clauses =
      [ ( positive from <> foldMap positive required
        , map layer (filter (not . testsPartial) forbidden)
        )
      | (required, forbidden) <- maybe [([], [])] patternClauses guard
      ]
    -- A projection's variants are those of the base part it reads:
    -- @Status.Up@ with @Status __from core.Core / core.Link@ is
    -- @core.Link.Up@.
    layer = Set.map throughProjection . ownVariants
    positive p = layer p <> Set.fromList (concatMap selectedVariants (patternHeads p))
    -- Matching a rooted projection requires each variant on the path to
    -- exist. Past a lookup, the variants describe only the selected row.
    selectedVariants h
      | Just path <- Map.lookup (nameText h) (modelTypeDefs env) >>= typeDefFrom
      , let root = typeStepName (NE.head path)
      , Just base <- nameQualifier root >>= (\q -> Map.lookup q (modelImports env))
      , Just (nameText root) == (nameText <$> baseInfoRoot base) =
          [ pos
          | TypeStep n _ vs <- takeWhile (isNothing . typeStepKey) (NE.toList path)
          , (pos, _) <- variantSteps [] n vs
          ]
      | otherwise = []
    throughProjection = \case
      h : vs
        | h `Set.notMember` partial
        , Just p <- Map.lookup h (modelTypeDefs env) >>= typeDefFrom ->
            projectionSource env p : vs
      pos -> pos
    -- Failure to match a partial projection says nothing about the other
    -- parts of the pattern. Its nested projections also need it to exist.
    testsPartial = any ((`Set.member` partial) . nameText) . patternHeads
    partial =
      descendants
        Set.empty
        [ nameText (typeDefName d)
        | d <- Map.elems (modelTypeDefs env)
        , Just p <- [typeDefFrom d]
        , hasBaseStateKey p || any (not . null . typeStepVariants) p
        ]
    descendants seen = \case
      [] -> seen
      t : rest
        | t `Set.notMember` seen
        , Just d <- Map.lookup t (modelTypeDefs env)
        , isJust (typeDefFrom d) ->
            descendants (Set.insert t seen) (typeExprNames (typeDefBody d) <> rest)
        | otherwise -> descendants seen rest
    -- Whether every state with these variants matches a source. A state
    -- the clause rules out is covered.
    covered sources (facts, forbidden)
      | excludes facts facts || any (`Set.isSubsetOf` facts) forbidden = True
      | any (`Set.isSubsetOf` facts) sources = True
      | otherwise = case [s | s <- sources, not (excludes facts s)] of
          [] -> False
          open -> case sortOn length (concatMap (Set.toList . (`Set.difference` facts)) open) of
            [] -> True
            r : _ ->
              let place = init r
              in  case placeVariants env place of
                    Nothing -> True
                    Just vs ->
                      all
                        (\v -> covered sources (Set.insert (place <> [v]) facts, forbidden))
                        vs
    -- The variants a source needs that the facts don't give, each written
    -- as its path (@core.Link.Up@), the longest of each path only.
    missing facts s =
      let ps = Set.toList (s `Set.difference` facts)
      in  [ T.intercalate "." p
          | p <- ps
          , not (any (\q -> q /= p && p `isPrefixOf'` q) ps)
          ]
    isPrefixOf' p q = take (length p) q == p

-- | The variants a pattern writes, each rooted at the type that heads its
-- path: @core.Core(core.Link.Up)@ gives @[core.Link, Up]@, as
-- @core.Link.Up@ does, since a pattern on a type applies wherever the type
-- occurs.
ownVariants :: Pattern -> Set Position
ownVariants p =
  Set.fromList
    [ pos
    | PatternPath (h :| path) _ <- subPatterns (applied p)
    , (pos, _) <- variantSteps [] h path
    ]
  where
    applied = \case
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> PatternPath ns (concat gs)
      q -> q

-- | The variants of the sum at a place (a type, then variants on the way
-- down: @[core.Link]@, @[Plot, Drawn]@), or 'Nothing' when it isn't a
-- known sum.
placeVariants :: Model -> Position -> Maybe [Text]
placeVariants env = \case
  [] -> Nothing
  h : vs -> case foldM (\here v -> snd <$> step env here (nameAt v)) (typeBody env h) vs of
    Right (Just (TypeSum variants)) -> Just (map (nameText . variantName) variants)
    _ -> Nothing
  where
    nameAt = Name (initialPos "")

-- | A guard in disjunctive form, by its patterns only: each clause is the
-- patterns it requires and those it forbids. Comparisons and memberships
-- are taken to hold.
patternClauses :: Guard -> [([Pattern], [Pattern])]
patternClauses = positive
  where
    positive = \case
      GuardPattern p -> [([p], [])]
      GuardCompare {} -> [([], [])]
      GuardCall {} -> [([], [])]
      GuardIn {} -> [([], [])]
      GuardNot g -> negative g
      GuardAnd gs -> foldr1 both (map positive (NE.toList gs))
      GuardOr gs -> concatMap positive (NE.toList gs)
    negative = \case
      GuardPattern p -> [([], [p])]
      GuardCompare {} -> [([], [])]
      GuardCall {} -> [([], [])]
      GuardIn {} -> [([], [])]
      GuardNot g -> positive g
      GuardAnd gs -> concatMap negative (NE.toList gs)
      GuardOr gs -> foldr1 both (map negative (NE.toList gs))
    both xs ys = [(a <> c, b <> d) | (a, b) <- xs, (c, d) <- ys]

-- | The warning about a dispatch whose event has a reaction that can apply
-- in the same state, since the dispatching transition counts as one of the
-- event's transitions too.
warnDispatches :: Model -> [Event] -> [CheckError]
warnDispatches env events =
  [ warningAt (dispatchEvent d) $
      "this transition fires "
        <> nameText (dispatchEvent d)
        <> ", whose reaction on line "
        <> lineOf at
        <> " can apply to the same state, and which one happens isn't said; "
        <> "make their sources or guards exclude each other"
  | (f@(Flat _ _ from _ _ _ _), d) <- fired
  , r@(Flat _ _ other _ _ at _) <- reactions
  , nameText (eventName' r) == nameText (dispatchEvent d)
  , patternKey from == patternKey other
  , mayOverlap env f r
  ]
  where
    fired =
      [ (f, d)
      | e <- events
      , isNothing (nameQualifier (eventName e))
      , (f, d) <- dispatches e
      ]
    reactions = concatMap flatten [e | e <- events, isJust (nameQualifier (eventName e))]
    eventName' (Flat n _ _ _ _ _ _) = n

-- ---------- Projections ----------

-- | A layer's projections (@T __from path = ...@): types read from a base's
-- state, never written. The path is a chain of a base's types; a
-- projection outside another reads from the base's root, one inside
-- another from where its parent reads. Its body fits its source: some of
-- a product's factors, every variant of a sum, a keyed list's element.
-- No target and no @__init@ names one. See "Projections" in sumspec.md.
checkProjections :: Model -> [Pattern] -> [Pattern] -> [CheckError]
checkProjections env inits targets =
  misplaced <> checkProjectionTypes env inits targets <> checkProjectionKeys env
  where
    -- After an annotation, __from would be read as its arguments.
    misplaced =
      [ errorAt n $
          "__from goes right after the type's name, before its annotations: "
            <> nameText (typeDefName t)
            <> " __from ... @"
            <> nameText n
            <> " ..."
      | t <- Map.elems (modelTypeDefs env)
      , isNothing (nameQualifier (typeDefName t))
      , Annotation n args <- typeDefAnnotations t
      , "__from" `elem` T.words args
      ]

-- | The projections' paths and bodies, and the patterns that would write
-- one.
checkProjectionTypes :: Model -> [Pattern] -> [Pattern] -> [CheckError]
checkProjectionTypes env inits targets
  | Map.null projections = []
  | Map.null (modelImports env) =
      [ errorAt (typeStepName (NE.head path)) $
          "a projection reads a base spec's state, and this spec imports none; "
            <> "list the base in __imports"
      | TypeDef _ _ _ _ (Just path) <- Map.elems projections
      ]
  | otherwise =
      concat
        [ case path of
            names
              | Left e <- traverse baseType (concatMap stepNames names) -> [e]
            names@(TypeStep h _ _ :| _)
              | isRoot h -> case resolveFrom Nothing names of
                  Left e -> [e]
                  Right src -> project (Set.singleton (nameText d)) d body src
              | nameText d `Set.member` nested
              , nameText d `Set.notMember` topLevel ->
                  [] -- checked inside the projections that hold it
              | otherwise ->
                  [ errorAt h $
                      "projection "
                        <> nameText d
                        <> " isn't inside another projection, so it reads from the base's root; "
                        <> "start its path with "
                        <> T.intercalate " or " (map nameText roots)
                  ]
        | TypeDef d _ _ body (Just path) <- Map.elems projections
        ]
        <> [ errorAt n $
               "projection "
                 <> nameText n
                 <> " is read from the base's state, so "
                 <> what
                 <> " doesn't set it; leave it out"
           | (what, ps) <- [("__init", inits), ("a target", targets)]
           , p <- ps
           , q <- subPatterns p
           , n <- take 1 (patternHeads' q)
           , nameText n `Map.member` projections
           ]
  where
    -- This spec's own projections.
    projections =
      Map.filter
        (\t -> isJust (typeDefFrom t) && isNothing (nameQualifier (typeDefName t)))
        (modelTypeDefs env)
    roots = [r | BaseInfo _ (Just r) <- Map.elems (modelImports env)]
    isRoot h = nameText h `elem` map nameText roots
    isProjection t = Map.member t projections
    patternHeads' = \case
      PatternPath (h :| _) _ -> [h]
      PatternElement (h :| _) _ _ -> [h]
      PatternAlts (h :| _) _ -> [h]
      _ -> []
    -- The projections named inside another projection's body.
    nested =
      Set.fromList
        [ t
        | TypeDef _ _ _ body _ <- Map.elems projections
        , t <- typeExprNames body
        , isProjection t
        ]
    -- The projections the layer's state holds outside any projection.
    topLevel = case modelRoot env of
      Nothing -> Set.empty
      Just r -> stateTypes Set.empty [nameText r]
    stateTypes seen = \case
      [] -> Set.filter isProjection seen
      t : rest
        | Set.member t seen -> stateTypes seen rest
        | isProjection t -> stateTypes (Set.insert t seen) rest
        | isJust (nameQualifier' t) -> stateTypes seen rest
        | otherwise ->
            stateTypes (Set.insert t seen) (foldMap typeExprNames (typeBody env t) <> rest)
    nameQualifier' t = if T.any (== '.') t then Just () else Nothing
    -- The type at the end of a path, read from the base's root (no parent)
    -- or from the parent's source part.
    resolveFrom parent (first :| rest) = do
      let h = typeStepName first
      _ <- baseType h
      case parent of
        Nothing
          | isRoot h -> pure ()
          | otherwise ->
              Left $
                errorAt h $
                  nameText h
                    <> " is not a base's root; a projection reads from "
                    <> T.intercalate " or " (map nameText roots)
        Just src
          | nameText h == srcName src || nameText h `elem` srcFactors src -> pure ()
          | otherwise ->
              Left $
                errorAt h $
                  nameText h
                    <> " is not "
                    <> srcName src
                    <> " or one of its factors, where the enclosing projection reads"
      start <- readStep first
      foldM stepTo start rest
    stepTo prev s = do
      let n = typeStepName s
      _ <- baseType n
      if nameText n `elem` srcFactors prev
        then readStep s
        else Left (errorAt n (nameText n <> " is not a factor of " <> srcName prev))
    readStep s = do
      t <- element s
      selectPayload "read" t (typeStepVariants s)
    -- A key is applied before any variant selectors.
    element = \case
      TypeStep n Nothing _ -> pure n
      s@(TypeStep n (Just selector) _) -> do
        k <- case selector of
          SiblingKey key -> key <$ baseType key
          BaseStateKey segments -> baseKeyType n segments
        case typeInfoShape <$> underlying env (nameText n) of
          Just (ShapeList (TermName _) (Just lk))
            | nameText lk == nameText k -> pure (projectionStepType env s)
            | otherwise ->
                Left $
                  errorAt k $
                    nameText n <> " is keyed by " <> nameText lk <> ", not by " <> nameText k
          _ ->
            Left $
              errorAt k $
                nameText n
                  <> " is not a keyed list of a named type, so it takes no key"
    -- The bracketed path starts at the root of the base that owns the
    -- list, even when the list itself is projected from a nested source.
    baseKeyType list segments@(first@(h :| _) :| rest) = do
      root <- case nameQualifier list >>= (`Map.lookup` modelImports env) >>= baseInfoRoot of
        Just n -> Right n
        Nothing -> Left (errorAt h "a base-state key path needs its base's root")
      start <- keyStep list (nameText h == nameText root) (sourceOf (nameText root)) first
      _ <- foldM (keyStep list False) start rest
      case NE.last segments of
        k :| [] -> Right k
        _ :| (v : vs) ->
          Left
            (errorAt (NE.last (v :| vs)) "a base-state key path must end at a named key type")
    keyStep list startsAtRoot src (h :| vs) = do
      _ <- baseType h
      case vs of
        _
          | nameQualifier h /= nameQualifier list
          , not (isModuleName env h) ->
              Left (errorAt h (nameText h <> " is outside the base of " <> nameText list))
        _
          | not startsAtRoot
          , nameText h `notElem` srcFactors src ->
              Left (errorAt h (nameText h <> " is not a factor of " <> srcName src))
        _ -> selectPayload "read a key from" h vs
    selectPayload _ h [] = Right (sourceOf (nameText h))
    selectPayload action h (v : vs) = do
      (label, payload) <- variant (nameText h) (typeBody env (nameText h)) v
      uncurry sourceOfExpr <$> foldM (\(l, p) -> variant l (Just p)) (label, payload) vs
      where
        variant label here n = case step env here n of
          Right (_, Just payload) -> Right (label <> "." <> nameText n, payload)
          Right (_, Nothing) ->
            Left (errorAt n (label <> "." <> nameText n <> " has no payload to " <> action))
          Left NotAVariant -> Left (errorAt n (nameText n <> " is not a variant of " <> label))
          Left (NewtypeOfSum base) ->
            Left
              ( errorAt
                  n
                  (label <> " has no variants of its own; select a variant of " <> nameText base)
              )
          Left NoVariants -> Left (errorAt n (label <> " has no variants"))
    baseType n = case nameQualifier n of
      Just q
        | Map.member q (modelImports env) || Map.member q (modelModules env)
        , isType env (nameText n) ->
            Right ()
      _ ->
        Left $
          errorAt n $
            nameText n <> " is not a type of a base spec; a projection reads a base's state"
    factorsOf t = case typeInfoShape <$> underlying env t of
      Just (ShapeProduct fs) -> map (termKey . factorTerm) fs
      _ -> []
    -- A source: a name for messages, and its body.
    sourceOf t = ProjSource t (typeInfoBody =<< underlying env t)
    srcName (ProjSource n _) = n
    srcFactors (ProjSource _ body) = case body of
      Just (TypeProduct fs) -> map (termKey . factorTerm) fs
      Just (TypeTerm (TermName n)) -> factorsOf (nameText n)
      _ -> []
    -- A payload or element of the source, as a source of its own.
    sourceOfExpr label = \case
      TypeTerm (TermName n) -> sourceOf (nameText n)
      e -> ProjSource label (Just e)
    -- The body of projection d against its source.
    project seen d body src@(ProjSource label sbody) = case (body, sbody) of
      (TypeSum vs, Just (TypeSum svs)) ->
        [ errorAt d $
            "projection "
              <> nameText d
              <> " has no variant "
              <> nameText (variantName sv)
              <> "; it has every variant of "
              <> label
        | sv <- svs
        , nameText (variantName sv) `notElem` map (nameText . variantName) vs
        ]
          <> concat
            [ case find ((== nameText (variantName v)) . nameText . variantName) svs of
                Nothing ->
                  [ errorAt
                      (variantName v)
                      (nameText (variantName v) <> " is not a variant of " <> label)
                  ]
                Just sv -> case (variantPayload v, variantPayload sv) of
                  (Nothing, _) -> []
                  (Just _, Nothing) ->
                    [ errorAt (variantName v) $
                        label <> "." <> nameText (variantName v) <> " has no payload to show"
                    ]
                  (Just p, Just sp) ->
                    project
                      seen
                      (variantName v)
                      p
                      (sourceOfExpr (label <> "." <> nameText (variantName v)) sp)
            | v <- vs
            ]
      (TypeSum _, _) ->
        [ errorAt
            d
            (label <> " is not a sum, so its projection " <> nameText d <> " isn't one")
        ]
      (TypeTerm (TermList (TermName e) key), Just (TypeTerm (TermList (TermName se) skey)))
        | fmap nameText key /= fmap nameText skey ->
            [ errorAt d $
                "projection "
                  <> nameText d
                  <> " is keyed "
                  <> maybe "by nothing" (("by " <>) . nameText) key
                  <> ", but "
                  <> label
                  <> " is keyed "
                  <> maybe "by nothing" (("by " <>) . nameText) skey
            ]
        | otherwise -> part seen (sourceOf (nameText se)) True e
      (TypeTerm (TermList _ _), _) ->
        [ errorAt
            d
            (label <> " is not a list of that kind, so projection " <> nameText d <> " isn't one")
        ]
      (TypeProduct fs, Just _) -> concatMap (part seen src False . termName . factorTerm) fs
      (TypeTerm (TermName n), Just (TypeProduct _)) -> part seen src False n
      (TypeTerm (TermName n), _) -> part seen src True n
      (_, Nothing) ->
        [errorAt d (label <> " has no parts for projection " <> nameText d <> " to show")]
    -- A part of a projection: a part of the source of the same type, or a
    -- projection read inside the source. @whole@: it stands for the whole
    -- source (a list element, or a single term), not one of its factors.
    part seen src whole n
      | isProjection (nameText n) =
          case Map.lookup (nameText n) projections of
            Just (TypeDef d _ _ body (Just path@(TypeStep h _ _ :| _)))
              | Set.member (nameText d) seen -> []
              -- A sibling key lives in the layer's state ('checkProjectionKeys').
              | not (null [() | TypeStep _ (Just SiblingKey {}) _ <- NE.toList path]) -> []
              -- A rooted base-keyed path is checked at its declaration.
              | hasBaseStateKey path
              , isRoot h ->
                  [ errorAt n (nameText d <> " reads from a different base than " <> srcName src)
                  | nameQualifier h /= nameQualifier (h {nameText = srcName src})
                  ]
              | otherwise -> case resolveFrom (Just src) path of
                  Left e -> [e]
                  Right source -> project (Set.insert (nameText d) seen) d body source
            _ -> []
      | whole, nameText n == srcName src = []
      | not whole, nameText n `elem` srcFactors src = []
      | otherwise =
          [ errorAt n $
              nameText n
                <> " is not "
                <> (if whole then "" else "a part of ")
                <> srcName src
                <> "; a projection shows its source's parts, or projections of them"
          ]

-- | Where a projection reads: a name for messages, and the body there.
data ProjSource = ProjSource Text (Maybe TypeExpr)

typeExprNames :: TypeExpr -> [Text]
typeExprNames = \case
  TypeSum vs -> concat [foldMap typeExprNames p | Variant _ p _ <- vs]
  TypeProduct fs -> concatMap (termTypes . factorTerm) fs
  TypeTerm t -> termTypes t
  where
    termTypes (TermName n) = [nameText n]
    termTypes (TermList t _) = termTypes t

hasBaseStateKey :: NonEmpty TypeStep -> Bool
hasBaseStateKey path = not (null [() | TypeStep _ (Just BaseStateKey {}) _ <- NE.toList path])

-- | The names in a projection's path step: its type and its key's.
stepNames :: TypeStep -> [Name]
stepNames (TypeStep n key _) = n : foldMap names key
  where
    names (SiblingKey k) = [k]
    names (BaseStateKey segments) = map NE.head (NE.toList segments)

-- | A projection of one element (@T __from core.Core / core.Missions[core.At]@)
-- takes its key from the factor of the key's type beside it, so each of its
-- uses is a factor of a product that holds one, in the layer's own state.
checkProjectionKeys :: Model -> [CheckError]
checkProjectionKeys env =
  concat
    [ inExpr (nameText (typeDefName t) <$ typeDefFrom t) (typeDefBody t)
    | t <- Map.elems (modelTypeDefs env)
    , isNothing (nameQualifier (typeDefName t))
    ]
  where
    -- The keys each keyed projection of this spec needs, outermost first.
    keyed =
      Map.fromList
        [ (nameText (typeDefName t), map nameText keys)
        | t <- Map.elems (modelTypeDefs env)
        , isNothing (nameQualifier (typeDefName t))
        , Just path <- [typeDefFrom t]
        , let keys = [k | TypeStep n (Just (SiblingKey k)) _ <- NE.toList path, fits n k]
        , not (null keys)
        ]
    -- A key that isn't the list's is reported on the path, not at the uses.
    fits n k = case typeInfoShape <$> underlying env (nameText n) of
      Just (ShapeList _ (Just lk)) -> nameText lk == nameText k
      _ -> False
    -- The list a key picks from, for messages.
    listOf p k =
      case [ nameText n
           | Just path <- [Map.lookup p (modelTypeDefs env) >>= typeDefFrom]
           , TypeStep n (Just (SiblingKey k')) _ <- NE.toList path
           , nameText k' == k
           ] of
        n : _ -> n
        [] -> "a list"
    -- @inside@: the projection whose body this is, if any.
    inExpr inside = \case
      TypeSum vs -> concat [foldMap (inExpr inside) p | Variant _ p _ <- vs]
      TypeProduct fs ->
        concat
          [ inTerm inside siblings (factorTerm f)
          | f <- fs
          , let siblings = [termKey (factorTerm g) | g <- fs, g /= f]
          ]
      TypeTerm t -> inTerm inside [] t
    inTerm inside siblings = \case
      TermList t _ -> inTerm inside [] t
      TermName n
        | Just keys <- Map.lookup (nameText n) keyed -> case inside of
            Just d ->
              [ errorAt n $
                  nameText n
                    <> " shows one element of a base's list, at a key the layer holds, "
                    <> "so it goes in the layer's state, not inside projection "
                    <> d
              ]
            Nothing ->
              [ errorAt n $
                  nameText n
                    <> " shows the "
                    <> listOf (nameText n) k
                    <> " element at a "
                    <> k
                    <> ", so it goes in a product beside a "
                    <> k
              | k <- take 1 (filter (`notElem` siblings) keys)
              ]
        | otherwise -> []

-- ---------- Environment ----------

-- | The body of the type with this name: 'Nothing' for an atomic (which
-- wins over a definition of the same name, an error reported in
-- 'checkTypeDefs') and for an unknown name.
typeBody :: Model -> Text -> Maybe TypeExpr
typeBody env name = Map.lookup name (modelTypes env) >>= typeInfoBody

-- ---------- Headers and the initial state ----------

checkHeaders :: Spec -> [CheckError]
checkHeaders spec =
  [ errorAt n (nameText n <> " is listed twice in __atomics")
  | (n, _) <- repeats nameText (map atomicName (specAtomics spec))
  ]
    <> [ errorAt n (nameText n <> " is listed twice in __events")
       | (n, _) <- repeats nameText (specEvents spec)
       ]
    <> [ errorAt n ("@" <> nameText n <> " is listed twice in __annotations")
       | (n, _) <- repeats nameText (fromMaybe [] (specAnnotations spec))
       ]

-- | Every annotation used is declared in @__annotations@. SumSpec gives
-- annotations no meaning, so this is all it checks of them.
checkAnnotations :: Spec -> [CheckError]
checkAnnotations spec =
  [ errorAt n ("@" <> nameText n <> " is not listed in __annotations")
  | Annotation n _ <- annotationUses spec
  , nameText n `Set.notMember` declared
  ]
  where
    declared = Set.fromList (map nameText (fromMaybe [] (specAnnotations spec)))

-- | The annotations written in a spec: on types, variants (in inline
-- payloads too), product factors and transitions.
annotationUses :: Spec -> [Annotation]
annotationUses spec = concatMap fromDefinition (allDefinitions spec)
  where
    fromDefinition = \case
      DefType (TypeDef _ _ notes body _) -> notes <> fromExpr body
      DefEvent (Event _ _ transitions) ->
        [ a
        | Transition _ branches <- NE.toList transitions
        , b <- NE.toList branches
        , a <- branchAnnotations b
        ]
      _ -> []
    fromExpr = \case
      TypeSum variants ->
        concat [notes <> foldMap fromExpr p | Variant _ p notes <- variants]
      TypeProduct factors -> concatMap factorAnnotations factors
      TypeTerm _ -> []

-- | A spec has exactly one @__init :: P@. @P@ is a whole new state: there's
-- no old value and no input, so nothing in it takes a prime, a naming, a
-- name or an element path. Apart from those it's checked like a target.
-- See "Initial state" in sumspec.md.
checkInit :: FilePath -> Model -> [(Name, Pattern)] -> [CheckError]
checkInit file env inits = case inits of
  [] ->
    [ errorAtPos
        (initialPos file)
        "no __init; every spec needs an initial state, such as __init :: T"
    ]
  _ ->
    [ errorAt k ("__init is written twice (first on line " <> lineOf first <> ")")
    | ((k, _), (first, _)) <- repeats (const "__init") inits
    ]
      <> concat [initValues p <> plain p | (_, p) <- inits]
  where
    -- A name or an element as the whole state is reported, and not
    -- checked further.
    plain p = case bare p of
      PatternName _ -> []
      PatternElement {} -> []
      PatternListUpdate {} -> []
      PatternExpr e | not (null (exprNames e)) -> []
      q -> checkPattern env Map.empty (withoutValues q)
    initValues = \case
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> initValues (PatternPath ns (concat gs))
      PatternAlts {} -> [] -- expanded before this check (see 'expandAlts')
      PatternPrimed pos inner ->
        errorAtPos
          pos
          ( "the initial state has no old value, so nothing in it takes a prime ('); "
              <> "write "
              <> patternKey inner
              <> " without one"
          )
          : initValues inner
      PatternNamed inner n ->
        errorAt
          n
          ("the initial state takes no input, so it names no value; remove #" <> nameText n)
          : initValues inner
      PatternName n ->
        [ errorAt n $
            "the initial state takes no input, so there's no value named "
              <> nameText n
              <> " to use"
        ]
      PatternElement (h :| _) _ _ ->
        [ errorAt h $
            "the initial state takes no input, so an element path can't pick an element; "
              <> "write "
              <> nameText h
        ]
      PatternListUpdate _ pos _ -> [listUpdatePlacement pos]
      PatternPath _ args -> concatMap initValues args
      PatternList _ _ -> []
      PatternEmptyList _ -> []
      PatternBound _ -> []
      PatternExpr e ->
        [ errorAt n $
            "the initial state takes no input, so there's no value named "
              <> nameText n
              <> " to use"
        | n <- exprNames e
        ]
    -- Drops what 'initValues' reports, so it isn't reported again.
    withoutValues = \case
      PatternPath names args ->
        PatternPath names [withoutValues (bare a) | a <- args, keep (bare a)]
      p -> p
    keep = \case
      PatternName _ -> False
      PatternElement {} -> False
      PatternListUpdate {} -> False
      PatternExpr e -> null (exprNames e)
      _ -> True

-- ---------- Type definitions ----------

checkTypeDefs :: Model -> [TypeDef] -> [CheckError]
checkTypeDefs env defs =
  [ errorAt n (nameText n <> " is defined twice (first on line " <> lineOf first <> ")")
  | (TypeDef n _ _ _ _, TypeDef first _ _ _ _) <- repeats (nameText . typeDefName) defs
  ]
    <> [ errorAt n (nameText n <> " is declared in __atomics and also defined")
       | TypeDef n _ _ _ _ <- defs
       , Map.member (nameText n) (modelAtomics env)
       ]
    <> concatMap (checkTypeExpr env . typeDefBody) defs
    <> mapMaybe (newtypeCycle env) (firsts (nameText . typeDefName) defs)

-- | Named constants: each name is new, its type is known, and its value
-- fits that type.
checkConsts :: Model -> [ConstDef] -> [CheckError]
checkConsts env consts =
  [ errorAt n (nameText n <> " is defined twice (first on line " <> lineOf first <> ")")
  | (ConstDef n _ _, ConstDef first _ _) <- repeats (nameText . constName) consts
  ]
    <> concatMap clash (firsts (nameText . constName) consts)
    <> concatMap (constValueErrors env) consts
  where
    clash c
      | Map.member (nameText n) (modelTypeDefs env) =
          [errorAt n (nameText n <> " is defined as a type and as a constant")]
      | Map.member (nameText n) (modelAtomics env) =
          [ errorAt n (nameText n <> " is declared in __atomics and also defined as a constant")
          ]
      | otherwise = []
      where
        n = constName c

-- | The problems with a constant's value: its type is known, and its
-- literal or variant fits that type.
constValueErrors :: Model -> ConstDef -> [CheckError]
constValueErrors env (ConstDef _ ty value)
  | not (isType env (nameText ty)) = [unknownType env ty]
  | otherwise = case value of
      ConstLiteral pos lit
        | literalFits (kindOf env (nameText ty)) lit -> []
        | otherwise ->
            [ errorAtPos pos $
                nameText ty
                  <> " is "
                  <> describeKind (kindOf env (nameText ty))
                  <> ", so "
                  <> renderLiteral lit
                  <> " doesn't fit it"
            ]
      ConstVariant v -> variantRefErrors env "a constant variant" ty v

-- | Defaults (@T __default v@): a type takes one when a part of it can be
-- a value: a sum takes one of its variants, a newtype of an atomic with a
-- base a literal that fits it, and either a constant of the type. A
-- product's default is its factors', and a list, an atomic with no base
-- and a projection take none. See "Defaults" in sumspec.md.
checkDefaults :: Model -> [TypeDef] -> [CheckError]
checkDefaults env defs =
  concat [check d k v | d@TypeDef {typeDefDefault = Just (Default k v)} <- defs]
  where
    check d k value
      | Just _ <- typeDefFrom d =
          [ errorAt k $
              t
                <> " is a projection: its value is read from the base, so it has no default"
          ]
      | otherwise = case typeInfoShape <$> underlying env t of
          Nothing -> [] -- an unknown type or a newtype cycle, reported elsewhere
          Just (ShapeSum _) -> case value of
            DefaultLiteral pos _ ->
              [ errorAtPos pos $
                  t <> " is a sum, so its default is one of its variants, such as " <> firstVariant
              ]
            DefaultName (n :| rest) -> case followPath body (n : rest) of
              Nothing -> []
              Just (v, err)
                | null rest, v == n, Just c <- constant n -> constantOf c n
                | otherwise -> [variantError v err]
          Just (ShapeAtomic Nothing) ->
            [ errorAt k $
                t
                  <> " is an atomic with no base, so no value of it is written; "
                  <> "it has no default"
            ]
          Just (ShapeAtomic (Just _)) -> case value of
            DefaultLiteral pos lit
              | literalFits (kindOf env t) lit -> []
              | otherwise ->
                  [ errorAtPos pos $
                      t
                        <> " is "
                        <> describeKind (kindOf env t)
                        <> ", so "
                        <> renderLiteral lit
                        <> " doesn't fit it"
                  ]
            DefaultName (n :| [])
              | Just c <- constant n -> constantOf c n
            DefaultName (n :| _) ->
              [ errorAt n $
                  t
                    <> " is "
                    <> describeKind (kindOf env t)
                    <> ", so its default is a literal or a constant of "
                    <> t
                    <> "; there's no constant "
                    <> nameText n
              ]
          Just (ShapeProduct _) ->
            [ errorAt k $
                t
                  <> " is a product, so it takes no default: a factor left out "
                  <> "takes its own type's; give the default to the factor's type"
            ]
          Just (ShapeList _ _) ->
            [ errorAt k $
                t <> " is a list, so it takes no default; a list left out may hold any elements"
            ]
          Just (ShapeNewtype _) -> []
      where
        t = nameText (typeDefName d)
        body = typeInfoBody =<< underlying env t
        firstVariant = case body of
          Just (TypeSum (v : _)) -> nameText (variantName v)
          _ -> "V"
        -- The first name that isn't a variant where the path is.
        followPath here = \case
          [] -> Nothing
          v : more -> either (Just . (v,)) (\(_, here') -> followPath here' more) (step env here v)
        constant n = Map.lookup (nameText n) (modelConsts env)
        constantOf c n
          | nameText (constType c) == t = []
          | otherwise =
              [ errorAt n $
                  nameText n
                    <> " is a constant of "
                    <> nameText (constType c)
                    <> ", so it isn't a default of "
                    <> t
              ]
        variantError v = \case
          NotAVariant ->
            errorAt v $
              nameText v
                <> " is not a variant here; "
                <> t
                <> "'s default is one of its variants, such as "
                <> firstVariant
          _ ->
            errorAt v $
              "a default picks a variant inside an inline sum only, and "
                <> nameText v
                <> " comes after a variant whose payload isn't one"

-- | Whether a literal fits a value of this kind: an integer an @__int@ or a
-- @__float@, a decimal only a @__float@, a string only a @__text@.
literalFits :: Kind -> Literal -> Bool
literalFits kind = \case
  LitInt _ -> kind `elem` [KInt, KFloat]
  LitDecimal _ -> kind == KFloat
  LitText _ -> kind == KText

checkTypeExpr :: Model -> TypeExpr -> [CheckError]
checkTypeExpr env = \case
  TypeSum variants ->
    [ errorAt n ("variant " <> nameText n <> " appears twice in this sum")
    | (Variant n _ _, _) <- repeats (nameText . variantName) variants
    ]
      <> concat [checkTypeExpr env p | Variant _ (Just p) _ <- variants]
  TypeProduct (map factorTerm -> terms) ->
    [ errorAt (termName t) ("factor " <> termKey t <> " appears twice in this product")
    | (t, _) <- repeats termKey terms
    ]
      <> concatMap (checkTerm env) terms
  TypeTerm term -> checkTerm env term

checkTerm :: Model -> TypeTerm -> [CheckError]
checkTerm env term =
  [ unknownType env n
  | n <- termName term : termKeys term
  , not (isType env (nameText n))
  ]

-- | A newtype that leads back to itself (@A = B@, @B = A@) has no
-- structure at all. Reported at the definition, with the chain.
newtypeCycle :: Model -> TypeDef -> Maybe CheckError
newtypeCycle env (TypeDef start _ _ _ _) = go [nameText start] (nameText start)
  where
    go seen current = case typeBody env current of
      Just (TypeTerm (TermName next))
        | nameText next == nameText start ->
            Just
              ( errorAt start $
                  "newtype "
                    <> nameText start
                    <> " refers back to itself: "
                    <> T.intercalate " = " (reverse (nameText start : seen))
              )
        | nameText next `elem` seen -> Nothing
        | otherwise -> go (nameText next : seen) (nameText next)
      _ -> Nothing

-- ---------- Transitions ----------

-- | One transition with its event's name and input (then its source,
-- target and guard): what most checks look at. The last name is where
-- the transition is written: the head of its first source argument, so
-- branches under one shared path are told apart.
data Flat
  = Flat Name [Pattern] Pattern Pattern (Maybe Guard) Name (Maybe GuardBranch)

-- | An elaborated branch, with shared paths and source alternatives expanded.
-- The caller supplies the spec after named patterns, guards and paths have expanded.
data TransitionView = TransitionView
  { transitionEvent :: Name
  , transitionSource :: Pattern
  , transitionTarget :: Pattern
  , transitionCondition :: Maybe Guard
  , transitionSite :: SourcePos
  , transitionFallback :: Bool
  , transitionBindings :: Map Text Text
  }

transitionViews :: Model -> Spec -> [TransitionView]
transitionViews env spec =
  [ TransitionView
      event
      from
      to
      guard
      (namePos at)
      (maybe False guardIsOtherwise group)
      names
  | DefEvent e <- specDefinitions spec
  , Flat event input from to guard at group <- flatten (elaborateEvent env e)
  , let names = Map.fromList [(nameText n, k) | (n, k) <- transitionNames env input from]
  ]

initialPattern :: Model -> Pattern -> Pattern
initialPattern env = collapseAlts . elaborateValues env . elaborate env

flatten :: Event -> [Flat]
flatten (Event n input transitions) =
  [ Flat
      n
      (collapseAlts <$> input)
      (expand paths (NE.fromList source))
      (expand paths (collapseAlts <$> to))
      (expandGuard paths <$> guard)
      ( case site of
          Just b -> (patternHead (NE.head from)) {namePos = guardBranchPos b}
          Nothing -> fromMaybe (patternHead (NE.head from)) (listToMaybe picked)
      )
      site
  | Transition paths branches <- NE.toList transitions
  , arms <- NE.toList (groupBranches branches)
  , from <- NE.toList (branchSources (NE.head arms))
  , Branch _ guard to _ _ written <- NE.toList arms
  , -- A fallback excludes its own source's explicit arms only.
  let site = case branchSources (NE.head arms) of
        _ :| [] -> written
        _ -> (\g -> g {guardGroupPos = namePos (patternHead (NE.head from))}) <$> written
  , (source, picked) <- expandSide from
  ]
  where
    expandSide side =
      [ (map fst combo, concatMap snd combo)
      | combo <- traverse expandAlts (NE.toList side)
      ]

-- | A pattern with alternatives (@S.{A | B}@) as the patterns it stands
-- for, one per combination of alternatives, each with the alternatives it
-- picked (outermost first), so a warning can point at them.
expandAlts :: Pattern -> [(Pattern, [Name])]
expandAlts = \case
  PatternAlts prefix alts ->
    [ (q, patternHead alt : picked)
    | alt <- firsts (nameText . patternHead) (NE.toList alts)
    , (q, picked) <- expandAlts (under prefix (unbind alt))
    ]
  PatternPath names args -> [(PatternPath names qs, picked) | (qs, picked) <- each args]
  PatternElement names key args ->
    [(PatternElement names key qs, picked) | (qs, picked) <- each args]
  PatternNaming kind p n -> [(PatternNaming kind q n, picked) | (q, picked) <- expandAlts p]
  PatternPrimed pos p -> [(PatternPrimed pos q, picked) | (q, picked) <- expandAlts p]
  PatternListUpdate op pos p -> [(PatternListUpdate op pos q, picked) | (q, picked) <- expandAlts p]
  p -> [(p, [])]
  where
    each args = [(map fst combo, concatMap snd combo) | combo <- traverse expandAlts args]
    -- A repeated alternative and a binding inside one are reported by
    -- 'checkAlternatives'; the expansion leaves them out.
    unbind = \case
      PatternNamed p _ -> unbind p
      PatternPath names [PatternBound _] -> PatternPath names []
      PatternElement names key [PatternBound _] -> PatternElement names key []
      PatternPath names args -> PatternPath names (map unbind args)
      PatternElement names key args -> PatternElement names key (map unbind args)
      PatternAlts names alts -> PatternAlts names (fmap unbind alts)
      PatternPrimed pos p -> PatternPrimed pos (unbind p)
      PatternListUpdate op pos p -> PatternListUpdate op pos (unbind p)
      p -> p
    -- An alternative is written from the prefix: @Flying(...)@ in
    -- @MissionFlight.{...}@ is @MissionFlight.Flying(...)@.
    under prefix = \case
      PatternPath names args -> PatternPath (prefix <> names) args
      PatternAlts names alts -> PatternAlts (prefix <> names) alts
      p -> p

-- | Alternatives (@S.{A | B}@) go only in a source and in a guard, which
-- can test for several states; a target, an input and an @__init@ each
-- give one. An alternative is written once in its group, and binds no
-- value: the other alternatives don't have it.
checkAlternatives :: [Pattern] -> [Event] -> [CheckError]
checkAlternatives inits events =
  concat
    [ misplaced
        "the initial state is one state, so it has no alternatives; pick one variant"
        p
    | p <- inits
    ]
    <> concat
      [ misplaced "an input is one value, so it has no alternatives; pick one variant" p
      | Event _ inputs _ <- events
      , p <- inputs
      ]
    <> concat
      [ misplaced "a target sets one state, so it has no alternatives; pick one variant" p
      | Event _ _ transitions <- events
      , Transition _ branches <- NE.toList transitions
      , Branch _ _ to _ _ _ <- NE.toList branches
      , p <- NE.toList to
      ]
    <> concatMap inGroups (inits <> concatMap eventPatterns events)
  where
    misplaced message p = [errorAt (NE.head prefix) message | prefix <- outermost p]
    outermost = \case
      PatternAlts prefix _ -> [prefix]
      PatternPath _ args -> concatMap outermost args
      PatternElement _ _ args -> concatMap outermost args
      PatternListUpdate _ _ p -> outermost p
      PatternNamed p _ -> outermost p
      PatternPrimed _ p -> outermost p
      _ -> []
    inGroups p =
      concat
        [ [ errorAt (patternHead alt) $
              renderAlt prefix alt <> " is written twice in these alternatives"
          | (alt, _) <- repeats (nameText . patternHead) (NE.toList alts)
          ]
            <> [ errorAt n $
                   "an alternative binds no value, since the other alternatives don't have it; "
                     <> "write a transition for it, or name the value outside the alternatives"
               | alt <- NE.toList alts
               , n <- bindings alt
               ]
        | (prefix, alts) <- groups p
        ]
    renderAlt prefix alt =
      T.intercalate "." (map nameText (NE.toList prefix))
        <> "."
        <> nameText (patternHead alt)
    -- Every group of alternatives, with its prefix, at any depth.
    groups = \case
      PatternAlts prefix alts ->
        (prefix, alts) : concatMap groups (NE.toList alts)
      PatternPath _ args -> concatMap groups args
      PatternElement _ _ args -> concatMap groups args
      PatternListUpdate _ _ p -> groups p
      PatternNamed p _ -> groups p
      PatternPrimed _ p -> groups p
      _ -> []
    bindings = \case
      PatternNamed p n -> n : bindings p
      PatternBound n -> [n]
      PatternPath _ args -> concatMap bindings args
      PatternElement _ _ args -> concatMap bindings args
      PatternListUpdate _ _ p -> bindings p
      PatternPrimed _ p -> bindings p
      PatternAlts _ alts -> concatMap bindings alts
      _ -> []

-- | Alternatives where they aren't allowed (a target, an input, an
-- @__init@) are reported by 'checkAlternatives' and then read as their
-- first alternative, so nothing else is reported about them.
collapseAlts :: Pattern -> Pattern
collapseAlts p = case expandAlts p of
  (q, _) : _ -> q
  [] -> p

-- | A guard reads where the source's arguments go, so each pattern in it
-- gets the shared paths around it, as the source does: after @App =>@,
-- @Link.Off@ is @App(Link.Off)@.
expandGuard :: [Shared] -> Guard -> Guard
expandGuard paths = \case
  GuardPattern p -> case [GuardPattern (expand paths (q :| [])) | (q, _) <- expandAlts p] of
    [g] -> g
    g : gs -> GuardOr (g :| gs)
    [] -> GuardPattern (expand paths (p :| []))
  g@(GuardCompare {}) -> g
  g@(GuardIn {}) -> g
  g@GuardCall {} -> g
  GuardNot g -> GuardNot (expandGuard paths g)
  GuardAnd gs -> GuardAnd (fmap (expandGuard paths) gs)
  GuardOr gs -> GuardOr (fmap (expandGuard paths) gs)

-- | A side of a transition as one pattern: its shared paths put back
-- around it (@S1 / S2 => a * b@ is @S1(S2(a * b))@).
expand :: [Shared] -> NonEmpty Pattern -> Pattern
expand paths side = case reverse paths of
  [] -> NE.head side
  innermost : outer -> foldl (wrap . pure) (wrap (NE.toList side) innermost) outer
  where
    wrap args (Shared names key) =
      maybe (PatternPath names args) (\k -> PatternElement names k args) key

-- | Every event is listed in @__events@ and defined once, with all its
-- transitions; every listed event is defined. The input is checked once
-- per event, like a source: it's what the event brings, so it can name
-- values but not give new ones.
checkEvents :: Model -> Spec -> [Event] -> [CheckError]
checkEvents env spec events =
  [ errorAt n ("event " <> nameText n <> " is not listed in __events")
  | Event n _ _ <- firsts (nameText . eventName) events
  , nameText n `Set.notMember` listed
  , isNothing (nameQualifier n) -- a reaction: the event is the base's
  ]
    <> [ errorAt n $
           "event "
             <> nameText n
             <> " is defined twice (first on line "
             <> lineOf first
             <> "); write all its transitions under one name, each starting with ::"
       | (Event n _ _, Event first _ _) <- repeats (nameText . eventName) events
       ]
    <> [ errorAt n ("event " <> nameText n <> " is listed in __events but has no transition")
       | n <- firsts nameText (specEvents spec)
       , nameText n `Set.notMember` defined
       ]
    <> concatMap checkInput (concatMap eventInputs events)
  where
    listed = Set.fromList (map nameText (specEvents spec))
    defined = Set.fromList (map (nameText . eventName) events)
    checkInput input =
      checkPrimes Source input
        <> misplacedValues input
        <> [ errorAt k "an element path goes on the source or target side, not in the input"
           | k <- elementKeys input
           ]
        -- An element in the input is reported above; its key can't be
        -- named anywhere the input could see it.
        <> [ e
           | null (elementKeys input)
           , e <-
               checkPattern env (Map.fromList [(nameText n, k) | (n, k) <- namings input]) input
           ]

-- Check only names read by a shared ending. Ordinary transition checks
-- report missing names and duplicate bindings in each source separately.
checkSharedBindings :: Model -> Event -> [CheckError]
checkSharedBindings env (Event _ inputs transitions) =
  [ errorAt
      n
      ( "shared binding "
          <> nameText n
          <> " has type "
          <> actual
          <> " but the first source binds it as "
          <> expected
      )
  | Transition paths branches <- NE.toList transitions
  , b <- NE.toList branches
  , first :| rest@(_ : _) <- [branchSources b]
  , let
      bindings = transitionNames env inputs . expand paths
      types = Map.fromList [(nameText x, t) | (x, t) <- bindings first]
      used = Set.fromList (map nameText (endingUses b))
  , source <- rest
  , (n, actual) <- bindings source
  , Set.member (nameText n) used
  , Just expected <- [Map.lookup (nameText n) types]
  , actual /= expected
  ]
  where
    endingUses b =
      foldMap guardUses (branchGuard b)
        <> concatMap nameUses (branchTo b)
        <> concat
          [ concatMap (concatMap nameUses) args
          | Dispatch _ args <- maybeToList (branchDispatch b)
          ]
    guardUses = \case
      GuardPattern p -> nameUses p
      GuardCompare _ a b -> operand a <> operand b
      GuardIn a xs -> operand a <> [xs]
      GuardCall _ args -> concatMap operand args
      GuardNot g -> guardUses g
      GuardAnd gs -> concatMap guardUses gs
      GuardOr gs -> concatMap guardUses gs
    operand = \case
      OperandName n -> [n]
      OperandLength n -> [n]
      _ -> []

checkTransitions :: Model -> [Flat] -> [CheckError]
checkTransitions env = concatMap checkTransition
  where
    checkTransition (Flat _ input from to guard _ _) =
      checkPrimes Source from
        <> checkPrimes Target to
        <> misplacedValues from
        <> checkNamings env input from to
        <> checkElementsIn from
        <> checkPattern env names from
        <> checkPattern env names to
        <> checkSides env names from to
        <> checkNewStateWrites from to
        <> checkListUpdates env names from guard to
      where
        names = Map.fromList [(nameText n, k) | (n, k) <- transitionNames env input from]

-- | A transition picks several elements (@L[each ...]@) once.
-- The source here includes its shared paths.
checkElementsIn :: Pattern -> [CheckError]
checkElementsIn from =
  [ errorAt x $
      "a transition picks several elements once; "
        <> elementSegmentIn h first
        <> " already does here"
  | (h, first) : rest <- [nubOrdOn same (manyKeys from)]
  , (_, keyName -> x) <- rest
  ]
  where
    same (h, k) = (nameText h, renderKey k)

-- | @L[each ...]@ picks elements, and may name their key, so it is
-- written where names are given: on the source side, or in a shared path,
-- which is written once for both sides. The target uses the name,
-- @L[x]@, and a guard picks no elements. Checked on the transitions as written, as the
-- checker puts a shared path on both sides.
checkWrittenKeys :: Event -> [CheckError]
checkWrittenKeys (Event _ _ transitions) =
  concat
    [ [ errorAt (keyName k) $ case keyBinder k of
          Just x ->
            "on the target side, write "
              <> nameText h
              <> "["
              <> nameText x
              <> "]; each #"
              <> nameText x
              <> " names the key on the source side"
          Nothing ->
            "on the target side, "
              <> elementSegmentIn h k
              <> " can't be written; name the key on the source side, "
              <> elementSegmentIn h (withKeyName k)
              <> ", and write "
              <> nameText h
              <> "[p] here"
      | (h, k) <- concatMap manyKeys (NE.toList to)
      ]
        <> [ errorAt x $
               "a guard can't pick elements with "
                 <> elementSegmentIn h k
                 <> "; write it on the source side"
           | (h, k@(keyName -> x)) <- concatMap manyKeys (maybe [] guardPatterns guard)
           ]
    | Transition _ branches <- NE.toList transitions
    , Branch _ guard to _ _ _ <- NE.toList branches
    ]

-- | @L[each]@ or @L[each in xs]@ with the key named @p@, for a message
-- that suggests naming it.
withKeyName :: ElementKey -> ElementKey
withKeyName k = case k of
  KeyEach pos _ xs -> KeyEach pos (Just (Name pos "p")) xs
  KeyOne _ -> k

-- | @L[each ...]@, for messages.
elementSegmentIn :: Name -> ElementKey -> Text
elementSegmentIn h k = nameText h <> renderKey k

-- | The two sides of a transition are states of the same type: they're
-- headed by the same type name (an element path by its list type). An
-- unknown type or name is reported elsewhere, so it isn't compared. See
-- "Arguments in state patterns" in sumspec.md.
checkSides :: Model -> Names -> Pattern -> Pattern -> [CheckError]
checkSides env names from to =
  [ errorAt (patternHead to) $
      "the target is a state of "
        <> toKey
        <> ", but the source (line "
        <> lineOf (patternHead from)
        <> ") is a state of "
        <> fromKey
        <> "; both sides of a transition are states of the same type"
  | Just fromKey <- [argKey env names from]
  , Just toKey <- [argKey env names to]
  , isType env fromKey
  , isType env toKey
  , fromKey /= toKey
  ]

-- | A prime goes directly after its pattern. Check the original source
-- because the AST does not retain whitespace before the prime.
warnPrimeSpaces :: Text -> [Pattern] -> [CheckError]
warnPrimeSpaces source patterns =
  [ CheckError Warning pos message
  | p <- patterns
  , (pos, message) <- suffixes p
  , maybe True isSpace (charBefore sourceLines pos)
  ]
  where
    sourceLines = T.lines source
    suffixes = \case
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> suffixes (PatternPath ns (concat gs))
      PatternAlts _ alts -> concatMap suffixes alts
      PatternPrimed pos inner -> (pos, primeMessage inner) : suffixes inner
      PatternNamed inner _ -> suffixes inner
      PatternPath _ args -> concatMap suffixes args
      PatternElement _ _ args -> concatMap suffixes args
      PatternListUpdate _ _ p -> suffixes p
      PatternList _ _ -> []
      PatternEmptyList _ -> []
      PatternName _ -> []
      PatternBound _ -> []
      PatternExpr _ -> []
    primeMessage = \case
      PatternPath (n :| []) [] ->
        "a prime (') goes right after its name, with no space: write "
          <> nameText n
          <> "'"
      _ -> "a prime (') goes right after the pattern it marks, with no space"

-- | The character before a position on its line, or 'Nothing' at the start
-- of the line. Columns are counted as megaparsec counts them, with a tab
-- reaching the next multiple of 8, plus one.
charBefore :: [Text] -> SourcePos -> Maybe Char
charBefore sourceLines pos = case drop (unPos (sourceLine pos) - 1) sourceLines of
  line : _ -> go 1 Nothing (T.unpack line)
  [] -> Nothing
  where
    column = unPos (sourceColumn pos)
    go c previous rest
      | c >= column = previous
      | otherwise = case rest of
          [] -> Nothing
          x : xs -> go (next c x) (Just x) xs
    next c '\t' = ((c - 1) `div` 8 + 1) * 8 + 1
    next c _ = c + 1

-- | Where a part is in a state: the head type, then each variant, argument
-- head and element (@Todos[id]@) on the way down. Products are keyed by
-- type, so a part has the same position on both sides of a transition.
type Position = [Text]

-- | A prime marks a new value of a part that keeps its place, so it
-- doesn't go inside a new state: a variant on the target side that the
-- source doesn't fix. Nothing there has an old value to change. Other
-- misplaced primes are reported by 'checkPrimes', and sides of different
-- types by 'checkSides'. See "Source and target" in sumspec.md.
checkNewStateWrites :: Pattern -> Pattern -> [CheckError]
checkNewStateWrites from to
  | patternKey from /= patternKey to = []
  | otherwise = go [] Nothing to
  where
    fixed = fixedVariants from
    -- @new@ is the enclosing new state, as written (@Page.Plan@).
    go at new = \case
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> go at new (PatternPath ns (concat gs))
      PatternAlts {} -> [] -- expanded before this check (see 'expandAlts')
      PatternPrimed pos (PatternPath (n :| []) []) ->
        [ errorAtPos pos $
            label
              <> " is a new state here (the source doesn't fix it), so "
              <> nameText n
              <> " has no old value to change; write "
              <> nameText n
              <> " without a prime ('), or leave it out"
        | Just label <- [new]
        ]
      PatternPrimed _ p -> go at new p
      PatternNamed p _ -> go at new p
      PatternPath (h :| path) args ->
        let
          steps = variantSteps at h path
          new' = case new of
            Just _ -> new
            Nothing -> snd <$> find ((`Set.notMember` fixed) . fst) steps
        in
          concatMap (go (lastPosition at h steps) new') args
      PatternListUpdate op pos p ->
        [ errorAtPos pos $
            "a keyed list update needs an existing list; "
              <> label
              <> " is a new state here"
        | Just label <- [new]
        ]
          <> go
            at
            ( case op of
                InsertElement -> Just (patternKey p <> " at its inserted key")
                DeleteElement -> new
            )
            p
      PatternElement (h :| _) key args ->
        concatMap (go (at <> [elementSegment h key]) new) args
      PatternList _ _ -> []
      PatternEmptyList _ -> []
      PatternName _ -> []
      PatternBound _ -> []
      PatternExpr _ -> []

-- | A list location includes the enclosing types, variants and element keys.
-- Transition bindings are unique, so a key name identifies that binding
-- throughout the flattened source, guard and target.
listElements :: Pattern -> [(Position, Pattern)]
listElements = go []
  where
    go at p = case p of
      PatternPath (h :| path) args ->
        descend (lastPosition at h (variantSteps at h path)) args
      PatternElement (h :| _) key args ->
        (at, p) : descend (at <> [elementSegment h key]) args
      PatternListUpdate _ _ (PatternElement (h :| _) key args) ->
        (at, p) : descend (at <> [elementSegment h key]) args
      PatternNamed q _ -> go at q
      PatternPrimed _ q -> go at q
      _ -> []
    descend at = concatMap (go at)

-- | In each alternative of the guard, the source and positive tests can
-- establish presence. To establish absence, a negated test must end in a
-- bare element path. Any enclosing variant and element must already match,
-- since otherwise failure of the enclosing pattern explains the negation.
checkListUpdates
  :: Model -> Names -> Pattern -> Maybe Guard -> Pattern -> [CheckError]
checkListUpdates env names from guard to =
  [ errorAtPos pos $
      "to "
        <> verb op
        <> " "
        <> elementSegmentIn h (KeyOne key)
        <> ", the source or guard must require that key to be "
        <> (case op of InsertElement -> "absent"; DeleteElement -> "present")
  | (at, PatternListUpdate op pos (PatternElement (h :| []) (KeyOne key) _)) <-
      listElements to
  , Just (TypeTerm (TermList _ (Just keyType))) <- [typeBody env (nameText h)]
  , Map.lookup (nameText key) names == Just (nameText keyType)
  , let wanted = at <> [elementSegment h (KeyOne key)]
  , not (all (proves op wanted) alternatives)
  ]
  where
    verb InsertElement = "insert"
    verb DeleteElement = "delete"
    alternatives = maybe [([], [])] patternClauses guard
    present p =
      [ at <> [elementSegment h key]
      | (at, PatternElement (h :| []) key@(KeyOne _) _) <- listElements p
      ]
    proves op wanted (positive, negative) =
      let known = Set.fromList (concatMap present (from : positive))
      in  case op of
            DeleteElement -> wanted `Set.member` known
            InsertElement ->
              let variants = foldMap fixedVariants (from : positive)
              in  any (absent variants known [] wanted) negative
    absent variants known at wanted = \case
      PatternPath (h :| path) [p]
        | let steps = variantSteps at h path
        , all ((`Set.member` variants) . fst) steps ->
            absent variants known (lastPosition at h steps) wanted p
      PatternElement (h :| []) key@(KeyOne _) args
        | let here = at <> [elementSegment h key] -> case args of
            [] -> here == wanted
            [p] | here `Set.member` known -> absent variants known here wanted p
            _ -> False
      _ -> False

-- | The variant positions a pattern writes: each variant of a dotted path,
-- at every depth.
fixedVariants :: Pattern -> Set Position
fixedVariants = go []
  where
    go at = \case
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> go at (PatternPath ns (concat gs))
      PatternAlts {} -> Set.empty -- expanded before this check (see 'expandAlts')
      PatternPath (h :| path) args ->
        let steps = variantSteps at h path
        in  Set.fromList (map fst steps)
              <> foldMap (go (lastPosition at h steps)) args
      PatternElement (h :| _) key args -> foldMap (go (at <> [elementSegment h key])) args
      PatternListUpdate _ _ p -> go at p
      PatternPrimed _ p -> go at p
      PatternNamed p _ -> go at p
      PatternList _ _ -> Set.empty
      PatternEmptyList _ -> Set.empty
      PatternName _ -> Set.empty
      PatternBound _ -> Set.empty
      PatternExpr _ -> Set.empty

-- | Each variant of the path @h.V1.V2@ at @at@: its position, and the path
-- up to it as written (@h.V1@).
variantSteps :: Position -> Name -> [Name] -> [(Position, Text)]
variantSteps at h path =
  [ ( at <> map nameText (h : vs)
    , T.intercalate "." (map nameText (h : vs))
    )
  | k <- [1 .. length path]
  , let vs = take k path
  ]

-- | The position a path ends at: its last variant, or its head type.
lastPosition :: Position -> Name -> [(Position, Text)] -> Position
lastPosition at h steps = case steps of
  [] -> at <> [nameText h]
  _ -> fst (last steps)

elementSegment :: Name -> ElementKey -> Text
elementSegment h key = nameText h <> "[" <> nameText (keyName key) <> "]"

-- | A list goes only as the whole body of a type definition, so every
-- list has a type name (@Points = [Point]@) and is written by it, in
-- patterns as well. A list's element is a type name too (@Row = [Cell]@
-- for a list of lists).
checkListPlaces :: [TypeDef] -> [Pattern] -> [Flat] -> [CheckError]
checkListPlaces defs inits transitions =
  concatMap (definitionLists . typeDefBody) defs
    <> concatMap patternLists inits
    <> concat
      [ concatMap patternLists (i <> [from, to])
      | Flat _ i from to _ _ _ <- transitions
      ]
  where
    report term = errorAt (termName term)
    definitionLists = \case
      TypeTerm (TermList element _) -> elementLists element
      TypeTerm (TermName _) -> []
      expr -> inlineLists expr
    inlineLists = \case
      TypeSum variants -> concat [inlineLists p | Variant _ (Just p) _ <- variants]
      TypeProduct (map factorTerm -> terms) -> concatMap termLists terms
      TypeTerm term -> termLists term
    termLists = \case
      TermName _ -> []
      term ->
        [ report term $
            "a list goes only as a whole type definition; give it a type name, "
              <> "such as L = [T], and write the name here"
        ]
    elementLists = \case
      TermName _ -> []
      term ->
        [ report term $
            "the element of a list is a type name; give the inner list a type name, "
              <> "such as L = [T]"
        ]
    patternLists = \case
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> patternLists (PatternPath ns (concat gs))
      PatternAlts _ alts -> concatMap patternLists alts
      PatternList t key ->
        [ report (TermList t key) $
            "a list isn't written in a pattern; give it a type name, such as "
              <> "L = [T], and write the name (L, or L#l to name it)"
        ]
      PatternEmptyList _ -> []
      PatternPath _ args -> concatMap patternLists args
      PatternElement _ _ args -> concatMap patternLists args
      PatternListUpdate _ _ p -> patternLists p
      PatternNamed p _ -> patternLists p
      PatternPrimed _ p -> patternLists p
      PatternName _ -> []
      PatternBound _ -> []
      PatternExpr _ -> []

-- | The names a transition gives, with their types: in its input and on
-- its source side.
transitionNames :: Model -> [Pattern] -> Pattern -> [(Name, Text)]
transitionNames env input from =
  concatMap namings input <> namings from <> keyNamings env from

-- | The keys an element path over several elements names (@x@ in
-- @L[each #x]@ and @L[each #x in xs]@), each with the key type of its list. A list
-- without a key is reported by 'checkElement', so its key gets no type.
keyNamings :: Model -> Pattern -> [(Name, Text)]
keyNamings env p =
  [ (x, nameText k)
  | (h, key) <- manyKeys p
  , Just x <- [keyBinder key]
  , Just (TypeTerm (TermList _ (Just k))) <- [typeBody env (nameText h)]
  ]

-- | The element paths over several elements in a pattern (@L[each ...]@),
-- as the list type and the key.
manyKeys :: Pattern -> [(Name, ElementKey)]
manyKeys = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> manyKeys (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap manyKeys alts
  PatternListUpdate _ _ p -> case p of
    PatternElement _ _ args -> concatMap manyKeys args
    _ -> []
  PatternElement (h :| _) k args ->
    [(h, k) | many k] <> concatMap manyKeys args
  PatternPath _ args -> concatMap manyKeys args
  PatternNamed p _ -> manyKeys p
  PatternPrimed _ p -> manyKeys p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []
  where
    many = \case
      KeyOne _ -> False
      KeyEach {} -> True

-- | The values a pattern names (@P#x@), with the type of each: the head
-- type of @P@, or its list type. A name given to a name (@x#y@) is an
-- error, so it gives no type here.
namings :: Pattern -> [(Name, Text)]
namings = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> namings (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap namings alts
  PatternNamed (PatternName _) _ -> []
  PatternNamed (PatternExpr _) _ -> []
  -- Naming an element is an error, so it gives no type either.
  PatternNaming NamePattern p@PatternElement {} _ -> namings p
  PatternNamed p n -> (n, patternKey p) : namings p
  PatternPath _ args -> concatMap namings args
  PatternElement _ _ args -> concatMap namings args
  PatternListUpdate _ _ p -> namings p
  PatternPrimed _ p -> namings p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []

-- | The keys of the element paths in a pattern (@id@ in @Todos[id]@).
elementKeys :: Pattern -> [Name]
elementKeys = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> elementKeys (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap elementKeys alts
  PatternElement _ k args -> keyName k : concatMap elementKeys args
  PatternListUpdate _ _ p -> elementKeys p
  PatternPath _ args -> concatMap elementKeys args
  PatternNamed p _ -> elementKeys p
  PatternPrimed _ p -> elementKeys p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []

-- | The element paths in a pattern, as the list type and the key.
elementPaths :: Pattern -> [(Text, Name)]
elementPaths = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> elementPaths (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap elementPaths alts
  PatternElement (h :| _) k args -> (nameText h, keyName k) : concatMap elementPaths args
  PatternListUpdate _ _ p -> elementPaths p
  PatternPath _ args -> concatMap elementPaths args
  PatternNamed p _ -> elementPaths p
  PatternPrimed _ p -> elementPaths p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []

-- | Where names may be given: once each, in the input or on the source
-- side, and only to a type pattern. On the target side a name is only
-- used, to set a value.
checkNamings :: Model -> [Pattern] -> Pattern -> Pattern -> [CheckError]
checkNamings env input from to =
  [ errorAt n (nameText n <> " is named twice in this transition")
  | ((n, _), _) <- repeats (nameText . fst) (transitionNames env input from)
  ]
    <> [ errorAt n $
           "a value is named only in the input or on the source side; "
             <> "on the target side, write the name alone: "
             <> nameText n
       | (_, n) <- named to
       ]
    <> [ errorAt
           n
           ("only a type pattern can be named; " <> nameText x <> " already names a value")
       | (PatternName x, n) <- concatMap named (input <> [from])
       ]
    <> [ errorAt n "an element can't be named yet; name its parts instead"
       | (PatternElement {}, n) <- concatMap named (input <> [from])
       ]

-- | Every @P#x@ in a pattern, as @P@ and @x@.
named :: Pattern -> [(Pattern, Name)]
named = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> named (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap named alts
  PatternNaming NameKeyedList p@(PatternElement ns _ _) n ->
    (PatternPath ns [], n) : named p
  PatternNamed p n -> (p, n) : named p
  PatternPath _ args -> concatMap named args
  PatternElement _ _ args -> concatMap named args
  PatternListUpdate DeleteElement _ (PatternElement _ KeyEach {} _) -> []
  PatternListUpdate _ _ p -> named p
  PatternPrimed _ p -> named p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []

-- | The side of a transition a pattern is on: the source is a
-- precondition, the target is the effect.
data Side = Source | Target

-- | A prime marks a new value, so it goes only on the target side, once,
-- on a bare type name (@Missions'@). On a path or after arguments it
-- would say nothing new: the written variant already gives the value.
checkPrimes :: Side -> Pattern -> [CheckError]
checkPrimes side = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> checkPrimes side (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap (checkPrimes side) alts
  PatternPrimed pos inner ->
    [ errorAtPos pos "a prime (') marks a new value, so it can only be on the target side"
    | Source <- [side]
    ]
      <> case inner of
        PatternPrimed _ _ -> [errorAtPos pos "a name takes at most one prime (')"]
        PatternPath (_ :| []) [] -> []
        PatternElement names _ _ ->
          [ errorAtPos pos $
              "an element takes no prime ('); prime its parts instead, such as "
                <> nameText (NE.head names)
                <> "[x](A')"
          ]
        _ ->
          [ errorAtPos pos $
              "a prime (') goes only on a bare type name; "
                <> "a written variant or argument already says what the new value is"
          ]
      <> checkPrimes side inner
  PatternPath _ args -> concatMap (checkPrimes side) args
  PatternElement _ _ args -> concatMap (checkPrimes side) args
  PatternListUpdate _ _ p -> checkPrimes side p
  PatternNamed p _ -> checkPrimes side p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []
  PatternExpr _ -> []

-- | What a position in a pattern stands for: a type or a variant, with a
-- label for messages (@Page.Plan@) and the type expression its path and
-- arguments look into. The body is 'Nothing' for an atomic type and for a
-- variant without a payload.
data Node = Node
  { nodeLabel :: Text
  , nodeBody :: Maybe TypeExpr
  }

typeNode :: Model -> Text -> Maybe Node
typeNode env name
  | isType env name = Just (Node name (typeBody env name))
  | otherwise = Nothing

-- ---------- Bare bindings ----------

-- | What @#n@ finds in the parentheses after a head.
data Bound
  = -- | One value, of this type.
    BoundValue Name
  | -- | No single value; the message says why.
    BoundNothing (Name -> Text)
  | -- | The head doesn't resolve, which 'checkPattern' reports.
    BoundUnresolved

-- | What a type or a variant holds. A newtype holds its base, so a newtype
-- of a newtype binds the next value, not the innermost.
nodeBound :: Node -> Bound
nodeBound node = case nodeBody node of
  Just (TypeTerm (TermName base)) -> BoundValue base
  Just (TypeTerm (TermList _ _)) ->
    BoundNothing $ \n ->
      label
        <> " is a list type, so it holds no single value; write "
        <> label
        <> "#"
        <> nameText n
  Just (TypeSum _) ->
    BoundNothing $ \_ ->
      label <> " is a sum, so it holds no single value; pick a variant with \".\""
  Just (TypeProduct (map factorTerm -> factors)) ->
    BoundNothing $ \n ->
      label
        <> " holds several parts, so #"
        <> nameText n
        <> " can't bind them; name a part, such as "
        <> label
        <> "("
        <> T.concat (take 1 (map termKey factors))
        <> "#"
        <> nameText n
        <> ")"
  Nothing ->
    BoundNothing $ \n ->
      label <> " holds no value inside it; write " <> label <> "#" <> nameText n
  where
    label = nodeLabel node

-- | What @#n@ finds after a path.
pathBound :: Model -> NonEmpty Name -> Bound
pathBound env (h :| path) = case typeNode env (nameText h) of
  Just node | Right (end, _) <- resolve env node h path -> nodeBound end
  _ -> BoundUnresolved

-- | What @#n@ finds after an element path. Like the arguments of an
-- element (see 'checkElement'), it is a product's factors, or else one
-- value of the element type.
elementBound :: Model -> NonEmpty Name -> Name -> Bound
elementBound env (h :| path) key = case nodeBody <$> typeNode env (nameText h) of
  Just (Just (TypeTerm (TermList element (Just _))))
    | null path -> case element of
        TermName e
          | Just body@(TypeProduct _) <- typeBody env (nameText e) ->
              nodeBound (Node label (Just body))
          | otherwise -> BoundValue e
        TermList _ _ -> nodeBound (Node label (Just (TypeTerm element)))
  _ -> BoundUnresolved
  where
    label = nameText h <> "[" <> nameText key <> "]"

-- | Reads @Head(#n)@ as @Head(T#n)@, where @T@ is what @Head@ holds, so no
-- other check needs to know the short form. A head that holds no single
-- value is reported by 'checkBoundHeads'; it becomes @Head#n@, so that @n@
-- is still a name and its uses aren't reported too.
elaborate :: Model -> Pattern -> Pattern
elaborate env = \case
  PatternPath names [PatternBound n] -> case pathBound env names of
    BoundValue base -> PatternPath names [explicit base n]
    _ -> PatternNamed (PatternPath names []) n
  PatternElement names key [PatternBound n] -> case elementBound env names (keyName key) of
    BoundValue base -> PatternElement names key [explicit base n]
    _ -> PatternElement names key []
  PatternPath names args
    | BoundValue base <- pathBound env names
    , Just inner <- throughProduct env base args ->
        PatternPath names [elaborate env inner]
    | BoundValue _ <- pathBound env names
    , Just e <- multiplied args ->
        PatternPath names [PatternExpr e]
    | otherwise -> PatternPath names (map (elaborate env) args)
  PatternElement names key args
    | BoundValue base <- elementBound env names (keyName key)
    , Just inner <- throughProduct env base args ->
        PatternElement names key [elaborate env inner]
    | BoundValue _ <- elementBound env names (keyName key)
    , Just e <- multiplied args ->
        PatternElement names key [PatternExpr e]
    | otherwise -> PatternElement names key (map (elaborate env) args)
  PatternNaming kind p n -> PatternNaming kind (elaborate env p) n
  PatternListUpdate op pos p -> PatternListUpdate op pos (elaborate env p)
  PatternPrimed pos p -> PatternPrimed pos (elaborate env p)
  -- A binding inside alternatives is an error ('checkAlternatives'), so
  -- they hold no @#n@ to read.
  p -> p
  where
    explicit base n = PatternNamed (PatternPath (Name (namePos n) (nameText base) :| []) []) n
    -- A head that holds one value takes no factors, so values joined by
    -- "*" under it (@Attempts(n * 2)@) are a multiplication. The operator's
    -- position is where its right operand starts.
    multiplied = \case
      first : rest@(_ : _) -> do
        e <- value first
        es <- traverse value rest
        pure (foldl (\l r -> ExprBin OpMul (exprPos r) l r) e es)
      _ -> Nothing
    value = \case
      PatternName n -> Just (ExprName n)
      PatternPath (c :| []) [] -> Just (ExprConst c)
      PatternExpr e -> Just e
      _ -> Nothing

-- | The arguments of a head that holds one value of the named product
-- @base@, written as the product's factors, as the product they stand
-- for: @Plot.Drawn(Boundary)@ is @Plot.Drawn(PlotDrawn(Boundary))@, one
-- level deep. Several arguments are factors (never a multiplication: a
-- product isn't a number), and so is one headed by another type. A lone
-- name or constant may be the whole value or a factor, which only its
-- type tells: 'checkArgs' reads it. 'Nothing' when nothing is to be read
-- so.
throughProduct :: Model -> Name -> [Pattern] -> Maybe Pattern
throughProduct env base args = case typeBody env (nameText base) of
  Just (TypeProduct _) -> case args of
    _ : _ : _ -> wrap
    [arg] | Just h <- typeHead (bare arg), nameText h /= nameText base -> wrap
    _ -> Nothing
  _ -> Nothing
  where
    wrap = Just (PatternPath (Name (argsPos args) (nameText base) :| []) args)
    typeHead = \case
      PatternPath (h :| _) _ | isType env (nameText h) -> Just h
      PatternElement (h :| _) _ _ -> Just h
      PatternListUpdate _ _ p -> typeHead p
      PatternAlts (h :| _) _ -> Just h
      _ -> Nothing
    argsPos = \case
      arg : _ -> namePos (patternHead arg)
      [] -> initialPos ""

-- | Reads a constant as an argument of a target or @__init@ as the value it
-- names (@Attempts(MaxTries)@): the parser can't tell it from a type.
elaborateValues :: Model -> Pattern -> Pattern
elaborateValues env = \case
  PatternPath names args -> PatternPath names (map (valueArg env) args)
  PatternElement names key args -> PatternElement names key (map (valueArg env) args)
  PatternListUpdate op pos p -> PatternListUpdate op pos (elaborateValues env p)
  PatternNaming kind p n -> PatternNaming kind (elaborateValues env p) n
  PatternPrimed pos p -> PatternPrimed pos (elaborateValues env p)
  p -> p

-- | One argument of a target, read by 'elaborateValues'.
valueArg :: Model -> Pattern -> Pattern
valueArg env = \case
  PatternPath (c :| []) []
    | Map.member (nameText c) (modelConsts env)
    , not (isType env (nameText c)) ->
        PatternExpr (ExprConst c)
  p -> elaborateValues env p

elaborateEvent :: Model -> Event -> Event
elaborateEvent env event =
  event
    { eventInputs = collapseAlts . elaborate env <$> eventInputs event
    , eventTransitions = transition <$> eventTransitions event
    }
  where
    transition t =
      t
        { transitionBranches =
            branch (null (transitionShared t)) (held (transitionShared t))
              <$> transitionBranches t
        }
    -- Under a shared path, each side of a branch is arguments, and so is
    -- each pattern of its guard. When the innermost path holds one value of
    -- a named product, they may be its factors ('throughProduct').
    branch whole base b =
      b
        { branchSources = through base . fmap (elaborate env) <$> branchSources b
        , branchGuard = guard base <$> branchGuard b
        , branchTo =
            through base $
              (if whole then elaborateValues env else valueArg env) . elaborate env
                <$> branchTo b
        }
    held paths = case reverse paths of
      Shared names Nothing : _ | BoundValue base <- pathBound env names -> Just base
      Shared names (Just key) : _
        | BoundValue base <- elementBound env names (keyName key) ->
            Just base
      _ -> Nothing
    through base side = case base >>= \b -> throughProduct env b (NE.toList side) of
      Just inner -> inner :| []
      Nothing -> side
    guard base = \case
      GuardPattern p -> GuardPattern (NE.head (through base (elaborate env p :| [])))
      g@(GuardCompare {}) -> g
      g@(GuardIn {}) -> g
      g@GuardCall {} -> g
      GuardNot g -> GuardNot (guard base g)
      GuardAnd gs -> GuardAnd (guard base <$> gs)
      GuardOr gs -> GuardOr (guard base <$> gs)

-- | Every pattern written in an event.
eventPatterns :: Event -> [Pattern]
eventPatterns (Event _ input transitions) =
  input
    <> concat
      [ concatMap NE.toList from <> foldMap guardPatterns guard <> NE.toList to
      | Transition _ branches <- NE.toList transitions
      , Branch from guard to _ _ _ <- NE.toList branches
      ]

-- | @Head(#n)@ needs a head that holds one value.
checkBoundHeads :: Model -> Pattern -> [CheckError]
checkBoundHeads env = \case
  PatternPath names [PatternBound n] -> report n (pathBound env names)
  PatternElement names key [PatternBound n] -> report n (elementBound env names (keyName key))
  PatternPath _ args -> concatMap (checkBoundHeads env) args
  PatternElement _ _ args -> concatMap (checkBoundHeads env) args
  PatternListUpdate _ _ p -> checkBoundHeads env p
  PatternNamed p _ -> checkBoundHeads env p
  PatternPrimed _ p -> checkBoundHeads env p
  _ -> []
  where
    report n = \case
      BoundNothing why -> [errorAt n (why n)]
      _ -> []

-- | The names a transition gives, with the type of each.
type Names = Map Text Text

-- A lone binding of the element type supplies the entire inserted value.
-- A product's other arguments still describe its factors.
wholeElement :: Names -> Name -> [Pattern] -> Bool
wholeElement names element [PatternName n] =
  Map.lookup (nameText n) names == Just (nameText element)
wholeElement _ _ _ = False

-- | A whole side of a transition, or an input. Its first name must be a
-- type, or it's a name. Primes are checked by 'checkPrimes' and the
-- places of names by 'checkNamings'; here a primed or named pattern is
-- checked like the pattern inside.
checkPattern :: Model -> Names -> Pattern -> [CheckError]
checkPattern env names = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> checkPattern env names (PatternPath ns (concat gs))
  PatternAlts {} -> [] -- expanded before this check (see 'expandAlts')
  PatternPrimed _ inner -> checkPattern env names inner
  PatternNamed inner _ -> checkPattern env names inner
  PatternName n -> [unknownName n | nameText n `Map.notMember` names]
  PatternBound _ -> []
  -- A lone constant stands for the value of its type, as a name does.
  PatternExpr e@(ExprConst _) -> maybe [] (\key -> checkExpr env names key e) (argKey env names (PatternExpr e))
  PatternExpr e -> [notInHead e "a whole state"]
  PatternList term key -> checkTerm env (TermList term key)
  PatternEmptyList pos -> [emptyListWithoutType pos]
  PatternListUpdate
    DeleteElement
    pos
    (PatternElement (h :| path) (KeyEach _ binder keys) args) ->
      [ errorAtPos pos "bulk deletion uses [each] without a binding or a key list"
      | isJust binder || isJust keys
      ]
        <> case (path, typeBody env (nameText h)) of
          ([], Just (TypeTerm (TermList element _))) ->
            concatMap (checkPrimes Source) args
              <> concatMap bulkFilterWrites args
              <> [errorAt n "a bulk deletion filter binds no values" | (_, n) <- concatMap named args]
              <> checkElementArgs env names (nameText h) element h args
          _ -> [errorAt h "bulk deletion requires a named list"]
  PatternListUpdate InsertElement _ (PatternElement ns@(h :| []) key@KeyOne {} args)
    | Just (TypeTerm (TermList (TermName e) _)) <- typeBody env (nameText h)
    , wholeElement names e args ->
        checkPattern env names (PatternElement ns key [])
  PatternListUpdate op pos p ->
    [ errorAtPos pos "a keyed list update requires a single key, such as L[k]"
    | PatternElement _ KeyEach {} _ <- [p]
    ]
      <> [ errorAtPos pos "a keyed list deletion takes no payload"
         | DeleteElement <- [op]
         , PatternElement _ _ (_ : _) <- [p]
         ]
      <> checkPattern env names p
  PatternPath (h :| path) args -> case typeNode env (nameText h) of
    Nothing -> [unknownType env h]
    Just node -> walk env names node h path args
  PatternElement (h :| path) key args -> case typeNode env (nameText h) of
    Nothing -> [unknownType env h]
    Just node -> checkElement env names node h path key args

-- | Follows the rest of a path from a node, then checks the arguments at
-- its end.
walk :: Model -> Names -> Node -> Name -> [Name] -> [Pattern] -> [CheckError]
walk env names node at path args = case resolve env node at path of
  Left errors -> errors
  Right (end, endAt) -> checkArgs env names end endAt args

-- | Follows the rest of a path from a node, to the node at its end and
-- the last name read. @at@ is the last name read so far, where errors
-- about the node go.
resolve :: Model -> Node -> Name -> [Name] -> Either [CheckError] (Node, Name)
resolve env node at path = case path of
  [] -> Right (node, at)
  v : rest -> case step env (nodeBody node) v of
    Right (_, payload) ->
      resolve env (Node (nodeLabel node <> "." <> nameText v) payload) v rest
    Left NotAVariant -> Left [errorAt v (nameText v <> " is not a variant of " <> nodeLabel node)]
    Left (NewtypeOfSum base) ->
      Left
        [ errorAt v $
            nodeLabel node
              <> " carries "
              <> nameText base
              <> " and has no variants of its own; write "
              <> nodeLabel node
              <> "("
              <> nameText base
              <> "."
              <> nameText v
              <> ")"
        ]
    Left NoVariants ->
      Left
        [ errorAt v (nodeLabel node <> " has no variants, so ." <> nameText v <> " is invalid")
        ]

-- | An element path, @L[x](...)@: @L@ is a keyed list type
-- (@Todos = [Todo by TodoId]@), and @x@ a named value of its key type.
-- The arguments are the element's: its factors when it is a product, or
-- else one argument headed by the element type, as for a variant
-- payload. The path is resolved like any other, but must be a single
-- name: from a variant, the list type is its argument
-- (@Ring.Points(Points[x])@).
checkElement
  :: Model -> Names -> Node -> Name -> [Name] -> ElementKey -> [Pattern] -> [CheckError]
checkElement env names node h path ekey args = case resolve env node h path of
  Left errors -> errors
  Right (list, at)
    | not (null path) ->
        [ errorAt at $
            "an element path starts at a list type, not at a variant; "
              <> case nodeBody list of
                Just (TypeTerm (TermName base)) ->
                  "write "
                    <> nodeLabel list
                    <> "("
                    <> nameText base
                    <> renderKey ekey
                    <> "(...))"
                _ -> "write the path to the variant, then the list type as its argument"
        ]
    | Just (TypeTerm (TermList element (Just keyType))) <- nodeBody list ->
        checkKey (nodeLabel list) keyType
          <> checkElementArgs env names (nodeLabel list) element at args
    | Just (TypeTerm (TermList element Nothing)) <- nodeBody list ->
        [ errorAt at $
            nodeLabel list
              <> " has no key, so "
              <> renderKey ekey
              <> (case ekey of KeyOne _ -> " can't pick an element"; _ -> " can't pick elements")
              <> "; declare one, such as "
              <> nodeLabel list
              <> " = ["
              <> termKey element
              <> " by "
              <> fromMaybe "Id" keyTypeHint
              <> "]"
        ]
    | otherwise ->
        [ errorAt at $
            nodeLabel list
              <> " is not a list type; "
              <> renderKey ekey
              <> (case ekey of KeyOne _ -> " picks an element"; _ -> " picks elements")
              <> " of a keyed list type, such as L = [T by K]"
        ]
  where
    key = keyName ekey
    listName = keyList ekey
    -- The key type a list without one could take: the named value's type,
    -- or what the list after @in@ holds.
    keyTypeHint = case listName of
      Nothing -> Map.lookup (nameText key) names
      Just xs -> Map.lookup (nameText xs) names >>= listBody env >>= memberType
    -- @each #x@ names the key, so there is nothing to look up.
    checkKey label keyType = case ekey of
      KeyEach _ _ (Just xs) -> checkKeys label keyType xs
      KeyEach _ _ Nothing -> []
      KeyOne _ -> checkOneKey label keyType
    -- @each #x in xs@: @x@ is named by the path, so only @xs@ is checked.
    checkKeys label keyType xs = case Map.lookup (nameText xs) names of
      Nothing -> [unknownName xs]
      Just t -> case listBody env t of
        Nothing ->
          [ errorAt xs $
              nameText xs
                <> " is a "
                <> t
                <> ", not a list, so "
                <> renderKeyBody ekey
                <> " can't pick elements of "
                <> label
          ]
        Just list
          | memberType list == Just (nameText keyType) -> []
          | otherwise ->
              [ errorAt xs $
                  nameText xs
                    <> " holds "
                    <> termKey (fst list)
                    <> ", but the key of "
                    <> label
                    <> " is "
                    <> nameText keyType
              ]
    checkOneKey label keyType = case Map.lookup (nameText key) names of
      Nothing -> [unknownName key]
      Just k
        | k == nameText keyType -> []
        | otherwise ->
            [ errorAt key $
                nameText key
                  <> " has type "
                  <> k
                  <> ", but the key of "
                  <> label
                  <> " is "
                  <> nameText keyType
            ]

checkElementArgs
  :: Model -> Names -> Text -> TypeTerm -> Name -> [Pattern] -> [CheckError]
checkElementArgs env names label element at args = case element of
  TermName e
    | Just (TypeProduct _) <- typeBody env (nameText e)
    , Just n <- typeNode env (nameText e) ->
        checkArgs env names n at args
  _ ->
    checkArgs
      env
      names
      (Node ("an element of " <> label) (Just (TypeTerm element)))
      at
      args

-- | Written arguments must match the node: one argument for a single
-- payload or newtype, some or all of the factors of a product, none for a
-- sum (pick a variant with "." instead). What left-out parts mean depends
-- on the side (see "Source and target" in sumspec.md); either way they
-- are valid.
checkArgs :: Model -> Names -> Node -> Name -> [Pattern] -> [CheckError]
checkArgs _ _ _ _ [] = []
checkArgs env _ node _ [arg]
  | PatternEmptyList pos <- bare arg =
      [emptyListWithoutType pos | isNothing (listBody env (nodeLabel node))]
checkArgs env names node at args = case nodeBody node of
  Nothing -> [errorAt at (nodeLabel node <> " takes no arguments")]
  Just (TypeSum _) ->
    [ errorAt at $
        nodeLabel node <> " is a sum; pick a variant with \".\" instead of arguments"
    ]
  Just (TypeProduct (map factorTerm -> factors)) -> checkFactors env names node factors args
  -- A list type may be written bare, set to [] above, or pick an
  -- element with [x]. A list type used as a pattern is reported by 'checkListPlaces', and a name of the list
  -- fits where an inline list was written (also reported there).
  Just (TypeTerm (TermList _ _))
    | any (not . listOrName . bare) args ->
        [ errorAt at $
            nodeLabel node
              <> " takes only [] as an explicit list argument; pick an element with "
              <> nodeLabel node
              <> "[x](...)"
        ]
    where
      listOrName = \case
        PatternList _ _ -> True
        PatternName _ -> True
        _ -> False
  Just (TypeTerm term) -> case args of
    -- A lone name or constant under a head that holds a named product may
    -- stand for one of its factors (see 'elaborate'), by its type.
    [arg]
      | TermName p <- term
      , Just body@(TypeProduct (map factorTerm -> factors)) <- typeBody env (nameText p)
      , Just key <- argKey env names arg
      , key /= nameText p ->
          checkFactors env names (Node (nameText p) (Just body)) factors [arg]
    [arg] -> checkArg env names term arg
    _ ->
      [ errorAt at $
          nodeLabel node
            <> " takes one argument, "
            <> termKey term
            <> ", but "
            <> T.pack (show (length args))
            <> " are given"
      ]

-- | Arguments of a product: each one is a factor, matched by type name in
-- any order, and written at most once (@A * A'@ writes @A@ twice). Factors
-- may be left out. A name stands for the factor of its type.
checkFactors :: Model -> Names -> Node -> [TypeTerm] -> [Pattern] -> [CheckError]
checkFactors env names node factors args =
  [unknownName n | (a, Nothing) <- keyed, PatternName n <- [bare a]]
    <> [ notInHead e ("a factor of " <> nodeLabel node)
       | (a, Nothing) <- keyed
       , PatternExpr e <- [bare a]
       ]
    <> [emptyListWithoutType pos | a <- args, PatternEmptyList pos <- [bare a]]
    <> [ errorAt (patternHead a) $
           if Map.member key (modelConsts env)
             then constantNotType key
             else
               describeArg a key
                 <> " is not a factor of "
                 <> nodeLabel node
                 <> " ("
                 <> T.intercalate " * " (map termKey factors)
                 <> ")"
       | (a, Just key) <- keyed
       , key `Map.notMember` byKey
       ]
    <> [ errorAt (patternHead a) ("factor " <> key <> " is written twice")
       | ((a, key), _) <- repeats snd known
       ]
    <> concat
      [ checkArg env names factor a
      | (a, key) <- firsts snd known
      , Just factor <- [Map.lookup key byKey]
      ]
  where
    byKey = Map.fromList [(termKey f, f) | f <- factors]
    keyed = [(a, argKey env names a) | a <- args]
    known = [(a, key) | (a, Just key) <- keyed]

-- | An argument where the type @term@ is expected: a pattern headed by
-- that type, the same list type, or a name of that type.
checkArg :: Model -> Names -> TypeTerm -> Pattern -> [CheckError]
checkArg env names term arg = case (term, arg) of
  (_, PatternPrimed _ inner) -> checkArg env names term inner
  (_, PatternNamed inner _) -> checkArg env names term inner
  (TermName expected, p@(PatternListUpdate _ _ inner))
    | nameText expected == patternKey inner -> checkPattern env names p
  (_, PatternEmptyList pos) -> [emptyListWithoutType pos]
  (TermName expected, PatternExpr e) -> checkExpr env names (nameText expected) e
  (TermList _ _, PatternExpr e) ->
    [ errorAtPos (exprPos e) ("expected " <> termKey term <> " here, not a computed value")
    ]
  (_, PatternName n) -> case Map.lookup (nameText n) names of
    Nothing -> [unknownName n]
    Just key
      | key == termKey term -> []
      | otherwise ->
          [ errorAt n $
              nameText n <> " has type " <> key <> ", but " <> termKey term <> " is expected here"
          ]
  (TermName expected, PatternPath (h :| path) args)
    | nameText h == nameText expected -> case typeNode env (nameText h) of
        -- An unknown type is already reported where it is defined.
        Nothing -> []
        Just node -> walk env names node h path args
  (TermName expected, PatternElement (h :| path) key args)
    | nameText h == nameText expected -> case typeNode env (nameText h) of
        Nothing -> []
        Just node -> checkElement env names node h path key args
  (TermList _ _, PatternList element key)
    | termKey term == termKey (TermList element key) -> []
  _ ->
    [ errorAt (patternHead arg) $
        "expected " <> termKey term <> " here, not " <> patternKey arg
    ]

-- ---------- Computed values ----------

bulkFilterWrites :: Pattern -> [CheckError]
bulkFilterWrites = concatMap check . subPatterns
  where
    check = \case
      PatternEmptyList pos ->
        [ errorAtPos
            pos
            "[] constructs an empty list and cannot be used in a bulk deletion filter"
        ]
      PatternExpr e ->
        [ errorAtPos (exprPos e) $
            "a computed value (" <> renderValue e <> ") cannot be used in a bulk deletion filter"
        ]
      PatternListUpdate _ pos _ ->
        [errorAtPos pos "a keyed list update cannot be used in a bulk deletion filter"]
      _ -> []

-- | Values that can only be set on the target side or in @__init@.
misplacedValues :: Pattern -> [CheckError]
misplacedValues p =
  [ errorAtPos (exprPos e) $
      "a computed value ("
        <> renderValue e
        <> ") goes only on the target side; "
        <> "to test a value, name it (T#x) and compare it in a guard (// x == ...)"
  | e <- patternExprs p
  ]
    <> misplacedEmptyLists p
    <> misplacedListUpdates p

misplacedEmptyLists :: Pattern -> [CheckError]
misplacedEmptyLists p =
  [ errorAtPos pos "an empty list ([]) goes only on the target side or in __init"
  | PatternEmptyList pos <- subPatterns p
  ]

misplacedListUpdates :: Pattern -> [CheckError]
misplacedListUpdates p =
  [listUpdatePlacement pos | PatternListUpdate _ pos _ <- subPatterns p]

listUpdatePlacement :: SourcePos -> CheckError
listUpdatePlacement pos = errorAtPos pos "a keyed list update goes only on the target side"

emptyListWithoutType :: SourcePos -> CheckError
emptyListWithoutType pos =
  errorAtPos
    pos
    "write [] as the sole argument of a named list type, such as L([])"

-- | Every expression in a pattern.
patternExprs :: Pattern -> [Expr]
patternExprs = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> patternExprs (PatternPath ns (concat gs))
  PatternExpr e -> [e]
  PatternPath _ args -> concatMap patternExprs args
  PatternElement _ _ args -> concatMap patternExprs args
  PatternListUpdate _ _ p -> patternExprs p
  PatternAlts _ alts -> concatMap patternExprs alts
  PatternNamed p _ -> patternExprs p
  PatternPrimed _ p -> patternExprs p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternName _ -> []
  PatternBound _ -> []

-- | An expression where a value of type @key@ is expected: every name and
-- constant in it has that type, every literal fits it, and an operator
-- needs a number (an @__int@ or a @__float@, or a newtype of one).
checkExpr :: Model -> Names -> Text -> Expr -> [CheckError]
checkExpr env names key e =
  concatMap leaf (exprLeaves e)
    <> [ errorAtPos pos $
           arithWord op
             <> " needs a number, but "
             <> key
             <> " is "
             <> describeKind kind
       | (op, pos) <- take 1 (exprOps e)
       , kind `notElem` [KInt, KFloat]
       ]
  where
    kind = kindOf env key
    expected = ", but " <> key <> " is expected here"
    leaf = \case
      ExprName n -> case Map.lookup (nameText n) names of
        Nothing -> [unknownName n]
        Just k
          | k == key -> []
          | otherwise -> [errorAt n (nameText n <> " has type " <> k <> expected)]
      ExprConst c -> case Map.lookup (nameText c) (modelConsts env) of
        Nothing
          | isType env (nameText c) ->
              [errorAt c (nameText c <> " is a type, not a value; write a value of it")]
          | otherwise -> [errorAt c ("unknown constant " <> nameText c)]
        Just def
          -- A constant that doesn't fit its own type is reported there.
          | not (null (constValueErrors env def)) -> []
          | nameText (constType def) == key -> []
          | otherwise ->
              [ errorAt c $
                  nameText c <> " is a constant of type " <> nameText (constType def) <> expected
              ]
      ExprLit pos lit
        | literalFits kind lit -> []
        | otherwise ->
            [ errorAtPos pos $
                key
                  <> " is "
                  <> describeKind kind
                  <> ", so "
                  <> renderLiteral lit
                  <> " doesn't fit it"
            ]
      ExprBin {} -> []

-- | A computed value is the whole argument of the type it sets, so it
-- shows which part it sets; it isn't a factor or a whole state.
notInHead :: Expr -> Text -> CheckError
notInHead e what =
  errorAtPos (exprPos e) $
    "the value "
      <> renderValue e
      <> " goes inside the type it sets, as its whole argument (such as T(n + 1)), "
      <> "not as "
      <> what

-- | The names, literals and constants of an expression, left to right.
exprLeaves :: Expr -> [Expr]
exprLeaves = \case
  ExprBin _ _ l r -> exprLeaves l <> exprLeaves r
  e -> [e]

-- | The operators of an expression, left to right, with their positions.
exprOps :: Expr -> [(ArithOp, SourcePos)]
exprOps = \case
  ExprBin op pos l r -> exprOps l <> [(op, pos)] <> exprOps r
  _ -> []

exprNames :: Expr -> [Name]
exprNames e = [n | ExprName n <- exprLeaves e]

-- | Where an expression starts.
exprPos :: Expr -> SourcePos
exprPos = \case
  ExprName n -> namePos n
  ExprLit pos _ -> pos
  ExprConst c -> namePos c
  ExprBin _ _ l _ -> exprPos l

-- ---------- Warnings ----------

-- | Where a type occurs inside the root: the lists crossed on the way to it,
-- innermost first, and whether the type is the element of the innermost
-- list itself (@Todo@ in @[Todo]@).
data Place = Place [Crossed] Bool

-- | A list crossed on the way to a type: its element type, the name of
-- the list type when it has one (@Todos@ for @Todos = [Todo]@, but
-- 'Nothing' for an inline @[Todo]@), and its key type when it is keyed.
data Crossed = Crossed Text (Maybe Text) (Maybe Text)
  deriving stock (Eq, Ord)

-- | Every place of every type reachable from the root, the head type of
-- @__init@. A recursive type is followed again on a path only when it is
-- inside another list, so a tree's nodes are found both at the root and
-- inside @[Tree]@.
listPlaces :: Model -> Text -> Map Text [Place]
listPlaces env root =
  Map.fromListWith (flip (<>)) [(t, [p]) | (t, p) <- goType Set.empty [] False root]
  where
    goType seen lists direct name
      | Set.member visit seen = []
      | otherwise =
          (name, Place lists direct)
            : maybe [] (goBody (Set.insert visit seen) lists name) (typeBody env name)
      where
        visit = (name, take 1 lists)
    -- A type defined as a list (@Todos = [Todo]@) names that list.
    goBody seen lists name = \case
      TypeTerm term -> goTerm seen lists (Just name) term
      expr -> goExpr seen lists expr
    goExpr seen lists = \case
      TypeSum variants -> concat [goExpr seen lists p | Variant _ (Just p) _ <- variants]
      TypeProduct (map factorTerm -> terms) -> concatMap (goTerm seen lists Nothing) terms
      TypeTerm term -> goTerm seen lists Nothing term
    goTerm seen lists listName = \case
      TermName n -> goType seen lists False (nameText n)
      TermList element key -> goElement seen (crossed element listName key : lists) element
    goElement seen lists = \case
      TermName n -> goType seen lists True (nameText n)
      TermList element key -> goElement seen (crossed element Nothing key : lists) element
    crossed element listName key = Crossed (termKey element) listName (nameText <$> key)

-- | A transition on a part inside a list element changes one element, but
-- says which only when it picks the element by key: with an element path
-- on a keyed list (@Todos[id](...)@), or, in a list without a key,
-- written from the element, comparing a key with a named value
-- (@Todo(id * ...)@). Warns about the others, once per transition. Without
-- a root (no @__init@), there are no places to warn about.
warnListElements :: Model -> Maybe Text -> [Flat] -> [CheckError]
warnListElements env root transitions =
  [ warningAt h (nameText n <> " " <> message)
  | Flat n _ from _ _ _ _ <- transitions
  , PatternPath (h :| _) args <- [bare from]
  , Just message <- [firstJust (map (problem (nameText h) args) (placesOf (nameText h)))]
  ]
  where
    places = maybe Map.empty (listPlaces env) root
    placesOf t = [p | p@(Place (_ : _) _) <- Map.findWithDefault [] t places]
    keyed args = any (not . null . nameUses) args
    problem t args (Place lists direct) = case lists of
      Crossed element listName listKey : outer
        | not direct ->
            Just $
              "changes a "
                <> t
                <> " inside one "
                <> element
                <> " of a list, but doesn't say which "
                <> element
                <> "; to pick it, "
                <> pickHint element listName listKey (fromElement element)
        -- An element of a keyed list doesn't hold its key, so it can't be
        -- picked from the element.
        | isJust listKey || not (keyed args) ->
            Just $
              "changes one "
                <> t
                <> " of a list, but doesn't say which; to pick it, "
                <> pickHint element listName listKey (compareKey t)
        | Crossed outerElement outerList outerKey : _ <- outer ->
            Just $
              "picks a "
                <> t
                <> " by key, but not the "
                <> outerElement
                <> " it is in; to pick both, "
                <> case (outerList, outerKey, listName, listKey) of
                  (Just o, Just _, Just l, Just _) ->
                    "use element paths, such as " <> o <> "[x](" <> l <> "[y](...))"
                  _ -> "give both lists a type name and a key, and use element paths"
        | otherwise -> Nothing
      [] -> Nothing
    -- An element path when the list has a type name; otherwise the form
    -- written from the element.
    pickHint element listName listKey fallback = case (listName, listKey) of
      (Just list, Just _) ->
        "use an element path, such as "
          <> list
          <> "[id](...), or "
          <> each list
      (Just list, Nothing) ->
        "give "
          <> list
          <> " a key ("
          <> list
          <> " = ["
          <> element
          <> " by Id]) and use an element path, such as "
          <> list
          <> "[id](...), or "
          <> each list
      (Nothing, Just _) -> "give the list a type name and use an element path"
      (Nothing, Nothing) -> fallback
    each list = list <> "[each](...) for every one that matches"
    fromElement element = "write the transition from " <> element <> " and " <> compareKey element
    compareKey element = "compare a key with a named value, such as " <> element <> "(id * ...)"
    firstJust = foldr (\m rest -> maybe rest Just m) Nothing

-- | The names the brackets of an element path use: @x@ in @[x]@, @xs@ in
-- @[each #x in xs]@; @#x@ names one.
keyUses :: ElementKey -> [Name]
keyUses = \case
  KeyOne x -> [x]
  KeyEach _ _ xs -> maybeToList xs

-- | The names a pattern uses (@x@), not the ones it gives (@#x@).
nameUses :: Pattern -> [Name]
nameUses = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> nameUses (PatternPath ns (concat gs))
  PatternAlts _ alts -> concatMap nameUses alts
  PatternName n -> [n]
  PatternNamed p _ -> nameUses p
  PatternPath _ args -> concatMap nameUses args
  PatternElement _ k args -> keyUses k <> concatMap nameUses args
  PatternListUpdate _ _ p -> nameUses p
  PatternPrimed _ p -> nameUses p
  PatternList _ _ -> []
  PatternEmptyList _ -> []
  PatternBound _ -> []
  PatternExpr e -> exprNames e

-- | A variant, named by the type it belongs to and the path to it
-- (@PMode.ShowMission.List@). Variants are named by type, not by where
-- the type occurs, as a transition on a type applies wherever it occurs.
type Label = Text

-- | What a part a pattern leaves out means: on the target side it keeps
-- its value, but inside a new state (and in @__init@) it may have any
-- value.
data Fill = Keeps | AnyValue
  deriving stock (Eq)

-- | The variants and types of a value that may have any value: every
-- variant of the type, and of every type inside it.
anyType :: Model -> Text -> (Set Label, Set Text)
anyType env start = (foldMap labelsOf types, types)
  where
    types = close Set.empty [start]
    close seen = \case
      [] -> seen
      t : rest
        | Set.member t seen -> close seen rest
        | otherwise -> close (Set.insert t seen) (snd (contentsOf t) <> rest)
    labelsOf = Set.fromList . fst . contentsOf
    contentsOf t = maybe ([], []) (exprContents t) (typeBody env t)

-- | The variants and types of a fresh value of a type: one a new state or
-- @__init@ leaves out, or writes as a bare type. It is the type's default
-- (@__default@), and without one it is built from its parts: each factor
-- of a product, any variant of a sum with a fresh payload, the base of a
-- newtype. A list or an atomic may have any value, and so may a base's
-- part in a layer. See "Defaults" in sumspec.md.
freshType :: Model -> Text -> (Set Label, Set Text)
freshType env t = freshAt env t (typeBody env t)

-- | A fresh value at a place: a type, by its name, or a variant's payload,
-- by its label (@Page.Plan@).
freshAt :: Model -> Label -> Maybe TypeExpr -> (Set Label, Set Text)
freshAt env = go Set.empty
  where
    go seen label body
      | isType env label, Set.member label seen = mempty
      -- A base's part changes with the base's own events, which this
      -- spec's transitions don't follow: it may hold any of its values.
      | Just q <- nameQualifier . typeInfoName =<< Map.lookup label (modelTypes env)
      , Map.member q (modelImports env) =
          anyType env label
      | isType env label =
          (mempty, Set.singleton label)
            <> fromMaybe (fromBody (Set.insert label seen) label body) (fromDefault seen label)
      | otherwise = fromBody seen label body
    fromBody seen label = \case
      Nothing -> mempty
      Just (TypeSum variants) ->
        mconcat
          [ (Set.singleton l, mempty) <> go seen l payload
          | Variant n payload _ <- variants
          , let l = label <> "." <> nameText n
          ]
      Just (TypeProduct (map factorTerm -> terms)) -> foldMap (ofTerm seen) terms
      Just (TypeTerm term) -> ofTerm seen term
    ofTerm seen = \case
      TermName n -> go seen (nameText n) (typeBody env (nameText n))
      list@(TermList _ _) -> foldMap (anyType env) (termRefs list)
    -- A default: the variants its path picks, or a constant's variant,
    -- then a fresh payload. A literal holds no variant.
    fromDefault seen t = do
      Default _ value <- typeDefault env t
      sumType <- underlying env t
      let
        s = nameText (typeInfoName sumType)
        chain = (mempty, newtypeChain t)
      -- A default that doesn't fit is reported by 'checkDefaults' and read
      -- here as none.
      (chain <>) <$> case (value, typeInfoShape sumType) of
        (DefaultLiteral _ _, ShapeSum _) -> Nothing
        (DefaultLiteral _ _, _) -> Just mempty
        (DefaultName ns, _) -> case followDefault s (typeInfoBody sumType) (NE.toList ns) of
          Just found -> Just found
          Nothing -> case (ns, Map.lookup (nameText (NE.head ns)) (modelConsts env)) of
            (_ :| [], Just (ConstDef _ ty (ConstVariant v)))
              | nameText ty == t -> Just (Set.singleton (s <> "." <> nameText v), mempty)
            (_ :| [], Just (ConstDef _ ty (ConstLiteral _ _)))
              | nameText ty == t -> Just mempty
            _ -> Nothing
      where
        followDefault label here = \case
          [] -> Just (go (Set.insert t seen) label here)
          v : more -> case step env here v of
            Right (_, payload) ->
              let l = label <> "." <> nameText v
              in  ((Set.singleton l, mempty) <>) <$> followDefault l payload more
            Left _ -> Nothing
    -- The newtypes on the way from a type to what it stands for.
    newtypeChain = goChain Set.empty
      where
        goChain seen t
          | Set.member t seen = seen
          | otherwise = case typeBody env t of
              Just (TypeTerm (TermName n)) -> goChain (Set.insert t seen) (nameText n)
              _ -> Set.insert t seen

-- | The variants a type expression defines, under the label @prefix@, and
-- the types it names directly.
exprContents :: Label -> TypeExpr -> ([Label], [Text])
exprContents prefix = \case
  TypeSum variants ->
    mconcat
      [ ([label], []) <> maybe mempty (exprContents label) payload
      | Variant n payload _ <- variants
      , let label = prefix <> "." <> nameText n
      ]
  TypeProduct (map factorTerm -> terms) -> ([], concatMap termRefs terms)
  TypeTerm term -> ([], termRefs term)

-- | The types a term names: the type, or a list's element and key types.
termRefs :: TypeTerm -> [Text]
termRefs = \case
  TermName n -> [nameText n]
  TermList t key -> termRefs t <> map nameText (maybe [] pure key)

-- | The variants a pattern may put a value in, and the types it holds.
-- @fixed@ is the source's variant positions, which a target compares with
-- to find new states ('Nothing': nothing is a new state). A primed part, a
-- part left out of a new state, and a name (an input's value, or one
-- already there) may have any value. Errors are reported elsewhere, so a
-- pattern that doesn't fit its type adds nothing.
reach
  :: Model -> Names -> Maybe (Set Position) -> Fill -> Pattern -> (Set Label, Set Text)
reach env names fixed = goPattern []
  where
    goPattern at fill = \case
      PatternListUpdate InsertElement _ p@(PatternElement (h :| _) _ args) ->
        case typeBody env (nameText h) of
          Just (TypeTerm (TermList (TermName e) _))
            | wholeElement names e args -> typeOnly (nameText h) <> anyOf (nameText e)
            | null args -> typeOnly (nameText h) <> freshType env (nameText e)
            | otherwise -> typeOnly (nameText e) <> goPattern at AnyValue p
          _ -> mempty
      PatternListUpdate _ _ p -> typeOnly (patternKey p)
      -- Expanded before checking (see "SumSpec.Expand").
      PatternApply ns gs -> goPattern at fill (PatternPath ns (concat gs))
      PatternAlts {} -> mempty -- expanded before this check (see 'expandAlts')
      PatternPrimed _ p -> anyOf (patternKey p)
      PatternNamed p _ -> goPattern at fill p
      PatternName n -> maybe mempty anyOf (Map.lookup (nameText n) names)
      PatternBound _ -> mempty
      PatternList _ _ -> mempty
      PatternEmptyList _ -> mempty
      -- A computed value is any value of its type, like a name's.
      PatternExpr e -> maybe mempty anyOf (argKey env names (PatternExpr e))
      PatternPath (h :| path) args ->
        typeOnly (nameText h)
          <> walkVariants
            at
            fill
            (nameText h)
            (typeBody env (nameText h))
            h
            path
            args
      PatternElement (h :| _) key args ->
        typeOnly (nameText h) <> case typeBody env (nameText h) of
          Just (TypeTerm (TermList (TermName e) _)) ->
            let body = case typeBody env (nameText e) of
                  Just elementBody@(TypeProduct _) -> Just elementBody
                  _ -> Just (TypeTerm (TermName e))
            in  goNode (at <> [elementSegment h key]) fill (nameText e) body args
          _ -> mempty
    -- Follows the variants of the path @h.V1.V2@: each one is reached, and
    -- one the source doesn't fix starts a new state.
    walkVariants at fill label body h rest args = go fill label body [h] rest
      where
        go f l b seen = \case
          [] -> goNode (at <> map nameText seen) f l b args
          v : more -> case step env b v of
            Right (_, payload) ->
              let
                l' = l <> "." <> nameText v
                seen' = seen <> [v]
                f' = case fixed of
                  Just positions
                    | f == Keeps
                    , (at <> map nameText seen') `Set.notMember` positions ->
                        AnyValue
                  _ -> f
              in
                (Set.singleton l', mempty) <> go f' l' payload seen' more
            _ -> mempty
    -- The arguments at the end of a path, and what the left-out parts are.
    -- A whole part left out of a new state is a fresh value (see
    -- 'freshType'): a type's default, or built from its parts.
    goNode at fill label body args
      | null args, fill == AnyValue = freshAt env label body
      | otherwise = goNode' at fill body args
    goNode' at fill body args = case body of
      Nothing -> mempty
      Just (TypeSum _) -> mempty
      Just (TypeProduct (map factorTerm -> factors)) ->
        let given = Map.fromList [(k, a) | a <- args, Just k <- [argKey env names a]]
        in  mconcat
              [ case Map.lookup (termKey factor) given of
                  Just a -> goPattern at fill a
                  Nothing
                    | fill == AnyValue -> foldMap (freshType env) (termRefs factor)
                    | otherwise -> mempty
              | factor <- factors
              ]
      Just (TypeTerm term) -> case args of
        [a] | PatternEmptyList _ <- bare a -> case term of
          TermName n | isJust (listBody env (nameText n)) -> emptyListTypes n
          _ -> mempty
        -- A computed value is any value of the type it sets.
        [a] | PatternExpr _ <- bare a -> foldMap anyOf (termRefs term)
        [a] -> goPattern at fill a
        _ -> mempty
    emptyListTypes n =
      typeOnly (nameText n) <> case typeBody env (nameText n) of
        Just (TypeTerm (TermName base)) -> emptyListTypes base
        _ -> mempty
    anyOf = anyType env
    typeOnly t = (mempty, Set.singleton t)

-- | Every variant the app can reach, and every type that holds a value:
-- from @__init@, then each transition on a type that holds a value, and
-- whose source's variants have all been reached, adds what its target
-- may put the app in, until nothing more is added. Parts of a source are
-- tested one by one, and names are ignored, so this may find more than
-- the app can really reach, never less.
reachable :: Model -> Pattern -> [Flat] -> (Set Label, Set Text)
reachable env initial transitions =
  go (reach env Map.empty Nothing AnyValue initial <> projected)
  where
    -- A projection is read from the base's state, so it may hold any of
    -- its values from the start.
    projected =
      foldMap
        (anyType env . nameText . typeDefName)
        [ t
        | t <- Map.elems (modelTypeDefs env)
        , isJust (typeDefFrom t)
        , isNothing (nameQualifier (typeDefName t))
        ]
    go found =
      let found' = found <> foldMap fire [t | t <- transitions, enabled found t]
      in  if found' == found then found else go found'
    enabled (labels, live) (Flat _ _ from _ _ _ _) =
      patternKey from `Set.member` live
        && sourceVariants env from `Set.isSubsetOf` labels
    fire (Flat _ input from to _ _ _) =
      reach
        env
        (Map.fromList [(nameText n, k) | (n, k) <- transitionNames env input from])
        (Just (fixedVariants from))
        Keeps
        to

-- | The variants a source writes: a transition can happen only once all
-- of them have been reached.
sourceVariants :: Model -> Pattern -> Set Label
sourceVariants env = fst . reach env Map.empty Nothing Keeps

-- | Track one concrete key alongside a root enum factor. Each abstract
-- state records the enum variant and whether the key is present. Unknown
-- writes allow all possible results, and tests outside these two factors
-- may hold. An input key is concrete only when its pattern or a required
-- equality fixes it to a variant.
keyBlockedTransitions :: Model -> Pattern -> [Flat] -> Map Int Text
keyBlockedTransitions env initial transitions
  | not (Map.null (modelImports env)) = Map.empty
  | otherwise =
      Map.fromList
        [ (index, list <> "[" <> keyType <> "." <> key <> "]")
        | list <- root : fields
        , Just (TypeTerm (TermList _ (Just typ))) <- [typeBody env list]
        , let keyType = nameText typ
        , key <- enumVariants keyType
        , phase <- Nothing : [Just f | f <- fields, not (null (enumVariants f))]
        , let reached = solve list keyType key phase
        , (index, f) <- zip [0 ..] transitions
        , any (matches list keyType key phase True f) reached
        , not (any (matches list keyType key phase False f) reached)
        ]
  where
    root = patternKey initial
    fields = case typeBody env root of
      Just (TypeProduct factors) -> [nameText n | Factor (TermName n) _ <- factors]
      _ -> []
    enumVariants t = case typeBody env t of
      Just (TypeSum vs)
        | all (isNothing . variantPayload) vs ->
            map (nameText . variantName) vs
      _ -> []
    concrete t = \case
      PatternPath (h :| [v]) [] | nameText h == t -> Just (nameText v)
      _ -> Nothing

    -- Events may have effects on multiple heads. Treat a firing of such
    -- an event as an unknown write instead of assuming any effect order.
    heads =
      Map.fromListWith
        Set.union
        [ (nameText n, Set.singleton (patternKey from)) | Flat n _ from _ _ _ _ <- transitions
        ]
    severalHeads n = maybe False ((> 1) . Set.size) (Map.lookup (nameText n) heads)

    field names wanted p = case p of
      PatternPath (h :| []) args
        | nameText h == root
        , wanted /= root ->
            find ((== Just wanted) . argKey env names) args
      _ | argKey env names p == Just wanted -> Just p
      _ -> Nothing
    variantsOf Nothing = [Nothing]
    variantsOf (Just ph) = map Just (enumVariants ph)
    phaseChoices names ph target old
      | Just t <- ph
      , Just p <- field names t target =
          case bare p of
            PatternPath (_ :| []) [] | PatternPath {} <- p -> [old]
            value -> maybe (variantsOf ph) (pure . Just) (concrete t value)
      | PatternPath (_ :| []) _ <- target, patternKey target == root = [old]
      | argKey env names target /= Just root = [old]
      | otherwise = variantsOf ph
    keyChoices names list keys key target old
      | Just p <- field names list target = case p of
          PatternPath (_ :| []) [a] | PatternEmptyList _ <- bare a -> [False]
          PatternPath (_ :| []) [] -> [old]
          PatternElement {} -> [old]
          PatternListUpdate op _ (PatternElement _ ek args) -> case (op, ek) of
            (InsertElement, KeyOne k) -> write k True
            (DeleteElement, KeyOne k) -> write k False
            (DeleteElement, KeyEach {}) -> if null args then [False] else [old, False]
            _ -> [False, True]
          _ -> [False, True]
      | PatternPath (_ :| []) _ <- target, patternKey target == root = [old]
      | argKey env names target /= Just root = [old]
      | otherwise = [False, True]
      where
        write k present = case Map.lookup (nameText k) keys of
          Just v -> [if v == key then present else old]
          Nothing -> [old, present]

    keyBindings t (Flat _ input from _ guard _ _) =
      Map.fromList $
        [ (nameText n, v)
        | p <- from : input
        , (q, n) <- named p
        , Just v <- [concrete t (bare q)]
        ]
          <> foldMap required guard
      where
        required = \case
          GuardAnd gs -> concatMap required gs
          GuardCompare OpEq (OperandName n) (OperandVariant ps) -> equals n ps
          GuardCompare OpEq (OperandVariant ps) (OperandName n) -> equals n ps
          _ -> []
        equals n ps =
          [(nameText n, v) | Just v <- [concrete t (PatternPath ps [])]]

    matches list keyType key phase ignoreKey f@(Flat _ _ from _ guard _ _) (variant, present) =
      positive from && any clause (maybe [([], [])] patternClauses guard)
      where
        names = transitionNameMap env f
        keys = keyBindings keyType f
        clause (yes, no) = all positive yes && all (not . negative) no
        phaseTest p = do
          t <- phase
          q <- field names t p
          concrete t (bare q)
        keyTest p = do
          q <- field names list p
          case bare q of
            PatternElement (_ :| []) (KeyOne k) args
              | not ignoreKey
              , Map.lookup (nameText k) keys == Just key ->
                  Just (null args)
            _ -> Nothing
        positive p =
          maybe True ((== variant) . Just) (phaseTest p)
            && (isNothing (keyTest p) || present)
        -- A negated product with more than one constraint may fail on
        -- either factor. Only invert a single bare key or enum test.
        negative p
          | list == root = exact p
          | PatternPath (h :| []) [_] <- p, nameText h == root = exact p
          | patternKey p /= root = exact p
          | otherwise = False
        exact p =
          maybe False ((== variant) . Just) (phaseTest p)
            || (keyTest p == Just True && present)

    solve list keyType key phase = close initialStates
      where
        initPhases = case phase >>= (\t -> field Map.empty t initial >>= concrete t) of
          Just v -> [Just v]
          Nothing -> variantsOf phase
        initKeys = case field Map.empty list initial of
          Just (PatternPath _ [PatternEmptyList _]) -> [False]
          _ -> [False, True]
        initialStates = Set.fromList [(v, k) | v <- initPhases, k <- initKeys]
        close states =
          let
            more = foldMap (successors states) transitions
            next = states <> more
          in
            if next == states then states else close next
        successors states f@(Flat n _ from target _ _ _) =
          Set.fromList
            [ (v', k')
            | state@(v, k) <- Set.toList states
            , matches list keyType key phase False f state
            , (v', k') <-
                if severalHeads n
                  then [(a, b) | a <- variantsOf phase, b <- [False, True]]
                  else
                    if argKey env names from `elem` map Just (root : list : maybeToList phase)
                      then
                        [ (a, b)
                        | a <- phaseChoices names phase target v
                        , b <- keyChoices names list (keyBindings keyType f) key target k
                        ]
                      else [state]
            ]
          where
            names = transitionNameMap env f

-- | The warnings found from what the app can reach (see 'reachable'):
--
-- * a variant the app never reaches: neither @__init@ nor a transition
--   that can happen puts it there. Only variants of the types inside the
--   root are reported, and only the outermost one: a variant inside an
--   unreached variant, or of a type that never holds a value, is left
--   out;
-- * a transition that can never happen: its source writes a variant that
--   is never reached (the outermost one is named), or its type never
--   holds a value.
warnReachability :: Model -> [Pattern] -> [Flat] -> [CheckError]
warnReachability env inits transitions = case inits of
  [initial]
    | isType env (patternKey initial) ->
        let
          indexed = zip [0 ..] transitions
          blocked = keyBlockedTransitions env initial transitions
          (found, live) =
            reachable
              env
              initial
              [f | (index, f) <- indexed, Map.notMember index blocked]
          (inRoot, _) = anyType env (patternKey initial)
          unreached =
            [ warningAt n $
                label
                  <> " is never reached: neither __init nor any transition that can happen "
                  <> "puts the app there"
            | (label, n, parent) <- variantNames env
            , label `Set.member` inRoot
            , label `Set.notMember` found
            , maybe (Set.member (T.takeWhile (/= '.') label) live) (`Set.member` found) parent
            ]
          dead =
            [ warningAt at $
                nameText n <> ": this transition can never happen: " <> reason
            | (index, Flat n _ from _ _ at _) <- indexed
            , Just reason <-
                [ case Map.lookup index blocked of
                    Just k -> Just ("its key test on " <> k <> " cannot hold in any reachable state")
                    Nothing -> whyDead live (sourceVariants env from `Set.difference` found) from
                ]
            ]
        in
          unreached <> dead
  _ -> []
  where
    whyDead live missing from =
      case sortOn (\l -> (T.count "." l, l)) (Set.toList missing) of
        label : _ -> Just ("its source needs " <> label <> ", which is never reached")
        []
          | isType env (patternKey from)
          , patternKey from `Set.notMember` live ->
              Just ("no state holds a value of type " <> patternKey from)
          | otherwise -> Nothing

-- | Every variant defined, with its name and the variant it is inside
-- ('Nothing' for a variant of the type itself). A type defined twice
-- keeps the variants of its first definition.
variantNames :: Model -> [(Label, Name, Maybe Label)]
variantNames env =
  [ (variantPath v, variantName (variantInfo v), parent)
  | v <- concat (Map.elems (modelVariants env))
  , let owner = variantOwner v
  , (typeDefName <$> Map.lookup (nameText owner) (modelTypeDefs env)) == Just owner
  , let parent
          | null (variantParents v) = Nothing
          | otherwise = Just (variantOwnerPath v)
  ]

-- | Two transitions of one event on the same type overlap when a state
-- can match both sources: no part of the sources picks different
-- variants. The spec doesn't say which one happens (gap 5 in
-- spec/efsm-gaps.md). Transitions on different types describe effects
-- on different parts, so they aren't compared. Two element paths pick the
-- same element when their keys have the same name; with different names
-- they may pick different elements, so they exclude nothing. Warns once per
-- transition, naming the first one it overlaps.
warnOverlaps :: Model -> [Flat] -> [CheckError]
warnOverlaps env transitions =
  [ warningAt at $
      nameText n
        <> ": this transition and the one on line "
        <> lineOf earlierAt
        <> " can apply to the same state, and which one happens isn't said; "
        <> ( if isJust guard || isJust earlierGuard
               then "make their sources or guards exclude each other"
               else "give their sources different variants"
           )
  | (i, t@(Flat n _ _ _ guard at _)) <- indexed
  , Just (Flat _ _ _ _ earlierGuard earlierAt _) <-
      [find (overlaps t) [e | (j, e) <- indexed, j < i]]
  ]
  where
    indexed = zip [0 :: Int ..] transitions
    overlaps t@(Flat n _ from _ _ _ a) u@(Flat m _ other _ _ _ b) =
      nameText n == nameText m
        && patternKey from == patternKey other
        && not (fallbackAndSibling a b)
        && mayOverlap env t u
    fallbackAndSibling (Just a) (Just b) =
      guardGroupPos a == guardGroupPos b && guardIsOtherwise a /= guardIsOtherwise b
    fallbackAndSibling _ _ = False

-- | Whether two transitions can apply to the same state: their sources
-- pick no different variants at one place, and their guards can hold
-- together.
mayOverlap :: Model -> Flat -> Flat -> Bool
mayOverlap env t@(Flat _ _ from _ g _ _) u@(Flat _ _ other _ h _ _) =
  not (excludes (fixedVariants from) (fixedVariants other))
    && guardsMayHold env (transitionNameMap env t, g) (transitionNameMap env u, h)

-- | Two sets of variant positions exclude each other when a variant of one
-- and a variant of the other are at the same place and differ: their
-- positions share all but the last segment.
excludes :: Set Position -> Set Position -> Bool
excludes a b =
  or
    [ init pa == init pb && last pa /= last pb
    | pa <- Set.toList a
    , pb <- Set.toList b
    , not (null pa)
    , not (null pb)
    ]

-- | A guard in disjunctive form is a list of clauses, one of which must
-- hold. A clause holds in a state that has all the variants it requires,
-- matches none of the patterns it forbids (each given by the variants it
-- fixes), satisfies its comparisons, and has its memberships true or false
-- as marked.
data Clause = Clause (Set Position) [Set Position] [Constraint] [(Member, Bool)]

-- | What a guard says is in a list, to tell whether two guards can hold
-- together. As for a 'Constraint', two transitions that use the same name
-- with the same type are taken to mean the same value.
data Member
  = -- | @x in ys@: the left side, as a name with its type or as its value,
    -- then the list's name and type.
    ItemOf (Either (Text, Text) Value) (Text, Text)
  | -- | @L[k]@: the key's name and type, then the list type.
    KeyOf (Text, Text) Text
  deriving stock (Eq)

-- | A comparison of a named value with a literal or a variant, kept to tell
-- whether two guards can hold together. A value is told apart by its name
-- and its type: two transitions of one event that use the same name with
-- the same type are taken to mean the same value.
data Constraint = Constraint (Text, Text) Domain CompareOp Value

-- | Whether a value has a next one (an integer, a variant) or lies in a
-- continuum.
data Domain = Discrete | Dense
  deriving stock (Eq)

data Value = VNum Rational | VText Text | VIdx Int
  deriving stock (Eq, Ord)

guardClauses :: Model -> Names -> Guard -> [Clause]
guardClauses env names = positive
  where
    positive = \case
      GuardPattern p -> [Clause (fixedVariants p) [] [] [(m, True) | m <- keysOf p]]
      GuardCompare op l r -> [Clause Set.empty [] (constraint op l r) []]
      GuardCall {} -> [Clause Set.empty [] [] []]
      GuardIn l ys -> [Clause Set.empty [] [] (membership True l ys)]
      GuardNot g -> negative g
      GuardAnd gs -> foldr1 bothClauses (map positive (NE.toList gs))
      GuardOr gs -> concatMap positive (NE.toList gs)
    -- The clauses of @not g@, by De Morgan. The negation of a comparison is
    -- the opposite comparison.
    negative = \case
      -- A pattern with an element path also fails when the element is
      -- missing, whatever it says of the element's variants.
      GuardPattern p -> case (Set.null (fixedVariants p), keysOf p) of
        (True, ms@(_ : _)) -> map missing ms
        (_, ms) -> Clause Set.empty [fixedVariants p] [] [] : map missing ms
      GuardCompare op l r -> [Clause Set.empty [] (constraint (negateOp op) l r) []]
      GuardCall {} -> [Clause Set.empty [] [] []]
      GuardIn l ys -> [Clause Set.empty [] [] (membership False l ys)]
      GuardNot g -> positive g
      GuardAnd gs -> concatMap negative (NE.toList gs)
      GuardOr gs -> foldr1 bothClauses (map negative (NE.toList gs))
    constraint op l r = maybeToList (comparisonConstraint env names op l r)
    membership holds l ys = [(m, holds) | m <- maybeToList (guardMember env names l ys)]
    missing m = Clause Set.empty [] [] [(m, False)]
    keysOf p =
      [ KeyOf (nameText k, ty) list
      | (list, k) <- elementPaths p
      , Just ty <- [Map.lookup (nameText k) names]
      ]

-- | The clauses of @a and b@ from those of @a@ and of @b@.
bothClauses :: [Clause] -> [Clause] -> [Clause]
bothClauses xs ys =
  [ Clause (p <> q) (n <> m) (c <> d) (a <> b)
  | Clause p n c a <- xs
  , Clause q m d b <- ys
  ]

negateOp :: CompareOp -> CompareOp
negateOp = \case
  OpEq -> OpNe
  OpNe -> OpEq
  OpLt -> OpGe
  OpLe -> OpGt
  OpGt -> OpLe
  OpGe -> OpLt

-- | The comparison with its sides swapped: @3 < c@ is @c > 3@.
swapOp :: CompareOp -> CompareOp
swapOp = \case
  OpLt -> OpGt
  OpLe -> OpGe
  OpGt -> OpLt
  OpGe -> OpLe
  op -> op

-- | A comparison of a named value with a literal or a variant, as a
-- constraint on that value. Anything else (two names, two literals) is
-- unknown, so it may hold.
comparisonConstraint
  :: Model -> Names -> CompareOp -> Operand -> Operand -> Maybe Constraint
comparisonConstraint env names op l r = case (l, r) of
  (OperandName n, other) -> build n op other
  (other, OperandName n) -> build n (swapOp op) other
  (OperandLength n, other) -> lengthConstraint n op other
  (other, OperandLength n) -> lengthConstraint n (swapOp op) other
  _ -> Nothing
  where
    build n o other = do
      key <- Map.lookup (nameText n) names
      (domain, value) <- operandValue env (kindOf env key) other
      pure (Constraint (nameText n, key) domain o value)
    lengthConstraint n o other = do
      key <- Map.lookup (nameText n) names
      _ <- listBody env key
      (domain, value) <- operandValue env KInt other
      pure (Constraint (nameText n <> ".len", key) domain o value)

-- | A membership as a 'Member'. A left side or a list that isn't valid is
-- unknown, so it may hold.
guardMember :: Model -> Names -> Operand -> Name -> Maybe Member
guardMember env names l ys = do
  key <- Map.lookup (nameText ys) names
  element <- listBody env key >>= memberType
  left <- case l of
    OperandName n -> Left . (nameText n,) <$> Map.lookup (nameText n) names
    _ -> Right . snd <$> operandValue env (kindOf env element) l
  pure (ItemOf left (nameText ys, key))

-- | The value a literal or a variant stands for, when it fits the kind of
-- the value it is compared with.
operandValue :: Model -> Kind -> Operand -> Maybe (Domain, Value)
operandValue env kind = \case
  OperandLiteral _ (LitInt i) -> case kind of
    KInt -> Just (Discrete, VNum (fromInteger i))
    KFloat -> Just (Dense, VNum (fromInteger i))
    _ -> Nothing
  OperandLiteral _ (LitDecimal t) -> case kind of
    KFloat -> Just (Dense, VNum (decimalValue t))
    _ -> Nothing
  OperandLiteral _ (LitText t) -> case kind of
    KText -> Just (Discrete, VText t)
    _ -> Nothing
  OperandVariant (h :| [])
    | Just c <- Map.lookup (nameText h) (modelConsts env) ->
        operandValue env kind (constOperand c)
  OperandVariant (h :| [v])
    | KEnum <- kind
    , Just (TypeSum variants) <- typeBody env (nameText h)
    , Just i <- elemIndex (nameText v) (map (nameText . variantName) variants) ->
        Just (Discrete, VIdx i)
  _ -> Nothing

-- | The value a constant stands for, written as the operand it replaces.
constOperand :: ConstDef -> Operand
constOperand (ConstDef _ ty value) = case value of
  ConstLiteral pos lit -> OperandLiteral pos lit
  ConstVariant v -> OperandVariant (ty :| [v])

-- | The exact value of a decimal literal such as @-1.25@.
decimalValue :: Text -> Rational
decimalValue text =
  sign
    * (fromInteger (digits whole) + fromInteger (digits fraction) / 10 ^ T.length fraction)
  where
    (sign, unsigned) = case T.uncons text of
      Just ('-', rest) -> (-1, rest)
      _ -> (1, text)
    (whole, dotted) = T.breakOn "." unsigned
    fraction = T.drop 1 dotted
    digits = T.foldl' (\acc c -> acc * 10 + toInteger (digitToInt c)) 0

-- | Whether the comparisons can all hold. For each value, the bounds must
-- leave room (strict bounds on integers and variants tighten by one), an
-- equality must lie inside them and differ from every inequality, and two
-- equalities must agree.
consistent :: [Constraint] -> Bool
consistent cs = all holds (Map.elems grouped)
  where
    grouped = Map.fromListWith (<>) [(k, [c]) | c@(Constraint k _ _ _) <- cs]
    holds group = case eqs of
      [v] -> inRange v && v `notElem` nes
      _ : _ : _ -> False
      [] -> not emptyRange && not (excluded group)
      where
        discrete = or [d == Discrete | Constraint _ d _ _ <- group]
        bounds = [tighten discrete op v | Constraint _ _ op v <- group, op `notElem` [OpEq, OpNe]]
        los = [(v, op == OpGt) | (op, v) <- bounds, op `elem` [OpGt, OpGe]]
        his = [(v, op == OpLt) | (op, v) <- bounds, op `elem` [OpLt, OpLe]]
        eqs = nub [v | Constraint _ _ OpEq v <- group]
        nes = [v | Constraint _ _ OpNe v <- group]
        inRange v =
          all (\(l, strict) -> if strict then v > l else v >= l) los
            && all (\(h, strict) -> if strict then v < h else v <= h) his
        emptyRange = case (strongestLow los, strongestHigh his) of
          (Just (l, sl), Just (h, sh)) -> l > h || (l == h && (sl || sh))
          _ -> False
        excluded _ = case (strongestLow los, strongestHigh his) of
          (Just (l, _), Just (h, _))
            | discrete ->
                let vs = between l h
                in  not (null vs)
                      && length (take (length nes + 1) vs) <= length nes
                      && all (`elem` nes) vs
          _ -> False
    -- The strongest lower bound is the largest, and the strongest upper
    -- bound the smallest; at a tie, a strict bound wins.
    strongestLow = strongest (>)
    strongestHigh = strongest (<)
    strongest beats bs = case bs of
      [] -> Nothing
      _ ->
        Just
          . foldr1
            ( \(a, sa) (b, sb) -> if beats a b then (a, sa) else if beats b a then (b, sb) else (a, sa || sb)
            )
          $ bs
    -- A strict bound on a discrete value is the next value, non-strict.
    tighten discrete op v
      | discrete, OpGt <- op = (OpGe, shift 1 v)
      | discrete, OpLt <- op = (OpLe, shift (-1) v)
      | otherwise = (op, v)
    shift n = \case
      VNum r -> VNum (r + n)
      VIdx i -> VIdx (i + round n)
      v -> v
    between a b = case (a, b) of
      (VNum l, VNum h) -> map (VNum . fromInteger) [ceiling l .. floor h]
      (VIdx l, VIdx h) -> map VIdx [l .. h]
      _ -> []

-- | Whether two guards can hold in one state. No guard always holds. Two
-- clauses can hold together unless the variants they require pick
-- different variants of one place, one forbids a pattern whose variants
-- the other already requires, their comparisons leave no value, or one
-- membership is both true and false. It does not notice that several forbidden patterns together can cover every
-- variant of a place, so it may find an overlap that is not one.
guardsMayHold :: Model -> (Names, Maybe Guard) -> (Names, Maybe Guard) -> Bool
guardsMayHold env (names1, g) (names2, h) =
  any satisfiable (bothClauses (clausesOf names1 g) (clausesOf names2 h))
  where
    clausesOf names = maybe [Clause Set.empty [] [] []] (guardClauses env names)
    satisfiable (Clause p n cs ms) =
      not (excludes p p)
        && all (not . (`Set.isSubsetOf` p)) n
        && consistent cs
        && and [(m, not holds) `notElem` ms | (m, holds) <- ms]

-- ---------- Guards ----------

-- | The names a transition can use: the ones its input and its source
-- bind, with the type of each.
transitionNameMap :: Model -> Flat -> Names
transitionNameMap env (Flat _ input from _ _ _ _) =
  Map.fromList [(nameText n, k) | (n, k) <- transitionNames env input from]

-- | A guard is read where the source is, so each pattern in it (already
-- expanded with the shared paths, see 'expandGuard') describes the same
-- part of the state as the source: it is headed by the source's type.
-- It may use a name the transition binds (an element path @Files[p]@, a
-- value in a comparison), but binds none. A comparison needs two values of
-- one type, or a value and a literal or variant that fit it. Apart from
-- that it is checked like any pattern. See "Guards" in sumspec.md.
checkGuards :: Model -> [Flat] -> [CheckError]
checkGuards env transitions =
  concat
    [ concatMap (atom names from) (guardPatterns g)
        <> concatMap (checkPrimes Source) (guardPatterns g)
        <> concatMap misplacedValues (guardPatterns g)
        <> [ errorAt n $
               "a guard binds no value, so #"
                 <> nameText n
                 <> " names nothing; name the value in the input or on the source side"
           | (_, n) <- concatMap named (guardPatterns g)
           ]
        <> concat [checkComparison env names op l r | (op, l, r) <- guardComparisons g]
        <> concat [checkMembership env names l ys | (l, ys) <- guardMemberships g]
    | t@(Flat _ _ from _ (Just g) _ _) <- transitions
    , let names = transitionNameMap env t
    ]
  where
    atom names from = \case
      PatternList term _ ->
        [ errorAt (termName term) $
            "a guard describes a state, not a list type; write the name of the list's type"
        ]
      p
        | isType env (patternKey p)
        , isType env (patternKey from)
        , patternKey p /= patternKey from ->
            [ errorAt (patternHead p) $
                "a guard describes the same part of the state as the source, so it starts with "
                  <> patternKey from
                  <> ", not "
                  <> patternKey p
                  <> "; to look at a wider part, start the transition with a shared path "
                  <> "that holds both, as P => ..."
            ]
        | otherwise -> checkPattern env names p

guardPatterns :: Guard -> [Pattern]
guardPatterns = \case
  GuardPattern p -> [p]
  GuardCompare {} -> []
  GuardCall {} -> []
  GuardIn {} -> []
  GuardNot g -> guardPatterns g
  GuardAnd gs -> concatMap guardPatterns (NE.toList gs)
  GuardOr gs -> concatMap guardPatterns (NE.toList gs)

guardComparisons :: Guard -> [(CompareOp, Operand, Operand)]
guardComparisons = \case
  GuardPattern _ -> []
  GuardCompare op l r -> [(op, l, r)]
  GuardCall {} -> []
  GuardIn {} -> []
  GuardNot g -> guardComparisons g
  GuardAnd gs -> concatMap guardComparisons (NE.toList gs)
  GuardOr gs -> concatMap guardComparisons (NE.toList gs)

guardMemberships :: Guard -> [(Operand, Name)]
guardMemberships = \case
  GuardPattern _ -> []
  GuardCompare {} -> []
  GuardCall {} -> []
  GuardIn l ys -> [(l, ys)]
  GuardNot g -> guardMemberships g
  GuardAnd gs -> concatMap guardMemberships (NE.toList gs)
  GuardOr gs -> concatMap guardMemberships (NE.toList gs)

-- | What a value is, as far as a comparison goes. A type resolves through
-- newtypes to an atomic with a base, to a sum without payloads (an
-- enumeration, ordered by the order of its variants), to an atomic with no
-- base, or to anything else: these two have equality only.
data Kind = KInt | KFloat | KText | KEnum | KOpaque | KOther
  deriving stock (Eq)

kindOf :: Model -> Text -> Kind
kindOf env name = case typeInfoShape <$> underlying env name of
  Just (ShapeAtomic base) -> case base of
    Nothing -> KOpaque
    Just PrimInt -> KInt
    Just PrimFloat -> KFloat
    Just PrimText -> KText
  Just (ShapeSum variants) | all (isNothing . variantPayload) variants -> KEnum
  _ -> KOther

describeKind :: Kind -> Text
describeKind = \case
  KInt -> "an __int"
  KFloat -> "a __float"
  KText -> "a __text"
  KEnum -> "an enumeration"
  KOpaque -> "an atomic with no base"
  KOther -> "neither a number, text nor an enumeration"

-- | One side of a comparison, resolved.
data CmpSide = CmpSide
  { sideAt :: SourcePos
  , sideText :: Text
  -- ^ As written, for messages.
  , sideType :: Maybe Text
  -- ^ The type of a value or of a variant; a literal has none.
  , sideKind :: SideKind
  }

data SideKind = OfType Kind | LiteralInt | LiteralDecimal | LiteralText

resolveSide :: Model -> Names -> Operand -> Either [CheckError] CmpSide
resolveSide env names = \case
  OperandName n -> case Map.lookup (nameText n) names of
    Nothing -> Left [unknownName n]
    Just key -> Right (CmpSide (namePos n) (nameText n) (Just key) (OfType (kindOf env key)))
  OperandLength n -> case Map.lookup (nameText n) names of
    Nothing -> Left [unknownName n]
    Just key
      | isJust (listBody env key) ->
          Right (CmpSide (namePos n) (nameText n <> ".len") (Just "__int") (OfType KInt))
      | otherwise ->
          Left [errorAt n (nameText n <> " is a " <> key <> ", so it has no list length")]
  OperandLiteral pos lit -> Right $ CmpSide pos (renderLiteral lit) Nothing $ case lit of
    LitInt _ -> LiteralInt
    LitDecimal _ -> LiteralDecimal
    LitText _ -> LiteralText
  OperandVariant (h :| [])
    | Just c <- Map.lookup (nameText h) (modelConsts env) ->
        let ty = nameText (constType c)
        in  case constValueErrors env c of
              [] -> Right (CmpSide (namePos h) (nameText h) (Just ty) (OfType (kindOf env ty)))
              -- The constant's own definition reports the problem.
              _ -> Left []
  OperandVariant (h :| rest) -> case (typeBody env (nameText h), rest) of
    (Just (TypeSum _), [v]) -> case variantRefErrors env "a variant to compare" h v of
      [] ->
        Right
          ( CmpSide
              (namePos h)
              (nameText h <> "." <> nameText v)
              (Just (nameText h))
              (OfType (kindOf env (nameText h)))
          )
      errors -> Left errors
    _
      | isType env (nameText h) -> Left [notASum "a variant to compare" h]
      | Map.member (nameText h) (modelConsts env) ->
          Left [errorAt h (nameText h <> " is a constant, so it has no variants")]
      | otherwise -> Left [unknownType env h]

-- | The problems with @Type.Variant@ used as a value (@what@, for the
-- message): @Type@ is a sum, the variant is one of its, and it has no
-- payload, which has no form as a value.
variantRefErrors :: Model -> Text -> Name -> Name -> [CheckError]
variantRefErrors env what h v = case step env (typeBody env (nameText h)) v of
  Left NotAVariant -> [errorAt v (nameText v <> " is not a variant of " <> nameText h)]
  Left _ -> [notASum what h]
  Right (_, Just _) ->
    [ errorAt v $
        nameText h
          <> "."
          <> nameText v
          <> " has a payload, so it can't be written as a value; test it with a pattern"
    ]
  Right (_, Nothing) -> []

notASum :: Text -> Name -> CheckError
notASum what h =
  errorAt h $
    what <> " is written Type.Variant, where Type is a sum; " <> nameText h <> " is not"

-- | A comparison of two values of one type, or of a value and a literal or
-- variant that fits it. The ordering operators need numbers or an
-- enumeration; @==@ and @!=@ take every type.
checkComparison :: Model -> Names -> CompareOp -> Operand -> Operand -> [CheckError]
checkComparison env names op l r =
  case (resolveSide env names l, resolveSide env names r) of
    (Left e1, Left e2) -> e1 <> e2
    (Left e, _) -> e
    (_, Left e) -> e
    (Right a, Right b) -> case relateSides a b of
      [] -> concatMap order [a, b]
      errors -> errors
  where
    ordering = op `elem` [OpLt, OpLe, OpGt, OpGe]
    order side = case sideKind side of
      OfType k
        | ordering
        , k `notElem` [KInt, KFloat, KEnum] ->
            [ errorAtPos (sideAt side) $
                "ordering needs a number or an enumeration, but " <> describeSide side
            ]
      LiteralText
        | ordering ->
            [ errorAtPos
                (sideAt side)
                "ordering needs a number or an enumeration, but this is text"
            ]
      _ -> []

-- | Whether two sides can be compared: they have one type, or a literal
-- fits the other side.
relateSides :: CmpSide -> CmpSide -> [CheckError]
relateSides a b = case (sideType a, sideType b) of
  (Just ta, Just tb)
    | ta /= tb
    , not (("__int" `elem` [ta, tb]) && isInt a && isInt b) ->
        [ errorAtPos (sideAt b) $
            "cannot compare "
              <> sideText a
              <> " (a "
              <> ta
              <> ") with "
              <> sideText b
              <> " (a "
              <> tb
              <> "); they are different types"
        ]
  _ -> fits a b <> fits b a
  where
    isInt side = case sideKind side of
      OfType KInt -> True
      _ -> False
    -- A literal fits a value whose kind has that kind of literal.
    fits typed lit = case (sideKind typed, sideKind lit) of
      (OfType k, LiteralInt) | k `notElem` [KInt, KFloat] -> mismatch typed lit "the integer"
      (OfType k, LiteralDecimal) | k /= KFloat -> mismatch typed lit "the decimal"
      (OfType k, LiteralText) | k /= KText -> mismatch typed lit "the text"
      (LiteralText, LiteralInt) -> literals typed lit
      (LiteralText, LiteralDecimal) -> literals typed lit
      (LiteralInt, LiteralText) -> literals typed lit
      (LiteralDecimal, LiteralText) -> literals typed lit
      _ -> []
    mismatch typed lit what =
      [ errorAtPos (sideAt lit) $
          describeSide typed
            <> ", so it can't be compared with "
            <> what
            <> " "
            <> sideText lit
      ]
    literals x y =
      [errorAtPos (sideAt y) ("cannot compare " <> sideText x <> " with " <> sideText y)]

describeSide :: CmpSide -> Text
describeSide side = case (sideType side, sideKind side) of
  (Just ty, OfType k) -> sideText side <> " is a " <> ty <> " (" <> describeKind k <> ")"
  _ -> sideText side

-- | The list a type resolves to through newtypes: its element, and its key
-- type if it has one.
listBody :: Model -> Text -> Maybe (TypeTerm, Maybe Name)
listBody env name = case typeInfoShape <$> underlying env name of
  Just (ShapeList element key) -> Just (element, key)
  _ -> Nothing

-- | The type the left side of @x in ys@ has: the list's element, keyed or
-- not. A list of lists has no such type.
memberType :: (TypeTerm, Maybe Name) -> Maybe Text
memberType = \case
  (TermName element, _) -> Just (nameText element)
  (TermList _ _, _) -> Nothing

-- | @x in ys@: @ys@ is a name of a list type, and @x@ has its element type.
-- A key is tested with an element path instead.
checkMembership :: Model -> Names -> Operand -> Name -> [CheckError]
checkMembership env names l ys = case Map.lookup (nameText ys) names of
  Nothing -> either id (const []) left <> [unknownName ys]
  Just list -> case listBody env list of
    Nothing ->
      [ errorAt ys $
          nameText ys <> " is a " <> list <> ", not a list, so nothing can be in it"
      ]
    Just body -> case memberType body of
      Just ty -> either id (relateSides (side ty)) left
      -- A list directly inside a list is reported by 'checkListPlaces'.
      Nothing -> []
  where
    left = resolveSide env names l
    side ty =
      CmpSide
        (namePos ys)
        ("an element of " <> nameText ys)
        (Just ty)
        (OfType (kindOf env ty))

-- ---------- Helpers ----------

errorAt :: Name -> Text -> CheckError
errorAt = errorAtPos . namePos

errorAtPos :: SourcePos -> Text -> CheckError
errorAtPos = CheckError Error

warningAt :: Name -> Text -> CheckError
warningAt = CheckError Warning . namePos

unknownType :: Model -> Name -> CheckError
unknownType env n
  | Map.member (nameText n) (modelConsts env) =
      errorAt n (constantNotType (nameText n))
  | Just q <- nameQualifier n = unknownQualified env n q "type"
  | otherwise =
      errorAt n $
        "unknown type " <> nameText n <> "; declare it in __atomics or define it"

constantNotType :: Text -> Text
constantNotType name =
  name
    <> " is a constant, not a type; it can only be compared in a guard, "
    <> "or be a value in a target"

unknownName :: Name -> CheckError
unknownName n =
  errorAt n $
    "unknown name "
      <> nameText n
      <> "; name a value with #"
      <> nameText n
      <> " in the input or on the source side"

lineOf :: Name -> Text
lineOf = T.pack . show . unPos . sourceLine . namePos

-- | The name a type term is built on: @A@ for @A@, @[A]@ and @[[A]]@.
termName :: TypeTerm -> Name
termName = \case
  TermName n -> n
  TermList t _ -> termName t

-- | The key types of the keyed lists in a type term, outermost first.
termKeys :: TypeTerm -> [Name]
termKeys = \case
  TermName _ -> []
  TermList t key -> maybe id (:) key (termKeys t)

-- | How a factor is identified in a product: its type name, or the list
-- type written out (@[A]@, @[A by K]@).
termKey :: TypeTerm -> Text
termKey = \case
  TermName n -> nameText n
  TermList t key -> "[" <> termKey t <> maybe "" ((" by " <>) . nameText) key <> "]"

patternHead :: Pattern -> Name
patternHead = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> patternHead (PatternPath ns (concat gs))
  PatternAlts (h :| _) _ -> h
  PatternPath (h :| _) _ -> h
  PatternElement (h :| _) _ _ -> h
  PatternListUpdate _ _ p -> patternHead p
  PatternList t _ -> termName t
  PatternEmptyList pos -> Name pos "[]"
  PatternPrimed _ p -> patternHead p
  PatternNamed p _ -> patternHead p
  PatternName n -> n
  PatternBound n -> n
  PatternExpr e -> Name (exprPos e) (renderArith e)

-- | The type a pattern is headed by: its first name, or its list type.
-- A prime or a naming doesn't change it: @A'@ and @A#x@ are headed by
-- @A@. For a name (@x@) it is the name itself; see 'argKey' for its type.
patternKey :: Pattern -> Text
patternKey = \case
  -- Expanded before checking (see "SumSpec.Expand").
  PatternApply ns gs -> patternKey (PatternPath ns (concat gs))
  PatternAlts (h :| _) _ -> nameText h
  PatternPath (h :| _) _ -> nameText h
  PatternElement (h :| _) _ _ -> nameText h
  PatternListUpdate _ _ p -> patternKey p
  PatternList t key -> termKey (TermList t key)
  PatternEmptyList _ -> "[]"
  PatternPrimed _ p -> patternKey p
  PatternNamed p _ -> patternKey p
  PatternName n -> nameText n
  PatternBound n -> nameText n
  PatternExpr e -> renderArith e

-- | The factor an argument stands for: 'patternKey', for a name the type
-- of the value it names, and for a lone constant its type ('Nothing' for
-- an unknown name, and for a computed value, which is never a factor).
argKey :: Model -> Names -> Pattern -> Maybe Text
argKey env names arg = case bare arg of
  PatternName n -> Map.lookup (nameText n) names
  PatternExpr (ExprConst c) -> nameText . constType <$> Map.lookup (nameText c) (modelConsts env)
  PatternExpr _ -> Nothing
  PatternEmptyList _ -> Nothing
  _ -> Just (patternKey arg)

-- | A pattern without its primes and naming.
bare :: Pattern -> Pattern
bare = \case
  PatternPrimed _ p -> bare p
  PatternNamed p _ -> bare p
  p -> p

-- | An argument in messages: its type, and for a name the name too.
describeArg :: Pattern -> Text -> Text
describeArg arg key = case bare arg of
  PatternName n -> nameText n <> " (of type " <> key <> ")"
  PatternExpr e -> renderArith e <> " (of type " <> key <> ")"
  _ -> key

-- | Every element whose key was already seen, paired with the first
-- element that had that key.
repeats :: (a -> Text) -> [a] -> [(a, a)]
repeats key = go Map.empty
  where
    go _ [] = []
    go seen (x : xs) = case Map.lookup (key x) seen of
      Just first -> (x, first) : go seen xs
      Nothing -> go (Map.insert (key x) x seen) xs

-- | The first element for each key, in order.
firsts :: (a -> Text) -> [a] -> [a]
firsts key = go Set.empty
  where
    go _ [] = []
    go seen (x : xs)
      | Set.member (key x) seen = go seen xs
      | otherwise = x : go (Set.insert (key x) seen) xs
