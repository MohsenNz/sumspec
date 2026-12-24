{-# LANGUAGE OverloadedStrings #-}

-- | Golden tests over two corpora of spec files.
--
-- test/parse/: the golden file next to each case holds the spec printed
-- back in canonical form, or the parse error.
-- test/check/: the golden file holds "OK", or the type errors.
-- test/model/: the golden file holds the model of the spec (see
-- 'renderModel'), built from the definitions that parse.
-- Agreement: in every spec the checker accepts, every path resolves in
-- the model, and the strict rule ('step') reads it as the lenient
-- resolver does.
-- The example specs in example/ are cases in both, with their golden
-- files in those directories.
--
-- Run with @cabal test --test-options=--accept@ to regenerate, then
-- review the diff before committing.
module Main (main) where

import Control.Exception (bracket)
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (toList)
import Data.List (nub)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import SumSpec
import SumSpec.Diagram
import System.Directory (getTemporaryDirectory, removeFile)
import System.Exit (ExitCode (..))
import System.FilePath (replaceExtension, takeBaseName, (</>))
import System.IO (hClose, openTempFile)
import System.Process (readProcessWithExitCode)
import Test.Tasty (TestTree, defaultMain, testGroup)
import Test.Tasty.Golden (findByExtension, goldenVsString)
import Test.Tasty.HUnit (assertBool, assertEqual, assertFailure, testCase)

main :: IO ()
main = do
  fixtures <- findByExtension [".sumspec"] "test/format"
  parseCases <- corpus "test/parse"
  checkCases <- corpus "test/check"
  modelCases <- corpus "test/model"
  defaultMain $
    testGroup
      "sumspec"
      [ testGroup
          "format golden"
          [ golden
              (\path -> either (T.pack . renderParseError) id . formatSpec path)
              (file, replaceExtension file ".golden")
          | file <- fixtures
          ]
      , testGroup
          "format stability"
          [ formatStable f
          | f <-
              nub
                ( fixtures
                    <> ["example/approval.sumspec"]
                    <> map fst (parseCases <> checkCases <> modelCases)
                )
          ]
      , formatCLI
      , formatLayouts
      , sectionOrderTests
      , testGroup "format width" [formatWidth n | n <- [84 .. 86]]
      , testGroup "parse" [golden parseOnce c | c <- parseCases]
      , testGroup "round trip" [golden parseTwice c | c <- parseCases]
      , testGroup "check" [goldenIO check c | c <- checkCases]
      , testGroup "model" [goldenIO modelOf c | c <- modelCases]
      , testGroup "model agrees with the checker" [agreement file | (file, _) <- checkCases]
      , diagrams
      ]

formatCLI :: TestTree
formatCLI = testCase "fmt prints, checks and writes only valid syntax" $ do
  tmp <- getTemporaryDirectory
  bracket (openTempFile tmp "fmt.sumspec") (removeFile . fst) $ \(file, handle) -> do
    hClose handle
    let
      run flags = readProcessWithExitCode "sumspec" (["fmt"] <> flags <> [file]) ""
      source = "__atomics{} __events{}"
      expected = "__atomics {\n}\n\n__events {\n}\n"
    T.writeFile file source
    run [] >>= assertEqual "stdout" (ExitSuccess, T.unpack expected, "")
    (status, _, _) <- run ["--check"]
    assertEqual "needs formatting" (ExitFailure 1) status
    T.readFile file >>= assertEqual "no edits" source
    run ["--write"] >>= assertEqual "write" (ExitSuccess, "", "")
    T.readFile file >>= assertEqual "on disk" expected
    run ["--check"] >>= assertEqual "already formatted" (ExitSuccess, "", "")
    mapM_
      ( \layout -> do
          let valid = expected <> "\n" <> layout <> "\n"
          T.writeFile file valid
          run ["--check"] >>= assertEqual "valid sum layout" (ExitSuccess, "", "")
          run ["--write"] >>= assertEqual "format sum" (ExitSuccess, "", "")
          T.readFile file >>= assertEqual "preserve sum layout" valid
      )
      ["Completion = Active | Completed", "Completion\n  = Active\n  | Completed"]
    T.writeFile file "broken"
    (failure, out, err) <- run ["--write"]
    assertBool "diagnostic" (failure == ExitFailure 1 && null out && not (null err))
    T.readFile file >>= assertEqual "unchanged" "broken"

formatStable :: FilePath -> TestTree
formatStable file = testCase file $ do
  source <- T.readFile file
  case (parseSpec file source, formatSpec file source) of
    (Left _, Left _) -> pure ()
    (Right spec, Right formatted) -> do
      assertEqual
        "same syntax"
        (Right (renderSpec spec))
        (renderSpec <$> parseSpec file formatted)
      assertEqual "idempotent" (Right formatted) (formatSpec file formatted)
    (_, Left err) -> assertFailure (renderParseError err)
    _ -> assertFailure "formatted a parse error"

-- Reverse each pair of neighbouring sections in an otherwise valid file.
sectionOrderTests :: TestTree
sectionOrderTests =
  testGroup "section order" $
    testCase "all sections" (checkOrder True sections)
      : [ testCase (T.unpack (fst a <> " before " <> fst b)) $
            checkOrder False (take i sections <> [b, a] <> drop (i + 2) sections)
        | (i, (a, b)) <- zip [0 ..] (zip sections (drop 1 sections))
        ]
  where
    sections =
      [ ("__version", "1.0")
      , ("__imports", "{}")
      , ("__annotations", "{ @note }")
      , ("__atomics", "{ Id }")
      , ("__events", "{ go }")
      , ("__init", ":: Start")
      , ("App", "= Page * Id Page = Home | Detail")
      , ("__inputs", "{ Input = Id }")
      , ("__consts", "{ Home = Page.Home }")
      , ("__paths", "{ Root = App }")
      , ("__patterns", "{ Start = App(Page.Home) }")
      , ("go", ":: Root => Page.Home -> Page.Detail")
      ]
    checkOrder valid parts =
      let source = T.unwords [a <> " " <> b | (a, b) <- parts]
      in  case parseSpec "order" source of
            Left err -> assertBool (renderParseError err) (not valid)
            Right _ -> assertBool "accepted out-of-order declarations" valid

-- Keep intentional line breaks while normalizing spacing and wrapping.
formatLayouts :: TestTree
formatLayouts =
  testGroup
    "format layouts"
    [ same
        "header spacing and definition alignment"
        "__atomics{A B} __events{go stop} X=A LongOne=B"
        "__atomics\n{ A\n\n B }\n\n__events {go\n stop}\nX = A\nLongOne = B"
    , preserve "short inline sum" "Completion = Active | Completed"
    , preserve "short expanded sum" "Completion\n  = Active\n  | Completed"
    , preserve
        "preserve manually aligned comments on a sum and its variants"
        ( T.intercalate
            "\n"
            [ "LogTag       -- the part of the app that wrote it"
            , "  = Link     -- the link opening, failing, closing"
            , "  | Mavlink  -- the app's exchange with the aircraft"
            , "  | Vehicle  -- the aircraft's own words"
            , "  | Storage  -- saved missions and devices"
            , "  | Basemap  -- the basemap's tiles"
            , "  | Crash    -- the app stopped; written before it went"
            ]
        )
    , preserve
        "leave unaligned comments unaligned"
        "LogTag  -- source\n  = Link  -- link\n  | Mavlink  -- traffic"
    , canonical
        "keep the comment column when the code changes width"
        "LogTag       -- source\n  =Link      -- link\n             -- continued\n  | Mavlink  -- traffic"
        "LogTag       -- source\n  = Link     -- link\n             -- continued\n  | Mavlink  -- traffic"
    , preserve "padding after an annotation" "A = B @tag value     -- note"
    , preserve "short expanded product" "Central\n  = Account\n  * Enrollment"
    , preserve
        "expanded payload"
        "Mode\n  = Present\n      ( X\n      * Y\n      )\n  | Absent"
    , preserve "compact initial state" "__init :: Mode.Present(X(1) * Y([]))"
    , canonical
        "expand even a short multiline initial state below its header"
        "__init :: Mode.Present(\n    X(1)\n  * Y([])\n  )"
        "__init\n  :: Mode.Present\n      ( X(1)\n      * Y([])\n      )"
    , canonical
        "align boolean operators under the first guard operand"
        "go\n  :: App\n  // ids.len > 0\n    and due > 0\n    and not Writeoffs[checkout]\n    or done == 1\n  -> App"
        "go\n  :: App\n  // ids.len > 0\n     and due > 0\n     and not Writeoffs[checkout]\n     or done == 1\n  -> App"
    , preserve
        "separate comment paragraphs"
        "-- A title\n\n-- Details\n-- More details\nX = A"
    , canonical
        "one empty line between indented comment paragraphs"
        "Choice\n  = A\n  -- First\n\n\n  -- Second\n  | B"
        "Choice\n  = A\n  -- First\n\n  -- Second\n  | B"
    , canonical
        "space the binding dot but keep variant and qualifier dots tight"
        "go .\\ core.State.Ready.x::A -> B"
        "go .\\ core.State.Ready . x :: A -> B"
    , canonical
        "a variant path before the binding row"
        "go .\\ Id,State.Ready.i,_ :: A -> B"
        "go\n  .\\ Id, State.Ready\n   . i , _\n  :: A -> B"
    , canonical "compact one input" "go.\\Id.i::A -> B" "go .\\ Id . i :: A -> B"
    , canonical
        "a single binding stays with its input"
        "go\n  .\\ Id\n   . i\n  :: A -> B"
        "go\n  .\\ Id . i\n  :: A -> B"
    , preserve "one-line unnamed input" "f .\\ A . _ :: B -> C"
    , canonical
        "move an unnamed input above a split transition"
        "e .\\ A . _\n  :: B\n  -> C"
        "e\n  .\\ A . _\n  :: B\n  -> C"
    , canonical
        "move an input above a one-line transition"
        "e .\\ A . a\n  :: B -> C"
        "e\n  .\\ A . a\n  :: B -> C"
    , canonical
        "move an input when only the target starts a new line"
        "e .\\ A . a :: B\n  -> C"
        "e\n  .\\ A . a\n  :: B\n  -> C"
    , preserve
        "expanded event"
        "login\n  .\\ Token . t\n  :: A\n  => B // n < Limit\n  -> C"
    , canonical
        "align input columns and space nested bindings"
        "e .\\ A,Long,C . alpha,b,c :: D(E#e * F#f)\n  -> G"
        "e\n  .\\ A    , Long, C\n   . alpha, b   , c\n  :: D(E #e * F #f)\n  -> G"
    , canonical
        "use leading commas for long inputs and compact bindings"
        "send .\\ AttemptId, CheckoutId, LineSnapshot, Provider, TenderAmount(#amount), ProviderContext . id, owner, snapshot, provider, _, context :: A -> B"
        "send\n  .\\ AttemptId\n   , CheckoutId\n   , LineSnapshot\n   , Provider\n   , TenderAmount(#amount)\n   , ProviderContext\n   . id, owner, snapshot, provider, _, context\n  :: A -> B"
    , let a = T.replicate 77 "A"
      in  canonical
            "aligned inputs fit at exactly 85 columns"
            ("go .\\ " <> a <> ", B . x, y :: A -> B")
            ("go\n  .\\ " <> a <> ", B\n   . x" <> T.replicate 76 " " <> ", y\n  :: A -> B")
    , let a = T.replicate 78 "A"
      in  canonical
            "use leading commas at 86 columns"
            ("go .\\ " <> a <> ", B . x, y :: A -> B")
            ("go\n  .\\ " <> a <> "\n   , B\n   . x, y\n  :: A -> B")
    , let x = T.replicate 78 "x"
      in  canonical
            "use leading commas for bindings that also overflow"
            ("go .\\ A, B . " <> x <> ", y :: A -> B")
            ("go\n  .\\ A\n   , B\n   . " <> x <> "\n   , y\n  :: A -> B")
    , preserve
        "keep input comments with their rows"
        "copy\n  .\\ Id, Id  -- pair\n   . old, new  -- names\n  :: A -> B"
    , canonical
        "leave bare bindings and element keys intact"
        "e .\\ core.Id . i :: D(Count(#n) * Items#xs[i] * Rows[each #r]) -> G"
        "e .\\ core.Id . i :: D(Count(#n) * Items #xs[i] * Rows[each #r]) -> G"
    , canonical
        "separate expanded and compact transitions by one blank line"
        "e\n  :: A\n  => B\n  -> C\n  :: D\n  => E\n  -> F\n\n\n  :: G -> H\n  :: I => J -> K"
        "e\n  :: A\n  => B\n  -> C\n\n  :: D\n  => E\n  -> F\n\n  :: G -> H\n\n  :: I => J -> K"
    , canonical
        "group simple transitions even when the event fits on one line"
        "e :: A -> B :: C -> D"
        "e\n  :: A -> B\n  :: C -> D"
    , canonical
        "only adjacent single-line source and target pairs share a group"
        "e\n  :: A -> B\n\n  :: C -> D\n  :: E -> F\n  :: G => H -> I\n  :: J\n  -> K\n  :: L\n  -> M"
        "e\n  :: A -> B\n  :: C -> D\n  :: E -> F\n\n  :: G => H -> I\n\n  :: J\n  -> K\n\n  :: L\n  -> M"
    , preserve
        "guards and dispatches interrupt simple groups"
        "e\n  :: A -> B\n\n  :: C // n > 0 -> D\n\n  :: E -> F >> core.go\n\n  :: G -> H\n  :: I -> J"
    , canonical
        "keep transition comments attached"
        "e :: A -> B -- first\n-- second\n:: C -> D"
        "e\n  :: A -> B  -- first\n\n  -- second\n  :: C -> D"
    , preserve "shared path on signature line" "go :: Root\n  => A\n  -> B"
    , canonical
        "group adjacent one-line branches and separate multiline branches"
        "e\n  :: A\n  => B\n  -> C\n  => D\n  -> E\n  => F\n  -> G\n  => H -> I\n\n  => J -> K\n  => L -> M\n  => N\n  -> O"
        "e\n  :: A\n  => B\n  -> C\n\n  => D\n  -> E\n\n  => F\n  -> G\n\n  => H -> I\n  => J -> K\n  => L -> M\n\n  => N\n  -> O"
    , canonical
        "group short guarded branches separately under each shared path"
        "e :: A => B // n > 0 -> C => D -> E :: F => G -> H => I -> J"
        "e\n  :: A\n  => B // n > 0 -> C\n  => D -> E\n\n  :: F\n  => G -> H\n  => I -> J"
    , preserve
        "keep comments with their branches"
        "e\n  :: A\n  => B -> C  -- first\n\n  -- second\n  => D\n  // n > 0\n  -> E"
    , preserve
        "named pattern"
        "__patterns {\n  Pair\n    = Both\n        ( A\n        * B\n        )\n}"
    , preserve "named path" "__paths {\n  Shared\n    = Page.Home\n    / Items\n}"
    , canonical
        "normalize a multiline sum"
        "Completion\n =Active\n    |Completed"
        "Completion\n  = Active\n  | Completed"
    , canonical "expand payloads even when short" "Mode = A X | B" "Mode\n  = A X\n  | B"
    , body
        "leading and trailing comments"
        "X=A -- keep\n\n-- next\nY=B"
        "X = A  -- keep\n   -- next\n\n Y = B"
    , canonical
        "annotations and dispatch"
        "send .\\ Id . i\n :: Source\n -> Target\n >> core.receive( i )\n @tag   \"a -- b\""
        "send\n  .\\ Id . i\n  :: Source\n  -> Target\n  >> core.receive(i)\n  @tag \"a -- b\""
    , body
        "width-driven nesting"
        "go :: A -> Account.Present(Panel.Disabled * Roles([]) * Direct([]) * Operators([]) * StaffStores([]))"
        "go\n :: A -> Account.Present( Panel.Disabled * Roles([]) * Direct([]) * Operators([]) * StaffStores([]) )"
    , let a = T.replicate 41 "A"
      in  canonical
            "align wrapped source and target factors after transition operators"
            (T.unwords ["go :: Root =>", a, "* B *", a, "->", a, "*", a])
            ( T.intercalate
                "\n"
                ["go", "  :: Root", "  => " <> a, "   * B", "   * " <> a, "  -> " <> a, "   * " <> a]
            )
    , canonical
        "align adjacent definitions at six characters"
        "A=X\nBBBBBBB=Y"
        "A       = X\nBBBBBBB = Y"
    , canonical
        "collapse blank lines and align each type group independently"
        "A=X\nBB=Y\n  \n\nCCC=X\nD=Y"
        "A  = X\nBB = Y\n\nCCC = X\nD   = Y"
    , preserve "separate event groups" "go :: A -> B\n\nstop :: B -> A"
    , canonical
        "separate pattern groups"
        "__patterns{First=A\n\n\nSecond=B}"
        "__patterns {\n  First = A\n\n  Second = B\n}"
    , canonical
        "skip alignment at seven characters"
        "A       = X\nBBBBBBBB = Y"
        "A = X\nBBBBBBBB = Y"
    , canonical
        "keep a comment continuation with its definition"
        "A=X -- first\n    -- second\nB=Y"
        "A = X  -- first\n       -- second\n\nB = Y"
    , canonical
        "put each annotation on its own line in long events"
        "send .\\ Id . i :: Source -> Target >> core.receive(i) @tag \"first annotation\" @tag \"second annotation\""
        "send\n  .\\ Id . i\n  :: Source\n  -> Target\n  >> core.receive(i)\n  @tag \"first annotation\"\n  @tag \"second annotation\""
    ]
  where
    preserve name source = canonical name source source
    canonical name source expected = testCase name $ do
      let
        prefix = "__atomics {\n}\n\n__events {\n}\n\n"
        result = prefix <> expected <> "\n"
      assertEqual "canonical layout" (Right result) (formatSpec name (prefix <> source))
      assertEqual "stable layout" (Right result) (formatSpec name result)
    body name a b = let prefix = "__atomics{} __events{}\n" in same name (prefix <> a) (prefix <> b)
    same name a b = testCase name $ case (formatSpec "a" a, formatSpec "b" b) of
      (Right x, Right y) -> assertEqual "same layout" x y
      (Left e, _) -> assertFailure (renderParseError e)
      (_, Left e) -> assertFailure (renderParseError e)

formatWidth :: Int -> TestTree
formatWidth n = testCase (show n) $ do
  let
    rhs = T.replicate (n - 8) "A"
    source = "__atomics {} __events {} X = " <> rhs <> " * B"
    expected = if n > 85 then ["X", "  = " <> rhs, "  * B"] else ["X = " <> rhs <> " * B"]
  case formatSpec "width" source of
    Left err -> assertFailure (renderParseError err)
    Right result -> assertBool (T.unpack result) (T.unlines expected `T.isSuffixOf` result)

diagrams :: TestTree
diagrams =
  testGroup
    "workflow diagrams"
    [ testCase "the Git overview keeps shared events and unspecified effects" $ do
        source <- T.readFile "example/git.sumspec"
        case parseSpec "example/git.sumspec" source of
          Left err -> assertFailure (renderParseError err)
          Right spec -> do
            let
              overview = buildDiagram [] spec
              eventBranches name =
                [ b
                | e <- diagramEvents overview
                , diagramEventName e == name
                , b <- diagramEventBranches e
                ]
              prefix = "Repository.Initialized/"
              file = prefix <> "Files[*]/FileState"
              scopes = concatMap diagramBranchScopes (eventBranches "Rebase")
            assertEqual
              "all state workflows"
              ["Repository", prefix <> "Head", file, prefix <> "Operation"]
              (map workflowScope (diagramWorkflows overview))
            assertBool
              "rebase changes both HEAD and operation"
              (all (`elem` scopes) [(prefix <> "Head", True), (prefix <> "Operation", True)])
            assertBool
              "rebase replaces files without a concrete resulting file state"
              ((file, False) `elem` scopes)
            assertBool
              "merge preserves its raw data-only effect"
              (any (T.isInfixOf "Branches'" . diagramBranchTarget) (eventBranches "Merge"))
            assertEqual "commit alternatives stay separate" 2 (length (eventBranches "Commit"))
    , testCase "TodoMVC keeps item variants distinct and identifies opaque writes" $ do
        flows <- diagramExample "example/todomvc.sumspec"
        let scope = "App/Screen.WithTodos/Todos[*]/Todo/Completion"
        completion <- getWorkflow scope flows
        let toggleEdges =
              [ (edgeFrom e, edgeTo e) | e <- workflowEdges completion, edgeEvent e == "Toggle todo"
              ]
        assertEqual "one-item title" "Completion of one todo" (workflowTitle completion)
        assertEqual "no initial item is assumed" Nothing (workflowInitial completion)
        assertEqual
          "reversible action"
          [ (VariantState "Active", VariantState "Completed")
          , (VariantState "Completed", VariantState "Active")
          ]
          toggleEdges
        assertBool
          "opaque list updates are reported"
          (any (T.isInfixOf "without specifying") (workflowIssues completion))
        filters <- getWorkflow "App/Filter" flows
        assertEqual "explicit initial filter" (Just "All") (workflowInitial filters)
        assertEqual "filter changes are complete" [] (workflowIssues filters)
    , testCase "an approval fallback retains the condition it negates" $ do
        flows <- diagramExample "example/approval.sumspec"
        request <- getWorkflow "Request" flows
        assertEqual "initial request" (Just "Draft") (workflowInitial request)
        assertEqual
          "guarded submit branches"
          [ (VariantState "InReview", Just "Amount is at least 1000")
          , (VariantState "Approved", Just "Otherwise (unless Amount is at least 1000)")
          ]
          [(edgeTo e, edgeCondition e) | e <- workflowEdges request, edgeEvent e == "Submit"]
        assertBool
          "the request can go back to draft"
          ( any
              ( \e -> edgeFrom e == VariantState "ChangesRequested" && edgeTo e == VariantState "Draft"
              )
              (workflowEdges request)
          )
    , testCase "one event projects across scopes and retains a sibling condition" $ do
        flows <-
          diagramSource $
            T.unlines
              [ "__atomics {}"
              , "__events { apply }"
              , "__init :: App(Left(Mode.Open) * Right(Mode.Closed) * Gate.Allowed)"
              , "App = Left * Right * Gate"
              , "Left = Mode"
              , "Right = Mode"
              , "Mode = Open | Closed"
              , "Gate = Allowed | Denied"
              , "apply :: App => Left(Mode.Open) * Right(Mode.Closed) * Gate.Allowed -> Left(Mode.Closed) * Right(Mode.Open)"
              ]
        left <- getWorkflow "App/Left/Mode" flows
        right <- getWorkflow "App/Right/Mode" flows
        assertEqual
          "opposite changes at the two occurrences"
          [ [(VariantState "Open", VariantState "Closed")]
          , [(VariantState "Closed", VariantState "Open")]
          ]
          (map (map (\e -> (edgeFrom e, edgeTo e)) . workflowEdges) [left, right])
        assertBool
          "the sibling precondition is visible"
          ( any
              (maybe False (T.isInfixOf "Gate is Allowed") . edgeCondition)
              (workflowEdges left)
          )
    , testCase "keyed insertion takes defaults and deletion has an explicit exit" $ do
        flows <-
          diagramSource $
            T.unlines
              [ "__atomics { Id }"
              , "__events { add remove }"
              , "__init :: App(Items([]))"
              , "App = Items"
              , "Items = [Item by Id]"
              , "Item = Status"
              , "Status __default Active = Active | Completed"
              , "add .\\ Id . id :: Items // not Items[id] -> +Items[id]"
              , "remove .\\ Id . id :: Items[id] -> -Items[id]"
              ]
        items <- getWorkflow "App/Items[*]/Item/Status" flows
        assertEqual
          "entry and exit"
          [(Absent, VariantState "Active"), (AnyState, Absent)]
          [(edgeFrom e, edgeTo e) | e <- workflowEdges items]
        assertEqual "complete keyed lifecycle" [] (workflowIssues items)
    , testCase "a parent change uses the child default to enter and exits with the parent" $ do
        flows <-
          diagramSource $
            T.unlines
              [ "__atomics {}"
              , "__events { open close }"
              , "__init :: Page.Home"
              , "Page = Home | Detail Wrapper"
              , "Wrapper = Tab __default Settings"
              , "Tab __default Overview = Overview | Settings"
              , "open :: Page.Home -> Page.Detail"
              , "close :: Page.Detail -> Page.Home"
              ]
        tabs <- getWorkflow "Page.Detail/Wrapper/Tab" flows
        assertEqual
          "newtype default and exit"
          [(Absent, VariantState "Settings"), (AnyState, Absent)]
          [(edgeFrom e, edgeTo e) | e <- workflowEdges tabs]
    , testCase "entering a default variant does not enter its siblings" $ do
        flows <-
          diagramSource $
            T.unlines
              [ "__atomics {}"
              , "__events { open switch }"
              , "__init :: Page.Home"
              , "Page = Home | Detail Mode"
              , "Mode __default First = First Status | Second Status"
              , "Status __default Idle = Idle | Busy"
              , "open :: Page.Home -> Page.Detail"
              , "switch :: Page.Detail(Mode.First) -> Page.Detail(Mode.Second)"
              ]
        first <- getWorkflow "Page.Detail/Mode.First/Status" flows
        second <- getWorkflow "Page.Detail/Mode.Second/Status" flows
        assertEqual
          "opening starts only the default workflow"
          ["Open", "Switch"]
          (map edgeEvent (workflowEdges first))
        assertEqual
          "the sibling begins on switch"
          ["Switch"]
          (map edgeEvent (workflowEdges second))
    ]
  where
    diagramSource = checkedDiagram "diagram.sumspec"
    diagramExample file = T.readFile file >>= checkedDiagram file
    checkedDiagram file source = case parseSpec file source of
      Left err -> assertFailure (renderParseError err) >> pure []
      Right spec -> do
        let problems = checkSpecWith [] file source spec
        whenErrors problems source
        pure (snd (workflows [] spec))
    whenErrors problems source =
      assertBool (renderCheckErrors source problems) (not (hasErrors problems))
    getWorkflow scope flows = case [w | w <- flows, workflowScope w == scope] of
      [w] -> pure w
      _ -> assertFailure ("Expected workflow " <> T.unpack scope) >> fail "Missing workflow"

-- | Each case is a spec file and its golden file. The example specs are
-- cases in every corpus, with golden files named @example-<name>.golden@.
corpus :: FilePath -> IO [(FilePath, FilePath)]
corpus dir = do
  files <- findByExtension [".sumspec"] dir
  pure $
    [(file, dir </> "example-" <> takeBaseName file <> ".golden") | file <- examples]
      <> [(file, replaceExtension file ".golden") | file <- files]

examples :: [FilePath]
examples =
  [ "example/drone.sumspec"
  , "example/counter.sumspec"
  , "example/inputs.sumspec"
  , "example/todomvc.sumspec"
  , "example/git.sumspec"
  , "example/todo-core.sumspec"
  , "example/todo-ui.sumspec"
  , "parvaz/parvaz-core.sumspec"
  , "parvaz/parvaz-ui.sumspec"
  ]

golden :: (FilePath -> Text -> Text) -> (FilePath, FilePath) -> TestTree
golden run (file, goldenFile) =
  goldenVsString (takeBaseName file) goldenFile $
    LBS.fromStrict . T.encodeUtf8 . run file <$> T.readFile file

-- | A golden test whose output reads more files than the case: the bases
-- a spec imports.
goldenIO :: (FilePath -> IO Text) -> (FilePath, FilePath) -> TestTree
goldenIO run (file, goldenFile) =
  goldenVsString (takeBaseName file) goldenFile $
    LBS.fromStrict . T.encodeUtf8 <$> run file

-- | The canonical form of the spec, or the parse error.
parseOnce :: FilePath -> Text -> Text
parseOnce file source =
  either (T.pack . renderParseError) renderSpec (parseSpec file source)

-- | Parses the canonical form again. It must print the same, so this
-- test shares the golden file of 'parseOnce'.
parseTwice :: FilePath -> Text -> Text
parseTwice file source = case parseSpec file source of
  Left err -> T.pack (renderParseError err)
  Right spec -> parseOnce file (renderSpec spec)

-- | "OK", or the type errors (or the parse error, if it doesn't parse).
-- The bases the spec imports are loaded from their files.
check :: FilePath -> IO Text
check file = do
  Loaded source parsed imports <- loadSpec file
  pure $ case parsed of
    Left err -> T.pack (renderParseError err)
    Right spec -> case checkSpecWith imports file source spec of
      [] -> T.pack "OK\n"
      errors -> T.pack (renderCheckErrors source errors)

-- | The model of the definitions that parse, with the bases they import,
-- or the parse error of the header.
modelOf :: FilePath -> IO Text
modelOf file = do
  source <- T.readFile file
  case parseSpecPartial file source of
    Left err -> pure (T.pack (renderParseError err))
    Right (spec, _) -> do
      imports <- loadImports file spec
      pure (renderModel (modelWith (importedBases imports) spec))

-- | In a spec the checker accepts, every path resolves in the model with
-- nothing unknown; and from a type, the strict rule ('step') accepts each
-- name after the head and finds the variant the lenient resolver finds.
-- A spec with errors, or that doesn't parse, is skipped.
agreement :: FilePath -> TestTree
agreement file = testCase (takeBaseName file) $ do
  Loaded source parsed imports <- loadSpec file
  case parsed of
    Right spec
      | not (hasErrors (checkSpecWith imports file source spec)) ->
          case concatMap (disagreement (modelWith (importedBases imports) spec)) (specPaths spec) of
            [] -> pure ()
            problems -> assertFailure (T.unpack (T.unlines problems))
    _ -> pure ()

disagreement :: Model -> NonEmpty Name -> [Text]
disagreement m p@(h :| rest) =
  [problem "doesn't resolve" | any (isUnknown . snd) refs]
    <> case M.lookup (nameText h) (modelTypes m) of
      Just t -> strict (typeInfoBody t) rest (drop 1 refs)
      Nothing -> []
  where
    (refs, _) = resolvePath m p
    written = T.intercalate "." (map nameText (toList p))
    problem what = written <> " " <> what
    strict _ [] _ = []
    strict here (n : ns) rs = case (step m here n, rs) of
      (Right (v, payload), (_, RefVariant v') : rs')
        | variantName (variantInfo v) == variantName (variantInfo v') ->
            strict payload ns rs'
      (Right _, _) -> [problem ("reads " <> nameText n <> " otherwise than step")]
      (Left _, _) -> [problem ("is rejected by step at " <> nameText n)]
    isUnknown = \case
      RefUnknown -> True
      _ -> False

-- | Every path written in a spec, with the alternatives of @S.{A | B}@
-- each a path from @S@.
-- Named patterns are expanded, so every use is read in its body.
specPaths :: Spec -> [NonEmpty Name]
specPaths spec = concatMap definition (allDefinitions (expansionSpec (expandSpec spec)))
  where
    definition = \case
      DefType _ -> []
      DefPattern _ -> []
      DefPath _ -> []
      DefConst (ConstDef _ ty value) -> case value of
        ConstVariant v -> [ty :| [v]]
        ConstLiteral _ _ -> []
      DefInit _ p -> pattern p
      DefEvent (Event _ input transitions) ->
        concatMap pattern (toList input)
          <> concat
            [ [q | Shared q _ <- shared]
                <> concatMap pattern (toList from <> toList to)
                <> maybe [] guardPaths guard
            | Transition shared branches <- toList transitions
            , Branch from guard to _ _ _ <- toList branches
            ]
    pattern = \case
      PatternPath p args -> p : concatMap pattern args
      PatternElement p _ args -> p : concatMap pattern args
      PatternAlts p alts -> concatMap (alternative p) alts
      PatternNamed p _ -> pattern p
      PatternPrimed _ p -> pattern p
      _ -> []
    alternative (h :| rest) = \case
      PatternPath q args -> (h :| (rest <> toList q)) : concatMap pattern args
      PatternAlts q alts -> concatMap (alternative (h :| (rest <> toList q))) alts
      PatternNamed q _ -> alternative (h :| rest) q
      PatternPrimed _ q -> alternative (h :| rest) q
      q -> pattern q
    guardPaths = \case
      GuardPattern p -> pattern p
      GuardCompare _ a b -> concatMap operand [a, b]
      GuardIn a _ -> operand a
      GuardNot g -> guardPaths g
      GuardAnd gs -> concatMap guardPaths gs
      GuardOr gs -> concatMap guardPaths gs
    operand = \case
      OperandVariant p -> [p]
      _ -> []
