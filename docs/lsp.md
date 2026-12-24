# SumSpec language server: plan

Notes for LSP development; the steps are tracked in `TODO.md` under
"Editor support". Built so far: parse recovery, diagnostics, the
outline, go to definition, references, semantic tokens, hover and
completion (features 1 to 4), the resolved model, and the Neovim plugin. See "What's built" below. Until errors
carry ranges, a diagnostic's range is the token at its position
(`tokenRange` in `lsp/SumSpec/Lsp/Position.hs`).

## Goal

A language server, `sumspec lsp`, that gives Neovim (the main editor)
and VS Code what `sumspec check` gives on the command line, live while
editing: errors and warnings, navigation, highlighting and completion.
Editor support is one of the main reasons for the language, so the
server comes before any other editor tooling.

## Decisions

- **LSP first.** Highlighting comes from the server (semantic tokens),
  so it uses the real parser. A tree-sitter grammar is optional and
  comes later (see "Highlighting").
- **In this repository, outside the core library.** The server reuses
  `SumSpec.Parser` and `SumSpec.Check`, so it lives with them, in the
  same cabal package: an internal library `sumspec-lsp`
  (`lsp/SumSpec/Lsp.hs`), so the core library keeps its few
  dependencies. It runs as a subcommand of the existing executable,
  `sumspec lsp` (stdio). Editor setup files go in `editors/`.
- **The `lsp` package** (haskell/lsp, the library HLS is built on).
  Add it in `sumspec.cabal`, not in `flake.nix`. `lsp-test` for tests.
- **A tiny base grammar per editor** as a fallback, so a file is
  coloured before the server attaches or when it isn't running.

## What exists already

- `parseSpec :: FilePath -> Text -> Either ParseError Spec`.
- `checkSpec` returns every error and warning, sorted by position, with a
  severity (`sumspec check` exits 0 with only warnings).
- Every `Name` in the AST (`SumSpec.Syntax`) carries its source position.
- `SumSpec.Pretty` prints the canonical form.
- Golden test corpora in `test/parse` and `test/check`, and the example
  specs in `example/`.

## What's built

The server (`lsp/SumSpec/Lsp.hs`) parses the document from the editor's
copy on each request, with no cache, using `parseSpecPartial`. Its pure
parts are modules of their own in `lsp/SumSpec/Lsp/`.

### Recovery

`parseSpecPartial` (`src/SumSpec/Parser.hs`) reads the definitions one
at a time. When one doesn't parse, it records the error and skips to the
next line whose first character, in column 1, is neither a space nor the
start of a `--` comment, then reads on. Every example starts its
definitions in column 1 and indents the lines that continue them. It
skips at least a line, unless the error is at the start of a line past
the definition's start, which may be the next definition.

- An error at the very start of a definition is reported with the hints
  of the definition before it (what could have continued it), as if
  nothing had been recovered: the parser parses that definition again
  to get them.
- An error in the version header or the header blocks stops the parse;
  the server then answers requests with nothing.
- An annotation's arguments may span lines inside brackets, so a bracket
  left open runs on to the end of the file. It is reported at the
  outermost open bracket, and recovery goes on from the line after the
  annotation, so the next definition is not lost.
- A parser error at another offset than the current one goes through
  `failAt` (`src/SumSpec/Lexer.hs`), never `setOffset`: that would put
  the offset out of step with the input, and shift every position
  after the recovery.

While a document has parse errors, the server shows every parse error
and no checker diagnostics; the partial AST still feeds the outline,
navigation and highlighting.

### The index (`lsp/SumSpec/Lsp/Index.hs`)

Every name in the spec, with its kind (type, variant, event, annotation,
constant, value), whether it is the definition, and its target (the
defining name), or none when it doesn't resolve. Definitions are the
atomics, type definitions, variants (inline payloads included), event
definitions, `__annotations` entries, constants, input bindings and `#x`. An
`__events` entry is a use of the event's definition.

Paths are resolved left to right. The head is a type, a constant when
it names one, or else the one variant with that name in the spec. Each
later name is:

1. a variant of the sum the path is at; else
2. a type of that name; else
3. the one variant with that name in the spec.

After a variant, the path is at its payload: a named type, or an inline
sum (`Landed (Spot | Field)`). A newtype (`T = A`) is followed to the
type it names, a few steps at most. The alternatives of `S.{A | B}` are
resolved from where `S` is; their arguments are paths of their own.

Whole inputs bind names after `.`. Nested patterns and the source can
bind names with `#x`. Input names are visible in every transition of the
event. Source names belong to one transition. A use (in the source, guard, target, dispatch, element key
`L[x]` or a shared path's key) points at the first binding with the
same text.

### The model (`src/SumSpec/Model.hs`)

`model :: Spec -> Model`, in the core library: every type with its
shape (atomic, sum, product, newtype, list), every variant with the sum
it belongs to (`Mode.Flying.Landed` for one in an inline payload), the
constants, the events (and whether `__events` lists them), the declared
annotations and the root type. A name defined twice keeps its first
definition.

`step` is the language's rule for a name after a dot: a variant of the
sum the path is at, or a `StepError` (not a variant of it, a newtype of
a sum, no variants). It's written only there: the checker's `resolve`,
constant and guard variants and reachability call it and word the
errors, and completion offers only what it accepts (`variantsAt`).
`resolvePath` and `resolveFrom` are lenient, for navigation on code that
doesn't check: on a `StepError` they try the sum behind newtypes, then a
type of that name, then the one variant with that name (see "The index"
below). The test group "model agrees with the checker" checks that, on
every spec the checker accepts, every path resolves and the lenient
reading equals `step`'s. The index, hover and completion read the spec
through the model, and the checker builds its `Env` from it. `renderModel` prints it for
the golden corpus `test/model/`.

### Hover (`lsp/SumSpec/Lsp/Hover.hs`)

Markdown with a `sumspec` code block: a type's definition (printed by
`Pretty`), a variant's path and the sum it belongs to, a constant's
definition, an event's input and its number of transitions (and whether
`__events` lists it), an annotation, a value's type (`T` of `T#x`).
Then the comments about the definition, read from the source since the
AST has none: the comment lines just above it at its indentation, and
the comment after it on its line with the comment lines under that one
at the same column. An event also gets the comment beside its
`__events` entry.

### Completion (`lsp/SumSpec/Lsp/Completion.hs`)

The line being typed seldom parses, so the context is the text before
the cursor, and the names come from the model of what parses:

- in a comment or a string: nothing;
- inside `__events { }`: the events defined but not listed; inside the
  other header blocks, nothing;
- after `@`: the declared annotations, with their comments;
- after `Path.`: the variants of the sum the path is at, by `step`: only
  what the checker accepts, so nothing after a newtype of a sum or a
  product;
- at the start of a line: `__init`, `__annotations`, and the events
  listed but not yet defined;
- elsewhere: every type and constant, and input and pattern bindings written so far
  in the definition being typed (read from its text).

Trigger characters are `.` and `@`; the editor filters by the prefix.

### Imports (layered specs)

A document that imports base specs (`__imports { core "file" }`) is read with
them: on each request and diagnosis, `loadImports` reads each base from
disk, relative to the document, and the model (`modelWith`) holds the
bases' names, qualified. A base open in the editor with unsaved changes
is still read from disk. A base's names keep their positions in its own
file, so go to definition gives a location there (with the name's range
as written in the base, without the qualifier), and hover reads the
comments from that file. Diagnostics check against the bases
(`checkSpecWith`); a base that can't be read, doesn't parse or has
errors is one error on its entry in `__imports`. Completion after `core.` offers
the base's types, constants and events, and the qualifier is a
`namespace` token.

### Semantic tokens (`lsp/SumSpec/Lsp/Tokens.hs`)

A lexical scan finds comments, strings, numbers, `__` words, operators,
`@name` and names. A name takes its kind from the index: `type`,
`enumMember` (a variant), `event`, `variable` (a value, or a constant
with `readonly`), `decorator` (an annotation), with `declaration` on a
definition. An unclaimed `by`, `not`, `and`, `or` or `in` is a keyword;
any other unclaimed name gets no token, so the editor's syntax file
colours it. Annotation arguments are opaque and get no tokens (a
comment inside them still does), so the editor colours them as one
unit; their extent is the parser's `scanArguments`. The legend is LSP's
standard one.

## Groundwork in the Haskell code

Do these before (or while) writing the server. Each comes with golden
tests.

1. **Ranges.** LSP diagnostics and semantic tokens need a start and an
   end. A `Name`'s end follows from its text; a `CheckError` has one
   position today, so give it a range (or derive one from the token at
   its position). Parse errors need a range too. Names are done:
   `nameRange` (`lsp/SumSpec/Lsp/Position.hs`) gives a name's range from
   its text, which navigation and semantic tokens use; errors are not.
2. **Parse recovery.** Done; see "Recovery" above. Still open: the
   checker should accept the partial AST, checking only the definitions
   that parsed without errors about the names they define.
3. **A resolved model, `SumSpec.Model`.** Done; see "The model" above.
   The checker's rule for a path step is `step` in it.
4. **Comments for formatting** (done). The parser supplies block offsets
   so `SumSpec.Format` can recover comments and line breaks from the source
   alongside the parsed spec.

## Features, in order

1. **Diagnostics**: parse and check on open and on change, publish
   errors (Error) and warnings (Warning). Usable on its own.
2. **Document symbols** (outline): types, constants, events, `__init`.
   **Go-to-definition and references** for type names, event names
   (`__events` entry to its transitions), annotations (a use to its line
   in `__annotations`), and constants.
3. **Semantic tokens**: type, variant, event, value name (`#x`, `x`),
   constant, annotation name and its opaque arguments, keywords (`__atomics`,
   `__init`, ...), context words (`by`, `not`, `and`, `or`, `in`),
   operators, literals, comments. The parser knows each role, which a
   regex grammar can't (a type vs a variant in a path, `by` as a word
   only inside `[T by K]`).
4. **Hover** (the definition of a type, the sum a variant belongs to, a
   constant's value, an annotation's declaration comment) and
   **completion**: type names after `::` and in patterns, variants after
   `.`, declared annotations after `@`, events in `__events`.
5. **Formatting** (done). `textDocument/formatting` applies the same
   fixed style as `sumspec fmt` to the current editor buffer. It returns
   one whole-document edit, or no edits for unchanged or invalid syntax.
6. **Rename** (done): the name under the cursor and every use of it in
   the document, with `prepareRename`. A name defined in a base spec, a
   qualified name, a qualifier and a name that doesn't resolve are
   refused, since the edit would reach another file or part of a name.
   The new name must have the shape of the old (a capital for types,
   variants, constants and patterns; a small letter for the rest) and
   not clash with a type, constant or pattern, an event or an annotation
   already defined.
7. Later: rename across files, code actions for checker suggestions (an element path
   for a list element, a missing `__events` entry), folding ranges.

## Highlighting

- **From the server**: semantic tokens (feature 3). Neovim (0.9+) and
  VS Code both lay them over their base highlighting.
- **Fallback, Neovim**: `syntax/sumspec.vim` in the
  [sumspec.nvim](https://github.com/MohsenNz/sumspec.nvim) plugin, a
  short Vim syntax file: comments, strings, numbers, `__` keywords and
  primitives, `@name`, `#name`, names, operators. It spell-checks
  comments only. The plugin's ftplugin links the semantic token groups
  (`@lsp.type.<type>.sumspec`) to the usual tree-sitter groups.
- **Fallback, VS Code**: a lexical TextMate grammar
  (`editors/vscode/syntaxes/sumspec.tmLanguage.json`) with the same
  tokens. It also serves Shiki, Sublime and GitHub (Linguist).
- **Optional later, tree-sitter**: folding, indentation, text objects,
  and Helix/Zed support. Keep it in `editors/tree-sitter-sumspec/`
  (nvim-treesitter can install from a subdirectory) and check it in CI:
  every file the Haskell parser accepts (`example/*`, valid
  `test/parse/*.sumspec`) must parse with no ERROR node. Annotation
  arguments up to the end of the line need care there (an external
  scanner if brackets must balance).

Every language change then also touches the fallback grammars (and
tree-sitter, if it exists); `AGENTS.md` lists them.

## Editor setup (sketch)

Neovim (0.11+): the plugin
[sumspec.nvim](https://github.com/MohsenNz/sumspec.nvim), a repository
of its own so that plugin managers can install it. It ships
`lsp/sumspec.lua`, which Neovim reads as the server's configuration, so
the user's config is only:

```lua
vim.lsp.enable("sumspec")
```

Enable LSP folding in the current SumSpec window with this command.

```vim
:setlocal foldmethod=expr foldexpr=v:lua.vim.lsp.foldexpr()
```

The server supplies folds for multiline header blocks, definitions and
consecutive standalone comments. Use `zc` to close a fold and `zo` to open it.

For document highlighting in Neovim, add this to your config before
enabling the server. When the cursor pauses over a symbol, Neovim
highlights its definition and uses in the current buffer.

```lua
local group = vim.api.nvim_create_augroup("SumSpecDocumentHighlight", { clear = true })
vim.api.nvim_create_autocmd("LspAttach", {
  group = group,
  callback = function(event)
    local client = vim.lsp.get_client_by_id(event.data.client_id)
    if not client or client.name ~= "sumspec"
        or not client:supports_method("textDocument/documentHighlight") then
      return
    end
    vim.api.nvim_clear_autocmds({ group = group, buffer = event.buf })
    vim.api.nvim_create_autocmd({ "CursorHold", "CursorHoldI" }, {
      group = group,
      buffer = event.buf,
      callback = vim.lsp.buf.document_highlight,
    })
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
      group = group,
      buffer = event.buf,
      callback = vim.lsp.buf.clear_references,
    })
  end,
})
```

VS Code: a minimal extension in `editors/vscode/` (`package.json`, the
TextMate grammar, a language configuration for comments and brackets,
and `vscode-languageclient` starting `sumspec lsp`). Its version and
release are its own, not `sumspec.cabal`'s.

## Testing

- Golden tests for recovery (a file with several broken definitions
  gives every parse error and checks the rest) and for ranges.
- `lsp-test` for the server (`test/lsp/Main.hs`, the test suite
  `sumspec-lsp-test`, which runs the server inside the test process, over
  pipes): open a document, expect diagnostics; ask for a definition,
  symbols, semantic tokens.
- The example specs as smoke tests: no diagnostics but the expected
  warnings.

## Open

- Whether diagnostics run on every change or after a short delay, for
  large specs.
