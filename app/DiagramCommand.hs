{-# LANGUAGE OverloadedStrings #-}

module DiagramCommand (runDiagram, diagramUsage) where

import Control.Exception (IOException, bracketOnError, try)
import Control.Monad (forM, when)
import Data.Char (isControl, ord)
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.List (find)
import Data.Map.Strict qualified as M
import Data.Maybe (maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import OverviewViewer (viewerScript, viewerStyle)
import SumSpec
import SumSpec.Diagram
import System.Directory (removeFile, renameFile)
import System.Exit (ExitCode (..), die, exitFailure)
import System.FilePath (takeBaseName)
import System.IO
  ( hClose
  , hPutStr
  , hSetEncoding
  , openTempFileWithDefaultPermissions
  , stderr
  , utf8
  )
import System.Process (readProcessWithExitCode)
import Text.Megaparsec (sourcePosPretty)

diagramUsage :: String
diagramUsage =
  "usage: sumspec diagram FILE [--scope PATH] [--format svg|mermaid|dot]"

data Output = Report | Overview Format | Focused Text Format

data Format = Svg | Mermaid | Dot

runDiagram :: [String] -> IO ()
runDiagram (file : args) = do
  output <- maybe (die diagramUsage) pure (parseOutput args)
  loaded <- try (loadSpec file)
  Loaded source parsed imports <- either (die . showIO) pure loaded
  spec <- case parsed of
    Left err -> hPutStr stderr (renderParseError err) >> exitFailure
    Right value -> pure value
  let diagnostics = checkSpecWith imports file source spec
  hPutStr stderr (renderCheckErrors source diagnostics)
  when (hasErrors diagnostics) exitFailure
  let
    diagram = buildDiagram (importedBases imports) spec
    flows = diagramWorkflows diagram
    limitations = diagramLimitations diagram
    overviewDot = renderOverviewDot False diagram
    available = T.unlines (map workflowScope flows)
    warnings =
      [ T.pack (sourcePosPretty (errorPos diagnostic)) <> " — " <> errorMessage diagnostic
      | diagnostic <- diagnostics
      , errorSeverity diagnostic == Warning
      ]
  case output of
    Report -> do
      overview <-
        namespaceSvg "overview" <$> renderSvg "the overview" (renderOverviewDot True diagram)
      graphics <- forM (numbered flows) $ \(identifier, flow) ->
        namespaceSvg identifier <$> renderSvg (workflowScope flow) (renderDot flow)
      let destination = takeBaseName file <> "-diagrams.html"
      result <-
        try
          (writeReport destination (report file diagram warnings overview (zip flows graphics)))
      either (die . showIO) pure result
      putStrLn destination
    Overview format -> do
      mapM_ (T.hPutStrLn stderr) (nubOrd (limitations <> concatMap workflowIssues flows))
      case format of
        Svg -> renderSvg "the overview" overviewDot >>= T.putStrLn
        Mermaid -> T.putStr (renderOverviewMermaid diagram)
        Dot -> T.putStr overviewDot
    Focused scope format -> case find ((== scope) . workflowScope) flows of
      Nothing ->
        die
          ( T.unpack
              ("Unknown workflow scope " <> scope <> ".\nAvailable scopes:\n" <> available)
          )
      Just flow
        | not (null (workflowIssues flow)) ->
            die
              ( T.unpack
                  ( "Cannot export the full workflow "
                      <> scope
                      <> ".\n"
                      <> T.unlines (workflowIssues flow)
                  )
              )
        | otherwise -> case format of
            Svg -> renderSvg scope (renderDot flow) >>= T.putStrLn
            Mermaid -> T.putStr (renderMermaid flow)
            Dot -> T.putStr (renderDot flow)
  where
    showIO :: IOException -> String
    showIO e = "sumspec diagram: " <> show e
runDiagram [] = die diagramUsage

parseOutput :: [String] -> Maybe Output
parseOutput [] = Just Report
parseOutput ["--format", name] = Overview <$> parseFormat name
parseOutput ["--scope", scope] = Just (Focused (T.pack scope) Svg)
parseOutput ["--scope", scope, "--format", name] = Focused (T.pack scope) <$> parseFormat name
parseOutput ["--format", name, "--scope", scope] = Focused (T.pack scope) <$> parseFormat name
parseOutput _ = Nothing

parseFormat :: String -> Maybe Format
parseFormat "svg" = Just Svg
parseFormat "mermaid" = Just Mermaid
parseFormat "dot" = Just Dot
parseFormat _ = Nothing

writeReport :: FilePath -> Text -> IO ()
writeReport path contents =
  bracketOnError
    (openTempFileWithDefaultPermissions "." ".sumspec-diagrams.html")
    (\(temp, handle) -> hClose handle >> removeFile temp)
    ( \(temp, handle) -> do
        hSetEncoding handle utf8
        T.hPutStr handle contents
        hClose handle
        renameFile temp path
    )

renderSvg :: Text -> Text -> IO Text
renderSvg label source = do
  result <- try (readProcessWithExitCode "dot" ["-Tsvg"] (T.unpack source))
  case result of
    Left e ->
      die
        ( "Could not run Graphviz (dot). Install Graphviz and make dot available on PATH.\n"
            <> show (e :: IOException)
        )
    Right (ExitFailure _, _, err) ->
      die ("Graphviz could not render " <> T.unpack label <> ":\n" <> err)
    Right (ExitSuccess, out, _) -> case T.breakOn "<svg" (T.pack out) of
      (_, svg) | "</svg>" `T.isInfixOf` svg -> pure svg
      _ -> die "Graphviz returned no SVG."

namespaceSvg :: Text -> Text -> Text
namespaceSvg prefix = T.replace " id=\"" (" id=\"" <> prefix <> "-")

nodes :: Workflow -> [(State, Text)]
nodes flow = zip states ["s" <> T.pack (show n) | n <- [(0 :: Int) ..]]
  where
    states =
      nubOrd
        ( map VariantState (workflowStates flow)
            <> concatMap (\e -> [edgeFrom e, edgeTo e]) (workflowEdges flow)
        )

stateLabel :: State -> Text
stateLabel = \case
  VariantState v -> readable v
  AnyState -> "Any state"
  Absent -> "Absent"
  AnyOrAbsent -> "Any state or absent"

edgeLabel :: Edge -> Text
edgeLabel edge = edgeEvent edge <> maybe "" ("\n" <>) (edgeCondition edge)

renderDot :: Workflow -> Text
renderDot flow = T.unlines (dotHeader <> dotWorkflow "" True flow <> ["}"])

dotHeader :: [Text]
dotHeader =
  [ "digraph workflows {"
  , "  graph [rankdir=LR, compound=true, bgcolor=transparent, pad=0.25, nodesep=0.45, ranksep=0.65];"
  , "  node [shape=box, style=\"rounded,filled\", color=\"#9aabc3\", fillcolor=\"#eff5ff\", fontcolor=\"#14253d\", fontname=\"sans-serif\", margin=\"0.16,0.10\"];"
  , "  edge [color=\"#516580\", fontcolor=\"#14253d\", fontname=\"sans-serif\", fontsize=11];"
  ]

dotWorkflow :: Text -> Bool -> Workflow -> [Text]
dotWorkflow prefix detailed flow =
  [ "  " <> prefix <> identifier <> " [label=" <> quote (stateLabel s) <> style s <> "];"
  | (s, identifier) <- states
  ]
    <> [ "  "
           <> prefix
           <> "start [shape=point, label=\"\", color=\"#516580\"];\n  "
           <> prefix
           <> "start -> "
           <> identifier
           <> ";"
       | s <- maybeToList (workflowInitial flow)
       , identifier <- nodeId (VariantState s)
       ]
    <> [ "  "
           <> a
           <> " -> "
           <> b
           <> " [label="
           <> quote (if detailed then edgeLabel e else edgeEvent e)
           <> ", tooltip="
           <> quote (edgeLocation e)
           <> "];"
       | e <- if detailed then workflowEdges flow else overviewEdges flow
       , a <- nodeId (edgeFrom e)
       , b <- nodeId (edgeTo e)
       ]
  where
    states = nodes flow
    nodeId s = map (prefix <>) (maybeToList (lookup s states))
    style (VariantState _) = ""
    style _ = ", style=\"rounded,dashed\", fillcolor=white"

overviewEdges :: Workflow -> [Edge]
overviewEdges = nubOrdOn (\e -> (edgeFrom e, edgeTo e, edgeEvent e)) . workflowEdges

quote :: Text -> Text
quote t = "\"" <> T.concatMap escapeDot t <> "\""
  where
    escapeDot '\\' = "\\\\"
    escapeDot '"' = "\\\""
    escapeDot '\n' = "\\n"
    escapeDot c = if isControl c then " " else T.singleton c

mermaidEscape :: Text -> Text
mermaidEscape = T.concatMap $ \c ->
  if isControl c || c `elem` ("\"#%:;<>[]{}&|`\\" :: String)
    then "#" <> T.pack (show (ord c)) <> ";"
    else T.singleton c

renderMermaid :: Workflow -> Text
renderMermaid flow =
  T.unlines $
    ["stateDiagram-v2", "    direction LR"]
      <> [ "    state \"" <> mermaidEscape (stateLabel s) <> "\" as " <> identifier
         | (s, identifier) <- states
         ]
      <> [ "    [*] --> " <> identifier
         | s <- maybeToList (workflowInitial flow)
         , identifier <- nodeId (VariantState s)
         ]
      <> concat
        [ [ "    %% "
              <> T.unwords (T.words (edgeLocation e <> " " <> edgeSource e <> " -> " <> edgeTarget e))
          , "    "
              <> a
              <> " --> "
              <> b
              <> ": "
              <> mermaidEscape (T.replace "\n" " — " (edgeLabel e))
          ]
        | e <- workflowEdges flow
        , a <- nodeId (edgeFrom e)
        , b <- nodeId (edgeTo e)
        ]
  where
    states = nodes flow
    nodeId s = maybeToList (lookup s states)

-- These event nodes connect mentions of the same event across workflows.
-- An undirected link denotes participation, without ordering the effects.
overviewEvents :: Diagram -> [(Text, DiagramEvent, M.Map Text Bool)]
overviewEvents diagram =
  [ (identifier, event, effects)
  | (identifier, event) <- zip (identifiers "event") (diagramEvents diagram)
  , let
      branches = map diagramBranchScopes (diagramEventBranches event)
      effects = M.fromListWith (||) (concat branches)
  , M.size effects > 1 || any (not . any snd) branches
  ]

overviewGroups :: Diagram -> [(Text, Text, Workflow)]
overviewGroups diagram = zip3 (identifiers "group") (identifiers "workflow-") (diagramWorkflows diagram)

overviewTitle :: Diagram -> Workflow -> Text
overviewTitle diagram flow = heading <> if null (workflowIssues flow) then "" else " (partial)"
  where
    title = workflowTitle flow
    heading
      | length [() | other <- diagramWorkflows diagram, workflowTitle other == title] > 1 =
          title <> " (" <> workflowScope flow <> ")"
      | otherwise = title

renderOverviewDot :: Bool -> Diagram -> Text
renderOverviewDot linked diagram =
  T.unlines $
    dotHeader
      <> ["  graph [rankdir=TB];"]
      <> concat
        [ [ "  subgraph cluster_" <> group <> " {"
          , "  graph [label="
              <> quote (overviewTitle diagram flow)
              <> ", labeljust=l, style=\"rounded,filled\", color=\"#a3b5cd\", fillcolor=\"#f6f9fd\", fontname=\"sans-serif\""
              <> url section
              <> "];"
          , "  " <> group <> "_anchor [shape=point, width=0, label=\"\", style=invis];"
          ]
            <> ["  node [URL=" <> quote ("#" <> section) <> "];" | linked]
            <> dotWorkflow (group <> "_") False flow
            <> ["  }"]
        | (group, section, flow) <- overviewGroups diagram
        ]
      <> concat
        [ [ "  "
              <> identifier
              <> " [shape=oval, label="
              <> quote (diagramEventName event)
              <> ", fillcolor=\"#fff4dc\", color=\"#c39955\""
              <> url identifier
              <> "];"
          ]
            <> [ "  "
                   <> identifier
                   <> " -> "
                   <> group
                   <> "_anchor [lhead=cluster_"
                   <> group
                   <> ", style=dashed, arrowhead=none, tooltip="
                   <> quote (if known then "Event in this workflow" else "Effect details are unspecified")
                   <> "];"
               | (group, _, flow) <- overviewGroups diagram
               , known <- maybeToList (M.lookup (workflowScope flow) effects)
               ]
        | (identifier, event, effects) <- overviewEvents diagram
        ]
      <> [ "  empty [label=\"No state workflows or events\"];"
         | null (diagramWorkflows diagram) && null (diagramEvents diagram)
         ]
      <> ["}"]
  where
    url identifier = if linked then ", URL=" <> quote ("#" <> identifier) else ""

renderOverviewMermaid :: Diagram -> Text
renderOverviewMermaid diagram =
  T.unlines $
    ["flowchart TB"]
      <> [ "    empty[\"No state workflows or events\"]"
         | null (diagramWorkflows diagram) && null (diagramEvents diagram)
         ]
      <> map
        comment
        ( diagramLimitations diagram
            <> nubOrd (concatMap workflowIssues (diagramWorkflows diagram))
        )
      <> concatMap eventNotes (diagramEvents diagram)
      <> concatMap groupLines (overviewGroups diagram)
      <> concat
        [ ["    " <> identifier <> "([" <> label (diagramEventName event) <> "])"]
            <> [ "    " <> identifier <> " -.- " <> group
               | (group, _, flow) <- overviewGroups diagram
               , M.member (workflowScope flow) effects
               ]
        | (identifier, event, effects) <- overviewEvents diagram
        ]
  where
    label value = "\"" <> mermaidEscape value <> "\""
    comment = ("    %% " <>) . T.unwords . T.words
    eventNotes event =
      [ comment
          ( diagramEventName event
              <> " — "
              <> diagramBranchLocation branch
              <> " — "
              <> diagramBranchSource branch
              <> maybe "" (" // " <>) (diagramBranchCondition branch)
              <> " -> "
              <> diagramBranchTarget branch
          )
      | branch <- diagramEventBranches event
      ]
    groupLines (group, _, flow) =
      ["    subgraph " <> group <> "[" <> label (overviewTitle diagram flow) <> "]"]
        <> [ "        " <> group <> "_" <> i <> "[" <> label (stateLabel s) <> "]"
           | (s, i) <- states
           ]
        <> [ "        " <> group <> "_start((Start)) --> " <> i
           | s <- maybeToList (workflowInitial flow)
           , i <- nodeId (VariantState s)
           ]
        <> [ "        " <> a <> " -->|" <> label (edgeEvent edge) <> "| " <> b
           | edge <- overviewEdges flow
           , a <- nodeId (edgeFrom edge)
           , b <- nodeId (edgeTo edge)
           ]
        <> ["    end"]
      where
        states = nodes flow
        nodeId = map ((group <> "_") <>) . maybeToList . (`lookup` states)

numbered :: [a] -> [(Text, a)]
numbered = zip (identifiers "workflow-")

identifiers :: Text -> [Text]
identifiers prefix = [prefix <> T.pack (show n) | n <- [(1 :: Int) ..]]

report :: FilePath -> Diagram -> [Text] -> Text -> [(Workflow, Text)] -> Text
report file diagram warnings overview flows =
  T.unlines $
    [ "<!doctype html>"
    , "<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
    , "<title>" <> title <> " — SumSpec workflows</title>"
    , "<style>"
    , "body{font:16px/1.55 system-ui,sans-serif;color:#14253d;background:#f3f6fa;margin:0}main{max-width:76rem;margin:auto;padding:2rem 1rem}"
    , "h1,h2,h3{line-height:1.2}a{color:#174985}nav ul{display:flex;flex-wrap:wrap;gap:.6rem 1.5rem;padding-left:1.2rem}"
    , "section{background:white;border:1px solid #d8e0eb;border-radius:.75rem;padding:1.3rem;margin:1.5rem 0;scroll-margin:1rem}"
    , ".diagram,.table{overflow:auto}svg{display:block;margin:.8rem auto;height:auto}table{border-collapse:collapse;width:100%;text-align:left}"
    , "th,td{padding:.45rem .65rem;vertical-align:top;border-bottom:1px solid #d8e0eb}code{overflow-wrap:anywhere}"
    , ".issues{border-left:4px solid #ab6417;padding:.6rem .9rem;background:#fff6e4}details{margin-top:1rem}summary{cursor:pointer}"
    , "@media print{body{background:white}section{break-inside:avoid}svg{max-width:100%}}"
    , viewerStyle
    , "</style></head><body><main><h1>" <> title <> " workflows</h1>"
    , "<p>Arrows show events that can change each part of the application. Transition details include the conditions and source patterns for each arrow.</p>"
    , "<nav aria-label=\"Workflows\"><ul>" <> foldMap nav (numbered flows) <> "</ul></nav>"
    ]
      <> issueBlock "Report limitations" (diagramLimitations diagram)
      <> issueBlock "Specification warnings" warnings
      <> overviewSection
      <> concatMap section (numbered flows)
      <> eventSection
      <> ["</main>", viewerScript, "</body></html>"]
  where
    title = escapeHtml (readable (T.pack (takeBaseName file)))
    overviewSection =
      [ "<section id=\"overview\"><h2>Overview</h2>"
      , "<p>Choose a workflow to see its transitions and conditions. Dashed lines connect event labels to the workflows they affect.</p>"
      , "<div class=\"overview-viewer\"><div class=\"overview-toolbar\" aria-label=\"Diagram controls\">"
      , "<button type=\"button\" data-zoom=\"out\" aria-label=\"Zoom out\">−</button><button type=\"button\" data-zoom=\"in\" aria-label=\"Zoom in\">+</button>"
      , "<output aria-label=\"Zoom level\">100%</output><button type=\"button\" data-zoom=\"fit\">Fit to view</button><button type=\"button\" data-fullscreen>Full screen</button></div>"
      , "<div class=\"overview-canvas\" tabindex=\"0\" role=\"region\" aria-label=\"Workflow overview diagram\">"
          <> overview
          <> "</div></div></section>"
      ]
    nav (identifier, (flow, _)) =
      "<li><a href=\"#"
        <> identifier
        <> "\">"
        <> escapeHtml (workflowTitle flow)
        <> "</a></li>"
    section (identifier, (flow, graphic)) =
      [ "<section id=\""
          <> identifier
          <> "\"><h2>"
          <> escapeHtml (workflowTitle flow)
          <> "</h2>"
      , "<p><code>"
          <> escapeHtml (workflowScope flow)
          <> "</code> · <a href=\"#overview\">Back to overview</a></p>"
      ]
        <> issueBlock "Behavior this diagram cannot show" (workflowIssues flow)
        <> [ "<div class=\"diagram\" role=\"img\" aria-label=\""
               <> escapeHtml (workflowTitle flow)
               <> " state diagram\">"
               <> graphic
               <> "</div>"
           ]
        <> [details (workflowEdges flow) | not (null (workflowEdges flow))]
        <> ["</section>"]
    details edges =
      "<details><summary>Transition details</summary><div class=\"table\"><table>"
        <> "<thead><tr><th>Event</th><th>From</th><th>To</th><th>Condition</th><th>SumSpec</th></tr></thead><tbody>"
        <> foldMap row edges
        <> "</tbody></table></div></details>"
    row e =
      "<tr>"
        <> foldMap
          cell
          [ edgeEvent e
          , stateLabel (edgeFrom e)
          , stateLabel (edgeTo e)
          , maybe "" id (edgeCondition e)
          ]
        <> "<td><code>"
        <> escapeHtml (edgeSource e <> " → " <> edgeTarget e)
        <> "</code><br><small>"
        <> escapeHtml (edgeLocation e)
        <> "</small></td></tr>"
    cell value = "<td>" <> escapeHtml value <> "</td>"
    eventSection =
      ["<section aria-labelledby=\"all-events\"><h2 id=\"all-events\">Events</h2>"]
        <> map eventDetails (zip (identifiers "event") (diagramEvents diagram))
        <> ["</section>"]
    eventDetails (identifier, event) =
      "<details id=\""
        <> identifier
        <> "\"><summary>"
        <> escapeHtml (diagramEventName event)
        <> "</summary><div class=\"table\"><table><thead><tr><th>Source</th><th>Condition</th><th>Target</th><th>Location</th></tr></thead><tbody>"
        <> foldMap branchRow (diagramEventBranches event)
        <> "</tbody></table></div></details>"
    branchRow branch =
      "<tr>"
        <> foldMap
          cell
          [ diagramBranchSource branch
          , maybe "" id (diagramBranchCondition branch)
          , diagramBranchTarget branch
          , diagramBranchLocation branch
          ]
        <> "</tr>"
    issueBlock heading messages =
      [ "<div class=\"issues\"><strong>"
          <> heading
          <> "</strong><ul>"
          <> foldMap (\m -> "<li>" <> escapeHtml m <> "</li>") messages
          <> "</ul></div>"
      | not (null messages)
      ]

escapeHtml :: Text -> Text
escapeHtml = T.concatMap $ \case
  '&' -> "&amp;"
  '<' -> "&lt;"
  '>' -> "&gt;"
  '"' -> "&quot;"
  '\'' -> "&#39;"
  c -> T.singleton c
