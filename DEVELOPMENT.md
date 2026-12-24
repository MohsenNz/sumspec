# Development

How to build, run and test `sumspec`, the parser and type checker for
SumSpec, written in Haskell.

## Development environment

Every tool runs inside the Nix flake (GHC, cabal, HLS, fourmolu):

```
nix develop
```

The shell sources `.env` for local settings such as a proxy. It's
git-ignored; copy `.env.example` to start one.

Note: alternatively you can enable direnv with `direnv allow` to enable `nix develop`
each time you enter the directory.

## Using the `sumspec` CLI

Inside `nix develop`, build and run the CLI with cabal:

```
cabal run sumspec -- check example/drone.sumspec
```

To install `sumspec` on your `PATH`, use the flake's package:

```
nix profile add .           # install
nix profile upgrade sumspec   # update after changes (see `nix profile list` for the name)
nix run . -- check FILE     # or run it without installing
```

Nix takes the dependencies prebuilt from the binary cache and compiles
only `sumspec`, without running the tests. It builds the files git
tracks, so `git add` new files first.

`cabal install exe:sumspec` works too, but run it inside `nix develop`.
Cabal keeps one package store per GHC build, and the flake's GHC is the
one that already has the dependencies built; with another GHC (one from
`~/.nix-profile`, say), cabal compiles every dependency, `lsp` and
`lens` among them, from scratch.

### `sumspec check FILE`

Parses the spec and type-checks it. A valid spec prints nothing and exits
with code 0. Otherwise every error is printed to stderr, sorted by
position, and the exit code is 1.

Warnings point at parts of a valid spec that are less precise than they
could be, such as a transition inside a list element that doesn't say
which element it changes. They are printed like errors, marked
`warning:`, and a spec with only warnings exits with code 0:

```
$ sumspec check test/check/error-bad-path.sumspec
test/check/error-bad-path.sumspec:10:20:
   |
10 | notVariant :: Page.Nope -> Page.Home
   |                    ^
Nope is not a variant of Page
...
```

### `sumspec parse FILE`

Parses the spec without type-checking it, and prints it back in a
canonical layout: one definition per line, with comments removed. A
parse error is printed to stderr with exit code 1.

```
$ sumspec parse test/parse/v1-initial-state.sumspec
...
__init :: Z(Y.V1)
Z = Y * C
Y = V1 | V2 | V3 A
trans1 :: Y.V1 -> Y.V3(A)
trans2 :: Z(Y.V1 * C) -> Z(Y.V2 * C)
```

### `sumspec lsp`

Runs the language server on stdin and stdout, for an editor to start. It
shows every parse error, or else every error and warning of the checker,
as you edit, and gives the outline, go to definition, references, hover,
completion and semantic highlighting. For Neovim, see the
[sumspec.nvim](https://github.com/MohsenNz/sumspec.nvim) plugin.

## Running the tests

```
cabal test
```

The core suite discovers `.sumspec` files in four directories. Each file
has a matching `.golden` file with the expected output.

- `test/format/` holds formatter inputs and expected layouts. The suite also
  checks that formatting preserves syntax and that a second pass changes
  nothing. Width tests that generate exact character counts live in
  `test/Main.hs`.
- `test/parse/` checks the canonical form or the parse error.
- `test/check/` checks for `OK` or the expected diagnostics.
- `test/model/` checks the resolved model.

The example specs are also parse, check and model cases. To add or update
golden files, run `cabal test sumspec-test --test-options=--accept`, then
review every new or changed golden file.

The language server has its own suite, `cabal test sumspec-lsp-test`,
which drives the server with `lsp-test`.

Format the code with fourmolu before committing:

```
fourmolu -i src app lsp test
```

## Building downloadable binaries

Develop on a branch and open a pull request when the changes are ready
for review. GitHub Actions runs the Cabal test suites on pull requests
and pushes to `main`.

To build a downloadable binary for a branch, open **Actions → Build
SumSpec → Run workflow**, select the branch, and leave **publish**
unchecked. After the run passes, download the Linux or macOS archive
from **Artifacts** on the run summary.

To publish, run the workflow on `main` with **publish** checked.
The workflow marks 0.x versions as beta pre-releases and stable versions
as **Latest**. See [the release checklist](VERSIONING.md#releasing).

## Project layout

- `src/SumSpec/Syntax.hs`: the AST.
- `src/SumSpec/Lexer.hs`, `src/SumSpec/Parser.hs`: tokens, and one
  parser per rule in `spec/grammar.ebnf`.
- `src/SumSpec/Pretty.hs`: prints an AST back as canonical source.
- `src/SumSpec/Model.hs`: the resolved model of a spec.
- `src/SumSpec/Check.hs`: the type checker.
- `lsp/SumSpec/Lsp.hs`: the language server, an internal library, with
  `lsp/SumSpec/Lsp/` (positions, the index of names, semantic tokens,
  hover, completion).
- `app/Main.hs`: the `sumspec` command-line tool.
- `test/Main.hs`: the golden test runner.
- `test/lsp/Main.hs`: the language server tests.
- `editors/`: editor setup; the Neovim plugin is its own repository,
  `sumspec.nvim`.

## More

- `TODO.md`: what's done and what remains.
- `CHANGES.md`: every user-visible change, under **Unreleased**.
- `VERSIONING.md`: the language version and the tool version.
- `docs/lsp.md`: the plan for the language server.
- `docs/sumspec-vs-quint-tla.md`: how SumSpec relates to Quint and TLA+.
