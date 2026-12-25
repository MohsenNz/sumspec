{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Named guards, named patterns (@__patterns { P(a, b) = body }@) and shared paths
-- (@__paths { P = A / B.C }@): their rules, and their expansion. Every use of a
-- pattern is replaced by its body, each parameter by its argument, and
-- every use of a path, in a transition's shared paths, by its segments,
-- before the spec is checked; the checker then sees only ordinary
-- patterns, predicates and paths.
--
-- A name copied from a body keeps its line and column there, and its
-- position's file name is replaced by a tag for the use it was copied
-- for ('patternOrigin'), so an error found in it can be reported at the
-- use, with a pointer into the body.
module SumSpec.Expand
  ( Expansion (..)
  , Origin (..)
  , expandSpec
  , expandSpecWith
  , expandWithGuards
  , guardDefs
  , expandPatternIn
  , pathDefs
  , patternDefs
  , patternOrigin
  ) where

import Control.Monad.Trans.State.Strict (State, gets, modify', runState)
import Data.Graph (SCC (..), stronglyConnComp)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Semigroup (sconcat)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Syntax
import Text.Megaparsec (SourcePos (..), unPos)
import Text.Read (readMaybe)

-- | A spec with every use of a pattern expanded, the errors found on the
-- way, and where each use is.
data Expansion = Expansion
  { expansionSpec :: Spec
  , expansionErrors :: [(SourcePos, Text)]
  -- ^ The errors in the definitions of patterns and in their uses. An
  -- error found inside a body is at a tagged position (see
  -- 'patternOrigin').
  , expansionUses :: Map Int SourcePos
  -- ^ Each use, by the number in its tag: the position of its name.
  }

-- | Where a position copied from a body comes from: the use it was copied
-- for, the pattern or path whose body holds it (@pattern P@, @path P@),
-- and its place in that body.
data Origin = Origin
  { originUse :: SourcePos
  , originDefinition :: Text
  , originBody :: SourcePos
  }

-- | The origin of a position, when it was copied from a body.
patternOrigin :: Expansion -> SourcePos -> Maybe Origin
patternOrigin ex pos = do
  (i, name) <- parseTag (sourceName pos)
  use <- M.lookup i (expansionUses ex)
  pure (Origin use name pos {sourceName = sourceName use})

-- | The patterns a spec defines, the first of each name.
patternDefs :: Spec -> Map Text PatternDef
patternDefs spec =
  M.fromListWith
    (\_ old -> old)
    [(nameText (patternDefName d), d) | DefPattern d <- allDefinitions spec]

-- | The paths a spec defines, the first of each name.
pathDefs :: Spec -> Map Text PathDef
pathDefs spec =
  M.fromListWith
    (\_ old -> old)
    [(nameText (pathDefName d), d) | DefPath d <- allDefinitions spec]

-- ---------- Tags ----------

-- | The file name of a position copied from the body of a definition
-- (@pattern P@, @path P@) for the use numbered. It starts with a
-- character no file path holds.
tag :: Int -> Text -> FilePath
tag i label = "\0use " <> show i <> " " <> T.unpack label

parseTag :: FilePath -> Maybe (Int, Text)
parseTag file = case words <$> stripPrefix "\0use " file of
  Just (i : label@(_ : _)) -> (,T.pack (unwords label)) <$> readMaybe i
  _ -> Nothing
  where
    stripPrefix prefix s
      | take (length prefix) s == prefix = Just (drop (length prefix) s)
      | otherwise = Nothing

-- ---------- Expansion ----------

-- | What a use can expand to: the patterns and the paths that can be used,
-- each with whether it is in a cycle.
data Env
  = Env
      (Map Text (PatternDef, Bool))
      (Map Text (PathDef, Bool))
      (Map Text (GuardDef, Bool))

data St = St
  { stNext :: Int
  , stUses :: Map Int SourcePos
  , stErrors :: [(SourcePos, Text)]
  }

type M = State St

-- | Checks the definitions of patterns and expands every use in the spec:
-- in sources, targets, guards, shared paths, inputs, dispatches and
-- @__init@. A use that can't be expanded is reported and left as
-- written. The definitions stay in the spec, as written.
expandSpec :: Spec -> Expansion
expandSpec = expandSpecWith M.empty

-- | 'expandSpec' for a layer: the patterns of its bases can be used too,
-- under their qualified names (@core.Ready@). They were checked with
-- their bases, so they are taken to be free of errors and cycles.
expandSpecWith :: Map Text PatternDef -> Spec -> Expansion
expandSpecWith bases = expandWithGuards bases M.empty

-- | Expand with the patterns and predicates visible through dependencies.
expandWithGuards :: Map Text PatternDef -> Map Text GuardDef -> Spec -> Expansion
expandWithGuards bases guards spec =
  Expansion
    spec {specDefinitions = defs'}
    (defErrors <> reverse (stErrors st))
    (stUses st)
  where
    (defs', st) = runState (mapM (definition env) (specDefinitions spec)) (St 0 M.empty [])
    (env, defErrors) = prepare bases guards spec

-- | A pattern with every use of the spec's patterns, and of these patterns
-- of its bases, in it expanded, for the language server; errors are
-- dropped.
expandPatternIn :: Map Text PatternDef -> Spec -> Pattern -> Pattern
expandPatternIn bases spec p = fst (runState (pat env p) (St 0 M.empty []))
  where
    env = fst (prepare bases M.empty spec)

-- | The patterns that can be used, and the errors in their definitions. A
-- pattern with the name of a type or a constant isn't one: the name is
-- the type's.
prepare
  :: Map Text PatternDef -> Map Text GuardDef -> Spec -> (Env, [(SourcePos, Text)])
prepare bases guards spec =
  ( Env (M.union usable (M.map (,False) bases)) usablePaths usableGuards
  , errors <> pathErrors <> guardErrors
  )
  where
    (usableGuards, guardErrors) = prepareGuards guards spec
    defs = [d | DefPattern d <- allDefinitions spec]
    taken =
      M.fromList $
        [(nameText (atomicName a), "a type") | a <- specAtomics spec]
          <> [(nameText (typeDefName t), "a type") | DefType t <- allDefinitions spec]
          <> [(nameText (constName c), "a constant") | DefConst c <- allDefinitions spec]
    known = M.filterWithKey (\k _ -> M.notMember k taken) (patternDefs spec)
    cyclic = cycles (uses . patternDefBody) known
    usable = M.mapWithKey (\k d -> (d, k `S.member` cyclic)) known
    -- Paths: a name new to the spec, patterns included.
    pathList = [d | DefPath d <- allDefinitions spec]
    pathTaken = taken <> M.map (const "a pattern") (patternDefs spec)
    knownPaths = M.filterWithKey (\k _ -> M.notMember k pathTaken) (pathDefs spec)
    cyclicPaths = cycles pathUses knownPaths
    usablePaths = M.mapWithKey (\k d -> (d, k `S.member` cyclicPaths)) knownPaths
    pathErrors =
      [ ( namePos n
        , "path " <> nameText n <> " is defined twice (first on line " <> lineOf first <> ")"
        )
      | (i, d) <- zip [0 :: Int ..] pathList
      , let n = pathDefName d
      , first : _ <-
          [[pathDefName f | f <- take i pathList, nameText (pathDefName f) == nameText n]]
      ]
        <> [ ( namePos n
             , "path "
                 <> nameText n
                 <> " has the name of "
                 <> what
                 <> "; a path's name is new to the spec"
             )
           | d <- pathList
           , let n = pathDefName d
           , Just what <- [M.lookup (nameText n) pathTaken]
           ]
        <> [ ( namePos n
             , "path " <> nameText n <> " uses itself; a path may use another, but not in a cycle"
             )
           | d <- M.elems knownPaths
           , let n = pathDefName d
           , nameText n `S.member` cyclicPaths
           ]
    lineOf n = T.pack (show (unPos (sourceLine (namePos n))))
    errors =
      concat
        [ [ ( namePos n
            , "pattern "
                <> nameText n
                <> " is defined twice (first on line "
                <> line first
                <> ")"
            )
          | (d, first) <- repeats defs
          , let n = patternDefName d
          ]
        , [ ( namePos n
            , "pattern "
                <> nameText n
                <> " has the name of "
                <> what
                <> "; a pattern's name is new to the spec"
            )
          | d <- defs
          , let n = patternDefName d
          , Just what <- [M.lookup (nameText n) taken]
          ]
        , [ ( namePos n
            , "pattern "
                <> nameText n
                <> " uses itself"
                <> through n
                <> "; a pattern may use another, but not in a cycle"
            )
          | d <- M.elems known
          , let n = patternDefName d
          , nameText n `S.member` cyclic
          ]
        , concatMap bodyErrors defs
        ]
    line first = T.pack (show (unPos (sourceLine (namePos (patternDefName first)))))
    repeats ds =
      [ (d, first)
      | (i, d) <- zip [0 :: Int ..] ds
      , first : _ <-
          [[f | f <- take i ds, nameText (patternDefName f) == nameText (patternDefName d)]]
      ]
    through n = case [ u
                     | u <- uses (patternDefBody (known M.! nameText n))
                     , u /= nameText n
                     , u `S.member` cyclic
                     ] of
      [] -> ""
      us -> ", through " <> T.intercalate ", " us

-- | The names of the definitions in a cycle, given the names each uses.
cycles :: (d -> [Text]) -> Map Text d -> Set Text
cycles usesOf known =
  S.fromList . concat $
    [ case scc of
        CyclicSCC ns -> ns
        AcyclicSCC n
          | n `elem` usesOf (known M.! n) -> [n]
          | otherwise -> []
    | scc <-
        stronglyConnComp
          [ (k, k, filter (`M.member` known) (usesOf d))
          | (k, d) <- M.toList known
          ]
    ]

-- | The segments of a path that may be paths: those of one name.
pathUses :: PathDef -> [Text]
pathUses d = [nameText n | n :| [] <- NE.toList (pathDefBody d)]

-- | The names at the head of a pattern and of its arguments: the patterns
-- it may use. The paths of alternatives are variants.
uses :: Pattern -> [Text]
uses = \case
  PatternPath (h :| _) args -> nameText h : concatMap uses args
  PatternApply (h :| _) groups -> nameText h : concatMap (concatMap uses) groups
  PatternElement (h :| _) _ args -> nameText h : concatMap uses args
  PatternListUpdate _ _ p -> uses p
  PatternAlts (h :| _) alts -> nameText h : concatMap altUses alts
  PatternNamed p _ -> uses p
  PatternPrimed _ p -> uses p
  _ -> []
  where
    altUses = \case
      PatternPath _ args -> concatMap uses args
      PatternApply _ groups -> concatMap (concatMap uses) groups
      PatternAlts _ alts -> concatMap altUses alts
      p -> uses p

parameterErrors :: Name -> [Name] -> [Name] -> [(SourcePos, Text)]
parameterErrors name params values =
  [ (namePos p, "parameter " <> nameText p <> " is written twice")
  | (i, p) <- zip [0 :: Int ..] params
  , any ((== nameText p) . nameText) (take i params)
  ]
    <> [ ( namePos p
         , "parameter "
             <> nameText p
             <> " is not used in the body of "
             <> nameText name
         )
       | p <- params
       , nameText p `notElem` map nameText values
       ]

-- | A body names nothing, uses only its parameters, and each of them, a
-- parameter standing for a whole argument or the key of an element path.
bodyErrors :: PatternDef -> [(SourcePos, Text)]
bodyErrors (PatternDef name params body) =
  parameterErrors name params (bodyNames body)
    <> go True body
  where
    isParam n = nameText n `elem` map nameText params
    free n =
      ( namePos n
      , nameText n
          <> " is not a parameter of "
          <> nameText name
          <> "; a pattern's body uses only its parameters"
      )
    naming n =
      ( namePos n
      , "a pattern's body names no value; name it at the use, as an argument"
      )
    whole n =
      ( namePos n
      , "parameter "
          <> nameText n
          <> " stands for a whole argument; write the prime or the name at the use"
      )
    go top = \case
      PatternPath _ args -> concatMap (go False) args
      PatternApply _ groups -> concatMap (concatMap (go False)) groups
      PatternElement _ key args -> keyErrors key <> concatMap (go False) args
      PatternListUpdate _ _ p -> go top p
      PatternAlts _ alts -> concatMap (go top) alts
      PatternName n
        | isParam n -> []
        | otherwise -> [free n]
      PatternNamed (PatternName p) _ | isParam p -> [whole p]
      PatternNamed p n -> naming n : go top p
      PatternBound n -> [naming n]
      PatternPrimed _ (PatternName p) | isParam p -> [whole p]
      PatternPrimed _ p -> go top p
      PatternExpr e ->
        [ if isParam n
            then
              ( namePos n
              , "parameter "
                  <> nameText n
                  <> " stands for a whole argument, not a value inside a computed one"
              )
            else free n
        | n <- exprNames e
        ]
      PatternList {} -> []
      PatternEmptyList _ -> []
    keyErrors = \case
      KeyOne x
        | isParam x -> []
        | otherwise -> [free x]
      KeyEach _ binder xs ->
        [naming b | Just b <- [binder]]
          <> [free x | Just x <- [xs], not (isParam x)]

-- | Every lowercase name in a pattern: in arguments, element keys and
-- computed values.
bodyNames :: Pattern -> [Name]
bodyNames = \case
  PatternPath _ args -> concatMap bodyNames args
  PatternApply _ groups -> concatMap (concatMap bodyNames) groups
  PatternElement _ key args -> keyNames key <> concatMap bodyNames args
  PatternListUpdate _ _ p -> bodyNames p
  PatternAlts _ alts -> concatMap bodyNames alts
  PatternName n -> [n]
  PatternNamed p _ -> bodyNames p
  PatternPrimed _ p -> bodyNames p
  PatternExpr e -> exprNames e
  PatternBound _ -> []
  PatternList {} -> []
  PatternEmptyList _ -> []
  where
    keyNames = \case
      KeyOne x -> [x]
      KeyEach _ _ xs -> maybe [] pure xs

exprNames :: Expr -> [Name]
exprNames = \case
  ExprName n -> [n]
  ExprBin _ _ a b -> exprNames a <> exprNames b
  _ -> []

report :: Name -> Text -> M ()
report n message = modify' (\s -> s {stErrors = (namePos n, message) : stErrors s})

definition :: Env -> Definition -> M Definition
definition env = \case
  DefInit k p -> DefInit k <$> pat env p
  DefEvent (Event n input transitions) ->
    fmap DefEvent $
      Event n <$> traverse (pat env) input <*> traverse (transition env) transitions
  d -> pure d

transition :: Env -> Transition -> M Transition
transition env (Transition paths branches) =
  Transition . concat
    <$> mapM (shared env) paths
    <*> (sconcat <$> traverse expandGroup (groupBranches branches))
  where
    expandGroup group = do
      expanded <- traverse (branch env) group
      let
        conditions = [g | b <- NE.toList expanded, not (isFallback b), Just g <- [branchGuard b]]
        fallback = case conditions of
          [] -> Nothing
          [g] -> Just (GuardNot g)
          g : gs -> Just (GuardNot (GuardOr (g :| gs)))
      pure (setFallback fallback <$> expanded)
    isFallback = maybe False guardIsOtherwise . branchGroup
    setFallback g b
      | isFallback b = b {branchGuard = g}
      | otherwise = b

branch :: Env -> Branch -> M Branch
branch env (Branch from g to notes d site) =
  Branch
    <$> traverse (traverse (pat env)) from
    <*> traverse (guard env) g
    <*> traverse (pat env) to
    <*> pure notes
    <*> traverse (\(Dispatch e args) -> Dispatch e <$> traverse (traverse (pat env)) args) d
    <*> pure site

-- Validate declarations even when unused. Types depend on the caller.
guardDefs :: Spec -> Map Text GuardDef
guardDefs spec =
  M.fromListWith
    (\_ old -> old)
    [(nameText (guardDefName d), d) | DefGuard d <- allDefinitions spec]

prepareGuards
  :: Map Text GuardDef -> Spec -> (Map Text (GuardDef, Bool), [(SourcePos, Text)])
prepareGuards imported spec = (M.mapWithKey (\k d -> (d, S.member k invalid)) known, errors)
  where
    defs = [d | DefGuard d <- allDefinitions spec]
    known = guardDefs spec <> imported
    cyclic = cycles (map (nameText . fst) . calls . guardDefBody) known
    checked = [(guardDefName d, validate d) | d <- defs]
    invalid = cyclic <> S.fromList [nameText n | (n, es) <- checked, not (null es)]
    errors =
      [ (namePos n, "guard " <> nameText n <> " is defined twice")
      | (i, d) <- zip [0 ..] defs
      , let n = guardDefName d
      , any ((== nameText n) . nameText . guardDefName) (take i defs)
      ]
        <> [ (namePos n, "guard " <> nameText n <> " uses itself in a cycle")
           | d <- defs
           , let n = guardDefName d
           , S.member (nameText n) cyclic
           ]
        <> concatMap snd checked
    validate (GuardDef n params body) =
      parameterErrors n params (values body)
        <> [ (namePos v, nameText v <> " is not a parameter of guard " <> nameText n)
           | v <- values body
           , nameText v `notElem` map nameText params
           ]
        <> atoms restrictions body
        <> [ (namePos h, msg)
           | (h, args) <- calls body
           , Just msg <- [guardCallError (M.lookup (nameText h) known) h args]
           ]
    restrictions (GuardPattern p) = checkPattern p
    restrictions _ = []
    checkPattern = \case
      PatternPath _ args -> concatMap checkPattern args
      PatternApply _ gs -> concatMap (concatMap checkPattern) gs
      PatternElement _ k args -> maybe [] binding (keyBinder k) <> concatMap checkPattern args
      PatternAlts _ ps -> concatMap checkPattern ps
      PatternListUpdate _ pos _ -> [(pos, "a guard cannot update a list")]
      PatternNamed _ n -> binding n
      PatternBound n -> binding n
      PatternPrimed pos _ -> [(pos, "a guard cannot use a prime")]
      PatternExpr e -> [(namePos x, "a guard cannot compute a value") | x <- exprNames e]
      _ -> []
    binding n = [(namePos n, "a guard cannot bind a value")]
    calls = atoms $ \case
      GuardCall h args -> [(h, args)]
      _ -> []
    values = atoms $ \case
      GuardPattern p -> bodyNames p
      GuardCompare _ a b -> names a <> names b
      GuardIn a xs -> names a <> [xs]
      GuardCall _ args -> concatMap names args
      _ -> []
    names = \case
      OperandName n -> [n]
      OperandLength n -> [n]
      _ -> []
    atoms f = \case
      GuardNot g -> atoms f g
      GuardAnd gs -> concatMap (atoms f) gs
      GuardOr gs -> concatMap (atoms f) gs
      g -> f g

guardCallError :: Maybe GuardDef -> Name -> [Operand] -> Maybe Text
guardCallError found h args = case found of
  Nothing -> Just ("unknown guard " <> nameText h)
  Just d
    | let k = length (guardDefParams d)
    , k /= length args ->
        Just
          ( "guard "
              <> nameText h
              <> " expects "
              <> T.pack (show k)
              <> " arguments, got "
              <> T.pack (show (length args))
          )
    | otherwise -> Nothing

-- Copy only the definition's positions. Arguments retain caller positions
-- and are never substituted a second time.
instantiate :: Name -> GuardDef -> [Operand] -> M Guard
instantiate h (GuardDef _ params body) args = do
  i <- useTag h
  let
    mark p = p {sourceName = tag i ("guard " <> nameText h)}
    nm (Name pos t) = Name (mark pos) t
    actual n = M.lookup (nameText n) bindings
    bound n = case actual n of
      Just (OperandName x) -> pure x
      _ -> nm n <$ report (nm n) ("parameter " <> nameText n <> " requires a bound name")
    operand = \case
      OperandName n -> pure (maybe (OperandName (nm n)) id (actual n))
      OperandLength n -> OperandLength <$> bound n
      OperandVariant ns -> pure (OperandVariant (fmap nm ns))
      OperandLiteral pos v -> pure (OperandLiteral (mark pos) v)
    go = \case
      GuardCompare op a b -> GuardCompare op <$> operand a <*> operand b
      GuardIn a xs -> GuardIn <$> operand a <*> bound xs
      GuardCall f xs -> GuardCall (nm f) <$> traverse operand xs
      GuardNot g -> GuardNot <$> go g
      GuardAnd gs -> GuardAnd <$> traverse go gs
      GuardOr gs -> GuardOr <$> traverse go gs
      GuardPattern p -> do
        let tagged = mapPositions mark p
        pairs <- traverse argument (bodyNames tagged)
        let (expanded, errors) = substitute (M.fromList pairs) tagged
        mapM_ (uncurry report) errors
        pure (GuardPattern expanded)
    argument n = do
      a <- case actual n of
        Just (OperandVariant ns) -> pure (PatternPath ns [])
        Just (OperandLiteral pos v) -> pure (PatternExpr (ExprLit pos v))
        _ -> PatternName <$> bound n
      pure (nameText n, [a])
  go body
  where
    bindings = M.fromList (zip (map nameText params) args)

guard :: Env -> Guard -> M Guard
guard env@(Env _ _ defs) = \case
  call@(GuardCall h args)
    | Just msg <- guardCallError (fst <$> M.lookup (nameText h) defs) h args ->
        call <$ report h msg
    | Just (d, False) <- M.lookup (nameText h) defs -> instantiate h d args >>= guard env
    | otherwise -> pure call
  GuardPattern p -> GuardPattern <$> pat env p
  GuardNot g -> GuardNot <$> guard env g
  GuardAnd gs -> GuardAnd <$> traverse (guard env) gs
  GuardOr gs -> GuardOr <$> traverse (guard env) gs
  g -> pure g

-- | A shared path that is a named path stands for its segments, the first
-- one standing where the name is. A pattern isn't a shared path.
shared :: Env -> Shared -> M [Shared]
shared env@(Env pats paths _) s@(Shared (h :| rest) key) =
  case M.lookup (nameText h) paths of
    Just (d, isCyclic)
      | not (null rest) -> [s] <$ report h (afterDot "path" h)
      | Just _ <- key -> [s] <$ report h ("path " <> nameText h <> " takes no element key")
      | isCyclic -> [s] <$ report h (cannotExpand "path" h)
      | otherwise -> do
          i <- useTag h
          let
            label = "path " <> nameText (pathDefName d)
            copy = fmap (\(Name pos t) -> Name pos {sourceName = tag i label} t)
            segments = [Shared (copy seg) Nothing | seg <- NE.toList (pathDefBody d)]
          expanded <- concat <$> mapM (shared env) segments
          pure $ case expanded of
            Shared ns k : more -> Shared (atUse h ns) k : more
            [] -> []
    Nothing
      | M.member (nameText h) pats ->
          [s]
            <$ report
              h
              ( nameText h
                  <> " is a pattern, which goes where a pattern goes; "
                  <> "declare a named shared path in __paths"
              )
      | otherwise -> pure [s]

-- | A pattern with every use in it expanded.
pat :: Env -> Pattern -> M Pattern
pat env@(Env defs paths _) = \case
  p
    | h : _ <- headNames p
    , M.member (nameText h) paths -> do
        report h (nameText h <> " is a path, which goes before =>, not where a pattern goes")
        pure p
  PatternPath ns@(h :| rest) args
    | Just found <- M.lookup (nameText h) defs ->
        if null rest
          then useOf env h found (if null args then [] else [args])
          else PatternPath ns <$> mapM (pat env) args <* report h (afterDot "pattern" h)
    | otherwise -> PatternPath ns <$> mapM (pat env) args
  PatternApply ns@(h :| rest) groups
    | Just found <- M.lookup (nameText h) defs
    , null rest ->
        useOf env h found (NE.toList groups)
    | otherwise -> do
        report
          h
          ( "a comma separates the arguments of a named pattern; "
              <> "join the arguments of a type with \"*\""
          )
        PatternPath ns <$> mapM (pat env) (concat groups)
  PatternElement ns@(h :| _) key args -> do
    case M.lookup (nameText h) defs of
      Just _ -> report h (keyed h)
      Nothing -> pure ()
    PatternElement ns key <$> mapM (pat env) args
  PatternListUpdate op pos p -> PatternListUpdate op pos <$> pat env p
  PatternAlts ns@(h :| _) alts -> do
    case M.lookup (nameText h) defs of
      Just _ -> report h (afterDot "pattern" h)
      Nothing -> pure ()
    PatternAlts ns <$> traverse alt alts
  PatternNaming kind p n -> (\q -> PatternNaming kind q n) <$> pat env p
  PatternPrimed pos p -> PatternPrimed pos <$> pat env p
  p -> pure p
  where
    -- An alternative is written from its sum: its path is variants.
    alt = \case
      PatternPath ns args -> PatternPath ns <$> mapM (pat env) args
      PatternApply ns@(h :| _) groups -> do
        report h "a comma separates the arguments of a named pattern, not of a variant"
        PatternPath ns <$> mapM (pat env) (concat groups)
      PatternAlts ns alts -> PatternAlts ns <$> traverse alt alts
      p -> pat env p

-- | The head of a pattern that may name a pattern or a path.
headNames :: Pattern -> [Name]
headNames = \case
  PatternPath (h :| _) _ -> [h]
  PatternApply (h :| _) _ -> [h]
  PatternElement (h :| _) _ _ -> [h]
  PatternListUpdate _ _ p -> headNames p
  PatternAlts (h :| _) _ -> [h]
  _ -> []

-- | A use of a pattern, with its groups of arguments: the body, each
-- parameter replaced by its group, and the uses in it expanded.
useOf :: Env -> Name -> (PatternDef, Bool) -> [[Pattern]] -> M Pattern
useOf env h (d, isCyclic) groups = do
  groups' <- mapM (mapM (pat env)) groups
  let
    asWritten = PatternPath (h :| []) (concat groups')
    params = patternDefParams d
  case () of
    _
      | isCyclic -> asWritten <$ report h (cannotExpand "pattern" h)
      | length groups' /= length params -> do
          report h (arity (length params) (length groups'))
          pure asWritten
      | otherwise -> do
          body <- copyBody h d
          let (expanded, errors) = substitute (M.fromList (zip (map nameText params) groups')) body
          mapM_ (\(n, message) -> report n message) errors
          withHead (atUse h) <$> pat env expanded
  where
    arity want got =
      "pattern "
        <> nameText h
        <> " takes "
        <> count want
        <> ", but "
        <> (if got == 0 then "none is" else count got <> (if got == 1 then " is" else " are"))
        <> " given"
        <> (if want > 1 then "; separate them with commas" else "")
    count k =
      T.pack (show k) <> if k == 1 then " argument" else " arguments"

-- | The head of an expansion stands where the pattern's name is: a
-- message that names the transition by its line names the use's.
atUse :: Name -> NonEmpty Name -> NonEmpty Name
atUse h (Name _ t :| rest) = Name (namePos h) t :| rest

withHead :: (NonEmpty Name -> NonEmpty Name) -> Pattern -> Pattern
withHead f = \case
  PatternPath ns args -> PatternPath (f ns) args
  PatternApply ns groups -> PatternApply (f ns) groups
  PatternElement ns k args -> PatternElement (f ns) k args
  PatternListUpdate op pos p -> PatternListUpdate op pos (withHead f p)
  PatternAlts ns alts -> PatternAlts (f ns) alts
  p -> p

-- | The body of a pattern, its positions tagged with the use at this
-- name: a new use, or, for a use inside a body, the use it was copied
-- for.
copyBody :: Name -> PatternDef -> M Pattern
copyBody h d = do
  i <- useTag h
  let file = tag i ("pattern " <> nameText (patternDefName d))
  pure (mapPositions (\p -> p {sourceName = file}) (patternDefBody d))

-- | The number of the use at this name: a new use, or, for a use inside a
-- body, the use it was copied for.
useTag :: Name -> M Int
useTag h = case parseTag (sourceName (namePos h)) of
  Just (i, _) -> pure i
  Nothing -> do
    i <- gets stNext
    modify' (\s -> s {stNext = i + 1, stUses = M.insert i (namePos h) (stUses s)})
    pure i

-- | The body with each parameter replaced by its group of arguments: as an
-- argument, the group is spliced in; as the key of an element path, it is
-- one name. A group that isn't one name there is reported at the key.
substitute :: Map Text [Pattern] -> Pattern -> (Pattern, [(Name, Text)])
substitute groups = go
  where
    go = \case
      PatternPath ns args -> PatternPath ns `first` spliced args
      PatternApply ns gs ->
        let results = map spliced (NE.toList gs)
        in  (PatternApply ns (NE.fromList (map fst results)), concatMap snd results)
      PatternElement ns key args ->
        let
          (key', e1) = keyed' key
          (args', e2) = spliced args
        in
          (PatternElement ns key' args', e1 <> e2)
      PatternAlts ns alts ->
        let results = map go (NE.toList alts)
        in  (PatternAlts ns (NE.fromList (map fst results)), concatMap snd results)
      PatternNaming kind p n -> (\q -> PatternNaming kind q n) `first` go p
      PatternPrimed pos p -> PatternPrimed pos `first` go p
      PatternListUpdate op pos p -> PatternListUpdate op pos `first` go p
      p -> (p, [])
    first f (a, e) = (f a, e)
    spliced args =
      let results =
            [ case a of
                PatternName n | Just g <- M.lookup (nameText n) groups -> (g, [])
                _ -> first pure (go a)
            | a <- args
            ]
      in  (concatMap fst results, concatMap snd results)
    keyed' = \case
      KeyOne x -> first KeyOne (keyName' x)
      KeyEach pos b (Just xs) -> first (KeyEach pos b . Just) (keyName' xs)
      k -> (k, [])
    keyName' x = case M.lookup (nameText x) groups of
      Nothing -> (x, [])
      Just [PatternName y] -> (y, [])
      Just _ ->
        ( x
        ,
          [
            ( x
            , "parameter "
                <> nameText x
                <> " is the key of an element path, so its argument is one name"
            )
          ]
        )

-- | Every position in a pattern, changed.
mapPositions :: (SourcePos -> SourcePos) -> Pattern -> Pattern
mapPositions f = go
  where
    go = \case
      PatternPath ns args -> PatternPath (fmap nm ns) (map go args)
      PatternApply ns gs -> PatternApply (fmap nm ns) (fmap (map go) gs)
      PatternElement ns key args -> PatternElement (fmap nm ns) (k key) (map go args)
      PatternListUpdate op pos p -> PatternListUpdate op (f pos) (go p)
      PatternList t key -> PatternList (term t) (nm <$> key)
      PatternEmptyList pos -> PatternEmptyList (f pos)
      PatternName n -> PatternName (nm n)
      PatternNaming kind p n -> PatternNaming kind (go p) (nm n)
      PatternBound n -> PatternBound (nm n)
      PatternAlts ns alts -> PatternAlts (fmap nm ns) (fmap go alts)
      PatternPrimed pos p -> PatternPrimed (f pos) (go p)
      PatternExpr e -> PatternExpr (expr e)
    nm (Name pos t) = Name (f pos) t
    k = \case
      KeyOne x -> KeyOne (nm x)
      KeyEach pos b xs -> KeyEach (f pos) (nm <$> b) (nm <$> xs)
    term = \case
      TermName n -> TermName (nm n)
      TermList t key -> TermList (term t) (nm <$> key)
    expr = \case
      ExprName n -> ExprName (nm n)
      ExprLit pos l -> ExprLit (f pos) l
      ExprConst c -> ExprConst (nm c)
      ExprBin op pos a b -> ExprBin op (f pos) (expr a) (expr b)

afterDot :: Text -> Name -> Text
afterDot kind h =
  kind
    <> " "
    <> nameText h
    <> " is a whole "
    <> kind
    <> ": nothing follows it after a dot"

keyed :: Name -> Text
keyed h = "pattern " <> nameText h <> " is a whole pattern, so it takes no element key"

cannotExpand :: Text -> Name -> Text
cannotExpand kind h = kind <> " " <> nameText h <> " uses itself, so it can't be expanded"
