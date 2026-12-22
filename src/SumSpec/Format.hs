{-# LANGUAGE OverloadedStrings #-}

-- | Layout for source files. Unlike the diagnostic pretty printer this
-- keeps the spelling of tokens, parentheses and the trivia between them.
module SumSpec.Format (formatSpec) where

import Data.Char (isAlphaNum, isAsciiLower, isSpace)
import Data.List (mapAccumL, transpose)
import Data.Text (Text)
import Data.Text qualified as T
import SumSpec.Parser
import SumSpec.Pretty (renderSpec)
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
    headers = length chunks - length (specDefinitions spec)
    kinds = replicate headers Nothing <> map Just (specDefinitions spec)
    blocks = zipWith block kinds chunks
    result = T.stripEnd (assemble blocks) <> "\n"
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
data Node = Node {key :: Text, gap :: Text, inside :: [Node], closingGap :: Text}

type Row = [Node]

close :: Text -> Text
close "(" = ")"
close "[" = "]"
close "{" = "}"
close _ = ""

-- The parser has already validated each slice. Keep strings and annotation
-- arguments opaque, including any brackets or comment markers inside them.
nodes :: Bool -> Text -> (Row, Text)
nodes declarations source = let (ns, g, _) = scan source in (ns, g)
  where
    scan s =
      let (g, rest) = trivia s
      in  case T.uncons rest of
            Nothing -> ([], g, "")
            Just (c, cs) | c `elem` (")]}" :: String) -> ([], g, cs)
            _ ->
              let
                (k, after) = token rest
                (children, end, next) = if T.null (close k) then ([], "", after) else scan after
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
      | op `elem` ["::", "=>", "->", "//", ">>", "==", "!=", "<=", ">="] = T.splitAt 2 s
      | c == '@' || c == '#' =
          let
            (name, r) = T.span ident (T.drop 1 s)
            prefix = T.cons c name
          in
            if c == '@' && not declarations
              then case scanArguments (T.unpack r) of
                Right (n, _) ->
                  let (args, after) = T.splitAt n r
                  in  (T.unwords (filter (not . T.null) [prefix, T.strip args]), after)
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

-- Render a forced line boundary. The first comment on the same line
-- stays with the preceding token. Blank lines separate comment groups.
boundary :: Int -> Text -> Text
boundary indent g = case T.splitOn "\n" g of
  first : rest ->
    let
      inline = if T.null (T.strip first) then "" else "  " <> T.strip first
      go [] = "\n" <> spaces indent
      go [""] = go []
      go (x : xs)
        | T.null x = "\n" <> go (dropWhile T.null xs)
        | otherwise = "\n" <> spaces indent <> x <> go xs
    in
      inline <> go (map T.strip rest)
  [] -> ""

broken :: Text -> Bool
broken g = T.any (== '\n') g || "--" `T.isInfixOf` g

firstGap :: Row -> Text
firstGap [] = ""
firstGap (n : _) = gap n

line :: Int -> Row -> Text
line i = boundary i . firstGap

data Context = Types | Patterns deriving (Eq)

-- Whether two tokens touch depends on the grammar. In a type, parentheses
-- introduce a payload. In a pattern they usually apply a constructor.
separator :: Context -> Text -> Text -> Text
separator ctx prev k
  | T.null prev || k `elem` [".", ",", "'"] || prev == "." = ""
  | "#" `T.isPrefixOf` k && prev `notElem` ["each", "*", "|", ",", "=>", "::", "->"] =
      ""
  | ctx == Patterns
      && k `elem` ["(", "["]
      && (endsName || prev == "[")
      && prev `notElem` ["not", "and", "or", "in"] =
      ""
  | otherwise = " "
  where
    endsName = maybe False (isAlphaNum . snd) (T.unsnoc prev)

-- Signs before a list update or a negative literal are prefixes.
parts :: Context -> Row -> [(Text, Node)]
parts ctx = snd . mapAccumL step ("", False)
  where
    step (prev, tight) n =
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
        sep = if tight then "" else separator ctx prev k
      in
        ((k, prefix), (sep, n))

flat :: Context -> Row -> Text
flat ctx =
  foldMap (\(sep, n) -> sep <> key n <> flat ctx (inside n) <> close (key n))
    . parts ctx

multiline :: Row -> Bool
multiline ns = any (broken . gap) (drop 1 ns) || any nested ns
  where
    nested n =
      broken (firstGap (inside n))
        || multiline (inside n)
        || broken (closingGap n)
        || T.any (== '\n') (key n)

fits :: Context -> Int -> Row -> Bool
fits ctx col ns =
  not (multiline ns)
    && (ctx /= Types || not (any nestedSum ns))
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

-- Render a side of a transition, a payload or a nested expression.
-- 'base' is the enclosing operator's indentation, 'col' the start column.
flow :: Context -> Int -> Int -> Row -> Text
flow ctx base col ns
  | fits ctx col ns = flat ctx ns
  | first : more@(_ : _) <- splitBefore split ns =
      flow ctx base col first <> foldMap continuation more
  | otherwise = snd (foldl emit (col, "") (parts ctx ns))
  where
    split n = key n `elem` ["*", "|", "/", "and", "or", ">>"] || "@" `T.isPrefixOf` key n
    continuation row = line (base + 2) row <> flow ctx (base + 2) (base + 2) row
    emit (pos, out) (sep, n) =
      let
        k = key n
        body = inside n
        raw = flat ctx [n]
        start = pos + T.length sep
        expanded = not (T.null (close k)) && not (fits ctx start [n])
        hanging =
          expanded
            && (broken (firstGap body) || ctx == Patterns && base == 0 && not (broken (gap n)))
        indent = base + if hanging then 2 else 4
        wrap =
          not (T.null out)
            && ( broken (gap n)
                   || expanded && not hanging
                   || start + T.length raw > width && sep == " " && not expanded
               )
        before = if wrap then boundary indent (gap n) else sep
        actual = if wrap then indent else start
        piece
          | not expanded = raw
          | otherwise = group ctx indent hanging n
        end =
          if T.any (== '\n') piece
            then T.length (snd (T.breakOnEnd "\n" piece))
            else actual + T.length piece
      in
        (end, out <> before <> piece)

group :: Context -> Int -> Bool -> Node -> Text
group ctx indent hanging n =
  key n <> content <> boundary indent (closingGap n) <> close (key n)
  where
    rawRows = splitBefore (\x -> key x `elem` ["*", "|"]) (inside n)
    rows = case ctx of
      Patterns -> rawRows
      Types -> alignVariants indent (nestedPayloads (inside n)) rawRows
    content = case rows of
      [] -> ""
      r : rs ->
        (if hanging || broken (firstGap r) then line (indent + 2) r else " ")
          <> flow ctx indent (indent + 2) r
          <> foldMap (\xs -> line indent xs <> flow ctx indent indent xs) rs

-- Each block owns the whitespace up to the next declaration.
data Block = Block {output :: Text, trailing :: Text, columns :: Maybe (Context, [Text])}

block :: Maybe Definition -> Text -> Block
block def source = Block body end cells
  where
    (ns, end) = nodes ("__annotations" `T.isPrefixOf` source) source
    body = case def of
      Nothing -> case ns of
        [h, b] | key b == "{" -> header h b
        _ -> T.stripStart (line 0 ns <> flow Patterns 0 0 ns)
      Just (DefType t) -> typeLayout t ns
      Just (DefEvent _) -> eventLayout ns
      Just (DefPattern _)
        | not (fits Patterns 0 ns) ->
            let (lhs, rhs) = break ((== "=") . key) ns
            in  flow Patterns 0 0 lhs <> line 2 rhs <> flow Patterns 2 2 rhs
      _ -> flow Patterns 0 0 ns
    cells
      | T.any (== '\n') body = Nothing
      | otherwise = case def of
          Just (DefType _) -> case ns of
            n : eq : rest | key eq == "=" -> Just (Types, [key n, "= " <> flat Types rest])
            _ -> Nothing
          Just (DefEvent _) -> eventCells ns
          _ -> Nothing

assemble :: [Block] -> Text
assemble [] = ""
assemble (b : bs) = T.stripStart (output b <> join (trailing b) (output b) bs)
  where
    join g _ [] = T.stripEnd (boundary 0 g)
    join g previous (x : xs) =
      let
        (others, rest) = collect x xs
        run = x : others
        blank = not (T.null previous) && (T.any (== '\n') previous || T.any (== '\n') (output x))
        gapText = if blank then separate g else g
        render row txt = txt <> join (trailing row) txt rest
        draw [row] [txt] = render row txt
        draw (row : rows) (txt : texts) = txt <> boundary 0 (trailing row) <> draw rows texts
        draw _ _ = ""
      in
        boundary 0 gapText <> draw run (align run)
    -- Keep a trailing comment and its continuation lines together.
    separate g = case map T.strip (T.splitOn "\n" g) of
      first : rest ->
        let (attached, after) = if T.null first then ([], rest) else span (not . T.null) rest
        in  T.intercalate "\n" (first : attached)
              <> "\n\n"
              <> T.intercalate "\n" (dropWhile T.null after)
      [] -> g
    collect x (y : ys)
      | Just (a, u) <- columns x
      , Just (b', v) <- columns y
      , a == b'
      , length u == length v
      , T.count "\n" (trailing x) < 2
      , not ("--" `T.isInfixOf` trailing x) =
          let (zs, rest) = collect y ys in (y : zs, rest)
    collect _ rest = ([], rest)

align :: [Block] -> [Text]
align blocks
  | (names : _) <- cols
  , withinSix (map T.length names)
  , all ((<= width) . T.length) padded =
      padded
  | otherwise = map output blocks
  where
    rows = [r | Block _ _ (Just (_, r)) <- blocks]
    cols = transpose rows
    sizes = map (maximum . map T.length) cols
    padded = map (T.stripEnd . T.unwords . zipWith (\n -> T.justifyLeft n ' ') sizes) rows

withinSix :: [Int] -> Bool
withinSix [] = False
withinSix xs = maximum xs - minimum xs <= 6

header :: Node -> Node -> Text
header h b =
  key h
    <> opening
    <> "{"
    <> entries (inside b)
    <> T.stripEnd (boundary 2 (closingGap b))
    <> "\n"
    <> "}"
  where
    opening = if broken (gap b) then boundary 0 (gap b) else " "
    entries [] = ""
    entries (x : xs) =
      let (row, rest) = case (key h, xs) of
            ("__imports", file : more) -> ([x, file], more)
            ("__atomics", eq : t : more) | key eq == "=" -> ([x, eq, t], more)
            _ -> ([x], xs)
      in  line 2 row <> flow Types 2 2 row <> entries rest

typeLayout :: TypeDef -> Row -> Text
typeLayout t ns
  | null payloads && fits Types 0 ns = flat Types ns
  | otherwise = flow Types 0 0 lhs <> foldMap render (alignVariants 2 payloads rows)
  where
    (lhs, rhs) = break ((== "=") . key) ns
    rows = splitBefore (\n -> key n `elem` ["|", "*"]) rhs
    payloads = case typeDefBody t of
      TypeSum vs -> [nameText name | Variant name (Just _) _ <- vs]
      _ -> []
    render r = line 2 r <> flow Types 2 2 r

alignVariants :: Int -> [Text] -> [Row] -> [Row]
alignVariants indent payloads rows
  | withinSix lengths && all fitsRow padded = padded
  | otherwise = rows
  where
    lengths = map T.length payloads
    target = maximum (0 : lengths)
    padded = map pad rows
    fitsRow r =
      let leading = case r of op : _ | key op `elem` ["=", "|"] -> 0; _ -> 2
      in  indent + leading + T.length (flat Types r) <= width
    pad (op : rest) | key op `elem` ["=", "|"] = op : pad rest
    pad row@(v : rest)
      | key v `elem` payloads && fits Types 0 row =
          v {key = T.justifyLeft target ' ' (key v)} : rest
    pad row = row

-- Event inputs start with a type path or an update. A dotted component,
-- key, argument group or binding continues the current input.
inputs :: Row -> [Row]
inputs [] = []
inputs (x : xs) = go [x] xs
  where
    go acc [] = [reverse acc]
    go acc@(prev : _) (y : ys)
      | key prev `elem` [".", "+", "-"]
          || key y `elem` [".", "(", "["]
          || "#" `T.isPrefixOf` key y =
          go (y : acc) ys
    go acc ys = reverse acc : inputs ys

eventCells :: Row -> Maybe (Context, [Text])
eventCells ns = case break ((== "::") . key) ns of
  (name : args, op : rest)
    | (from, arrow : to) <- break ((== "->") . key) rest
    , all (\x -> key x `notElem` ["::", "->", "=>", "//"]) to ->
        Just
          ( Patterns
          , [key name]
              <> map (flat Patterns) (inputs args)
              <> [key op <> " " <> flat Patterns from, key arrow <> " " <> flat Patterns to]
          )
  _ -> Nothing

eventLayout :: Row -> Text
eventLayout ns
  | fits Patterns 0 ns = flat Patterns ns
  | otherwise = heading <> foldMap transition (splitBefore ((== "::") . key) body)
  where
    (headRow, body) = break ((== "::") . key) ns
    heading = case headRow of
      name : args
        | not (fits Patterns 0 headRow) ->
            key name <> foldMap render (inputs args)
      _ -> flat Patterns headRow
    render r = line 2 r <> flow Patterns 2 2 r
    transition r
      | fits Patterns 2 r && not (any annotation r) = render r
      | otherwise =
          foldMap render (splitBefore startsLine r)
    startsLine n = key n `elem` ["=>", "//", "->", ">>"] || annotation n
    annotation n = "@" `T.isPrefixOf` key n
