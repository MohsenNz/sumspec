{-# LANGUAGE OverloadedStrings #-}

module DiagramCommand (runDiagram, diagramUsage) where

import Control.Exception (IOException, bracketOnError, try)
import Control.Monad (forM, when)
import Data.Char (isControl, ord)
import Data.Containers.ListUtils (nubOrd)
import Data.List (find)
import Data.Maybe (maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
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
  "usage: sumspec diagram FILE [--scope PATH [--format svg|mermaid|dot]]"

data Output = Report | Focused Text Format

data Format = Svg | Mermaid | Dot

runDiagram :: [String] -> IO ()
runDiagram (file : args) = do
  output <- case args of
    [] -> pure Report
    ["--scope", scope] -> pure (Focused (T.pack scope) Svg)
    ["--scope", scope, "--format", "svg"] -> pure (Focused (T.pack scope) Svg)
    ["--scope", scope, "--format", "mermaid"] -> pure (Focused (T.pack scope) Mermaid)
    ["--scope", scope, "--format", "dot"] -> pure (Focused (T.pack scope) Dot)
    _ -> die diagramUsage
  loaded <- try (loadSpec file)
  Loaded source parsed imports <- either (die . showIO) pure loaded
  spec <- case parsed of
    Left err -> hPutStr stderr (renderParseError err) >> exitFailure
    Right value -> pure value
  let diagnostics = checkSpecWith imports file source spec
  hPutStr stderr (renderCheckErrors source diagnostics)
  when (hasErrors diagnostics) exitFailure
  let
    (limitations, flows) = workflows (importedBases imports) spec
    issueText = T.unlines (limitations <> concatMap workflowIssues flows)
    available = T.unlines (map workflowScope flows)
    warnings =
      [ T.pack (sourcePosPretty (errorPos diagnostic)) <> " — " <> errorMessage diagnostic
      | diagnostic <- diagnostics
      , errorSeverity diagnostic == Warning
      ]
  case output of
    Report -> do
      when (all (null . workflowEdges) flows) $
        die (T.unpack ("No workflow diagrams could be generated.\n" <> issueText))
      graphics <- forM (numbered flows) $ \(identifier, flow) ->
        if null (workflowEdges flow)
          then pure Nothing
          else do
            svg <- renderSvg flow
            pure (Just (T.replace " id=\"" (" id=\"" <> identifier <> "-") svg))
      let destination = takeBaseName file <> "-diagrams.html"
      result <-
        try (writeReport destination (report file limitations warnings (zip flows graphics)))
      either (die . showIO) pure result
      putStrLn destination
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
            Svg -> renderSvg flow >>= T.putStrLn
            Mermaid -> T.putStr (renderMermaid flow)
            Dot -> T.putStr (renderDot flow)
  where
    showIO :: IOException -> String
    showIO e = "sumspec diagram: " <> show e
runDiagram [] = die diagramUsage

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

renderSvg :: Workflow -> IO Text
renderSvg flow = do
  result <- try (readProcessWithExitCode "dot" ["-Tsvg"] (T.unpack (renderDot flow)))
  case result of
    Left e ->
      die
        ( "Could not run Graphviz (dot). Install Graphviz and make dot available on PATH.\n"
            <> show (e :: IOException)
        )
    Right (ExitFailure _, _, err) ->
      die ("Graphviz could not render " <> T.unpack (workflowScope flow) <> ":\n" <> err)
    Right (ExitSuccess, out, _) -> case T.breakOn "<svg" (T.pack out) of
      (_, svg) | "</svg>" `T.isInfixOf` svg -> pure svg
      _ -> die "Graphviz returned no SVG."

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
renderDot flow =
  T.unlines $
    [ "digraph workflow {"
    , "  graph [rankdir=LR, bgcolor=transparent, pad=0.25, nodesep=0.45, ranksep=0.65];"
    , "  node [shape=box, style=\"rounded,filled\", color=\"#9aabc3\", fillcolor=\"#eff5ff\", fontcolor=\"#14253d\", fontname=\"sans-serif\", margin=\"0.16,0.10\"];"
    , "  edge [color=\"#516580\", fontcolor=\"#14253d\", fontname=\"sans-serif\", fontsize=11];"
    ]
      <> [ "  " <> identifier <> " [label=" <> quote (stateLabel s) <> style s <> "];"
         | (s, identifier) <- states
         ]
      <> [ "  start [shape=point, label=\"\", color=\"#516580\"];\n  start -> "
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
             <> quote (edgeLabel e)
             <> ", tooltip="
             <> quote (edgeLocation e)
             <> "];"
         | e <- workflowEdges flow
         , a <- nodeId (edgeFrom e)
         , b <- nodeId (edgeTo e)
         ]
      <> ["}"]
  where
    states = nodes flow
    nodeId s = maybeToList (lookup s states)
    style (VariantState _) = ""
    style _ = ", style=\"rounded,dashed\", fillcolor=white"
    quote t = "\"" <> T.concatMap escapeDot t <> "\""
    escapeDot '\\' = "\\\\"
    escapeDot '"' = "\\\""
    escapeDot '\n' = "\\n"
    escapeDot c = if isControl c then " " else T.singleton c

renderMermaid :: Workflow -> Text
renderMermaid flow =
  T.unlines $
    ["stateDiagram-v2", "    direction LR"]
      <> [ "    state \"" <> escape (stateLabel s) <> "\" as " <> identifier
         | (s, identifier) <- states
         ]
      <> [ "    [*] --> " <> identifier
         | s <- maybeToList (workflowInitial flow)
         , identifier <- nodeId (VariantState s)
         ]
      <> concat
        [ [ "    %% "
              <> T.unwords (T.words (edgeLocation e <> " " <> edgeSource e <> " -> " <> edgeTarget e))
          , "    " <> a <> " --> " <> b <> ": " <> escape (T.replace "\n" " — " (edgeLabel e))
          ]
        | e <- workflowEdges flow
        , a <- nodeId (edgeFrom e)
        , b <- nodeId (edgeTo e)
        ]
  where
    states = nodes flow
    nodeId s = maybeToList (lookup s states)
    escape = T.concatMap $ \c ->
      if isControl c || c `elem` ("\"#%:;<>[]{}&" :: String)
        then "#" <> T.pack (show (ord c)) <> ";"
        else T.singleton c

numbered :: [a] -> [(Text, a)]
numbered = zip ["workflow-" <> T.pack (show n) | n <- [(1 :: Int) ..]]

report :: FilePath -> [Text] -> [Text] -> [(Workflow, Maybe Text)] -> Text
report file limitations warnings flows =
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
    , "</style></head><body><main><h1>" <> title <> " workflows</h1>"
    , "<p>Arrows show events that can change each part of the application. Transition details include the conditions and source patterns for each arrow.</p>"
    , "<nav aria-label=\"Workflows\"><ul>" <> foldMap nav (numbered flows) <> "</ul></nav>"
    ]
      <> issueBlock "Report limitations" limitations
      <> issueBlock "Specification warnings" warnings
      <> concatMap section (numbered flows)
      <> ["</main></body></html>"]
  where
    title = escapeHtml (readable (T.pack (takeBaseName file)))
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
      , "<p><code>" <> escapeHtml (workflowScope flow) <> "</code></p>"
      ]
        <> issueBlock "Behavior this diagram cannot show" (workflowIssues flow)
        <> [ "<div class=\"diagram\" role=\"img\" aria-label=\""
               <> escapeHtml (workflowTitle flow)
               <> " state diagram\">"
               <> svg
               <> "</div>"
           | svg <- maybeToList graphic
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
