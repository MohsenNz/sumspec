{-# LANGUAGE OverloadedStrings #-}

-- | Layout for source files. Unlike the diagnostic pretty printer this
-- preserves token spelling, comments and intentional multiline layouts.
module SumSpec.Format (formatSpec) where

import Data.Char (isAlphaNum, isAsciiLower, isSpace)
import Data.List (groupBy, mapAccumL, transpose)
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Parser
import SumSpec.Pretty (renderInputRows, renderSpec)
import SumSpec.Syntax
import Text.Megaparsec (parse)

width :: Int
width = 85

-- | Work only on complete parses. Reparse before returning an edit so
-- whitespace-sensitive syntax (especially annotations) cannot change meaning.
formatSpec :: FilePath -> Text -> Either ParseError Text
formatSpec file source = do
  (spec, offsets) <- parseSpecLocated file source
  let
    chunks = slices 0 offsets source
    (initialAndTypes, rest) = splitDefinitions spec
    groups = declarationGroups spec
    headers = length chunks - length (specDefinitions spec) - length groups
    kinds =
      replicate headers Nothing
        <> map Just initialAndTypes
        <> replicate (length groups) Nothing
        <> map Just rest
    formatBlock Nothing chunk
      | any (\(word, _, _) -> word `T.isPrefixOf` chunk) groups =
          declarationLayout <$> parseDeclarationBlock file chunk
    formatBlock def chunk = pure (block 0 def chunk)
  blocks <- sequence (zipWith formatBlock kinds chunks)
  let result = T.stripEnd (assemble 0 blocks) <> "\n"
  checked <- parseSpec file result
  if renderSpec checked == renderSpec spec
    then pure result
    else parse (fail "formatting would change the parsed spec") file source
  where
    slices _ [] s = [s]
    slices i (j : js) s = let (a, b) = T.splitAt (j - i) s in a : slices j js b

spaces :: Int -> Text
spaces n = T.replicate n " "

-- A bracketed expression is one node. The gap before the closing
-- delimiter belongs to the group, including any final line comments.
data Node = Node {key :: Text, gap :: Gap, inside :: [Node], closingGap :: Gap}

type Row = [Node]

close :: Text -> Text
close "(" = ")"
close "[" = "]"
close "{" = "}"
close _ = ""

-- The parser has already validated each slice. Keep strings and annotation
-- arguments opaque, including any brackets or comment markers inside them.
nodes :: Bool -> Text -> (Row, Gap)
nodes declarations source = let (ns, g, _) = scan source in (ns, g)
  where
    scan s =
      let
        (raw, rest) = trivia s
        g = readGap (endColumn (T.dropEnd (T.length s) source)) raw
      in
        case T.uncons rest of
          Nothing -> ([], g, "")
          Just (c, cs) | c `elem` (")]}" :: String) -> ([], g, cs)
          _ ->
            let
              (k, after) = token rest
              (children, end, next) = if T.null (close k) then ([], emptyGap, after) else scan after
              (more, lastGap, left) = scan next
            in
              (Node k g children end : more, lastGap, left)
    trivia s =
      let (ws, r) = T.span isSpace s
      in  if "--" `T.isPrefixOf` r
            then
              let
                (comment, after) = T.break (== '\n') r
                (more, left) = trivia after
              in
                (ws <> comment <> more, left)
            else (ws, r)
    token s
      | "\"" `T.isPrefixOf` s =
          let (body, r) = T.break (== '"') (T.drop 1 s)
          in  ("\"" <> body <> "\"", T.drop 1 r)
      | op `elem` [".\\", "::", "=>", "->", "//", ">>", "==", "!=", "<=", ">="] =
          T.splitAt 2 s
      | c == '@' || c == '#' =
          let
            (name, r) = T.span ident (T.drop 1 s)
            prefix = T.cons c name
          in
            if c == '@' && not declarations
              then case scanArguments (T.unpack r) of
                Right (n, _) ->
                  let
                    args = T.stripEnd (T.take n r)
                    -- Keep padding before a trailing comment in the gap.
                    after = T.drop (T.length args) r
                  in
                    (T.unwords (filter (not . T.null) [prefix, T.stripStart args]), after)
                Left _ -> (prefix, r)
              else (prefix, r)
      | isAsciiLower c
      , (name, r) <- T.span ident s
      , Just ('.', rest) <- T.uncons r
      , Just (d, _) <- T.uncons rest
      , isAlphaNum d =
          let (member, after) = T.span ident rest in (name <> "." <> member, after)
      | ident c = T.span ident s
      | otherwise = T.splitAt 1 s
      where
        op = T.take 2 s
        c = T.head s
        ident x = isAlphaNum x || x == '_'

-- Preserve the distinction used by hover: lines aligned under an
-- inline comment continue that comment. A newline within a definition
-- requests expansion. A blank line between definitions starts a new group.
data Gap = Gap
  { lineBreaks :: Int
  , suffixComment :: Text
  , sourceEnd :: Int
  , commentPadding :: Int
  , continuations :: [Text]
  , leadingComments :: [Text]
  }

emptyGap :: Gap
emptyGap = Gap 0 "" 0 0 [] []

startsLine :: Gap -> Bool
startsLine g = lineBreaks g > 0

endColumn :: Text -> Int
endColumn = T.length . T.takeWhileEnd (/= '\n')

readGap :: Int -> Text -> Gap
readGap col raw = case T.lines raw of
  [] -> emptyGap
  first : rest ->
    let
      suffix = T.strip first
      indent = T.length . T.takeWhile isSpace
      aligned t = not (T.null suffix) && indent t == col + indent first
      (more, notes) = span (\t -> not (T.all isSpace t) && aligned t) rest
      -- Retain one empty line between comment paragraphs, including
      -- between an inline comment and a separate block of documentation.
      paragraphs [] = []
      paragraphs (t : ts)
        | T.null t = case dropWhile T.null ts of
            [] -> []
            remaining -> "" : paragraphs remaining
        | otherwise = t : paragraphs ts
      leading = paragraphs (map T.strip notes)
    in
      Gap
        (T.count "\n" raw)
        suffix
        col
        (indent first)
        (map T.strip more)
        (if T.null suffix then dropWhile T.null leading else leading)

hasComments :: Gap -> Bool
hasComments g = not (T.null (suffixComment g) && null (leadingComments g))

boundary :: Int -> Gap -> Text
boundary indent g =
  breakLine
    False
    indent
    (sourceEnd g)
    g {continuations = [], leadingComments = continuations g <> leadingComments g}

breakLine :: Bool -> Int -> Int -> Gap -> Text
breakLine blank indent col g =
  (if T.null suffix then "" else spaces separation <> suffix)
    <> foldMap (continuation <>) more
    <> (if blank then "\n" else "")
    <> foldMap renderNote (if blank then dropWhile T.null notes else notes)
    <> newline
  where
    suffix = suffixComment g
    original = sourceEnd g
    padding = commentPadding g
    more = continuations g
    notes = leadingComments g
    -- Retain a manually chosen column when formatting changes the code
    -- before it. Never pull a comment closer than the normal two spaces.
    separation
      | padding >= 2 = max 2 (original + padding - col)
      | otherwise = 2
    continuation = "\n" <> spaces (col + separation)
    newline = "\n" <> spaces indent
    renderNote t = if T.null t then "\n" else newline <> t

firstGap :: Row -> Gap
firstGap [] = emptyGap
firstGap (n : _) = gap n

line :: Int -> Row -> Text
line i = boundary i . firstGap

data Context = Types | Patterns deriving (Eq)

-- Whether two tokens touch depends on the grammar. In a type, parentheses
-- introduce a payload. In a pattern they usually apply a constructor.
-- A path continues with an uppercase name or a brace. The dot before
-- an input binding is spaced on both sides. Qualified names and list
-- lengths are already single tokens.
separator :: Context -> Text -> Text -> Text -> Text
separator ctx prev k next
  | T.null prev = ""
  | k == "." && binding next || prev == "." && binding k = " "
  | k `elem` [".", ",", "'"] || prev == "." = ""
  | ctx == Patterns
      && k `elem` ["(", "["]
      && (endsName || prev == "[")
      && prev `notElem` ["not", "and", "or", "in"] =
      ""
  | otherwise = " "
  where
    binding = maybe False (\(c, _) -> isAsciiLower c || c == '_') . T.uncons
    endsName = maybe False (isAlphaNum . snd) (T.unsnoc prev)

-- Signs before a list update or a negative literal are prefixes.
parts :: Context -> Row -> [(Text, Node)]
parts ctx ns = snd (mapAccumL step ("", False) (zip ns (drop 1 (map key ns) <> [""])))
  where
    step (prev, tight) (n, next) =
      let
        k = key n
        prefix =
          k `elem` ["+", "-"]
            && prev
              `elem` [ ""
                     , "*"
                     , "|"
                     , ","
                     , "=>"
                     , ".\\"
                     , "::"
                     , "->"
                     , "//"
                     , "not"
                     , "and"
                     , "or"
                     , "=="
                     , "!="
                     , "<"
                     , ">"
                     , "<="
                     , ">="
                     , "+"
                     , "-"
                     , "__default"
                     ]
        sep = if tight then "" else separator ctx prev k next
      in
        ((k, prefix), (sep, n))

flat :: Context -> Row -> Text
flat ctx =
  foldMap (\(sep, n) -> sep <> key n <> flat ctx (inside n) <> close (key n))
    . parts ctx

multiline :: Row -> Bool
multiline ns = any (startsLine . gap) (drop 1 ns) || any nested ns
  where
    nested n =
      startsLine (firstGap (inside n))
        || multiline (inside n)
        || startsLine (closingGap n)
        || T.any (== '\n') (key n)

fits :: Context -> Int -> Row -> Bool
fits ctx col ns =
  not (multiline ns)
    && (ctx == Patterns || not (any nestedSum ns))
    && col + T.length (flat ctx ns) <= width
  where
    nestedSum n = not (null (nestedPayloads (inside n))) || any nestedSum (inside n)

-- Inside a type payload, a top-level bar identifies an inline sum.
-- A variant can be followed by a payload, annotations, or both.
nestedPayloads :: Row -> [Text]
nestedPayloads ns
  | any ((== "|") . key) ns =
      [ key v
      | row <- splitBefore ((== "|") . key) ns
      , v : arg : _ <- [dropWhile ((== "|") . key) row]
      , not ("@" `T.isPrefixOf` key arg)
      ]
  | otherwise = []

-- Split before leading operators, without descending into groups.
splitBefore :: (Node -> Bool) -> Row -> [Row]
splitBefore _ [] = []
splitBefore p (x : xs) = let (a, b) = break p xs in (x : a) : splitBefore p b

annotation :: Node -> Bool
annotation = T.isPrefixOf "@" . key

-- Choose the layout of the list independently of its enclosing declaration.
renderAnnotations :: Context -> Int -> Int -> Text -> Row -> Text
renderAnnotations ctx base col body notes
  | startsLine (firstGap notes)
  , fits ctx separate notes =
      body <> breakLine False separate col (firstGap notes) <> flat ctx notes
  | not (startsLine (firstGap notes))
  , fits ctx inline notes =
      body <> " " <> flat ctx notes
  | otherwise = body <> snd (foldl append (col, "") notes)
  where
    separate = case ctx of
      Types -> base + 2
      Patterns -> 2
    inline = col + 1
    beside = not (hasComments (firstGap notes)) && all (fits ctx inline . pure) notes
    depth = if beside then inline else base + 4
    append (prev, acc) n =
      let
        before
          | beside && T.null acc = " "
          | otherwise = breakLine False depth prev (gap n)
        text = key n
      in
        (depth + T.length text, acc <> before <> text)

-- Render a side of a transition, a payload or a nested expression.
-- 'base' is the enclosing operator's indentation, 'col' the start column.
flow :: Context -> Int -> Int -> Row -> Text
flow ctx base col ns
  | fits ctx col ns = flat ctx ns
  | ctx == Types
  , (owner, notes@(_ : _ : _)) <- break annotation ns
  , not (null owner)
  , all annotation notes =
      let
        body = flow ctx base col owner
        end = endColumn (spaces col <> body)
      in
        renderAnnotations Types base end body notes
  | first : more@(_ : _) <- splitBefore split ns =
      flow ctx base col first <> foldMap continuation more
  | otherwise = snd (foldl emit (col, "") (parts ctx ns))
  where
    split n = key n `elem` ["*", "|", "/", "and", "or", ">>"] || "@" `T.isPrefixOf` key n
    -- Align the operands after a one-character star with the operand
    -- after a two-character transition operator. Keep the same nesting base.
    continuation row@(op : _)
      | key op `elem` ["and", "or"]
      , start : _ <- ns
      , key start == "//" =
          line (col + 3) row <> flow ctx (col + 3) (col + 3) row
      | key op == "*"
      , start : _ <- ns
      , key start `elem` ["::", "=>", "->"] =
          line (base + 1) row <> flow ctx base (base + 1) row
    continuation row = line (base + 2) row <> flow ctx (base + 2) (base + 2) row
    emit (pos, out) (sep, n) =
      let
        k = key n
        raw = flat ctx [n]
        start = pos + T.length sep
        expanded = not (T.null (close k)) && not (fits ctx start [n])
        indent = base + 4
        wrap =
          not (T.null out)
            && ( startsLine (gap n)
                   || expanded
                   || start + T.length raw > width && sep == " "
               )
        before = if wrap then boundary indent (gap n) else sep
        actual = if wrap then indent else start
        piece
          | not expanded = raw
          | otherwise = group ctx indent n
        end =
          if T.any (== '\n') piece
            then T.length (snd (T.breakOnEnd "\n" piece))
            else actual + T.length piece
      in
        (end, out <> before <> piece)

group :: Context -> Int -> Node -> Text
group ctx indent n =
  key n <> content <> boundary indent (closingGap n) <> close (key n)
  where
    rawRows = splitBefore (\x -> key x `elem` ["*", "|"]) (inside n)
    rows = zip rawRows $ case ctx of
      Patterns -> zipWith (flow ctx indent) columns rawRows
      Types -> typeRows indent columns (nestedPayloads (inside n)) (closingGap n) rawRows
    columns = (indent + 2) : repeat indent
    content = case rows of
      [] -> ""
      (r, body) : rs ->
        (if hasComments (firstGap r) then line (indent + 2) r else " ")
          <> body
          <> foldMap (\(xs, text) -> line indent xs <> text) rs

-- Group only consecutive single-line definitions of the same kind.
-- Headers and multiline definitions each form a group of their own.
data Kind
  = TypeDecl
  | EventDecl
  | InitDecl
  | ConstDecl
  | PatternDecl
  | PathDecl
  | GuardDecl
  deriving (Eq)

data Block = Block
  { output :: Text
  , trailing :: Gap
  , kind :: Maybe Kind
  , columns :: Maybe [Text]
  }

-- Use the same grouping and type layout inside declaration blocks as at top level.
declarationLayout :: DeclarationBlock -> Block
declarationLayout (DeclarationBlock opening entries closing) =
  Block body end Nothing Nothing
  where
    (start, notes) = case fst (nodes False opening) of
      [h, b] -> (headerStart h b, closingGap b)
      _ -> (T.stripEnd opening, emptyGap)
    prefix = Block "" notes Nothing Nothing
    -- Slices start at the name. Restore its column so a continuation
    -- aligned under a trailing comment stays attached to that comment.
    (_, defs) = mapAccumL entry (endColumn opening) entries
    entry col (text, d) =
      let source = spaces col <> text
      in  (endColumn source, block 2 (Just d) source)
    content = assemble 2 (prefix : defs)
    body = start <> (if T.null content then "" else "\n  " <> content) <> "\n}"
    end = readGap 1 (T.drop 1 closing)

block :: Int -> Maybe Definition -> Text -> Block
block indent def source = Block body end category cells
  where
    category
      | T.any (== '\n') body = Nothing
      | otherwise = case def of
          Just DefType {} -> Just TypeDecl
          Just DefEvent {} -> Just EventDecl
          Just DefInit {} -> Just InitDecl
          Just DefConst {} -> Just ConstDecl
          Just DefGuard {} -> Just GuardDecl
          Just DefPattern {} -> Just PatternDecl
          Just DefPath {} -> Just PathDecl
          Nothing -> Nothing
    (ns, end) = nodes ("__annotations" `T.isPrefixOf` source) source
    body = case def of
      Nothing -> case ns of
        [h, b] | key b == "{" -> header h b
        _ -> T.stripStart (line 0 ns <> "\n" <> flow Patterns 0 0 ns)
      Just (DefType t) -> typeLayout indent t end ns
      Just DefInit {}
        | name : rhs <- ns
        , not (fits Patterns 0 ns) ->
            key name <> line 2 rhs <> flow Patterns 2 2 rhs
        | otherwise -> flat Patterns ns
      Just (DefEvent _) -> eventLayout ns
      Just DefGuard {}
        | not (fits Patterns indent ns)
        , (lhs, eq : rhs) <- break ((== "=") . key) ns
        , not (hasComments (gap eq))
        , fits Patterns indent (lhs <> [eq]) ->
            flat Patterns (lhs <> [eq]) <> line depth rhs <> flow Patterns depth depth rhs
      Just d
        | not (fits Patterns indent ns) ->
            let
              (lhs, rhs) = break ((== "=") . key) ns
              rows = case d of
                DefPath {} -> splitBefore ((== "/") . key) rhs
                _ -> [rhs]
            in
              flow Patterns indent indent lhs
                <> foldMap (\r -> line depth r <> flow Patterns depth depth r) rows
      _ -> flow Patterns indent indent ns
    depth = indent + 2
    cells
      | T.any (== '\n') body = Nothing
      | otherwise = case def of
          Just (DefType _) -> case ns of
            n : eq : rest | key eq == "=" -> Just [key n, "= " <> flat Types rest]
            _ -> Nothing
          Just (DefEvent _) -> eventCells ns
          _ -> Nothing

assemble :: Int -> [Block] -> Text
assemble _ [] = ""
assemble indent (prefix : blocks) =
  T.stripStart
    (output prefix <> join (trailing prefix) (output prefix) blocks)
  where
    join notes prev [] = T.stripEnd (breakLine False indent (endColumn (spaces indent <> prev)) notes)
    join notes prev (x : xs) =
      let
        (run, rest) = collect x xs
        -- Different event arities can share a group but only compatible
        -- signatures have the same columns to align.
        compatible a b = fmap length (columns a) == fmap length (columns b)
        rendered = concatMap (align indent) (groupBy compatible run)
      in
        ( if T.null prev
            then boundary indent notes
            else breakLine True indent (endColumn (spaces indent <> prev)) notes
        )
          <> T.intercalate ("\n" <> spaces indent) rendered
          <> join (trailing (last run)) (last rendered) rest
    collect x (y : ys)
      | Just k <- kind x
      , kind y == Just k
      , lineBreaks (trailing x) < 2
      , not (hasComments (trailing x)) =
          let (more, rest) = collect y ys in (x : more, rest)
    collect x rest = ([x], rest)

align :: Int -> [Block] -> [Text]
align indent blocks
  | names : _ <- cols
  , withinSix (map T.length names)
  , all ((<= limit - indent) . T.length) padded =
      padded
  | otherwise = map output blocks
  where
    rows = [r | Just r <- map columns blocks]
    -- Allow one extra column for alignment when a group has inline guards.
    limit
      | any (any ("// " `T.isPrefixOf`)) cols = width + 1
      | otherwise = width
    cols = filter (any (not . T.null)) (transpose rows)
    pad col = map (T.justifyLeft (maximum (map T.length col)) ' ') col
    padded = map (T.stripEnd . T.unwords) (transpose (map pad cols))

withinSix :: [Int] -> Bool
withinSix [] = False
withinSix xs = maximum xs - minimum xs <= 6

headerStart :: Node -> Node -> Text
headerStart h b =
  key h <> (if hasComments (gap b) then boundary 0 (gap b) else " ") <> "{"

header :: Node -> Node -> Text
header h b = start <> entries True (endColumn start) (inside b)
  where
    start = headerStart h b
    qualifierWidth = maximum (0 : qualifierLengths (inside b))
    qualifierLengths (name : _ : rest) = T.length (key name) : qualifierLengths rest
    qualifierLengths _ = []
    entries _ col [] = T.stripEnd (breakLine False 2 col (closingGap b)) <> "\n}"
    entries first col (x : xs) =
      let
        (row, rest) = case (key h, xs) of
          ("__uses", file : more)
            | not (hasComments (gap file)) ->
                ([x {key = T.justifyLeft qualifierWidth ' ' (key x)}, file], more)
          (word, file : more) | word `elem` ["__imports", "__uses"] -> ([x, file], more)
          ("__atomics", eq : t : more) | key eq == "=" -> ([x, eq, t], more)
          _ -> ([x], xs)
        blank = not first && not (null (leadingComments (gap x)))
        text = breakLine blank 2 col (gap x) <> flow Types 2 2 row
      in
        text <> entries False (endColumn text) rest

typeLayout :: Int -> TypeDef -> Gap -> Row -> Text
typeLayout indent t end ns
  | null payloads && fits Types indent ns = flat Types ns
  | TypeTerm _ <- typeDefBody t
  , (term, notes@(_ : _ : _)) <- break annotation rhs
  , let owner = lhs <> term
  , fits Types indent owner =
      let body = flat Types owner
      in  renderAnnotations Types indent (indent + T.length body) body notes
  | otherwise =
      foldl render (flow Types indent indent lhs) (zip rows bodies)
  where
    (lhs, rhs) = break ((== "=") . key) ns
    rows = splitBefore (\n -> key n `elem` ["|", "*"]) rhs
    payloads = case typeDefBody t of
      TypeSum vs -> [nameText name | Variant name (Just _) _ <- vs]
      _ -> []
    depth = indent + 2
    bodies = typeRows depth (repeat depth) payloads end rows
    render acc (r, body) =
      acc <> breakLine False depth (endColumn acc) (firstGap r) <> body

-- A nested expression starts after "( " on its first row. Later rows
-- start at the operator, just like every row of a top-level definition.
typeRows :: Int -> [Int] -> [Text] -> Gap -> [Row] -> [Text]
typeRows indent columns payloads end rows
  | any (any ((== "*") . key)) rows
  , _ : _ : _ <- annotated
  , all (\(lhs, notes) -> fits Types 0 lhs && all (fits Types 0 . pure) notes) cells
  , and (zipWith3 fitsRow columns aligned gaps) =
      aligned
  | otherwise =
      zipWith (flow Types indent) columns (alignVariants indent payloads end rows)
  where
    cells = map (break annotation) rows
    annotated =
      [col + T.length (flat Types lhs) | (col, (lhs, _ : _)) <- zip columns cells]
    column = maximum annotated + 1
    gaps = map firstGap (drop 1 rows) <> [end]
    aligned = zipWith render columns cells
    render col (lhs, notes) = body <> snd (foldl append (bodyEnd, "") groups)
      where
        body = flat Types lhs
        bodyEnd = col + T.length body
        -- Apply ordinary wrapping before alignment so a second format
        -- pass sees the same annotation lines.
        original = splitBefore (startsLine . gap) notes
        groups
          | all (fits Types (bodyEnd + 1)) original = original
          | otherwise = map pure notes
        append (prev, acc) ns =
          let
            before
              | T.null acc && not (startsLine (firstGap ns)) = spaces (column - prev)
              | otherwise = breakLine False column prev (firstGap ns)
            text = flat Types ns
          in
            (column + T.length text, acc <> before <> text)
    fitsRow col body g =
      let
        text = spaces col <> body
        suffix = T.takeWhile (/= '\n') (breakLine False indent (endColumn text) g)
      in
        all ((<= width) . T.length) (T.lines (text <> suffix))

alignVariants :: Int -> [Text] -> Gap -> [Row] -> [Row]
alignVariants indent payloads end rows
  | not (null payloads) && not payloadsAligned = rows
  | any isBar rows
  , _ : _ : _ <- annotated
  , and (zipWith fitsAnnotated aligned gaps) =
      aligned
  | otherwise = padded
  where
    lengths = map T.length payloads
    target = maximum (0 : lengths)
    padded = map pad rows
    payloadsAligned = withinSix lengths && all ((<= width) . rowEnd) padded
    isBar (op : _) = key op == "|"
    isBar [] = False
    -- The first variant of a nested sum follows "( " instead of "= ".
    rowEnd r =
      let leading = case r of op : _ | key op `elem` ["=", "|"] -> 0; _ -> 2
      in  indent + leading + T.length (flat Types r)
    -- Only the first annotation on each variant participates.
    cells = map (break annotation) padded
    annotated = [rowEnd lhs | (lhs, _ : _) <- cells]
    column = maximum annotated + if null payloads then 2 else 1
    aligned = map alignNote cells
    alignNote (lhs, []) = lhs
    alignNote (lhs, note : rest) =
      let extra = spaces (column - rowEnd lhs - 1)
      in  lhs <> (note {key = extra <> key note} : rest)
    gaps = map firstGap (drop 1 rows) <> [end]
    fitsAnnotated r g =
      let
        col = rowEnd r
        suffix = T.takeWhile (/= '\n') (breakLine False indent col g)
      in
        fits Types 0 r && col + T.length suffix <= width
    pad (op : rest) | key op `elem` ["=", "|"] = op : pad rest
    pad row@(v : rest)
      | key v `elem` payloads && fits Types 0 row =
          v {key = T.justifyLeft target ' ' (key v)} : rest
    pad row = row

-- Bracketed arguments are single nodes, so only commas between
-- inputs occur at this level.
inputCells :: Row -> [Row]
inputCells [] = []
inputCells ns = let (a, b) = break ((== ",") . key) ns in a : inputCells (drop 1 b)

eventHeading :: Row -> Text
eventHeading (name : args@(op : rest)) =
  key name <> breakLine False 2 (T.length (key name)) (gap op) <> rows
  where
    -- Only the last top-level dot separates bindings from input types.
    (namesRev, suffix) = break ((== ".") . key) (reverse rest)
    types = reverse (drop 1 suffix)
    bindings = reverse namesRev
    bindingRow = take 1 suffix <> bindings
    cells = inputCells types
    rows
      | [_] <- cells
      , not (any commented rest)
      , not (any (multiline . pure) types)
      , T.length compact + 2 <= width =
          compact
      | any commented rest || any (not . fits Patterns 5) cells =
          let top = inputRow 2 (op : types)
          in  top
                <> breakLine False 3 (endColumn ("  " <> top)) (firstGap bindingRow)
                <> inputRow 3 bindingRow
      | otherwise =
          renderInputRows
            (zip (map (flat Patterns) cells) (map (flat Patterns) (inputCells bindings)))
    -- Keep comments and expanded constructors attached to their input.
    inputRow col ns
      | col + T.length (flat Patterns ns) > width
      , first : more <- splitBefore ((== ",") . key) ns =
          flow Patterns 2 col first
            <> foldMap (\r -> line 3 r <> flow Patterns 2 3 r) more
      | otherwise = flow Patterns 2 col ns
    compact = flat Patterns args
    commented n = hasComments (gap n) || hasComments (closingGap n) || any commented (inside n)
eventHeading ns = flat Patterns ns

eventCells :: Row -> Maybe [Text]
eventCells ns = case break ((== "::") . key) ns of
  (name : args, op : rest)
    | (from, arrow : to) <- break ((== "->") . key) rest
    , all (\x -> key x `notElem` ["::", "->", "=>", "//"]) to ->
        let (source, condition) = break ((== "//") . key) from
        in  Just
              ( [key name]
                  <> [flat Patterns args | not (null args)]
                  <> [flat Patterns (op : source), flat Patterns condition, flat Patterns (arrow : to)]
              )
  _ -> Nothing

eventLayout :: Row -> Text
eventLayout ns
  | any ((== ",") . key) headRow = renderTransitions
  | _ : _ : _ <- transitions = renderTransitions
  | _ : _ : _ <- filter isBranch body = renderTransitions
  | fits Patterns 0 ns = flat Patterns ns
  | _ : _ : _ <- headRow = renderTransitions
  | first : rest@(_ : _) <- clauses ns
  , any ((== "::") . key) first
  , fits Patterns 0 first
  , validClause first
  , all validContinuation rest =
      renderClauses 0 (flat Patterns first) rest
  | otherwise = renderTransitions
  where
    (headRow, body) = break ((== "::") . key) ns
    transitions = splitBefore ((== "::") . key) body
    isBranch = (== "=>") . key
    heading = eventHeading headRow
    renderTransitions = renderGroup transition heading transitions
    -- A shared path starts a fresh group. Each branch can wrap independently.
    transition r = case splitBefore isBranch r of
      path : branches@(_ : _ : _) ->
        renderGroup renderPart (flow Patterns 2 2 path) branches
      _ -> renderPart r
    renderPart r = case transitionRows r of
      [] -> ""
      row : rows -> renderClauses 2 (flow Patterns 2 2 row) rows
    renderClauses col prefix = go prefix . alignArrows (flow Patterns 2 2)
      where
        go acc [] = acc
        go acc partsLeft@(part : rest)
          | (notes@(_ : _ : _), more) <- span (all annotation . fst) partsLeft =
              let
                end = endColumn (spaces col <> acc)
                base = if T.any (== '\n') acc then 2 else col
              in
                go (renderAnnotations Patterns base end acc (concatMap fst notes)) more
          | otherwise = go (appendClause acc part) rest
    appendClause acc (r, bodyText) =
      let
        notes = firstGap r
        before = case r of
          n : _
            | key n == "//" ->
                breakLine
                  (lineBreaks notes > 1 && null (leadingComments notes))
                  2
                  (endColumn acc)
                  notes
          _ -> line 2 r
      in
        acc <> before <> bodyText
    -- Only plain transitions can group, but any single-line branch can.
    plain r = map key (filter operator r) == ["->"]
    renderGroup layout prefix = snd . foldl appendPart (Nothing, prefix) . alignArrows layout
    appendPart (previous, acc) (r, bodyText) =
      let
        startsSource = any isBranch (take 1 r)
        -- Keep consecutive sources together even when their ending wraps.
        continuesGroup = startsSource && not (any ((== "->") . key) r)
        simple = (startsSource || plain r) && not (T.any (== '\n') bodyText)
        notes = firstGap r
        blank = case previous of
          Nothing -> False
          Just (_, True) -> False
          Just (wasSimple, False) ->
            not (wasSimple && simple && null (leadingComments notes))
              || (plain r && lineBreaks notes > 1)
      in
        ( Just (simple, continuesGroup)
        , acc <> breakLine blank 2 (endColumn acc) notes <> bodyText
        )
    alignArrows _ [] = []
    alignArrows layout (r : rs)
      | eligible r =
          let
            (more, rest) = span continues rs
            rows = r : more
            cells = map arrowCells rows
            col = maximum (map (T.length . fst) cells)
            padded = [T.justifyLeft col ' ' lhs <> " " <> rhs | (lhs, rhs) <- cells]
            outputRows
              | all ((<= width - 2) . T.length) padded = padded
              | otherwise = map (flat Patterns) rows
          in
            zip rows outputRows <> alignArrows layout rest
      | otherwise = (r, layout r) : alignArrows layout rs
      where
        eligible row@(n : rest) = elem (key n) ["::", "//"] && plain rest && fits Patterns 2 row
        eligible [] = False
        continues row =
          let notes = firstGap row
          in  lineBreaks notes < 2 && null (leadingComments notes) && eligible row
        -- A quoted "->" stays inside its operand.
        arrowCells row =
          let (lhs, rhs) = break ((== "->") . key) row
          in  (flat Patterns lhs, flat Patterns rhs)
    transitionRows r
      | fits Patterns 2 r && not (any annotation r) = [r]
      | otherwise = concatMap wrapClause (clauses r)
    wrapClause row
      | validContinuation row = [row]
      | otherwise = splitBefore operator row
    -- Keep an existing clause on one line, including an inline guard.
    -- A shared path and its branch may share a line only with the target.
    validContinuation [] = False
    validContinuation row@(n : rest) =
      (key n == "::" || operator n)
        && validClause row
        && (fits Patterns 2 row || not (any operator rest))
    validClause [n] | annotation n = True
    validClause row =
      not (any annotation row)
        && (not (has "::" && has "=>") || has "->")
      where
        has word = any ((== word) . key) row
    -- Separate each annotation in a list without changing how a lone
    -- annotation on a different transition wraps.
    clauses = collect []
      where
        collect acc [] = flush acc []
        collect acc remaining@(x : y : _)
          | annotation x && annotation y =
              let (notes, rest) = span annotation remaining
              in  flush acc (map pure notes <> collect [] rest)
        collect acc (n : rest)
          | startsLine (gap n) && (key n == "::" || operator n) =
              flush acc (collect [n] rest)
          | otherwise = collect (n : acc) rest
        flush [] rest = rest
        flush acc rest = reverse acc : rest
    operator n = key n `elem` ["=>", "//", "->", ">>"] || annotation n
