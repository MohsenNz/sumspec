{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}

module OverviewViewer (viewerStyle, viewerScript) where

import Data.Text (Text)
import Data.Text qualified as T
import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)

viewerStyle :: Text
viewerStyle =
  T.pack
    $( addDependentFile "app/overview-viewer.css"
         >> runIO (readFile "app/overview-viewer.css")
         >>= lift
     )

viewerScript :: Text
viewerScript = "<script>" <> source <> "</script>"
  where
    source =
      T.pack
        $( addDependentFile "app/overview-viewer.js"
             >> runIO (readFile "app/overview-viewer.js")
             >>= lift
         )
