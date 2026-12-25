{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | The abstract syntax of SumSpec v1 (see spec/grammar.ebnf).
--
-- The AST is what the parser produces and the type checker consumes.
-- Every name carries the position where it was written, so the checker
-- can report errors at the right place.
module SumSpec.Syntax
  ( Spec (..)
  , declarationGroups
  , splitDefinitions
  , allDefinitions
  , Import (..)
  , Definition (..)
  , TypeDef (..)
  , TypeStep (..)
  , ProjectionKey (..)
  , Default (..)
  , DefaultValue (..)
  , ConstDef (..)
  , ConstValue (..)
  , PatternDef (..)
  , PathDef (..)
  , TypeExpr (..)
  , Atomic (..)
  , Primitive (..)
  , primitiveWord
  , Variant (..)
  , TypeTerm (..)
  , Factor (..)
  , Annotation (..)
  , Event (..)
  , Transition (..)
  , Branch (..)
  , GuardBranch (..)
  , groupBranches
  , Dispatch (..)
  , GuardDef (..)
  , Guard (..)
  , CompareOp (..)
  , compareWord
  , Operand (..)
  , Literal (..)
  , Expr (..)
  , ArithOp (..)
  , arithWord
  , Shared (..)
  , ElementKey (..)
  , keyName
  , keyList
  , keyBinder
  , ListUpdate (..)
  , NamingKind (..)
  , Pattern (.., PatternNamed)
  , Name (..)
  , nameQualifier
  , nameLocal
  ) where

import Data.List.NonEmpty (NonEmpty)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (catMaybes, fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Version (LanguageVersion)
import Text.Megaparsec (SourcePos)

-- | A whole spec. 'allDefinitions' includes the declarations in blocks
-- between the state types and event definitions.
data Spec = Spec
  { specVersion :: Maybe LanguageVersion
  -- ^ The version in @__version 1.0@; 'Nothing' without a header, which
  -- means 'SumSpec.Version.defaultVersion'.
  , specModule :: Bool
  -- ^ A stateless file marked with @__module@.
  , specUses :: [Import]
  -- ^ Module dependencies in @__uses@.
  , specImports :: [Import]
  -- ^ The base specs in @__imports { name "file" }@, in source order.
  , specAtomics :: [Atomic]
  -- ^ Types declared in @__atomics { ... }@.
  , specEvents :: [Name]
  -- ^ Names declared in @__events { ... }@.
  , specAnnotations :: Maybe [Name]
  -- ^ Names declared in @__annotations { ... }@, without the @\@@;
  -- 'Nothing' without the block.
  , specInputs :: Maybe ((SourcePos, SourcePos), [TypeDef])
  -- ^ Block bounds and types of the optional @__inputs@ block.
  , specGuards :: Maybe ((SourcePos, SourcePos), [GuardDef])
  , specPatterns :: Maybe ((SourcePos, SourcePos), [PatternDef])
  -- ^ Block bounds and definitions of the optional @__patterns@ block.
  , specPathDefs :: Maybe ((SourcePos, SourcePos), [PathDef])
  -- ^ Block bounds and local shared paths of @__paths@.
  , specConsts :: Maybe ((SourcePos, SourcePos), [ConstDef])
  -- ^ Block bounds and constants of @__consts@.
  , specDefinitions :: [Definition]
  }
  deriving stock (Eq, Show)

-- | Declaration blocks in canonical order, including empty blocks.
declarationGroups :: Spec -> [(Text, (SourcePos, SourcePos), [Definition])]
declarationGroups spec =
  catMaybes
    [ group "__inputs" DefType <$> specInputs spec
    , group "__consts" DefConst <$> specConsts spec
    , group "__paths" DefPath <$> specPathDefs spec
    , group "__patterns" DefPattern <$> specPatterns spec
    , group "__guards" DefGuard <$> specGuards spec
    ]
  where
    group word wrap (bounds, entries) = (word, bounds, map wrap entries)

-- | The definitions on either side of the optional declaration blocks.
splitDefinitions :: Spec -> ([Definition], [Definition])
splitDefinitions = break isEvent . specDefinitions
  where
    isEvent DefEvent {} = True
    isEvent _ = False

-- | Type checking and name resolution see a single namespace.
allDefinitions :: Spec -> [Definition]
allDefinitions spec =
  let (initialAndTypes, rest) = splitDefinitions spec
  in  initialAndTypes <> concat [defs | (_, _, defs) <- declarationGroups spec] <> rest

-- | A qualified dependency in @__uses@ or @__imports@.
data Import = Import
  { importName :: Name
  -- ^ The qualifier, @core@.
  , importPathPos :: SourcePos
  -- ^ Where the path's string starts.
  , importPath :: Text
  -- ^ The file, as written: relative to the importing file.
  }
  deriving stock (Eq, Show)

data Definition
  = DefType TypeDef
  | DefEvent Event
  | -- | @__init :: P@: the initial state, @P@. Its head type is the root,
    -- the type of every state. The name is the @__init@ keyword, for its
    -- position.
    DefInit Name Pattern
  | -- | @T = A(15)@ or @T = A.B@: a named constant.
    DefConst ConstDef
  | -- | @P(a, b) = body@ in @__patterns@: a named state pattern.
    DefPattern PatternDef
  | DefGuard GuardDef
  | -- | @P = A / B.C@ in @__paths@: a named shared path.
    DefPath PathDef
  deriving stock (Eq, Show)

-- | @T = expr@
data TypeDef = TypeDef
  { typeDefName :: Name
  , typeDefDefault :: Maybe Default
  -- ^ @T __default v = ...@ or @T = A __default v@: the value a part of
  -- the type takes when it's left out of a new state.
  , typeDefAnnotations :: [Annotation]
  -- ^ The annotations of the type: after its name (@T \@a = ...@), or
  -- after the body of a newtype or a list (@T = A \@a@).
  , typeDefBody :: TypeExpr
  , typeDefFrom :: Maybe (NonEmpty TypeStep)
  -- ^ @T __from A / B = ...@: the base part a projection reads, a path of
  -- type names, outermost first (@core.Core / core.AircraftLink@). A
  -- projection is read from the base's state and never written.
  }
  deriving stock (Eq, Show)

-- | A step of a projection's path: a type, an optional keyed list
-- lookup, then any variants selected from the result.
data TypeStep = TypeStep
  { typeStepName :: Name
  , typeStepKey :: Maybe ProjectionKey
  , typeStepVariants :: [Name]
  }
  deriving stock (Eq, Show)

-- | A key supplied by a sibling factor of the given type or by a path
-- from the base's root. Each segment of the latter is a type followed by
-- zero or more variants.
data ProjectionKey
  = SiblingKey Name
  | BaseStateKey (NonEmpty (NonEmpty Name))
  deriving stock (Eq, Show)

-- | @__default v@: a type's default. The name is the @__default@ keyword,
-- for its position.
data Default = Default Name DefaultValue
  deriving stock (Eq, Show)

data DefaultValue
  = -- | @16@: a literal, with the position it starts at.
    DefaultLiteral SourcePos Literal
  | -- | @Closed@ or @High.Partial@: a variant of the type's sum, or a
    -- named constant of the type.
    DefaultName (NonEmpty Name)
  deriving stock (Eq, Show)

-- | @C = T(literal)@ or @C = T.V@: a named constant, a fixed value with a
-- name. Its type is @T@. It is a value, not a type: a side of a
-- comparison in a guard.
data ConstDef = ConstDef
  { constName :: Name
  , constType :: Name
  , constValue :: ConstValue
  }
  deriving stock (Eq, Show)

-- | @P(a, b) = body@ in @__patterns@: a named state pattern with parameters. A
-- use, @P(x, y)@, stands for the body with each parameter replaced by its
-- argument; it is expanded before checking (see "SumSpec.Expand").
data PatternDef = PatternDef
  { patternDefName :: Name
  , patternDefParams :: [Name]
  -- ^ The parameters, in order; none without parentheses.
  , patternDefBody :: Pattern
  }
  deriving stock (Eq, Show)

-- | @P = A / B.C@ in @__paths@: a named shared path, the segments a transition's
-- shared paths stand for where it is written (@P => a -> b@). It is
-- expanded before checking (see "SumSpec.Expand").
data PathDef = PathDef
  { pathDefName :: Name
  , pathDefBody :: NonEmpty (NonEmpty Name)
  -- ^ The segments, outermost first, each a path (@Page.Plan@).
  }
  deriving stock (Eq, Show)

data ConstValue
  = -- | @T(15)@: a literal, with the position it starts at.
    ConstLiteral SourcePos Literal
  | -- | @T.V@: the variant @V@ of the sum @T@.
    ConstVariant Name
  deriving stock (Eq, Show)

data TypeExpr
  = -- | @V1 | V2 A | ...@, at least two variants.
    TypeSum [Variant]
  | -- | @A * B * ...@, at least two factors.
    TypeProduct [Factor]
  | -- | A single term: a newtype (@T = A@) or a list (@T = [A]@).
    TypeTerm TypeTerm
  deriving stock (Eq, Show)

-- | A type declared in @__atomics@: a leaf with no members. @Port = __int@
-- gives it a base, the kind of value it holds; a bare name is opaque and
-- each target supplies it.
data Atomic = Atomic
  { atomicName :: Name
  , atomicBase :: Maybe Primitive
  }
  deriving stock (Eq, Show)

-- | The built-in base types, written @__int@, @__float@ and @__text@.
data Primitive = PrimInt | PrimFloat | PrimText
  deriving stock (Bounded, Enum, Eq, Show)

-- | How a primitive is written in a spec.
primitiveWord :: Primitive -> Text
primitiveWord = \case
  PrimInt -> "__int"
  PrimFloat -> "__float"
  PrimText -> "__text"

-- | @V@ or @V payload@. A payload written in parentheses is any type
-- expression; a bare payload is a 'TypeTerm'.
data Variant = Variant
  { variantName :: Name
  , variantPayload :: Maybe TypeExpr
  , variantAnnotations :: [Annotation]
  -- ^ The annotations after the variant and its payload.
  }
  deriving stock (Eq, Show)

-- | A factor of a product, with the annotations after it.
data Factor = Factor
  { factorTerm :: TypeTerm
  , factorAnnotations :: [Annotation]
  }
  deriving stock (Eq, Show)

-- | @\@name args@: metadata for the target. SumSpec checks only that the
-- name is declared in @__annotations@; the arguments are opaque text.
data Annotation = Annotation
  { annotationName :: Name
  -- ^ The name without the @\@@, at the position of the @\@@.
  , annotationArgs :: Text
  -- ^ The arguments as written, with comments dropped, each run of
  -- whitespace made one space, and no space at the ends. Empty when
  -- there are none.
  }
  deriving stock (Eq, Show)

data TypeTerm
  = TermName Name
  | -- | @[T]@, or @[T by K]@ with the key type @K@: a list whose elements
    -- are identified by a unique key, which isn't part of the element. The
    -- checker allows a list only as the whole body of a type definition.
    TermList TypeTerm (Maybe Name)
  deriving stock (Eq, Show)

-- | @t X Y :: from -> to :: from -> to ...@: the event @t@, its
-- inputs, and its transitions, in order. An event is defined once.
data Event = Event
  { eventName :: Name
  , eventInputs :: [Pattern]
  -- ^ Each input is headed by a type. All input names are visible in every transition.
  , eventTransitions :: NonEmpty Transition
  }
  deriving stock (Eq, Show)

-- | @:: from -> to@, or shared paths and their branches: what one @::@
-- writes. @:: S1 / S2 => a * b -> c => d -> e@ is two transitions,
-- @S1(S2(a * b)) -> S1(S2(c))@ and @S1(S2(d)) -> S1(S2(e))@.
data Transition = Transition
  { transitionShared :: [Shared]
  -- ^ The paths written once after @::@, outermost first.
  , transitionBranches :: NonEmpty Branch
  -- ^ One branch per transition. Branches on a guard share a source
  -- within one @=>@ branch or one plain transition.
  }
  deriving stock (Eq, Show)

-- | One transition under the shared paths of a 'Transition'.
data Branch = Branch
  { branchFrom :: NonEmpty Pattern
  -- ^ The source. Without a shared path it is one pattern; after one,
  -- it is the arguments of the innermost shared path.
  , branchGuard :: Maybe Guard
  -- ^ The condition after @//@, before @->@: the transition applies only
  -- while it holds.
  , branchTo :: NonEmpty Pattern
  -- ^ The target, written like the source.
  , branchAnnotations :: [Annotation]
  -- ^ The annotations after the target.
  , branchDispatch :: Maybe Dispatch
  -- ^ The base event fired after the target, @>> core.e(x)@.
  , branchGroup :: Maybe GuardBranch
  -- ^ Where a shared-source guard branch was written.
  }
  deriving stock (Eq, Show)

-- | The source and @//@ positions identify a guard group and its branch.
data GuardBranch = GuardBranch
  { guardGroupPos :: SourcePos
  , guardBranchPos :: SourcePos
  , guardIsOtherwise :: Bool
  }
  deriving stock (Eq, Show)

-- | The branches written under each source, in source order.
groupBranches :: NonEmpty Branch -> NonEmpty (NonEmpty Branch)
groupBranches = NE.groupBy1 sameSource
  where
    sameSource a b = case (branchGroup a, branchGroup b) of
      (Just x, Just y) -> guardGroupPos x == guardGroupPos y
      _ -> False

-- | @>> core.e(args)@: the event of a base spec a transition fires, in the
-- same step, with one argument per input. No arguments when it takes
-- none.
data Dispatch = Dispatch
  { dispatchEvent :: Name
  -- ^ The event, qualified (@core.e@).
  , dispatchArgs :: [NonEmpty Pattern]
  -- ^ One group per input, with factors joined by @*@ inside a group.
  }
  deriving stock (Eq, Show)

-- | A reusable predicate. Parameters are checked in the caller's context.
data GuardDef = GuardDef
  { guardDefName :: Name
  , guardDefParams :: [Name]
  , guardDefBody :: Guard
  }
  deriving stock (Eq, Show)

-- | A condition on the current state, built from patterns. An 'And' or an
-- 'Or' has at least two operands.
data Guard
  = -- | The current state matches this pattern. The checker requires it to
    -- be headed by the root type.
    GuardPattern Pattern
  | -- | @left op right@: a comparison of two values. See 'Operand'.
    GuardCompare CompareOp Operand Operand
  | -- | @x in ys@: the value @x@ is in the list named @ys@.
    GuardIn Operand Name
  | GuardCall Name [Operand]
  | GuardNot Guard
  | GuardAnd (NonEmpty Guard)
  | GuardOr (NonEmpty Guard)
  deriving stock (Eq, Show)

data CompareOp = OpEq | OpNe | OpLt | OpLe | OpGt | OpGe
  deriving stock (Eq, Show)

-- | How a comparison operator is written.
compareWord :: CompareOp -> Text
compareWord = \case
  OpEq -> "=="
  OpNe -> "!="
  OpLt -> "<"
  OpLe -> "<="
  OpGt -> ">"
  OpGe -> ">="

-- | One side of a comparison.
data Operand
  = -- | @x@: a value named in the input or on the source side.
    OperandName Name
  | -- | @xs.len@: the number of elements in a bound list.
    OperandLength Name
  | -- | A literal, with the position it starts at.
    OperandLiteral SourcePos Literal
  | -- | @Type.Variant@: a variant of a sum without payloads.
    OperandVariant (NonEmpty Name)
  deriving stock (Eq, Show)

data Literal
  = LitInt Integer
  | -- | A decimal, as written (@1.50@ stays @1.50@).
    LitDecimal Text
  | -- | A string, without the quotes.
    LitText Text
  deriving stock (Eq, Show)

-- | A value computed in a target: names the transition binds, literals,
-- named constants, and @+ - *@. Parentheses aren't kept; the printer
-- writes those the structure needs.
data Expr
  = -- | @x@: a value named in the input or on the source side.
    ExprName Name
  | -- | A literal, with the position it starts at.
    ExprLit SourcePos Literal
  | -- | @C@: a named constant.
    ExprConst Name
  | -- | @a op b@, with the position of the operator.
    ExprBin ArithOp SourcePos Expr Expr
  deriving stock (Eq, Show)

data ArithOp = OpAdd | OpSub | OpMul
  deriving stock (Eq, Show)

-- | How an arithmetic operator is written.
arithWord :: ArithOp -> Text
arithWord = \case
  OpAdd -> "+"
  OpSub -> "-"
  OpMul -> "*"

-- | @P =>@ or @L[x] =>@: a path, with an optional element key, that both
-- sides of a transition share. It takes no arguments, prime or naming.
data Shared = Shared (NonEmpty Name) (Maybe ElementKey)
  deriving stock (Eq, Show)

-- | What is in the brackets of an element path.
data ElementKey
  = -- | @L[x]@: the one element whose key is the named value @x@.
    KeyOne Name
  | -- | @L[each #x in xs]@: several elements, at the position of @each@.
    -- With @in xs@, every element whose key is in the list @xs@, each of
    -- which must match; without it, each element that matches, the others
    -- keeping their values. @#x@, optional, names the key of each.
    KeyEach SourcePos (Maybe Name) (Maybe Name)
  deriving stock (Eq, Show)

-- | The name in the brackets: @x@ in @[x]@, @[each #x]@ and
-- @[each #x in xs]@. Without @#x@, it's the word @each@, at its position.
keyName :: ElementKey -> Name
keyName = \case
  KeyOne x -> x
  KeyEach pos x _ -> fromMaybe (Name pos "each") x

-- | The name @#x@ gives in @[each #x]@ and @[each #x in xs]@; none for
-- @[x]@, which uses a name, or for @[each]@, which gives none.
keyBinder :: ElementKey -> Maybe Name
keyBinder = \case
  KeyOne _ -> Nothing
  KeyEach _ x _ -> x

-- | @xs@ in @[each in xs]@ and @[each #x in xs]@.
keyList :: ElementKey -> Maybe Name
keyList = \case
  KeyEach _ _ xs -> xs
  KeyOne _ -> Nothing

data ListUpdate = InsertElement | DeleteElement
  deriving (Eq, Show)

data NamingKind = NamePattern | NameKeyedList
  deriving stock (Eq, Show)

data Pattern
  = -- | A path such as @Page.Plan@, with the arguments written in
    -- parentheses after it. No parentheses means no arguments.
    PatternPath (NonEmpty Name) [Pattern]
  | -- | @L[x]@: the element of the keyed list type @L@ whose key equals
    -- the named value @x@, with the element's arguments after it; or
    -- @L[each #x in xs]@, each element whose key is in @xs@; or @L[each #x]@, each
    -- element that matches. The path is the list type; the checker
    -- allows only one name.
    PatternElement (NonEmpty Name) ElementKey [Pattern]
  | -- | A prefix operation on an element path.
    PatternListUpdate ListUpdate SourcePos Pattern
  | -- | @[T]@ or @[T by K]@: any list of that type. The parser reads it;
    -- the checker reports it, since a list is written by its type name.
    PatternList TypeTerm (Maybe Name)
  | -- | The empty value of a named list type.
    PatternEmptyList SourcePos
  | -- | @x@: the value named @x@ in this transition.
    PatternName Name
  | -- | @P#x@ names the matched value. @L#x[k]@ wraps an element test
    -- and names its whole keyed list.
    PatternNaming NamingKind Pattern Name
  | -- | @#x@, the whole argument of @Head(#x)@: names the one value inside
    -- @Head@ without writing its type. The checker reads it as the explicit
    -- @Head(T#x)@.
    PatternBound Name
  | -- | @S.{A | B(...)}@: the sum at the path @S@ is one of these
    -- variants. Each alternative is written from @S@: a path with its
    -- arguments, or more alternatives (@Flying.{X | Y}@ for an inline
    -- payload). There are at least two. The checker expands a source into
    -- one transition per alternative, and a guard pattern into an @or@.
    PatternAlts (NonEmpty Name) (NonEmpty Pattern)
  | -- | A pattern followed by a prime, @A'@: a new value, set by the
    -- transition. The position is the prime's. The parser accepts a prime
    -- after any pattern; the checker allows it only on a bare type name on
    -- the target side.
    PatternPrimed SourcePos Pattern
  | -- | @P(a, b * c)@: a head with its arguments in two or more groups,
    -- separated by commas, one per parameter of the pattern @P@. A head
    -- with one group is a 'PatternPath'. Only a named pattern takes
    -- several groups; the expansion replaces every use.
    PatternApply (NonEmpty Name) (NonEmpty [Pattern])
  | -- | A value computed by the transition, such as @n + 1@ or @0@. The
    -- parser gives a lone name as 'PatternName', never as an expression.
    -- The checker allows it only on the target side and in @__init@.
    PatternExpr Expr
  deriving stock (Eq, Show)

-- | Traverse either naming form as a binding around a pattern.
-- Constructing it writes the ordinary @P#x@ form.
pattern PatternNamed :: Pattern -> Name -> Pattern
pattern PatternNamed p n <- PatternNaming _ p n
  where
    PatternNamed p n = PatternNaming NamePattern p n

{-# COMPLETE
  PatternPath
  , PatternElement
  , PatternListUpdate
  , PatternList
  , PatternEmptyList
  , PatternName
  , PatternNamed
  , PatternBound
  , PatternAlts
  , PatternPrimed
  , PatternApply
  , PatternExpr
  #-}

-- | An identifier and where it was written. A qualified name, @core.Todos@,
-- is one name whose text holds the qualifier, at the qualifier's position.
data Name = Name
  { namePos :: SourcePos
  , nameText :: Text
  }
  deriving stock (Eq, Show)

-- | The qualifier of a qualified name: @core@ in @core.Todos@.
nameQualifier :: Name -> Maybe Text
nameQualifier n = case T.breakOn "." (nameText n) of
  (q, rest) | not (T.null rest) -> Just q
  _ -> Nothing

-- | A name without its qualifier: @Todos@ in @core.Todos@.
nameLocal :: Text -> Text
nameLocal t = case T.breakOnEnd "." t of
  ("", _) -> t
  (_, local) -> local
