{-# LANGUAGE OverloadedStrings #-}

-- | Prints an AST back as SumSpec source in a canonical layout: one
-- definition per line, single spaces around operators, and parentheses
-- only around payloads that are sums or products.
--
-- Parsing the output gives the same AST again, apart from positions.
module SumSpec.Pretty
  ( renderSpec
  , renderDefinition
  , renderAtomic
  , renderPattern
  , renderEventHead
  , renderInputRows
  , renderGuard
  , renderLiteral
  , renderDefault
  , renderDefaultValue
  , renderArith
  , renderValue
  , renderKey
  , renderKeyBody
  , renderTypePath
  ) where

import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Syntax
import SumSpec.Version (renderVersion)

renderEventHead :: Name -> [Pattern] -> Text
renderEventHead = eventHeading ""

-- Include the transition text when deciding whether the whole event fits.
eventHeading :: Text -> Name -> [Pattern] -> Text
eventHeading body n inputs =
  nameText n <> case map splitInput inputs of
    [] -> ""
    [(p, b)]
      | let single = ".\\ " <> p <> " . " <> b
      , T.length single + 2 <= 85 ->
          if T.any (== '\n') body
            || T.length (nameText n) + 1 + T.length single + T.length body > 85
            then "\n  " <> single
            else " " <> single
    pairs -> "\n  " <> renderInputRows pairs
  where
    splitInput (PatternNamed p b) = (renderPattern p, nameText b)
    splitInput p = (renderPattern p, "_")

-- Both rows start after five columns of indentation and punctuation.
-- Once alignment overflows, list the patterns vertically and let the
-- unpadded bindings use a single line if they fit.
renderInputRows :: [(Text, Text)] -> Text
renderInputRows pairs
  | fitsRow types && fitsRow names = render types names
  | otherwise = render (vertical (map fst pairs)) bindings
  where
    render ps bs = ".\\ " <> ps <> "\n   . " <> bs
    fitsRow row = 5 + T.length row <= 85
    aligned select = T.stripEnd (T.intercalate ", " (map (pad select) pairs))
    pad select pair@(p, b) = T.justifyLeft (max (T.length p) (T.length b)) ' ' (select pair)
    types = aligned fst
    names = aligned snd
    vertical = T.intercalate "\n   , "
    compact = T.intercalate ", " (map snd pairs)
    bindings = if fitsRow compact then compact else vertical (map snd pairs)

renderSpec :: Spec -> Text
renderSpec spec =
  T.unlines $
    maybe [] (\v -> ["__version " <> T.pack (renderVersion v), ""]) version
      <> (if specModule spec then ["__module", ""] else [])
      <> ( if null uses
             then []
             else block "__uses" (map (renderImport qualifierWidth) uses) <> [""]
         )
      <> (if null imports then [] else block "__imports" (map (renderImport 0) imports) <> [""])
      <> maybe
        []
        (\ns -> block "__annotations" (map (("@" <>) . nameText) ns) <> [""])
        annotations
      <> block "__atomics" (map renderAtomic atomics)
      <> [""]
      <> (if specModule spec then [] else block "__events" (map nameText events) <> [""])
      <> map renderDefinition initialAndTypes
      <> ["" | not (null initialAndTypes) && not (null (declarationGroups spec))]
      <> concat
        [ block word (map renderDefinition ds) <> [""]
        | (word, _, ds) <- declarationGroups spec
        ]
      <> map renderDefinition rest
  where
    (initialAndTypes, rest) = splitDefinitions spec
    version = specVersion spec
    uses = specUses spec
    qualifierWidth = maximum (0 : map (T.length . nameText . importName) uses)
    imports = specImports spec
    atomics = specAtomics spec
    events = specEvents spec
    annotations = specAnnotations spec
    block keyword names =
      [keyword <> " {"] <> map ("  " <>) names <> ["}"]

-- | Pad qualifiers in @__uses@ and leave them unpadded in @__imports@.
renderImport :: Int -> Import -> Text
renderImport columns (Import name _ file) =
  T.justifyLeft columns ' ' (nameText name) <> " \"" <> file <> "\""

renderAtomic :: Atomic -> Text
renderAtomic (Atomic name base) =
  nameText name <> maybe "" ((" = " <>) . primitiveWord) base

renderDefinition :: Definition -> Text
renderDefinition = \case
  -- The default and the annotations of a newtype or a list follow its
  -- body; those of a sum or a product follow its name.
  DefType (TypeDef name dflt notes body from) ->
    nameText name
      <> maybe "" ((" __from " <>) . renderTypePath) from
      <> (if term then "" else extras)
      <> " = "
      <> renderTypeExpr body
      <> (if term then extras else "")
    where
      term = case body of
        TypeTerm _ -> True
        _ -> False
      extras = maybe "" ((" " <>) . renderDefault) dflt <> renderAnnotations notes
  DefConst (ConstDef name ty value) ->
    nameText name <> " = " <> nameText ty <> case value of
      ConstLiteral _ lit -> "(" <> renderLiteral lit <> ")"
      ConstVariant v -> "." <> nameText v
  DefEvent (Event name input transitions) ->
    heading <> body
    where
      signature = eventHeading (" " <> body) name input
      body = T.intercalate indent (map renderTransition (NE.toList transitions))
      indent
        | null input = "\n" <> T.replicate (1 + T.length (nameText name)) " "
        | otherwise = "\n  "
      heading = signature <> if T.any (== '\n') signature then indent else " "
      -- One branch goes on the line of its shared paths; several go one
      -- per line, each @=>@ under the @::@.
      renderTransition (Transition paths branches) = case (paths, groupBranches branches) of
        ([], bs :| _) -> ":: " <> renderBranch bs
        (_, (b :| []) :| [])
          | Nothing <- branchGroup b
          , _ :| [] <- branchSources b ->
              ":: " <> shared <> " => " <> renderBranch (pure b)
        (_, groups) ->
          ":: "
            <> shared
            <> T.concat [indent <> "=> " <> renderBranch bs | bs <- NE.toList groups]
        where
          shared = T.intercalate " / " (map renderShared paths)
      renderBranch bs@(first :| _) =
        T.intercalate (indent <> "=> ") (map renderSide (NE.toList (branchSources first))) <> case branchGroup first of
          Nothing -> maybe "" ((" // " <>) . renderGuard) (branchGuard first) <> renderTarget first
          Just _ -> foldMap renderArm bs
        where
          isFallback = maybe False guardIsOtherwise . branchGroup
          renderArm b =
            indent <> "  // " <> condition b <> renderTarget b
          condition b = case (isFallback b, branchGuard b) of
            (False, Just g) -> renderGuard g
            _ -> "otherwise"
      renderTarget b =
        " -> "
          <> renderSide (branchTo b)
          <> maybe "" renderDispatch (branchDispatch b)
          <> renderAnnotations (branchAnnotations b)
      renderDispatch (Dispatch event args) =
        " >> "
          <> nameText event
          <> if null args
            then ""
            else "(" <> T.intercalate ", " (map (renderArguments . NE.toList) args) <> ")"
      renderSide = renderArguments . NE.toList
      renderShared (Shared names key) =
        T.intercalate "." (map nameText (NE.toList names))
          <> maybe "" renderKey key
  DefInit _ p -> "__init :: " <> renderPattern p
  DefPath (PathDef name body) ->
    nameText name
      <> " = "
      <> T.intercalate " / " (map renderPath (NE.toList body))
    where
      renderPath = T.intercalate "." . map nameText . NE.toList
  DefGuard (GuardDef name params body) ->
    nameText name
      <> "("
      <> T.intercalate ", " (map nameText params)
      <> ") = "
      <> renderGuard body
  DefPattern (PatternDef name params body) ->
    nameText name
      <> (if null params then "" else "(" <> T.intercalate ", " (map nameText params) <> ")")
      <> " = "
      <> renderPattern body

-- | A path of types, @core.Core / core.Missions[core.At]@.
renderTypePath :: NonEmpty TypeStep -> Text
renderTypePath = T.intercalate " / " . map step . NE.toList
  where
    step (TypeStep n key variants) =
      nameText n
        <> maybe "" (\k -> "[" <> renderKeyPath k <> "]") key
        <> foldMap (("." <>) . nameText) variants
    renderKeyPath = \case
      SiblingKey n -> nameText n
      BaseStateKey segments ->
        T.intercalate
          " / "
          [T.intercalate "." (map nameText (NE.toList p)) | p <- NE.toList segments]

-- | The brackets of an element path: @[x]@, @[each]@, @[each #x]@,
-- @[each in xs]@ or @[each #x in xs]@.
renderKey :: ElementKey -> Text
renderKey k = "[" <> renderKeyBody k <> "]"

-- | What is inside the brackets of an element path.
renderKeyBody :: ElementKey -> Text
renderKeyBody = \case
  KeyOne x -> nameText x
  KeyEach _ x xs ->
    T.unwords
      ( "each"
          : ["#" <> nameText n | Just n <- [x]]
            <> ["in " <> nameText n | Just n <- [xs]]
      )

-- | A guard with the fewest parentheses its precedence allows: @not@ binds
-- tighter than @and@, and @and@ tighter than @or@.
renderGuard :: Guard -> Text
renderGuard = \case
  GuardOr operands -> T.intercalate " or " (map renderGuard (NE.toList operands))
  guard -> renderConjunct guard
  where
    renderConjunct = \case
      GuardAnd operands -> T.intercalate " and " (map renderNegated (NE.toList operands))
      guard -> renderNegated guard
    renderNegated = \case
      GuardNot inner -> "not " <> renderNegated inner
      GuardCall n args -> nameText n <> "(" <> T.intercalate ", " (map renderOperand args) <> ")"
      GuardPattern p -> renderPattern p
      GuardCompare op l r -> renderOperand l <> " " <> compareWord op <> " " <> renderOperand r
      GuardIn l ys -> renderOperand l <> " in " <> nameText ys
      guard -> "(" <> renderGuard guard <> ")"

renderOperand :: Operand -> Text
renderOperand = \case
  OperandName name -> nameText name
  OperandLength name -> nameText name <> ".len"
  OperandLiteral _ lit -> renderLiteral lit
  OperandVariant names -> T.intercalate "." (map nameText (NE.toList names))

renderLiteral :: Literal -> Text
renderLiteral = \case
  LitInt n -> T.pack (show n)
  LitDecimal text -> text
  LitText text -> "\"" <> text <> "\""

renderTypeExpr :: TypeExpr -> Text
renderTypeExpr = \case
  TypeSum variants -> T.intercalate " | " (map renderVariant variants)
  TypeProduct factors -> T.intercalate " * " (map renderFactor factors)
  TypeTerm term -> renderTerm term

renderVariant :: Variant -> Text
renderVariant (Variant name p notes) =
  nameText name <> maybe "" ((" " <>) . renderPayload) p <> renderAnnotations notes
  where
    renderPayload = \case
      TypeTerm term -> renderTerm term
      expr -> "(" <> renderTypeExpr expr <> ")"

renderFactor :: Factor -> Text
renderFactor (Factor term notes) = renderTerm term <> renderAnnotations notes

-- | Annotations after what they belong to, each with a space before it.
-- They go on one line: the arguments stop at the same characters when
-- they're read back.
-- | @__default 16@, @__default Closed@.
renderDefault :: Default -> Text
renderDefault (Default _ value) = "__default " <> renderDefaultValue value

renderDefaultValue :: DefaultValue -> Text
renderDefaultValue = \case
  DefaultLiteral _ lit -> renderLiteral lit
  DefaultName names -> T.intercalate "." (map nameText (NE.toList names))

renderAnnotations :: [Annotation] -> Text
renderAnnotations = T.concat . map render
  where
    render (Annotation name args) =
      " @" <> nameText name <> (if T.null args then "" else " " <> args)

renderTerm :: TypeTerm -> Text
renderTerm = \case
  TermName name -> nameText name
  TermList term key -> renderList term key

-- | @[T]@, or @[T by K]@ for a keyed list.
renderList :: TypeTerm -> Maybe Name -> Text
renderList term key = "[" <> renderTerm term <> maybe "" ((" by " <>) . nameText) key <> "]"

renderPattern :: Pattern -> Text
renderPattern = \case
  PatternPath names args ->
    renderPath names <> renderArgs args
  PatternElement names key args ->
    renderPath names <> renderKey key <> renderArgs args
  PatternListUpdate op _ p -> sign op <> renderPattern p
  PatternList term key -> renderList term key
  PatternEmptyList _ -> "[]"
  PatternName name -> nameText name
  PatternNaming NameKeyedList (PatternElement names key args) name ->
    renderPath names <> "#" <> nameText name <> renderKey key <> renderArgs args
  PatternNamed p name -> renderPattern p <> "#" <> nameText name
  PatternBound name -> "#" <> nameText name
  PatternAlts names alts ->
    renderPath names
      <> ".{"
      <> T.intercalate " | " (map renderPattern (NE.toList alts))
      <> "}"
  PatternApply names groups ->
    renderPath names
      <> "("
      <> T.intercalate ", " (map renderArguments (NE.toList groups))
      <> ")"
  PatternPrimed _ p -> renderPattern p <> "'"
  PatternExpr e -> renderArith e
  where
    sign InsertElement = "+"
    sign DeleteElement = "-"
    renderPath = T.intercalate "." . map nameText . NE.toList
    renderArgs [] = ""
    renderArgs args = "(" <> renderArguments args <> ")"

-- | Arguments joined by "*". Beside other arguments, a computed value is
-- written in parentheses, so its "+" and "-" don't read as joining them.
renderArguments :: [Pattern] -> Text
renderArguments = \case
  [arg] -> renderPattern arg
  args -> T.intercalate " * " (map factor args)
  where
    factor = \case
      PatternExpr e@ExprBin {} -> "(" <> renderExpr 0 e <> ")"
      p -> renderPattern p

-- | An expression where a pattern goes, with the parentheses its
-- structure needs. A multiplication at the top is kept in parentheses:
-- without them, @n * 2@ there is read as two arguments, which the checker
-- reads as a multiplication only under a head that holds one value.
renderArith :: Expr -> Text
renderArith = \case
  e@(ExprBin OpMul _ _ _) -> "(" <> renderExpr 0 e <> ")"
  e -> renderExpr 0 e

-- | An expression on its own, as in a message: @n * 2@.
renderValue :: Expr -> Text
renderValue = renderExpr 0

-- | An expression, with the parentheses its structure needs: "*" binds tighter than "+" and "-", and both group from the
-- left, so a right operand of the same precedence is parenthesized.
renderExpr :: Int -> Expr -> Text
renderExpr outer = \case
  ExprName n -> nameText n
  ExprLit _ lit -> renderLiteral lit
  ExprConst c -> nameText c
  ExprBin op _ left right ->
    let
      p = precedence op
      body = renderExpr p left <> " " <> arithWord op <> " " <> renderExpr (p + 1) right
    in
      if p < outer then "(" <> body <> ")" else body
  where
    precedence = \case
      OpMul -> 7
      _ -> 6
