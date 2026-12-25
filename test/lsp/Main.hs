{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Tests for the language server: each one runs the server in this
-- process, opens a document in it with lsp-test, and reads the
-- diagnostics it publishes or the answer to a request.
module Main (main) where

import Control.Concurrent (forkIO, killThread)
import Control.Exception (bracket, handle)
import Control.Monad (void)
import Data.Bits (testBit)
import Data.List (mapAccumL, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Language.LSP.Protocol.Message
import Language.LSP.Protocol.Types
import Language.LSP.Server (runServerWithHandles)
import Language.LSP.Test
import SumSpec.Lsp (serverDefinition)
import System.Exit (ExitCode)
import System.IO (hClose)
import System.Process (createPipe)
import Test.Tasty (TestTree, defaultMain, testGroup)
import Test.Tasty.HUnit (assertBool, testCase, (@?=))

main :: IO ()
main =
  defaultMain $
    testGroup
      "lsp"
      [ testCase "a valid spec has no errors" $ do
          diags <- diagnosticsOf "example/drone.sumspec"
          assertBool
            "no errors"
            (all ((/= Just DiagnosticSeverity_Error) . (._severity)) diags)
      , testCase "a parse error" $ do
          diags <- diagnosticsOfText "__atomics { }\n__events { }\n\nMode = A |\n"
          map summary diags
            @?= [(DiagnosticSeverity_Error, Range (Position 4 0) (Position 4 0))]
      , testCase "an error and a warning, with the range of their names" $ do
          diags <-
            diagnosticsOfText
              "__atomics { }\n__events { go }\n\n__init :: App.A\n\nApp = A | B\n\ngo :: App.A -> App.Nope\n"
          map summary diags
            @?= [ (DiagnosticSeverity_Warning, Range (Position 5 10) (Position 5 11))
                , (DiagnosticSeverity_Error, Range (Position 7 19) (Position 7 23))
                ]
      , testCase "the diagnostics follow an edit" $ do
          diags <- withServer $ do
            doc <- openDoc "example/todomvc.sumspec" "sumspec"
            _ <- waitForDiagnostics
            changeDoc
              doc
              [ TextDocumentContentChangeEvent
                  (InR (TextDocumentContentChangeWholeDocument "Broken ="))
              ]
            waitForDiagnostics
          map (._severity) diags @?= [Just DiagnosticSeverity_Error]
      , testGroup "recovery" recoveryTests
      , testGroup "outline" outlineTests
      , testCase "formatting edits the open buffer with a UTF-16 range" $ do
          let
            source = "__atomics{} __events{} -- 😀"
            expected = "__atomics {\n}\n\n__events {\n}  -- 😀\n"
            edits txt = withServer $ do
              doc <- createDoc "fmt.sumspec" "sumspec" txt
              let options = FormattingOptions 2 True Nothing Nothing Nothing
              reply <-
                request SMethod_TextDocumentFormatting (DocumentFormattingParams Nothing doc options)
              pure $ case reply._result of
                Right (InL changes) -> Just changes
                _ -> Nothing
          result <- edits source
          result @?= Just [TextEdit (range 0 0 (fromIntegral (T.length source + 1))) expected]
          edits expected >>= (@?= Just [])
          edits "__atomics {" >>= (@?= Just [])
      , testGroup "folding" foldingTests
      , testGroup "definition" definitionTests
      , testCase "references to a type" $ do
          (withDecl, withoutDecl) <- withNav $ \doc ->
            (,)
              <$> getReferences doc (Position 6 13) True
              <*> getReferences doc (Position 6 13) False
          map (._range) withDecl
            @?= [range 4 25 28, range 6 13 16, range 8 0 3, range 10 25 28, range 10 37 40]
          map (._range) withoutDecl
            @?= [range 4 25 28, range 6 13 16, range 10 25 28, range 10 37 40]
      , testGroup "document highlight" documentHighlightTests
      , testGroup "rename" renameTests
      , testGroup "hover" hoverTests
      , testGroup "completion" completionTests
      , testGroup "layered specs" layerTests
      , testCase "semantic tokens" $ do
          tokens <- withNav getSemanticTokens
          case tokens of
            InL t ->
              filter (\(l, _, _, _, _) -> l == 10) (decode t)
                @?= [ (10, 0, 4, "event", ["declaration"])
                    , (10, 5, 2, "operator", [])
                    , (10, 8, 2, "type", [])
                    , (10, 11, 1, "operator", [])
                    , (10, 13, 1, "variable", ["declaration"])
                    , (10, 15, 2, "operator", [])
                    , (10, 18, 3, "type", [])
                    , (10, 22, 2, "operator", [])
                    , (10, 25, 3, "type", [])
                    , (10, 29, 4, "enumMember", [])
                    , (10, 34, 2, "operator", [])
                    , (10, 37, 3, "type", [])
                    , (10, 41, 3, "enumMember", [])
                    , (10, 45, 1, "variable", [])
                    ]
            InR _ -> assertBool "no tokens" False
      , testCase "no semantic tokens in annotation arguments, but comments" $ do
          tokens <- withServer $ do
            doc <- createDoc "notes.sumspec" "sumspec" notes
            _ <- waitForDiagnostics
            getSemanticTokens doc
          case tokens of
            InL t ->
              filter (\(l, c, _, _, _) -> l == 7 || (l == 9 && c >= 26) || l >= 10) (decode t)
                @?= [ (7, 0, 4, "type", ["declaration"])
                    , (7, 5, 2, "decorator", [])
                    , (7, 12, 1, "operator", [])
                    , (7, 14, 2, "enumMember", ["declaration"])
                    , (7, 17, 1, "operator", [])
                    , (7, 19, 3, "enumMember", ["declaration"])
                    , (9, 26, 7, "decorator", [])
                    , (10, 2, 7, "decorator", [])
                    , (10, 18, 4, "comment", [])
                    ]
            InR _ -> assertBool "no tokens" False
      ]
  where
    summary d = (maybe DiagnosticSeverity_Hint id d._severity, d._range)

foldingTests :: [TestTree]
foldingTests =
  [ testCase "multiline blocks and comments use their own line ranges" $ do
      (before, after) <- withServer $ do
        doc <- createDoc "folds.sumspec" "sumspec" source
        before <- getFolds doc
        changeDoc
          doc
          [ TextDocumentContentChangeEvent
              (InR (TextDocumentContentChangeWholeDocument "__atomics {}\n__events {}\n"))
          ]
        after <- getFolds doc
        pure (before, after)
      before
        @?= Just
          [ (0, 1, Just FoldingRangeKind_Comment)
          , (2, 4, Just FoldingRangeKind_Imports)
          , (5, 7, Nothing)
          , (9, 11, Nothing)
          , (13, 14, Just FoldingRangeKind_Comment)
          , (17, 19, Nothing)
          ]
      after @?= Just []
  , testCase "comments still fold with an incomplete header" $ do
      ranges <- withServer $ do
        doc <- createDoc "folds.sumspec" "sumspec" "-- Notes\n-- More notes\n__atomics {\n"
        getFolds doc
      ranges @?= Just [(0, 1, Just FoldingRangeKind_Comment)]
  ]
  where
    getFolds doc = do
      reply <-
        request SMethod_TextDocumentFoldingRange (FoldingRangeParams Nothing Nothing doc)
      pure $ case reply._result of
        Right (InL ranges) -> Just (map summarize ranges)
        _ -> Nothing
    summarize r = (r._startLine, r._endLine, r._kind)
    source =
      T.unlines
        [ "-- An example"
        , "-- with folds"
        , "__imports {"
        , "  core \"missing.sumspec\""
        , "}"
        , "__atomics {"
        , "  Text = __text"
        , "}"
        , "__events { go }"
        , "Mode"
        , "= A"
        , "| B -- last variant"
        , ""
        , "-- Notes for the next definition"
        , "-- which is being edited"
        , "Broken = | X"
        , ""
        , "go"
        , "  :: Mode.A"
        , "  -> Mode.B"
        ]

-- | Two broken definitions among good ones: one error each, and the
-- requests still see the definitions that parse.
recoveryTests :: [TestTree]
recoveryTests =
  [ testCase "an error for each broken definition" $ do
      diags <- diagnosticsOfText broken
      map (\d -> (d._severity, d._range._start)) diags
        @?= [ (Just DiagnosticSeverity_Error, Position 6 9)
            , (Just DiagnosticSeverity_Error, Position 8 7)
            ]
  , testCase "the outline keeps the definitions that parse" $ do
      symbols <- withServer $ do
        doc <- createDoc "test.sumspec" "sumspec" broken
        _ <- waitForDiagnostics
        getDocumentSymbols doc
      fmap (map (\d -> (d._name, d._kind))) symbols
        @?= Right
          [ ("__init", SymbolKind_Constructor)
          , ("App", SymbolKind_Enum)
          , ("Mode", SymbolKind_Enum)
          , ("go", SymbolKind_Event)
          ]
  ]
  where
    broken =
      "__atomics { }\n__events { go }\n\n__init :: App.A\n\nApp = A | B\nBroken = | X\nMode = On | Off\n\
      \Also = = Y\n\ngo :: App.A -> App.B\n"

-- | The outline of the drone example.
outlineTests :: [TestTree]
outlineTests =
  [ testCase "type and input ranges end at their section boundaries" $ do
      symbols <- withServer $ do
        doc <- openDoc "example/inputs.sumspec" "sumspec"
        getDocumentSymbols doc
      fmap
        (map (._range) . filter (\d -> d._name `elem` ["Selection", "Snapshot"]))
        symbols
        @?= Right [Range (Position 13 0) (Position 15 18), range 18 2 29]
  , testCase "a symbol for each atomic and definition" $ do
      symbols <- withServer $ do
        doc <- openDoc "example/drone.sumspec" "sumspec"
        getDocumentSymbols doc
      case symbols of
        Left _ -> assertBool "document symbols, not symbol information" False
        Right syms -> do
          let
            kinds = [(d._name, d._kind) | d <- syms]
            children name = [map (._name) cs | d <- syms, d._name == name, Just cs <- [d._children]]
          mapM_
            (\k -> assertBool (show k) (k `elem` kinds))
            [ ("BatteryCharge", SymbolKind_TypeParameter)
            , ("App", SymbolKind_Struct)
            , ("Page", SymbolKind_Enum)
            , ("MinTakeoffCharge", SymbolKind_Constant)
            , ("__init", SymbolKind_Constructor)
            , ("goToPlan", SymbolKind_Event)
            ]
          assertBool
            "Page lists its variants"
            (any (\cs -> "Home" `elem` cs && "Plan" `elem` cs) (children "Page"))
          assertBool
            "each symbol's name is inside its range"
            (and [inside d._selectionRange d._range | d <- syms])
  ]
  where
    inside (Range a b) (Range c d) = c <= a && b <= d

-- | Go to definition in 'nav', from a use to where it's defined.
definitionTests :: [TestTree]
definitionTests =
  [ testCase "a type" $ definitionOf (Position 6 6) ==> Just (range 7 0 4)
  , testCase "a type referenced by __init" $
      definitionOf (Position 4 11) ==> Just (range 6 0 3)
  , testCase "a variant in a path" $
      definitionOf (Position 10 30) ==> Just (range 8 6 10)
  , testCase "an __events entry" $ definitionOf (Position 2 11) ==> Just (range 10 0 4)
  , testCase "an annotation" $ definitionOf (Position 8 22) ==> Just (range 0 16 24)
  , testCase "a value, to its input binding" $
      definitionOf (Position 10 45) ==> Just (range 10 13 14)
  , testCase "nothing at an operator" $ definitionOf (Position 10 23) ==> Nothing
  , testCase "a key of each #x in xs, to the x" $
      keyDefinitionOf (Position 9 57) ==> Just (range 9 36 37)
  , testCase "the list of each #x in xs, to its #xs" $
      keyDefinitionOf (Position 9 41) ==> Just (range 9 15 17)
  , testCase "a key of each #x used as a value, to the x" $
      keyDefinitionOf (Position 10 70) ==> Just (range 10 45 46)
  , testCase "the list of each in xs, to its #xs" $
      keyDefinitionOf (Position 11 46) ==> Just (range 11 16 18)
  , testCase "the list in an insertion" $
      updateDefinitionOf (Position 6 47) ==> Just (range 4 0 5)
  , testCase "the key in a deletion" $
      updateDefinitionOf (Position 7 40) ==> Just (range 7 16 17)
  , testCase "a variant in a default" $
      defaultDefinitionOf (Position 4 18) ==> Just (range 4 25 31)
  , testCase "a constant in a default" $
      defaultDefinitionOf (Position 5 22) ==> Just (range 6 11 16)
  ]
  where
    action ==> expected = action >>= (@?= expected)
    updateDefinitionOf pos = do
      result <- withServer $ do
        doc <- createDoc "updates.sumspec" "sumspec" updates
        _ <- waitForDiagnostics
        getDefinitions doc pos
      pure $ case result of
        InL (Definition (InL location)) -> Just location._range
        _ -> Nothing
    updates =
      "__atomics { Key Task }\n__events { add remove }\n\n\
      \__init :: Tasks([])\nTasks = [Task by Key]\n\n\
      \add .\\ Key . k :: Tasks // not Tasks[k] -> +Tasks[k]\n\
      \remove .\\ Key . k :: Tasks[k] -> -Tasks[k]\n"
    defaultDefinitionOf pos = do
      result <- withServer $ do
        doc <- createDoc "defaults.sumspec" "sumspec" defaults
        _ <- waitForDiagnostics
        getDefinitions doc pos
      pure $ case result of
        InL (Definition (InL location)) -> Just location._range
        _ -> Nothing
    defaults =
      "__atomics { Int = __int }\n__events { go }\n__init :: App\nApp = About * Zoom\n\
      \About __default Closed = Closed | Open\nZoom = Int __default Start\n\
      \__consts { Start = Zoom(4) }\ngo :: App => About.Closed -> About.Open\n"
    keyDefinitionOf pos = do
      result <- withServer $ do
        doc <- createDoc "keys.sumspec" "sumspec" keys
        _ <- waitForDiagnostics
        getDefinitions doc pos
      pure $ case result of
        InL (Definition (InL location)) -> Just location._range
        _ -> Nothing
    definitionOf pos = do
      result <- withNav (`getDefinitions` pos)
      pure $ case result of
        InL (Definition (InL location)) -> Just location._range
        _ -> Nothing

documentHighlightTests :: [TestTree]
documentHighlightTests =
  [ testCase "a type highlights its definition and uses from either position" $ do
      (fromUse, fromDefinition) <- withNav $ \doc ->
        (,) <$> highlightsAt doc (Position 6 13) <*> highlightsAt doc (Position 8 0)
      let expected =
            matches [range 4 25 28, range 6 13 16, range 8 0 3, range 10 25 28, range 10 37 40]
      fromUse @?= expected
      fromDefinition @?= expected
  , testCase "a value highlights only its own binding and use" $ do
      highlights <- withServer $ do
        doc <-
          createDoc
            "bindings.sumspec"
            "sumspec"
            (nav <> "pick .\\ Id . i :: Sel.One(i) -> Sel.None\n")
        highlightsAt doc (Position 10 45)
      highlights @?= matches [range 10 13 14, range 10 45 46]
  , testCase "a named shared path used in a declaration and a transition" $ do
      highlights <- withServer $ do
        doc <- openDoc "test/check/named-paths.sumspec" "sumspec"
        highlightsAt doc (Position 22 8)
      highlights @?= matches [range 16 2 4, range 17 10 12, range 22 8 10, range 24 8 10]
  , testCase "an input type highlights both event signatures" $ do
      highlights <- withServer $ do
        doc <- openDoc "example/inputs.sumspec" "sumspec"
        highlightsAt doc (Position 18 3)
      highlights @?= matches [range 18 2 10, range 22 5 13, range 27 5 13]
  , testCase "an imported type highlights uses in the current document" $ do
      highlights <- withServer $ do
        doc <- openDoc "example/todo-ui.sumspec" "sumspec"
        highlightsAt doc (Position 38 37)
      highlights @?= matches [range 38 35 44, range 61 21 30, range 72 20 29]
  , testCase "operators and unresolved names have no highlights" $ do
      atOperator <- withNav $ \doc -> highlightsAt doc (Position 10 23)
      unresolved <- withServer $ do
        doc <- createDoc "missing.sumspec" "sumspec" (nav <> "other :: Missing -> Missing\n")
        highlightsAt doc (Position 11 9)
      atOperator @?= Right (InR Null)
      unresolved @?= Right (InR Null)
  ]
  where
    highlightsAt doc pos = do
      reply <-
        request
          SMethod_TextDocumentDocumentHighlight
          (DocumentHighlightParams doc pos Nothing Nothing)
      pure reply._result
    matches = Right . InL . map (\r -> DocumentHighlight r (Just DocumentHighlightKind_Text))

-- | A spec to rename in: a type, a variant, an event and an annotation,
-- each used more than once.
renamable :: Text
renamable =
  "__annotations { @a }\n__atomics { Id }\n__events { go }\n\n\
  \__init :: App(Mode.Off)\n\nApp = Mode\nMode @a = On | Off\n\n\
  \go :: Mode.Off -> Mode.On @a\n"

-- | The text of 'renamable' after renaming the name at this position.
renamedTo :: Position -> Text -> IO Text
renamedTo pos new = withServer $ do
  doc <- createDoc "rename.sumspec" "sumspec" renamable
  _ <- waitForDiagnostics
  rename doc pos (T.unpack new)
  documentContents doc

-- | The error message of a rename that is refused.
renameRefused :: Position -> Text -> IO (Maybe Text)
renameRefused pos new = withServer $ do
  doc <- createDoc "rename.sumspec" "sumspec" renamable
  _ <- waitForDiagnostics
  reply <-
    request SMethod_TextDocumentRename (RenameParams Nothing doc pos new)
  pure $ case reply._result of
    Left e -> Just e._message
    Right _ -> Nothing

renameTests :: [TestTree]
renameTests =
  [ testCase "a type, in its definition and its uses" $ do
      -- From a use: the definition is renamed too.
      text <- renamedTo (Position 9 7) "Kind"
      text
        @?= "__annotations { @a }\n__atomics { Id }\n__events { go }\n\n\
            \__init :: App(Kind.Off)\n\nApp = Kind\nKind @a = On | Off\n\n\
            \go :: Kind.Off -> Kind.On @a\n"
  , testCase "shared ending links both source binders and their uses" $ do
      let source =
            T.unlines
              [ "__atomics { Count = __int }"
              , "__events { go }"
              , "__init :: App"
              , "App = State * Total"
              , "Total = Count"
              , "State = A Count | B Count"
              , "go :: App"
              , "=> State.A(#x)"
              , "=> State.B(#x)"
              , "// x > 0 -> Total(x + 1)"
              ]
      (defs, refs, text) <- withServer $ do
        doc <- createDoc "shared.sumspec" "sumspec" source
        defs <- getDefinitions doc (Position 9 3)
        refs <- getReferences doc (Position 8 12) True
        rename doc (Position 9 3) "amount"
        (defs,refs,) <$> documentContents doc
      case defs of
        InL (Definition (InR locations)) -> map (._range) locations @?= [range 7 12 13, range 8 12 13]
        _ -> assertBool "both definitions" False
      map (._range) refs @?= [range 7 12 13, range 8 12 13, range 9 3 4, range 9 18 19]
      text @?= T.replace "x" "amount" source
  , testCase "a guard and an event can share a name and rename independently" $ do
      let source =
            T.unlines
              [ "__atomics { Count = __int }"
              , "__events { go }"
              , "__init :: Count"
              , "__guards { go(n) = n > 0 }"
              , "go :: Count#x // go(x) -> Count'"
              ]
      (hover, definition, text) <- withServer $ do
        doc <- createDoc "guard.sumspec" "sumspec" source
        _ <- waitForDiagnostics
        let pos = Position 4 18
        h <- getHover doc pos
        d <- getDefinitions doc pos
        rename doc pos "positive"
        (h,d,) <$> documentContents doc
      case hover of
        Just (Hover (InL (MarkupContent _ description)) _) ->
          assertBool "guard body" ("go(n) = n > 0" `T.isInfixOf` description)
        _ -> assertBool "guard hover" False
      case definition of
        InL (Definition (InL location)) -> location._range @?= range 3 11 13
        _ -> assertBool "guard definition" False
      text @?= T.replace "go(" "positive(" source
  , testCase "a variant" $ do
      text <- renamedTo (Position 7 15) "Idle"
      text
        @?= "__annotations { @a }\n__atomics { Id }\n__events { go }\n\n\
            \__init :: App(Mode.Idle)\n\nApp = Mode\nMode @a = On | Idle\n\n\
            \go :: Mode.Idle -> Mode.On @a\n"
  , testCase "an event" $ do
      text <- renamedTo (Position 9 0) "run"
      text
        @?= "__annotations { @a }\n__atomics { Id }\n__events { run }\n\n\
            \__init :: App(Mode.Off)\n\nApp = Mode\nMode @a = On | Off\n\n\
            \run :: Mode.Off -> Mode.On @a\n"
  , testCase "an annotation keeps its @, and the new name may have it" $ do
      expected <- renamedTo (Position 7 6) "b"
      withAt <- renamedTo (Position 7 6) "@b"
      withAt @?= expected
      expected
        @?= "__annotations { @b }\n__atomics { Id }\n__events { go }\n\n\
            \__init :: App(Mode.Off)\n\nApp = Mode\nMode @b = On | Off\n\n\
            \go :: Mode.Off -> Mode.On @b\n"
  , testCase "prepareRename gives the name's range" $ do
      result <- withServer $ do
        doc <- createDoc "rename.sumspec" "sumspec" renamable
        _ <- waitForDiagnostics
        reply <-
          request
            SMethod_TextDocumentPrepareRename
            (PrepareRenameParams doc (Position 6 6) Nothing)
        pure $ case reply._result of
          Right (InL (PrepareRenameResult (InR (InL (PrepareRenamePlaceholder r p))))) -> Just (r, p)
          _ -> Nothing
      result @?= Just (range 6 6 10, "Mode")
  , testCase "a name that is already defined" $
      renameRefused (Position 6 6) "App" >>= (@?= Just "The name App is already defined.")
  , testCase "a name of the wrong shape" $ do
      renameRefused (Position 6 6) "mode"
        >>= (@?= Just "The name must start with a capital letter.")
      renameRefused (Position 9 0) "Go"
        >>= (@?= Just "The name must start with a small letter.")
      renameRefused (Position 6 6) "" >>= (@?= Just "The name is empty.")
  , testCase "nothing under the cursor" $
      renameRefused (Position 3 0) "X" >>= (@?= Just "There is no name here.")
  ]

-- | Hover in 'described': each text must be in what it shows.
hoverTests :: [TestTree]
hoverTests =
  [ testCase "a type, with the comment above it" $
      hoverAt (Position 11 0) ["App = Mode * Sel", "The whole state."]
  , testCase "a variant in a path" $
      hoverAt (Position 8 19) ["Mode.Off", "Variant of `Mode`"]
  , testCase "a variant in an inline payload" $
      hoverAt (Position 12 23) ["Mode.Lit.Dim", "Variant of `Mode.Lit`"]
  , testCase "a constant" $ hoverAt (Position 15 11) ["Max = Id(3)"]
  , testCase "an annotation, with its comment" $
      hoverAt (Position 13 23) ["@control", "the widget that edits a value"]
  , testCase "an event, with its comment in __events" $
      hoverAt (Position 17 0) ["pick .\\ Id . i", "1 transition", "Picks an element."]
  , testCase "multiple inputs in hover and navigation" $ do
      (hover, def) <- withServer $ do
        doc <- openDoc "example/todo-core.sumspec" "sumspec"
        _ <- waitForDiagnostics
        (,) <$> getHover doc (Position 40 0) <*> getDefinitions doc (Position 45 20)
      case hover of
        Just (Hover (InL (MarkupContent _ text)) _) ->
          assertBool
            "full signature"
            ("addTodo\n  .\\ ids.TodoId, Title\n   . id        , t" `T.isInfixOf` text)
        _ -> assertBool "an event hover" False
      case def of
        InL (Definition (InL location)) -> location._range @?= range 42 17 18
        _ -> assertBool "the second input binding" False
  , testCase "a value, with its type" $ hoverAt (Position 17 45) ["i : Id"]
  , testCase "nothing at an operator" $ do
      result <- withDescribed (`getHover` Position 17 15)
      result @?= Nothing
  , testCase "a named pattern's use, with its expansion" $ do
      result <- withServer $ do
        doc <- createDoc "patterns.sumspec" "sumspec" patterns
        _ <- waitForDiagnostics
        getHover doc (Position 7 18)
      case result of
        Just (Hover (InL (MarkupContent _ text)) _) ->
          mapM_
            (\e -> assertBool (T.unpack (e <> " in: " <> text)) (e `T.isInfixOf` text))
            ["Chosen(x) = App(Mode.On * Sel.One(x))", "App(Mode.On * Sel.One(i))"]
        _ -> assertBool "a hover" False
  ]
  where
    hoverAt pos expected = do
      result <- withDescribed (`getHover` pos)
      case result of
        Just (Hover (InL (MarkupContent _ text)) _) ->
          mapM_
            (\e -> assertBool (T.unpack (e <> " in: " <> text)) (e `T.isInfixOf` text))
            expected
        _ -> assertBool "a hover" False
    withDescribed session = withServer $ do
      doc <- createDoc "described.sumspec" "sumspec" described
      _ <- waitForDiagnostics
      session doc

-- | Completion, mostly on a line being typed after 'described', which
-- doesn't parse.
-- | A layer over a base spec: the base is read from its file, relative to
-- the document.
layerTests :: [TestTree]
layerTests =
  [ testCase "a layer over its base has no diagnostics" $ do
      diags <- diagnosticsOf "example/todo-ui.sumspec"
      diags @?= []
  , testCase "module completion and definition use the declaring file" $ do
      (items, defs, hover) <- withServer $ do
        doc <-
          createDoc
            "example/module-user.sumspec"
            "sumspec"
            ( T.unlines
                [ "__uses { ids \"todo-types.sumspec\" }"
                , "__atomics { }"
                , "__events { }"
                , "__init :: App"
                , "App = ids.TodoId"
                ]
            )
        _ <- waitForDiagnostics
        (,,)
          <$> getCompletions doc (Position 4 10)
          <*> getDefinitions doc (Position 4 12)
          <*> getHover doc (Position 0 10)
      sort (map (._label) items) @?= ["TodoId", "validTitle"]
      case defs of
        InL (Definition (InL (Location uri r))) -> do
          assertBool "module file" ("todo-types.sumspec" `T.isSuffixOf` getUri uri)
          r @?= range 7 2 8
        _ -> assertBool "one module declaration" False
      case hover of
        Just (Hover (InL (MarkupContent _ description)) _) ->
          assertBool "module qualifier" ("__uses" `T.isInfixOf` description)
        _ -> assertBool "module hover" False
  , testCase "a base that can't be read is an error on its import" $ do
      diags <-
        diagnosticsOfText
          "__imports { core \"no-such-file.sumspec\" }\n__atomics { }\n__events { }\n"
      map summary diags
        @?= [(DiagnosticSeverity_Error, Range (Position 0 17) (Position 0 39))]
  , testCase "the definition of a base's type, in the base's file" $ do
      defs <- withServer $ do
        doc <- openDoc "example/todo-ui.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getDefinitions doc (Position 38 37)
      case defs of
        InL (Definition (InL (Location uri r))) -> do
          assertBool "in todo-core.sumspec" ("todo-core.sumspec" `T.isSuffixOf` getUri uri)
          r @?= range 32 0 4
        _ -> assertBool "one location" False
  , testCase "a keyed projection's key goes to its base declaration" $ do
      defs <- withServer $ do
        doc <- openDoc "test/check/projection-keyed.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getDefinitions doc (Position 21 49)
      case defs of
        InL (Definition (InL (Location uri r))) -> do
          assertBool "in base-todo.sumspec" ("base-todo.sumspec" `T.isSuffixOf` getUri uri)
          r @?= range 2 42 48
        _ -> assertBool "one location" False
  , testCase "a keyed projection's key is highlighted as a qualified type" $ do
      tokens <- withServer $ do
        doc <- openDoc "test/check/projection-keyed.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getSemanticTokens doc
      case tokens of
        InL t ->
          filter
            (\(line, column, _, _, _) -> line == 21 && column >= 43 && column < 54)
            (decode t)
            @?= [(21, 43, 4, "namespace", []), (21, 48, 6, "type", [])]
        InR _ -> assertBool "no tokens" False
  , testCase "a base-state projection key resolves its types and variant" $ do
      defs <- withServer $ do
        doc <- openDoc "test/check/projection-state-key.sumspec" "sumspec"
        _ <- waitForDiagnostics
        mapM (getDefinitions doc . Position 13) [45, 49, 63]
      mapM_
        ( \(def, expected) -> case def of
            InL (Definition (InL (Location uri r))) -> do
              assertBool
                "in base-projection-state-key.sumspec"
                ("base-projection-state-key.sumspec" `T.isSuffixOf` getUri uri)
              r @?= expected
            _ -> assertBool "one location" False
        )
        (zip defs [range 6 0 3, range 6 13 19, range 0 12 14])
  , testCase "a base-state projection key highlights its types and variant" $ do
      tokens <- withServer $ do
        doc <- openDoc "test/check/projection-state-key.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getSemanticTokens doc
      case tokens of
        InL t ->
          filter (\(line, column, _, _, _) -> line == 13 && column >= 40) (decode t)
            @?= [ (13, 40, 4, "namespace", [])
                , (13, 45, 3, "type", [])
                , (13, 49, 6, "enumMember", [])
                , (13, 56, 1, "operator", [])
                , (13, 58, 4, "namespace", [])
                , (13, 63, 2, "type", [])
                ]
        InR _ -> assertBool "no tokens" False
  , testCase "projection selectors resolve to their base variants" $ do
      defs <- withServer $ do
        doc <- openDoc "test/check/projection-variant.sumspec" "sumspec"
        _ <- waitForDiagnostics
        mapM (getDefinitions doc) [Position 9 40, Position 14 51]
      mapM_
        ( \(def, expected) -> case def of
            InL (Definition (InL (Location uri r))) -> do
              assertBool
                "in base-projection-variant.sumspec"
                ("base-projection-variant.sumspec" `T.isSuffixOf` getUri uri)
              r @?= expected
            _ -> assertBool "one location" False
        )
        (zip defs [range 6 19 23, range 10 17 21])
  , testCase "the definition of a base's pattern, in the base's file" $ do
      defs <- withServer $ do
        doc <- openDoc "test/check/pattern-base.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getDefinitions doc (Position 23 31)
      case defs of
        InL (Definition (InL (Location uri r))) -> do
          assertBool
            "in base-patterns.sumspec"
            ("base-patterns.sumspec" `T.isSuffixOf` getUri uri)
          r @?= range 17 2 7
        _ -> assertBool "one location" False
  , testCase "a base's pattern, qualified, with its expansion" $ do
      result <- withServer $ do
        doc <- openDoc "test/check/pattern-base.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getHover doc (Position 23 31)
      case result of
        Just (Hover (InL (MarkupContent _ text)) _) ->
          mapM_
            (\e -> assertBool (T.unpack (e <> " in: " <> text)) (e `T.isInfixOf` text))
            [ "core.Ready = core.Core(core.Link.Up * core.Mode.On)"
            , "Expands to"
            ]
        _ -> assertBool "a hover" False
  , testCase "after a qualifier, what the base declares" $ do
      items <- withServer $ do
        doc <- createDoc "example/layer.sumspec" "sumspec" layer
        _ <- waitForDiagnostics
        getCompletions doc (Position 6 11)
      sort [i._label | i <- items]
        @?= [ "Completion"
            , "Core"
            , "Count"
            , "ItemsLeft"
            , "Text"
            , "Title"
            , "Todo"
            , "Todos"
            , "addTodo"
            , "clearCompleted"
            , "deleteTodo"
            , "rename"
            , "toggleAll"
            , "toggleTodo"
            ]
  , testCase "a qualifier is a namespace, and the name after it keeps its kind" $ do
      tokens <- withServer $ do
        doc <- openDoc "example/todo-ui.sumspec" "sumspec"
        _ <- waitForDiagnostics
        getSemanticTokens doc
      case tokens of
        InL t ->
          filter (\(l, c, _, _, _) -> l == 38 && c >= 33) (decode t)
            @?= [ (38, 33, 1, "operator", [])
                , (38, 35, 4, "namespace", [])
                , (38, 40, 4, "type", [])
                ]
        InR _ -> assertBool "no tokens" False
  ]
  where
    summary d = (maybe DiagnosticSeverity_Hint id d._severity, d._range)
    layer =
      T.unlines
        [ "__imports { core \"todo-core.sumspec\" }"
        , "__atomics { }"
        , "__events { go }"
        , "__init :: App"
        , "App = Mode * core.Core"
        , "Mode = On | Off"
        , "go :: core."
        ]

completionTests :: [TestTree]
completionTests =
  [ testCase "after @, the declared annotations" $
      typing "Extra = A | B @" ==> ["@control"]
  , testCase "after a sum and a dot, its variants" $
      typing "go :: App(Mode." ==> ["Lit", "Off", "On"]
  , testCase "nothing after a newtype of a sum, which the checker rejects" $
      typing "go :: Alias." ==> []
  , testCase "in an inline payload" $ typing "go :: Mode.Lit." ==> ["Bright", "Dim"]
  , testCase "nothing after a product, which has no variants" $
      typing "go :: App." ==> []
  , testCase "after ::, the types and constants" $
      typing "go :: " ==> ["Alias", "App", "Id", "Max", "Mode", "Sel"]
  , testCase "in a transition, its values too" $
      completeAt (described <> "  :: Sel.One(") (Position 18 14)
        ==> ["Alias", "App", "Id", "Max", "Mode", "Sel", "i"]
  , testCase "whole and nested input bindings, skipping unused slots" $
      typing "go .\\ Id, Sel.One(#inner) . outer, _ :: "
        ==> ["Alias", "App", "Id", "Max", "Mode", "Sel", "inner", "outer"]
  , testCase "in __events, the events not listed" $
      completeAt
        "__atomics { }\n__events {\n  \n}\n__init :: App.A\nApp = A | B\ngo :: App.A -> App.B\n"
        (Position 2 2)
        ==> ["go"]
  , testCase "at the start of a line, keywords and events not yet defined" $
      completeAt "__atomics { }\n__events { go }\nApp = A | B\ng" (Position 3 1)
        ==> [ "__annotations"
            , "__consts"
            , "__guards"
            , "__imports"
            , "__init"
            , "__inputs"
            , "__module"
            , "__paths"
            , "__patterns"
            , "__uses"
            , "go"
            ]
  , testCase "nothing in a comment" $ typing "-- App." ==> []
  ]
  where
    action ==> expected = action >>= (@?= expected)
    typing line = completeAt (described <> line) (Position 18 (fromIntegral (T.length line)))
    completeAt text pos = withServer $ do
      doc <- createDoc "typing.sumspec" "sumspec" text
      _ <- waitForDiagnostics
      items <- getCompletions doc pos
      pure (sort [i._label | i <- items])

-- | A spec with comments, for hover and completion. Positions are
-- zero-based:
--
-- > 0  __annotations {
-- > 1    @control  -- the widget that edits a value
-- > 3  __atomics { Id }
-- > 4  __events {
-- > 5    pick  -- Picks an element.
-- > 8  __init :: App(Mode.Off * Sel.None)
-- > 10 -- The whole state.
-- > 11 App = Mode * Sel
-- > 12 Mode = On | Off | Lit (Dim | Bright)
-- > 13 Sel = None | One(Id) @control
-- > 14 Alias = Mode
-- > 15 __consts { Max = Id(3) }
-- > 17 pick .\ Id . i :: App => Sel.None -> Sel.One(i)
described :: Text
described =
  "__annotations {\n  @control  -- the widget that edits a value\n}\n\
  \__atomics { Id }\n__events {\n  pick  -- Picks an element.\n}\n\n\
  \__init :: App(Mode.Off * Sel.None)\n\n\
  \-- The whole state.\nApp = Mode * Sel\nMode = On | Off | Lit (Dim | Bright)\n\
  \Sel = None | One(Id) @control\nAlias = Mode\n__consts { Max = Id(3) }\n\n\
  \pick .\\ Id . i :: App => Sel.None -> Sel.One(i)\n"

-- | A named pattern and a use of it, at line 7, column 15.
patterns :: Text
patterns =
  "__atomics { Id }\n__events { pick }\n\
  \__init :: App(Mode.Off * Sel.None)\n\
  \App = Mode * Sel\nMode = On | Off\nSel = None | One(Id)\n\
  \__patterns { Chosen(x) = App(Mode.On * Sel.One(x)) }\n\
  \pick .\\ Id . i :: Chosen(i) -> App(Mode.Off)\n"

-- | A small spec for the navigation tests. Positions are zero-based:
--
-- > 0  __annotations { @control }
-- > 1  __atomics { Id }
-- > 2  __events { pick }
-- > 4  __init :: App(Mode.Off * Sel.None)
-- > 6  App = Mode * Sel
-- > 7  Mode = On | Off
-- > 8  Sel = None | One(Id) @control
-- > 10 pick .\ Id . i :: App => Sel.None -> Sel.One(i)
nav :: Text
nav =
  "__annotations { @control }\n__atomics { Id }\n__events { pick }\n\n\
  \__init :: App(Mode.Off * Sel.None)\n\n\
  \App = Mode * Sel\nMode = On | Off\nSel = None | One(Id) @control\n\n\
  \pick .\\ Id . i :: App => Sel.None -> Sel.One(i)\n"

-- | Element paths over several elements, L[each #x in xs] and
-- L[each #x]: the key used as one element's key on the target, and as a value.
keys :: Text
keys =
  "__atomics { Name Hash }\n__events { tag retag mark }\n\n\
  \App = Branches * Sel\nBranches = [Tip by Name]\nTip = Hash\nNames = [Name]\n\
  \Sel = None | One(Name)\n\n\
  \tag .\\ Names . bs :: Branches[each #b in bs] -> Branches[b](Tip')\n\
  \retag .\\ Names . bs :: App => Branches[each #b] * Sel.None -> Sel.One(b)\n\
  \mark .\\ Names . bs :: App => Branches[each in bs] * Sel.None -> Sel.None\n"

-- | Annotations with arguments: on a type before its "=", after a
-- target, and in brackets over two lines with a comment.
notes :: Text
notes =
  "__annotations { @a @effect @unless }\n__atomics { Id }\n__events { go }\n\n\
  \__init :: App(Mode.Off)\n\nApp = Mode\nMode @a x y = On | Off\n\n\
  \go :: Mode.Off -> Mode.On @effect show \"a | b\" 3 not x\n\
  \  @unless ( A.B   -- c\n\
  \          * C )\n"

-- | Runs a session on 'nav', opened and diagnosed.
withNav :: (TextDocumentIdentifier -> Session a) -> IO a
withNav session = withServer $ do
  doc <- createDoc "nav.sumspec" "sumspec" nav
  _ <- waitForDiagnostics
  session doc

range :: UInt -> UInt -> UInt -> Range
range line start end = Range (Position line start) (Position line end)

-- | The tokens as (line, start, length, type, modifiers), from the
-- relative encoding LSP sends and the standard legend the server uses.
decode :: SemanticTokens -> [(UInt, UInt, UInt, Text, [Text])]
decode (SemanticTokens _ numbers) = snd (mapAccumL step (0, 0) (groups numbers))
  where
    SemanticTokensLegend types modifiers = defaultSemanticTokensLegend
    groups (a : b : c : d : e : rest) = (a, b, c, d, e) : groups rest
    groups _ = []
    step (line, start) (dLine, dStart, len, kind, mods) =
      let
        line' = line + dLine
        start' = if dLine == 0 then start + dStart else dStart
      in
        ( (line', start')
        ,
          ( line'
          , start'
          , len
          , types !! fromIntegral kind
          , [m | (i, m) <- zip [0 ..] modifiers, testBit (fromIntegral mods :: Int) i]
          )
        )

-- | The diagnostics the server publishes when this file is opened.
diagnosticsOf :: FilePath -> IO [Diagnostic]
diagnosticsOf file = withServer (openDoc file "sumspec" >> waitForDiagnostics)

-- | The diagnostics the server publishes when this text is opened.
diagnosticsOfText :: Text -> IO [Diagnostic]
diagnosticsOfText source =
  withServer (createDoc "test.sumspec" "sumspec" source >> waitForDiagnostics)

-- | Runs a session against a server running in this process.
withServer :: Session a -> IO a
withServer session = do
  (serverIn, clientOut) <- createPipe
  (clientIn, serverOut) <- createPipe
  bracket
    (forkIO (handle exited (void (server serverIn serverOut))))
    (\t -> killThread t >> mapM_ hClose [serverIn, serverOut, clientIn, clientOut])
    ( \_ ->
        runSessionWithHandles
          clientOut
          clientIn
          defaultConfig
          fullLatestClientCaps
          "."
          session
    )
  where
    server input output =
      runServerWithHandles mempty mempty input output serverDefinition
    -- The server exits the process on the client's exit notification;
    -- here it only ends its thread.
    exited :: ExitCode -> IO ()
    exited _ = pure ()
