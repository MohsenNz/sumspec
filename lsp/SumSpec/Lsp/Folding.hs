{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module SumSpec.Lsp.Folding (foldingRanges) where

import Data.List (sortOn)
import Data.Text (Text)
import Data.Text qualified as T
import Language.LSP.Protocol.Types (FoldingRange (..), FoldingRangeKind (..))
import SumSpec.Parser (BlockSpan (..), specBlockSpans)

-- | Fold complete multiline blocks and runs of standalone line comments.
foldingRanges :: FilePath -> Text -> [FoldingRange]
foldingRanges file source = sortOn (._startLine) (blocks <> comments)
  where
    blocks =
      [ range start end (if imports then Just FoldingRangeKind_Imports else Nothing)
      | BlockSpan start end imports <- specBlockSpans file source
      , start < end
      ]
    comments = commentRanges 1 (T.lines source)

    range start end kind =
      FoldingRange
        (fromIntegral (start - 1))
        Nothing
        (fromIntegral (end - 1))
        Nothing
        kind
        Nothing

    commentRanges _ [] = []
    commentRanges line (text : rest)
      | isComment text =
          let
            (run, remaining) = span isComment rest
            end = line + length run
          in
            [range line end (Just FoldingRangeKind_Comment) | line < end]
              <> commentRanges (end + 1) remaining
      | otherwise = commentRanges (line + 1) rest
    isComment = T.isPrefixOf "--" . T.stripStart
