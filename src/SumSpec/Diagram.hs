{-# LANGUAGE OverloadedStrings #-}

-- | State diagrams projected from a checked SumSpec file.
module SumSpec.Diagram
  ( Workflow (..)
  , Edge (..)
  , State (..)
  , Diagram (..)
  , DiagramEvent (..)
  , DiagramBranch (..)
  , buildDiagram
  , workflows
  , readable
  ) where

import Control.Applicative ((<|>))
import Data.Char (isLower, isUpper, toLower, toUpper)
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.Foldable (toList)
import Data.List (find, inits, isPrefixOf)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, mapMaybe, maybeToList)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Check (TransitionView (..), initialPattern, transitionViews)
import SumSpec.Expand (Expansion (..), Origin (..), expandSpecWith, patternOrigin)
import SumSpec.Model
import SumSpec.Pretty (renderGuard, renderKey, renderLiteral, renderPattern)
import SumSpec.Syntax
import Text.Megaparsec (sourcePosPretty)

data Workflow = Workflow
  { workflowScope :: Text
  , workflowTitle :: Text
  , workflowStates :: [Text]
  , workflowInitial :: Maybe Text
  , workflowEdges :: [Edge]
  , workflowIssues :: [Text]
  }
  deriving (Eq, Show)

data State = VariantState Text | AnyState | Absent | AnyOrAbsent
  deriving (Eq, Ord, Show)

data Edge = Edge
  { edgeFrom :: State
  , edgeTo :: State
  , edgeEvent :: Text
  , edgeCondition :: Maybe Text
  , edgeSource :: Text
  , edgeTarget :: Text
  , edgeLocation :: Text
  }
  deriving (Eq, Ord, Show)

data Diagram = Diagram
  { diagramLimitations :: [Text]
  , diagramWorkflows :: [Workflow]
  , diagramEvents :: [DiagramEvent]
  }

data DiagramEvent = DiagramEvent
  { diagramEventName :: Text
  , diagramEventBranches :: [DiagramBranch]
  }

data DiagramBranch = DiagramBranch
  { diagramBranchSource :: Text
  , diagramBranchTarget :: Text
  , diagramBranchCondition :: Maybe Text
  , diagramBranchLocation :: Text
  , diagramBranchScopes :: [(Text, Bool)]
  -- ^ A known state transition is True. An unspecified effect is False.
  }

data Segment = Part Text | VariantOf Text | Element
  deriving (Eq, Ord)

type Path = [Segment]

showPath :: Path -> Text
showPath =
  T.drop 1
    . foldMap (\case Part n -> "/" <> n; VariantOf n -> "." <> n; Element -> "[*]")

data Node = Node
  { nodePath :: Path
  , nodeName :: Maybe Text
  , nodeBody :: Here
  , nodeChildren :: [Node]
  , nodeRecursive :: Bool
  }

-- The inventory provides a single canonical path for each occurrence of a
-- sum. A local transition can instantiate at several occurrences of its head.
inventory :: Model -> Name -> Node
inventory env = named S.empty []
  where
    named seen parent n =
      let
        path = parent <> [Part (nameText n)]
        body = typeBodyOf env n
      in
        if nameText n `S.member` seen
          then Node path (Just (nameText n)) body [] True
          else node (S.insert (nameText n) seen) path (Just (nameText n)) body
    node seen path name body = Node path name body children False
      where
        children = case body of
          Just (TypeProduct fs) -> [named seen path n | Factor (TermName n) _ <- fs]
          Just (TypeTerm (TermName n)) -> [named seen path n]
          Just (TypeTerm (TermList (TermName n) _)) -> [named seen (path <> [Element]) n]
          Just (TypeTerm (TermList _ _)) -> []
          Just (TypeSum vs) ->
            [ node seen (path <> [VariantOf (nameText (variantName v))]) Nothing (variantPayload v)
            | v <- vs
            ]
          Nothing -> []

descendants :: Node -> [Node]
descendants node = node : concatMap descendants (nodeChildren node)

data Write = Opaque | EmptyList | Inserted | Deleted (Maybe Text)
  deriving (Eq)

data Facts = Facts
  { factVariants :: [(Path, Text)]
  , factKeys :: [(Path, Text)]
  , factWrites :: [(Path, Write)]
  }

instance Semigroup Facts where
  Facts v k w <> Facts v' k' w' = Facts (v <> v') (k <> k') (w <> w')

instance Monoid Facts where
  mempty = Facts [] [] []

patternType :: Model -> Map Text Text -> Pattern -> Maybe Text
patternType env bindings = \case
  PatternPath (h :| _) _ ->
    if isType env (nameText h) then Just (nameText h) else constant h
  PatternElement (h :| _) _ _ -> Just (nameText h)
  PatternListUpdate _ _ p -> patternType env bindings p
  PatternNamed p _ -> patternType env bindings p
  PatternPrimed _ p -> patternType env bindings p
  PatternName n -> M.lookup (nameText n) bindings
  PatternExpr (ExprConst n) -> constant n
  PatternExpr (ExprName n) -> M.lookup (nameText n) bindings
  _ -> Nothing
  where
    constant n = nameText . constType <$> M.lookup (nameText n) (modelConsts env)

facts :: Model -> Map Text Text -> Node -> Pattern -> Facts
facts env bindings = readPattern
  where
    readPattern node = \case
      PatternPath (h :| vs) args
        | Just c <- M.lookup (nameText h) (modelConsts env) -> constant node c
        | otherwise -> select node vs args
      PatternElement _ key args -> element node key args
      PatternListUpdate op _ (PatternElement _ key args) ->
        let
          at = nodePath node <> [Element]
          selected = element node key (if op == InsertElement then args else [])
          filterText = if null args then Nothing else Just (T.intercalate " * " (map renderPattern args))
        in
          selected
            <> write at (case op of InsertElement -> Inserted; DeleteElement -> Deleted filterText)
      PatternNamed p _ -> readPattern node p
      PatternPrimed _ _ -> write (nodePath node) Opaque
      PatternEmptyList _ -> write (nodePath node) EmptyList
      PatternExpr (ExprConst n)
        | Just c <- M.lookup (nameText n) (modelConsts env) -> constant node c
      PatternExpr _ -> write (nodePath node) Opaque
      PatternName _ -> write (nodePath node) Opaque
      _ -> mempty

    select node [] args = arguments node args
    select node (v : vs) args =
      let
        at = nodePath node
        childPath = at <> [VariantOf (nameText v)]
      in
        Facts [(at, nameText v)] [] []
          <> foldMap
            (\child -> select child vs args)
            (find ((== childPath) . nodePath) (nodeChildren node))

    constant node c = case constValue c of
      ConstVariant v -> select node [v] []
      ConstLiteral {} -> write (nodePath node) Opaque

    arguments node args = case nodeBody node of
      Just (TypeTerm (TermList _ _)) | [PatternEmptyList _] <- args -> write (nodePath node) EmptyList
      Just (TypeTerm (TermList _ _)) | not (null args) -> write (nodePath node) Opaque
      _ -> foldMap (argument node) args

    argument node arg = case patternType env bindings arg of
      Just typ -> foldMap (`readPattern` arg) (find ((== Just typ) . nodeName) (nodeChildren node))
      Nothing -> case nodeChildren node of
        [child] | isJust (nodeName child) -> readPattern child arg
        _ -> mempty

    element node key args =
      let at = nodePath node <> [Element]
      in  Facts [] [(at, keyIdentity key)] []
            <> case nodeChildren node of
              [item]
                | [arg] <- args
                , patternType env bindings arg == nodeName item ->
                    readPattern item arg
                | otherwise -> arguments item args
              _ -> mempty

    keyIdentity (KeyOne n) = nameText n
    keyIdentity key = maybe (renderKey key) nameText (keyBinder key)
    write path effect = Facts [] [] [(path, effect)]

requirements :: Path -> [(Path, Text)]
requirements path = [(p, v) | (p, VariantOf v) <- zip (inits path) path]

writtenDefault :: Model -> Node -> [Text]
writtenDefault env node = case nodeName node >>= typeDefault env of
  Just (Default _ (DefaultName (n :| ns)))
    | Just c <- M.lookup (nameText n) (modelConsts env)
    , ConstVariant v <- constValue c ->
        [nameText v]
    | otherwise -> map nameText (n : ns)
  _ -> []

-- Defaults specify variants for freshly constructed state only. Stop at list
-- elements, whose existence is never implied by a default on the list.
defaultAt :: Model -> Map Path Node -> Facts -> Path -> Maybe Text
defaultAt env nodes target path = case choices path of
  v : _ -> Just v
  [] -> Nothing
  where
    choices p
      | Just v <- lookup p (factVariants target) = [v]
      | not (null defaults) = defaults
      | Just (TypeSum [v]) <- M.lookup p nodes >>= nodeBody = [nameText (variantName v)]
      | otherwise = []
      where
        defaults = case inherited p of
          [] -> own p
          values -> values
    own p = maybe [] (writtenDefault env) (M.lookup p nodes)
    inherited p = case reverse p of
      VariantOf v : rest | outer : inner <- choices (reverse rest), outer == v -> inner
      Part n : rest
        | let parent = reverse rest
        , Just (TypeTerm (TermName name)) <- M.lookup parent nodes >>= nodeBody
        , nameText name == n ->
            case inherited parent of
              [] -> own parent
              values -> values
      _ -> []

workflows :: [Base] -> Spec -> ([Text], [Workflow])
workflows bases raw = (diagramLimitations report, filter changed (diagramWorkflows report))
  where
    report = buildDiagram bases raw
    changed flow =
      not (null (workflowEdges flow))
        || any (`notElem` diagramLimitations report) (workflowIssues flow)

buildDiagram :: [Base] -> Spec -> Diagram
buildDiagram bases raw = case modelRoot env of
  Nothing -> Diagram ["The spec has no initial state."] [] []
  Just rootName ->
    let
      root = inventory env rootName
      allNodes = descendants root
      nodes = M.fromList [(nodePath n, n) | n <- allNodes]
      normalized = zip [0 :: Int ..] (transitionViews env spec)
      placements = [(i, v, occurrences allNodes v) | (i, v) <- normalized]
      initial =
        foldMap
          (facts env M.empty root . initialPattern env)
          [p | DefInit _ p <- specDefinitions spec]
      positioned =
        [ ( i
          , v
          , nodePath n
          , facts env (transitionBindings v) n (transitionSource v)
          , facts env (transitionBindings v) n (transitionTarget v)
          )
        | (i, v, ns) <- placements
        , n <- ns
        ]
      missing =
        [ identify v <> " — transition could not be placed in the application state."
        | (_, v, []) <- placements
        ]
      recursive =
        [ "Recursive state below " <> showPath (nodePath n) <> " is outside this report."
        | n <- allNodes
        , nodeRecursive n
        ]
      layered =
        [ "Imported workflows and their combined effects are outside this report."
        | not (M.null (modelImports env))
        ]
      limitations = nubOrd (layered <> recursive <> missing)
      projected = mapMaybe (workflow nodes initial positioned layered) allNodes
      scopesByBranch =
        M.fromListWith
          (flip (<>))
          [ (i, [(workflowScope flow, concrete)])
          | (flow, effects) <- projected
          , (i, concrete) <- effects
          ]
      eventKey = nameText . transitionEvent
      branchesByEvent =
        M.fromListWith
          (flip (<>))
          [ (eventKey v, [branch (M.findWithDefault [] i scopesByBranch) v])
          | (i, v) <- normalized
          ]
      events =
        [ DiagramEvent (readable (nameLocal key)) (M.findWithDefault [] key branchesByEvent)
        | (_, v) <- nubOrdOn (eventKey . snd) normalized
        , let key = eventKey v
        ]
    in
      Diagram limitations (map fst projected) events
  where
    expansion = expandSpecWith (basePatterns bases) (resolveAliases bases raw)
    spec = expansionSpec expansion
    env = modelWith bases spec

    occurrences allNodes v =
      [ n
      | typ <-
          maybeToList
            ( patternType env (transitionBindings v) (transitionTarget v)
                <|> patternType env (transitionBindings v) (transitionSource v)
            )
      , n <- allNodes
      , Element `notElem` nodePath n
      , nodeName n == Just typ
      ]

    location v =
      T.pack . sourcePosPretty $
        maybe (transitionSite v) originUse (patternOrigin expansion (transitionSite v))
    identify v = location v <> " — " <> readable (nameLocal (nameText (transitionEvent v)))

    branch scopes v =
      DiagramBranch
        (renderPattern (transitionSource v))
        (renderPattern (transitionTarget v))
        (describeCondition v)
        (location v)
        (nubOrd scopes)

    workflow nodes initial positioned layered n = do
      TypeSum vs <- nodeBody n
      let
        path = nodePath n
        (issues, edges, effects) = foldMap (collect path) positioned
        collect p (i, v, at, before, after) =
          let (problems, arrows) = project nodes p (v, at, before, after)
          in  ( problems
              , arrows
              , [(i, True) | not (null arrows)] <> [(i, False) | not (null problems)]
              )
        start
          | Element `elem` path = Nothing
          | any (\(p, w) -> w == Opaque && p `isPrefixOf` path) (factWrites initial) = Nothing
          | all (\(p, v) -> defaultAt env nodes initial p == Just v) (requirements path) =
              defaultAt env nodes initial path
          | otherwise = Nothing
      pure
        ( Workflow
            { workflowScope = showPath path
            , workflowTitle = title path
            , workflowStates = map (nameText . variantName) vs
            , workflowInitial = start
            , workflowEdges = nubOrd edges
            , workflowIssues = nubOrd (layered <> issues)
            }
        , effects
        )

    title path = case reverse path of
      Part label : _
        | item : _ <- reverse [i | (Element, Part i) <- zip path (drop 1 path)] ->
            readable label
              <> if label == item then " (per item)" else " of one " <> T.toLower (readable item)
        | otherwise -> readable label
      _ -> readable (showPath path)

    project nodes path (v, at, before, after)
      | not (at `isPrefixOf` path) = mempty
      | sourceExcluded && targetExcluded = mempty
      | targetExcluded = edge (maybe AnyState VariantState sourceChoice) Absent Nothing
      | Just (Deleted filterText) <- listChange =
          edge (maybe AnyState VariantState sourceChoice) Absent filterText
      | any opaque writes =
          issue "the target replaces a value without specifying its resulting state"
      | fresh && not elementEstablished =
          issue "the new state does not specify whether the list contains this item"
      | any (\(p, value) -> newlyConstructed p && targetAt p /= Just value) ancestors =
          issue "the new state does not select this workflow's enclosing variant"
      | fresh = case defaultAt env nodes after path of
          Just t -> edge entry (VariantState t) Nothing
          Nothing -> issue "the new state has no concrete variant or default at this path"
      | Just t <- lookup path (factVariants after)
      , sourceChoice /= Just t =
          edge (maybe AnyState VariantState sourceChoice) (VariantState t) Nothing
      | otherwise = mempty
      where
        ancestors = requirements path
        sourceChoice = sourceAt path
        sourceAt p
          | all (matchesKey p) (factKeys after) = lookup p (factVariants before)
          | otherwise = Nothing
        matchesKey p (keyPath, key) =
          not (keyPath `isPrefixOf` p)
            || maybe True (== key) (lookup keyPath (factKeys before))
        sourceExcluded =
          any (\(p, v') -> maybe False (/= v') (sourceAt p)) ancestors
            || any emptyList (factWrites before)
        targetExcluded =
          any (\(p, value) -> maybe False (/= value) (targetAt p)) ancestors
            || any emptyList (factWrites after)
        targetAt p = lookup p (factVariants after) <|> constructedDefault p
        constructedDefault p
          | newlyConstructed p
          , elementsAt p
          , not (any (\(w, effect) -> effect == Opaque && w `isPrefixOf` p) writes) =
              defaultAt env nodes after p
          | otherwise = Nothing
        emptyList (p, EmptyList) = (p <> [Element]) `isPrefixOf` path
        emptyList _ = False
        writes = [(p, effect) | (p, effect) <- factWrites after, p `isPrefixOf` path]
        opaque (_, effect) = effect == Opaque
        listChange = snd <$> find (isListChange . snd) writes
        isListChange Inserted = True
        isListChange (Deleted _) = True
        isListChange _ = False
        freshAncestors =
          [ p <> [VariantOf value]
          | (p, value) <- ancestors
          , lookup p (factVariants after) == Just value
          , sourceAt p /= Just value
          ]
        freshRoots = freshAncestors <> [p | (p, Inserted) <- writes]
        newlyConstructed p = any (`isPrefixOf` p) freshRoots
        fresh = not (null freshRoots)
        elementEstablished = elementsAt path
        elementsAt p = all knownElement [prefix | prefix <- inits p, lastIsElement prefix]
        knownElement p =
          not (newlyConstructed p) || lookup p (factWrites after) == Just Inserted
        lastIsElement p = case reverse p of Element : _ -> True; _ -> False
        entry
          | sourceExcluded || listChange == Just Inserted = Absent
          | Just s <- sourceChoice = VariantState s
          | otherwise = AnyOrAbsent

        issue why = ([identify v <> " — " <> why <> "."], [])
        edge from to formula =
          ( []
          ,
            [ Edge from to event condition (renderPattern (transitionSource v)) target (location v)
            ]
          )
          where
            event = readable (nameLocal (nameText (transitionEvent v)))
            target = renderPattern (transitionTarget v)
            conditions =
              maybeToList (describeCondition v)
                <> context
                <> map ("Item matches " <>) (maybeToList formula)
            condition = if null conditions then Nothing else Just (T.intercalate "; " conditions)
            context =
              [ stateName p <> " is " <> readable state
              | (p, state) <- factVariants before
              , (p /= path || sourceChoice /= Just state)
              , (p, state) `notElem` ancestors
              ]
                <> [ "See source pattern for additional conditions"
                   | any
                       ( \(p, k) -> not (p `isPrefixOf` path) || maybe False (/= k) (lookup p (factKeys after))
                       )
                       (factKeys before)
                       || not (null (factWrites before))
                   ]
            stateName p = case reverse p of
              Part name : _ -> readable (nameLocal name)
              _ -> showPath p

describeCondition :: TransitionView -> Maybe Text
describeCondition v
  | transitionFallback v = fallback <$> transitionCondition v
  | otherwise = describe <$> transitionCondition v
  where
    fallback (GuardNot (GuardOr conditions)) =
      "Otherwise (none of: "
        <> T.intercalate "; " (map describe (toList conditions))
        <> ")"
    fallback (GuardNot condition) = "Otherwise (unless " <> describe condition <> ")"
    fallback condition = "Otherwise (" <> renderGuard condition <> ")"

    describe (GuardCompare OpNe (OperandName n) (OperandLiteral _ (LitText ""))) = readable (nameText n) <> " is not empty"
    describe (GuardCompare OpEq (OperandName n) (OperandLiteral _ (LitText ""))) = readable (nameText n) <> " is empty"
    describe (GuardCompare op (OperandName n) (OperandLiteral _ lit)) =
      T.unwords [readable (nameText n), comparison op, renderLiteral lit]
    describe condition = renderGuard condition

    comparison = \case
      OpEq -> "equals"
      OpNe -> "does not equal"
      OpLt -> "is less than"
      OpLe -> "is at most"
      OpGt -> "is greater than"
      OpGe -> "is at least"

readable :: Text -> Text
readable value = case T.unpack value of
  [] -> ""
  first : rest -> T.pack (toUpper first : split first rest)
  where
    split _ [] = []
    split previous (c : cs)
      | c == '_' || c == '-' = ' ' : split c cs
      | isUpper c && isLower previous, nextIsUpper cs = ' ' : c : split c cs
      | isUpper c && (isLower previous || startsWord cs) = ' ' : toLower c : split c cs
      | otherwise = c : split c cs
    startsWord (c : _) = isLower c
    startsWord [] = False
    nextIsUpper (c : _) = isUpper c
    nextIsUpper [] = False
