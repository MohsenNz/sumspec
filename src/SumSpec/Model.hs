{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | A resolved model of a spec: every name it defines, what each one is,
-- and how a path such as @Page.Plan.Draft@ resolves.
--
-- The checker reads the spec through it: facts about the spec live
-- here, judgements and their messages in "SumSpec.Check". The rule for a
-- name after a dot is 'step', the one place it is written: the checker
-- follows it, reporting a 'StepError' in its own words. The rest of the model is lenient. It is built from any spec,
-- one that doesn't type-check or that holds only the definitions that
-- parsed; 'resolvePath' tries more when 'step' finds nothing, and keeps a
-- name that doesn't resolve as 'RefUnknown'. When a name is defined
-- twice (an error the checker reports), the first definition wins. The
-- language server and code generators read the spec through it.
module SumSpec.Model
  ( Model (..)
  , TypeInfo (..)
  , TypeShape (..)
  , VariantInfo (..)
  , EventInfo (..)
  , Base (..)
  , BaseInfo (..)
  , Ref (..)
  , StepError (..)
  , Here
  , model
  , modelWith
  , basePatterns
  , expandDependencies
  , resolveAliases
  , qualifySpec
  , typeShape
  , typeBodyOf
  , typeDefault
  , isType
  , underlying
  , projectionSource
  , projectionStepType
  , step
  , steps
  , variantsAt
  , variantEntry
  , resolvePath
  , resolveFrom
  , variantOwnerPath
  , variantPath
  , renderModel
  ) where

import Data.Foldable (toList)
import Data.List (find)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Expand
  ( Expansion (..)
  , expandSpec
  , expandWithGuards
  , guardDefs
  , pathDefs
  , patternDefs
  )
import SumSpec.Pretty
  ( renderDefaultValue
  , renderDefinition
  , renderEventHead
  , renderTypePath
  )
import SumSpec.Syntax

data Model = Model
  { modelAtomics :: Map Text Atomic
  -- ^ The types declared in @__atomics@.
  , modelTypeDefs :: Map Text TypeDef
  -- ^ The types defined with @T = ...@.
  , modelTypes :: Map Text TypeInfo
  -- ^ Every type: the atomics, then the definitions. A name that is
  -- both is the atomic.
  , modelVariants :: Map Text [VariantInfo]
  -- ^ Every variant by its name, inline payloads included, in source
  -- order. A name may belong to several sums.
  , modelConsts :: Map Text ConstDef
  , modelPaths :: Map Text PathDef
  -- ^ The named shared paths (@__paths@) of this spec.
  , modelPatterns :: Map Text PatternDef
  -- ^ The named patterns (@__patterns@) of this spec; a base's aren't
  -- visible.
  , modelGuards :: Map Text GuardDef
  , modelEvents :: Map Text EventInfo
  -- ^ The events defined, whether listed in @__events@ or not.
  , modelAnnotations :: Map Text Name
  -- ^ The annotations declared in @__annotations@.
  , modelRoot :: Maybe Name
  -- ^ The head of the first @__init@, the type of every state.
  , modelModules :: Map Text BaseInfo
  -- ^ Direct module qualifiers. These dependencies own no state.
  , modelImports :: Map Text BaseInfo
  -- ^ The base specs this spec imports, by qualifier.
  , modelBaseVariants :: Map Text [VariantInfo]
  -- ^ The variants of the bases' types, by name. They are reached only
  -- through their qualified type, so they're kept apart from
  -- 'modelVariants'.
  , modelBaseEvents :: Map Text EventInfo
  -- ^ The bases' events, by qualified name (@core.toggleTodo@), with
  -- their patterns qualified.
  }

-- | A base spec as the loader read it: the qualifier it's imported with,
-- its file, and its own bases.
data Base = Base
  { baseName :: Text
  , baseFile :: FilePath
  , baseSource :: Text
  -- ^ The text the base was parsed from: its names' positions are in it.
  , baseSpec :: Spec
  , baseBases :: [Base]
  }

-- | What a spec knows of a base it imports.
data BaseInfo = BaseInfo
  { baseInfoFile :: FilePath
  , baseInfoRoot :: Maybe Name
  -- ^ The base's root, qualified (@core.Core@).
  }

data TypeInfo = TypeInfo
  { typeInfoName :: Name
  , typeInfoShape :: TypeShape
  , typeInfoAnnotations :: [Annotation]
  , typeInfoBody :: Maybe TypeExpr
  -- ^ 'Nothing' for an atomic.
  }

-- | What kind of type a type is.
data TypeShape
  = ShapeAtomic (Maybe Primitive)
  | ShapeSum [Variant]
  | ShapeProduct [Factor]
  | -- | @T = A@: another name for @A@.
    ShapeNewtype Name
  | -- | @T = [A]@ or @T = [A by K]@.
    ShapeList TypeTerm (Maybe Name)

data VariantInfo = VariantInfo
  { variantInfo :: Variant
  , variantOwner :: Name
  -- ^ The type whose definition holds the variant.
  , variantParents :: [Name]
  -- ^ The variants it is nested in, outermost first: @[Landed]@ for
  -- @Spot@ in @Flying = Landed (Spot | Field)@.
  }

data EventInfo = EventInfo
  { eventInfo :: Event
  , eventListed :: Bool
  -- ^ Whether @__events@ lists it.
  }

-- | What a name in a path refers to.
data Ref
  = RefType Name
  | RefVariant VariantInfo
  | RefConst ConstDef
  | RefPattern PatternDef
  | RefPath PathDef
  | RefUnknown

-- | The type a path is at: the body of a named type, or an inline
-- payload. 'Nothing' when it isn't known, or is an atomic.
type Here = Maybe TypeExpr

-- | The model of a spec without imports, or whose bases aren't loaded:
-- a qualified name is then unknown.
model :: Spec -> Model
model = modelWith []

-- | The model of a spec with its bases. Each base's types, constants and
-- events are in it under qualified names (@core.Todos@); a base's own
-- bases are there too (@core.lib.T@), so its types' bodies resolve, but no
-- name a spec can write reaches them.
modelWith :: [Base] -> Spec -> Model
modelWith bases spec =
  own
    { modelAtomics = M.union (modelAtomics own) (M.unions (map modelAtomics baseModels))
    , modelTypeDefs = M.union (modelTypeDefs own) (M.unions (map modelTypeDefs baseModels))
    , modelTypes = M.union (modelTypes own) (M.unions (map modelTypes baseModels))
    , modelConsts = M.union (modelConsts own) (M.unions (map modelConsts baseModels))
    , modelGuards = modelGuards own <> guards
    , modelPatterns = M.union (modelPatterns own) patterns
    , modelModules =
        M.fromList
          [(baseName b, BaseInfo (baseFile b) Nothing) | b <- bases, specModule (baseSpec b)]
    , modelImports =
        M.fromListWith
          (\_ old -> old)
          [ ( baseName b
            , BaseInfo (baseFile b) (modelRoot =<< M.lookup (baseName b) resolved)
            )
          | b <- bases
          , not (specModule (baseSpec b))
          ]
    , modelBaseVariants = M.unionsWith (<>) (map modelVariants baseModels)
    , modelBaseEvents = M.unions (map modelEvents baseModels)
    }
  where
    own = ownModel (expansionSpec (expandWithGuards patterns guards spec))
    -- A base reads the patterns of its own bases, so each is expanded
    -- with every base's patterns.
    qualified = dependencies bases
    guards = M.unions (map (guardDefs . snd) qualified)
    patterns = M.unions (map (patternDefs . snd) qualified)
    resolved =
      M.fromList
        [ (q, ownModel (expansionSpec (expandWithGuards patterns guards b)))
        | (q, b) <- qualified
        ]
    baseModels = M.elems resolved

-- Prefer direct qualifiers. A cached file has one baseFile even when
-- reached through different relative paths. Its first route supplies the
-- shared name used in every dependency's signatures and definitions.
routes :: [Base] -> Map FilePath Text
routes = visit M.empty . map (\b -> (baseName b, b))
  where
    visit seen [] = seen
    visit seen ((q, b) : rest)
      | M.member (baseFile b) seen = visit seen rest
      | otherwise =
          visit
            (M.insert (baseFile b) q seen)
            (rest <> [(q <> "." <> baseName child, child) | child <- baseBases b])

-- One entry for each direct alias, plus private dependencies reachable
-- only through other files. Dotted internal qualifiers cannot be written.
dependencies :: [Base] -> [(Text, Spec)]
dependencies bases = walk S.empty [(baseName b, b) | b <- bases]
  where
    names = routes bases
    walk _ [] = []
    walk seen ((q, b) : rest)
      | S.member q seen = walk seen rest
      | otherwise =
          let
            children = baseBases b
            prefix child = names M.! baseFile child
            qualify n = case nameQualifier n >>= (\k -> find ((== k) . baseName) children) of
              Just child -> n {nameText = prefix child <> "." <> nameLocal (nameText n)}
              Nothing -> n {nameText = q <> "." <> nameText n}
            qualified = qualifyWith qualify (baseSpec b)
          in
            (q, qualified) : walk (S.insert q seen) ([(prefix c, c) | c <- children] <> rest)

-- Normalize multiple direct aliases in the checker only. Editor indices
-- still see the exact qualifier written at each use.
resolveAliases :: [Base] -> Spec -> Spec
resolveAliases bases spec
  | M.null aliases = spec
  | otherwise = mapReferences rename spec
  where
    names = routes bases
    aliases =
      M.fromList
        [ (baseName b, q)
        | b <- bases
        , specModule (baseSpec b)
        , let q = names M.! baseFile b
        , q /= baseName b
        ]
    rename n = case nameQualifier n >>= (\k -> M.lookup k aliases) of
      Nothing -> n
      Just q -> n {nameText = q <> "." <> nameLocal (nameText n)}

basePatterns :: [Base] -> Map Text PatternDef
basePatterns = M.unions . map (patternDefs . snd) . dependencies

-- Use the same qualified declarations for checking and diagrams.
expandDependencies :: [Base] -> Spec -> Expansion
expandDependencies bases raw =
  let specs = map snd (dependencies bases)
  in  expandWithGuards
        (M.unions (map patternDefs specs))
        (M.unions (map guardDefs specs))
        (resolveAliases bases raw)

ownModel :: Spec -> Model
ownModel spec =
  Model
    { modelAtomics = atomics
    , modelTypeDefs = typeDefs
    , modelTypes =
        M.union
          (M.map atomicInfo atomics)
          (M.map defInfo typeDefs)
    , modelVariants =
        M.fromListWith
          (flip (<>))
          [ (nameText (variantName (variantInfo v)), [v])
          | DefType t <- defs
          , v <- nested (typeDefName t) [] (typeDefBody t)
          ]
    , modelConsts = firsts constName [c | DefConst c <- defs]
    , modelPatterns = patternDefs spec
    , modelGuards = guardDefs spec
    , modelPaths = pathDefs spec
    , modelEvents =
        firsts
          (eventName . eventInfo)
          [EventInfo e (nameText (eventName e) `S.member` listed) | DefEvent e <- defs]
    , modelAnnotations = firsts id (fromMaybe [] (specAnnotations spec))
    , modelRoot = listToMaybe [headName p | DefInit _ p <- expandedDefs]
    , modelModules = M.empty
    , modelImports = M.empty
    , modelBaseVariants = M.empty
    , modelBaseEvents = M.empty
    }
  where
    defs = allDefinitions spec
    -- The root is the head of @__init@ with its patterns expanded.
    expandedDefs = specDefinitions (expansionSpec (expandSpec spec))
    atomics = firsts atomicName (specAtomics spec)
    typeDefs = firsts typeDefName [t | DefType t <- defs]
    listed = S.fromList (map nameText (specEvents spec))
    atomicInfo a = TypeInfo (atomicName a) (ShapeAtomic (atomicBase a)) [] Nothing
    defInfo t =
      TypeInfo
        (typeDefName t)
        (typeShape (typeDefBody t))
        (typeDefAnnotations t)
        (Just (typeDefBody t))
    nested owner parents = \case
      TypeSum vs ->
        concat
          [ VariantInfo v owner parents
              : maybe [] (nested owner (parents <> [variantName v])) (variantPayload v)
          | v <- vs
          ]
      _ -> []
    headName = \case
      PatternPath (h :| _) _ -> h
      PatternElement (h :| _) _ _ -> h
      PatternListUpdate _ _ p -> headName p
      PatternAlts (h :| _) _ -> h
      PatternApply (h :| _) _ -> h
      PatternNamed p _ -> headName p
      PatternPrimed _ p -> headName p
      PatternList t _ -> termHead t
      PatternEmptyList pos -> Name pos "[]"
      PatternName n -> n
      PatternBound n -> n
      PatternExpr e -> exprHead e
    termHead = \case
      TermName n -> n
      TermList t _ -> termHead t
    exprHead = \case
      ExprName n -> n
      ExprConst n -> n
      ExprLit pos _ -> Name pos ""
      ExprBin _ _ a _ -> exprHead a

-- | A base spec as a spec importing it with this qualifier sees it: every
-- type, constant and event it declares, and every use of one, is written
-- with the qualifier (@Todos@ becomes @core.Todos@, @lib.T@ becomes
-- @core.lib.T@). Variants and value names stay as they are: a variant is
-- reached through its type. The base's own named patterns and paths are
-- expanded first. Its patterns are kept, qualified (@core.Ready@), for the
-- spec importing it to use; its paths are not: a path goes before @=>@, on
-- a type of the base, which the importing spec can't write.
qualifySpec :: Text -> Spec -> Spec
qualifySpec q = qualifyWith (\n -> n {nameText = q <> "." <> nameText n})

qualifyWith :: (Name -> Name) -> Spec -> Spec
qualifyWith qualify raw =
  (mapReferences qualify (expansionSpec (expandSpec raw)))
    { specUses = []
    , specImports = []
    , specPathDefs = Nothing
    }

mapReferences :: (Name -> Name) -> Spec -> Spec
mapReferences qn spec =
  spec
    { specAtomics = [a {atomicName = qn (atomicName a)} | a <- specAtomics spec]
    , specInputs = fmap (map qualifyType) <$> specInputs spec
    , specGuards = fmap (map qualifyGuard) <$> specGuards spec
    , specPatterns = fmap (map qualifyPattern) <$> specPatterns spec
    , specPathDefs =
        fmap (map (\d -> d {pathDefBody = fmap headed (pathDefBody d)}))
          <$> specPathDefs spec
    , specConsts = fmap (map qualifyConst) <$> specConsts spec
    , specEvents = map qn (specEvents spec)
    , specDefinitions = map definition (specDefinitions spec)
    }
  where
    qualifyStep (TypeStep t k vs) = TypeStep (qn t) (qualifyKey <$> k) vs
    qualifyKey = \case
      SiblingKey n -> SiblingKey (qn n)
      BaseStateKey segments -> BaseStateKey (fmap (\(n :| vs) -> qn n :| vs) segments)
    qualifyType (TypeDef n dflt notes body from) =
      TypeDef
        (qn n)
        (defaultValue <$> dflt)
        notes
        (typeExpr body)
        (fmap qualifyStep <$> from)
    qualifyConst (ConstDef n ty v) = ConstDef (qn n) (qn ty) v
    qualifyGuard (GuardDef n params body) = GuardDef (qn n) params (guard body)
    qualifyPattern (PatternDef n params body) = PatternDef (qn n) params (pat body)
    definition = \case
      DefType t -> DefType (qualifyType t)
      DefConst c -> DefConst (qualifyConst c)
      DefInit k p -> DefInit k (pat p)
      DefGuard d -> DefGuard (qualifyGuard d)
      DefPattern d -> DefPattern (qualifyPattern d)
      DefPath d -> DefPath d
      DefEvent (Event n input ts) -> DefEvent (Event (qn n) (pat <$> input) (fmap transition ts))
    -- A constant in a default is the base's, a variant its type's own.
    defaultValue = \case
      Default k (DefaultName (n :| []))
        | nameQualifier n /= Nothing
            || nameText n `elem` [nameText (constName c) | DefConst c <- allDefinitions spec] ->
            Default k (DefaultName (qn n :| []))
      d -> d
    typeExpr = \case
      TypeSum vs -> TypeSum [v {variantPayload = typeExpr <$> variantPayload v} | v <- vs]
      TypeProduct fs -> TypeProduct [f {factorTerm = term (factorTerm f)} | f <- fs]
      TypeTerm t -> TypeTerm (term t)
    term = \case
      TermName n -> TermName (qn n)
      TermList t key -> TermList (term t) (qn <$> key)
    transition (Transition paths branches) =
      Transition [Shared (headed ns) key | Shared ns key <- paths] (fmap branch branches)
    branch (Branch from g to notes d site) =
      Branch (fmap (fmap pat) from) (guard <$> g) (fmap pat to) notes (dispatch <$> d) site
    dispatch (Dispatch e args) = Dispatch (qn e) (map (fmap pat) args)
    headed (h :| rest) = qn h :| rest
    pat = \case
      PatternPath ns args -> PatternPath (headed ns) (map pat args)
      PatternElement ns k args -> PatternElement (headed ns) k (map pat args)
      PatternListUpdate op pos p -> PatternListUpdate op pos (pat p)
      PatternList t key -> PatternList (term t) (qn <$> key)
      PatternEmptyList pos -> PatternEmptyList pos
      PatternName n -> PatternName n
      PatternNaming kind p n -> PatternNaming kind (pat p) n
      PatternBound n -> PatternBound n
      PatternAlts ns alts -> PatternAlts (headed ns) (fmap alt alts)
      PatternApply ns groups -> PatternApply (headed ns) (fmap (map pat) groups)
      PatternPrimed pos p -> PatternPrimed pos (pat p)
      PatternExpr e -> PatternExpr (expr e)
    -- An alternative is written from the sum: its path is variants.
    alt = \case
      PatternPath ns args -> PatternPath ns (map pat args)
      PatternAlts ns alts -> PatternAlts ns (fmap alt alts)
      p -> pat p
    expr = \case
      ExprConst c -> ExprConst (qn c)
      ExprBin op pos a b -> ExprBin op pos (expr a) (expr b)
      e -> e
    guard = \case
      GuardCall n args -> GuardCall (qn n) (map operand args)
      GuardPattern p -> GuardPattern (pat p)
      GuardCompare op l r -> GuardCompare op (operand l) (operand r)
      GuardIn l ys -> GuardIn (operand l) ys
      GuardNot g -> GuardNot (guard g)
      GuardAnd gs -> GuardAnd (fmap guard gs)
      GuardOr gs -> GuardOr (fmap guard gs)
    operand = \case
      OperandVariant ns -> OperandVariant (headed ns)
      o -> o

-- | The first entry for each name.
firsts :: (a -> Name) -> [a] -> Map Text a
firsts key xs = M.fromListWith (\_ old -> old) [(nameText (key x), x) | x <- xs]

typeShape :: TypeExpr -> TypeShape
typeShape = \case
  TypeSum vs -> ShapeSum vs
  TypeProduct fs -> ShapeProduct fs
  TypeTerm (TermName n) -> ShapeNewtype n
  TypeTerm (TermList t key) -> ShapeList t key

-- | The body of the type with this name; 'Nothing' for an atomic or an
-- unknown name.
typeBodyOf :: Model -> Name -> Here
typeBodyOf m n = M.lookup (nameText n) (modelTypes m) >>= typeInfoBody

-- | A type's default (@T __default v@), if it has one.
typeDefault :: Model -> Text -> Maybe Default
typeDefault m t = typeDefDefault =<< M.lookup t (modelTypeDefs m)

-- | Whether a type of this name is declared or defined. A constant is not
-- a type.
isType :: Model -> Text -> Bool
isType m n = M.member n (modelTypes m)

-- | The type a projection's path ends at, named by the selected variant's
-- path if its payload is inline. Invalid selectors keep the step's type.
projectionSource :: Model -> NonEmpty TypeStep -> Text
projectionSource m path = case typeStepVariants lastStep of
  [] -> nameText n
  vs -> case steps m (typeBodyOf m n) vs of
    Right (Just (TypeTerm (TermName payload))) -> nameText payload
    Right (Just _) -> T.intercalate "." (map nameText (n : vs))
    _ -> nameText n
  where
    lastStep = NE.last path
    n = projectionStepType m lastStep

-- | The type a projection step reads before its variant selectors.
projectionStepType :: Model -> TypeStep -> Name
projectionStepType m = \case
  TypeStep n (Just _) _
    | Just TypeInfo {typeInfoShape = ShapeList (TermName e) _} <- underlying m (nameText n) ->
        e
  TypeStep n _ _ -> n

-- | The type a name stands for once newtypes (@T = A@) are followed: the
-- first type on the way that isn't a newtype. 'Nothing' for an unknown
-- name, or for newtypes that lead back to one already seen.
underlying :: Model -> Text -> Maybe TypeInfo
underlying m = go S.empty
  where
    go seen n
      | n `S.member` seen = Nothing
      | otherwise = case M.lookup n (modelTypes m) of
          Just TypeInfo {typeInfoShape = ShapeNewtype next} ->
            go (S.insert n seen) (nameText next)
          t -> t

-- | Why a name after a dot is not a variant where the path is.
data StepError
  = -- | The path is at a sum with no variant of that name.
    NotAVariant
  | -- | The path is at a newtype of this sum (@T = S@). It carries the
    -- sum's variants but has none of its own: they're written @T(S.V)@.
    NewtypeOfSum Name
  | -- | The path is at a type without variants: a product, a list, an
    -- atomic, a newtype of one of those, or a variant without a payload.
    NoVariants

-- | The language's rule for a name after a dot: a variant of the sum the
-- path is at, and nothing else. After it, the path is at the variant's
-- payload. The checker reports a 'StepError' in its own words; the
-- lenient 'resolveFrom' tries more on one.
step :: Model -> Here -> Name -> Either StepError (VariantInfo, Here)
step m here n = case here of
  Just (TypeSum vs) -> case find ((== nameText n) . nameText . variantName) vs of
    Just v -> Right (variantEntry m v, variantPayload v)
    Nothing -> Left NotAVariant
  Just (TypeTerm (TermName base))
    | Just (TypeSum _) <- typeDefBody <$> M.lookup (nameText base) (modelTypeDefs m) ->
        Left (NewtypeOfSum base)
  _ -> Left NoVariants

-- | 'step' along the names after a dot, from where the path is; the first
-- that is not a variant there stops it.
steps :: Model -> Here -> [Name] -> Either (Name, StepError) Here
steps _ here [] = Right here
steps m here (n : ns) = case step m here n of
  Right (_, here') -> steps m here' ns
  Left err -> Left (n, err)

-- | The variants a name after a dot may be, by 'step': those of the sum
-- the path is at. Empty when it isn't at a sum.
variantsAt :: Model -> Here -> [VariantInfo]
variantsAt m = \case
  Just (TypeSum vs) -> map (variantEntry m) vs
  _ -> []

-- | The model's entry for a variant of the spec: the same name at the
-- same place.
variantEntry :: Model -> Variant -> VariantInfo
variantEntry m v =
  fromMaybe (VariantInfo v (variantName v) []) $
    find
      ((== variantName v) . variantName . variantInfo)
      ( M.findWithDefault [] (nameText (variantName v)) (modelVariants m)
          <> M.findWithDefault [] (nameText (variantName v)) (modelBaseVariants m)
      )

-- | Resolves a path from left to right, leniently, so that a path the
-- checker rejects still finds what it most likely means. The head is a
-- type, else a constant, else the one variant with that name in the
-- spec; each later name is resolved by 'resolveFrom'. Gives what each
-- name refers to, and the type the whole path is at.
resolvePath :: Model -> NonEmpty Name -> ([(Name, Ref)], Here)
resolvePath m (h :| rest) = ((h, ref) : refs, here')
  where
    (ref, here) = case M.lookup (nameText h) (modelTypes m) of
      Just t -> (RefType (typeInfoName t), typeInfoBody t)
      Nothing -> case M.lookup (nameText h) (modelConsts m) of
        Just c -> (RefConst c, Nothing)
        Nothing
          | Just d <- M.lookup (nameText h) (modelPatterns m) -> (RefPattern d, Nothing)
          | Just d <- M.lookup (nameText h) (modelPaths m) -> (RefPath d, Nothing)
        Nothing -> case uniqueVariant m h of
          Just v -> (RefVariant v, variantPayload (variantInfo v))
          Nothing -> (RefUnknown, Nothing)
    (refs, here') = resolveFrom m here rest

-- | Resolves the names after a dot, leniently. Each one is what 'step'
-- finds; when that is nothing, a variant of the sum behind newtypes
-- (@T = S@, a few at most, as they may form a cycle); else a type of that
-- name; else the one variant with that name in the spec. After a
-- variant, the path is at its payload.
resolveFrom :: Model -> Here -> [Name] -> ([(Name, Ref)], Here)
resolveFrom _ here [] = ([], here)
resolveFrom m here (n : ns) = ((n, ref) : refs, here'')
  where
    (ref, here') = case step m here n of
      Right (v, payload) -> (RefVariant v, payload)
      Left _ -> case find ((== nameText n) . variantText) (behindNewtypes here) of
        Just v -> (RefVariant v, variantPayload (variantInfo v))
        Nothing -> case M.lookup (nameText n) (modelTypes m) of
          Just t -> (RefType (typeInfoName t), typeInfoBody t)
          Nothing -> case uniqueVariant m n of
            Just v -> (RefVariant v, variantPayload (variantInfo v))
            Nothing -> (RefUnknown, Nothing)
    (refs, here'') = resolveFrom m here' ns
    behindNewtypes = \case
      Just (TypeTerm (TermName t)) -> variantsAt m (underlying m (nameText t) >>= typeInfoBody)
      _ -> []

variantText :: VariantInfo -> Text
variantText = nameText . variantName . variantInfo

uniqueVariant :: Model -> Name -> Maybe VariantInfo
uniqueVariant m n = case M.lookup (nameText n) (modelVariants m) of
  Just [v] -> Just v
  _ -> Nothing

-- | The path of the sum a variant belongs to: @Flying.Landed@ for @Spot@
-- in @Flying = Landed (Spot | Field)@.
variantOwnerPath :: VariantInfo -> Text
variantOwnerPath v = T.intercalate "." (map nameText (variantOwner v : variantParents v))

-- | The path of a variant: @Flying.Landed.Spot@ for @Spot@ in
-- @Flying = Landed (Spot | Field)@.
variantPath :: VariantInfo -> Text
variantPath v = variantOwnerPath v <> "." <> variantText v

-- | The model as text, one entry per line: for tests, and to read.
renderModel :: Model -> Text
renderModel m =
  T.unlines $
    ["types"]
      <> [ "  " <> name <> " : " <> shape (typeInfoShape t) <> from name <> dflt name
         | (name, t) <- M.toList (modelTypes m)
         ]
      <> ["variants"]
      <> [ "  " <> name <> " : " <> variantOwnerPath v
         | (name, vs) <- M.toList (modelVariants m)
         , v <- vs
         ]
      <> ["constants"]
      <> [ "  " <> name <> " : " <> nameText (constType c)
         | (name, c) <- M.toList (modelConsts m)
         ]
      <> ( if M.null (modelPatterns m)
             then []
             else
               ["patterns"]
                 <> [ "  "
                        <> name
                        <> params (patternDefParams d)
                        <> " : "
                        <> bodyHead (patternDefBody d)
                    | (name, d) <- M.toList (modelPatterns m)
                    ]
         )
      <> ( if M.null (modelPaths m)
             then []
             else
               ["paths"]
                 <> [ "  " <> name <> " : " <> T.intercalate " / " (map segment (toList (pathDefBody d)))
                    | (name, d) <- M.toList (modelPaths m)
                    ]
         )
      <> ( if M.null (modelGuards m)
             then []
             else
               "guards" : ["  " <> renderDefinition (DefGuard g) | g <- M.elems (modelGuards m)]
         )
      <> ["events"]
      <> [ "  "
             <> signature
             <> separator inputs signature
             <> count (sum (map (length . transitionBranches) (toList transitions)))
             <> (if listed then "" else ", not listed")
         | EventInfo (Event n inputs transitions) listed <- M.elems (modelEvents m)
         , let signature = eventHead n inputs
         ]
      <> ["annotations"]
      <> ["  @" <> name | name <- M.keys (modelAnnotations m)]
      <> ["root " <> maybe "none" nameText (modelRoot m)]
      <> ( if M.null (modelModules m)
             then []
             else
               "uses"
                 : ["  " <> q <> " : " <> T.pack (baseInfoFile b) | (q, b) <- M.toList (modelModules m)]
         )
      <> ( if M.null (modelImports m)
             then []
             else
               ["imports"]
                 <> [ "  "
                        <> name
                        <> " : "
                        <> T.pack (baseInfoFile b)
                        <> ", root "
                        <> maybe "none" nameText (baseInfoRoot b)
                    | (name, b) <- M.toList (modelImports m)
                    ]
                 <> ["base variants"]
                 <> [ "  " <> name <> " : " <> variantOwnerPath v
                    | (name, vs) <- M.toList (modelBaseVariants m)
                    , v <- vs
                    ]
                 <> ["base events"]
                 <> [ "  " <> eventHead n inputs
                    | EventInfo (Event n inputs _) _ <- M.elems (modelBaseEvents m)
                    ]
         )
  where
    separator [] _ = " : "
    separator _ signature
      | T.any (== '\n') signature = "\n    :: "
      | otherwise = " :: "
    eventHead n inputs = T.replace "\n" "\n  " (renderEventHead n inputs)
    shape = \case
      ShapeAtomic base -> "atomic" <> maybe "" ((" " <>) . primitiveWord) base
      ShapeSum vs -> "sum of " <> T.intercalate ", " (map (nameText . variantName) vs)
      ShapeProduct fs -> "product of " <> T.intercalate ", " (map (term . factorTerm) fs)
      ShapeNewtype n -> "newtype of " <> nameText n
      ShapeList t key -> "list of " <> term t <> maybe "" ((" by " <>) . nameText) key
    term = \case
      TermName n -> nameText n
      TermList t key -> "[" <> term t <> maybe "" ((" by " <>) . nameText) key <> "]"
    count k = T.pack (show k) <> if k == 1 then " transition" else " transitions"
    -- A projection's path.
    from name = case M.lookup name (modelTypeDefs m) >>= typeDefFrom of
      Just p -> ", from " <> renderTypePath p
      Nothing -> ""
    dflt name = case typeDefault m name of
      Just (Default _ v) -> ", default " <> renderDefaultValue v
      Nothing -> ""
    segment = T.intercalate "." . map nameText . toList
    params [] = ""
    params ps = "(" <> T.intercalate ", " (map nameText ps) <> ")"
    -- A body is a type pattern, so it has a head.
    bodyHead = \case
      PatternPath (h :| _) _ -> nameText h
      PatternElement (h :| _) _ _ -> nameText h
      PatternListUpdate _ _ p -> bodyHead p
      PatternApply (h :| _) _ -> nameText h
      PatternAlts (h :| _) _ -> nameText h
      PatternList t _ -> term t
      _ -> "?"
