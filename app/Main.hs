module Main (main) where

import Control.Monad (when)
import Data.Text.IO qualified as T
import DiagramCommand (diagramUsage, runDiagram)
import SumSpec
  ( Loaded (..)
  , checkSpecWith
  , formatSpec
  , hasErrors
  , loadSpec
  , parseSpec
  , renderCheckErrors
  , renderParseError
  , renderSpec
  )
import SumSpec.Lsp (runLanguageServer)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitFailure, exitWith)
import System.IO (hPutStr, hPutStrLn, stderr)

main :: IO ()
main =
  getArgs >>= \case
    ["fmt", file] -> formatFile Print file
    ["fmt", "--write", file] -> formatFile Write file
    ["fmt", "--check", file] -> formatFile Check file
    ["parse", file] -> do
      source <- T.readFile file
      case parseSpec file source of
        Left err -> hPutStr stderr (renderParseError err) >> exitFailure
        Right spec -> T.putStr (renderSpec spec)
    ["check", file] -> do
      Loaded source parsed imports <- loadSpec file
      case parsed of
        Left err -> hPutStr stderr (renderParseError err) >> exitFailure
        Right spec -> do
          let problems = checkSpecWith imports file source spec
          hPutStr stderr (renderCheckErrors source problems)
          when (hasErrors problems) exitFailure
    ["lsp"] -> do
      code <- runLanguageServer
      exitWith (if code == 0 then ExitSuccess else ExitFailure code)
    "diagram" : args -> runDiagram args
    _ -> do
      hPutStrLn
        stderr
        ( "usage: sumspec (parse | check) FILE\n       sumspec fmt [--write | --check] FILE\n       sumspec lsp\n"
            <> diagramUsage
        )
      exitFailure

data FormatMode = Print | Write | Check

formatFile :: FormatMode -> FilePath -> IO ()
formatFile mode file = do
  source <- T.readFile file
  case formatSpec file source of
    Left err -> hPutStr stderr (renderParseError err) >> exitFailure
    Right result -> case mode of
      Print -> T.putStr result
      Write -> when (result /= source) (T.writeFile file result)
      Check -> when (result /= source) $ do
        hPutStrLn stderr (file <> " needs formatting")
        exitFailure
