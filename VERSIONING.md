# Versioning

SumSpec has two version numbers that change for different reasons.

| | Example | Changes when | Recorded in |
|---|---|---|---|
| **Language version** | `1.0`, `1.1`, `2.0` | The language changes | [Language specification](spec/sumspec.md), `CHANGES.md` |
| **Tool version** | `0.1.0.0` | Every release of `sumspec` | `sumspec.cabal`, `CHANGES.md` |

The language version belongs to the language, not to the `sumspec`
tool: agents and other tools read SumSpec too, and they need to know
which features a spec may use without looking at this implementation.

## Before the first stable release

All 0.x tool releases are betas. The language stays at **1.0, in
development**. Any beta may break existing specs or change their meaning.
Pin the tool version if you need reproducible results.

- Every change, additive or breaking, goes straight into 1.0 and
  `spec/sumspec.md`.
- No version checks in the tool, no "Added in" notes, and no warnings
  kept for older forms. A form that's removed is just an error.
- Record changes under **Unreleased** in `CHANGES.md`. Flag breaking
  changes and explain how to migrate from the previous beta.
- For breaking language, library or CLI changes, bump the tool's
  major version within 0.x (for example, `0.1.0.0` → `0.2.0.0`).
  Use the usual minor and patch increments for features and fixes.

Tool version `1.0.0.0` is the first stable release. It freezes language
1.0 and starts the language compatibility guarantees below.

## Language version

The language version is `major.minor`:

- **Major** goes up for a **breaking change**: one after which an
  existing valid spec is invalid, or valid but with a different meaning.
  The minor version starts again at `0` (`1.3` → `2.0`).
- **Minor** goes up for an **additive change**: every spec that was
  valid before stays valid and keeps its meaning. Examples: a new
  optional syntax, or something that used to be an error and now has a
  meaning.

There is no patch number. Corrections and clarifications to a spec
document don't change the language, so they don't change its version.

A spec written for `1.1` is valid in `1.2` and every later `1.x`, with
the same meaning. It isn't necessarily valid in `1.0` or in `2.0`.

### Language specification files

- [`spec/sumspec.md`](spec/sumspec.md) defines the language throughout
  the 1.x series. Each minor version adds to the document.
- When 2.0 ships, move the 1.x definition to `spec/sumspec-v1.md`, put
  the full 2.x definition in `spec/sumspec-v2.md`, and turn
  `spec/sumspec.md` into an index linking to the current definition and
  older versions. Later major versions get their own files and index
  entries. Limit edits to older definitions to corrections and
  clarifications.
- `spec/grammar.ebnf` describes the current language version.
- `spec/proposals.md` holds ideas that are in no version yet. Each
  proposal says whether it's additive (next minor version) or breaking
  (next major version).

### "Added in" notes

Everything in a major version's first release (`1.0`, `2.0`) needs no
note. Every feature added in a later minor version gets a line under
its section heading in the current language definition.

```
## Event inputs

Added in 1.1.
```

So a reader of the document, human or agent, can tell which features a
given language version has.

## Tool version

`sumspec.cabal` follows the Haskell [Package Versioning
Policy](https://pvp.haskell.org): `A.B.C.D`, where `A.B` is the major
version.

- **Major** (`A.B`): a breaking change to the library API or the CLI,
  or support for a new major language version.
- **Minor** (`C`): new features, including support for a new minor
  language version.
- **Patch** (`D`): bug fixes only.

A tool release doesn't have to change the language version: a release
that only fixes bugs or improves error messages implements the same
language version as the one before it.

The version in `sumspec.cabal` changes at release time, not with every
change.

## CHANGES.md

`CHANGES.md` lists every tool release, newest first, with the language
version it implements. Work that isn't released yet goes under
**Unreleased**. Each entry says whether it affects the language or the
tool.

## Releasing

1. Use language version 1.0 for all betas and the first stable release.
   For subsequent stable releases,
   keep the language version if there are no language changes, bump the
   minor version for additive changes, or bump the major version for
   breaking changes.
2. Move the **Unreleased** entries in `CHANGES.md` under the new tool
   version, with the date and the language version.
3. Set `version:` in `sumspec.cabal` to the new tool version. If the
   language version changed, also set `latestVersion` in
   `src/SumSpec/Version.hs`.
4. For the first stable release, remove the beta notices from the README
   and language definition. For later minor language releases, add the
   "Added in" notes. Keep the definition's version current.
5. Push the release commit to `main`. Run **Build SumSpec** from GitHub
   Actions with the **publish** input enabled.
6. After the Linux and macOS archives pass their checks, GitHub Actions
   creates the tag for the version in `sumspec.cabal` (for example
   `v0.1.0.0`), attaches the archives and `SHA256SUMS`, and marks
   0.x releases as **Pre-release** and stable releases as **Latest**. See [Building downloadable binaries](DEVELOPMENT.md#building-downloadable-binaries)
   for manual builds you can download before publishing.

Tags are for tool releases only; `CHANGES.md` says which language
version each release implements.

## Starting a new major language version

1. Collect the breaking changes and release them together, not one at a
   time.
2. Copy the current definition to `spec/sumspec-v<N+1>.md`, apply the
   changes, and remove the "Added in" notes for features carried into the
   new major version. For 2.0, also move the 1.x definition to
   `spec/sumspec-v1.md` and create the index at `spec/sumspec.md`. For
   later major versions, update the index.
3. Update `spec/grammar.ebnf`, the checker and the tests.
4. Update the examples in `example/` to the new version. Older versions
   of them stay in the git history.
5. Bump the major tool version.
