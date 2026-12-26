# TODO

## Remaining

### Closer to an EFSM (`spec/efsm-gaps.md`)
Decide on each gap, one at a time, then move it to `proposals.md`:
- [ ] Where a local transition applies (decided in part; waits for
      derived values in "How updates change values").
- [x] Require `__init` immediately after `__events` in the declaration order.
      Preserve forward references.
- [x] Event inputs.
- [x] Introduce event inputs with `.\` and bind whole values after `.`.
- [x] Require every defined type to belong to the root state, exempting
      atomics and types in `__inputs`.
- [x] Declare reusable event input types in an optional `__inputs` header.
- [x] Multiple event inputs, positional dispatch arguments and reactions.
- [x] Event outputs (decided: none; side effects go in annotations on
      transitions).
- [ ] Guards on data: see "Guards on data, in steps" below.
- [x] How updates change values, Part A: named values.
- [x] How updates change values, Part B: derived values (replaced by
      arithmetic in targets, now in v1: "Computed values" in
      `spec/sumspec.md`).
- [x] How updates change values, Part C, step 1: empty list values.
- [x] How updates change values, Part C, step 2: keyed insert and delete
      (see `spec/list-updates.md`).
- [x] Bulk deletion and reachability for concrete enum
      keys in root lists (see `spec/list-updates.md`).
- [ ] Nondeterminism between transitions: first match, once guards
      exist (see gap 5).
- [ ] Values inside a new state (decided in part: see `spec/efsm-gaps.md`
      gap 7; literals and arithmetic in targets are in v1, the warning
      for a part nothing sets is open).

### Guards on data, in steps
The design is in `spec/proposals.md` ("Guard on data", "Prelude"). Do
the steps in order; each one moves `sumspec.md`, `grammar.ebnf`, the
examples, the golden tests and `CHANGES.md` together.
- [x] 1. Primitive types: `__int`, `__float`, `__text` as the base of an
      atomic in `__atomics` (`Port = __int`). Types only: the atomic is
      still a leaf. No literals or operations yet.
- [x] 2. Guards with pattern predicates only: a `//` clause before `->`;
      read where the source is (after `P =>`, its patterns are arguments
      of `P`); `not`, `and`, `or`; binds no value; the overlap warning
      reads guards. Needs no primitives.
- [x] 3. Guards with comparisons and literals: `== != < <= > >=` on
      names, integer, decimal and string literals, and variants of sums
      without payloads (ordered by declaration); a newtype inherits its
      base's operations, so `Meters` and `Seconds` still don't compare.
      `in` moved to "Later".
- [x] 3b. Named constants: `__consts { BatteryLowThreshold = BatteryCharge(15) }` as
      a side of a comparison.
- [ ] 4. {Optional, later} Prelude: an embedded `.sumspec` with
      `Bool = True | False`, `Int = __int`, `Float = __float` and
      `Text = __text`; a definition of the same name in the user's spec
      replaces it.

### Editor support
The plan is in `docs/lsp.md`. In order:
- [x] `sumspec lsp` with diagnostics (the `lsp` package). A range is the
      token at the error's position for now.
- [ ] Ranges on errors (start and end). Names have them in the
      language server (a name's end follows from its text), which
      covers navigation and semantic tokens; errors still use the token
      at their position.
- [x] Parse recovery per definition: every parse error
      (`parseSpecPartial` also gives the partial AST).
- [ ] Check a partial AST in the language server, without spurious
      errors about names whose definitions didn't parse.
- [x] Document symbols, go-to-definition, references.
- [x] Semantic tokens.
- [x] Neovim: the plugin `sumspec.nvim` (a repository of its own), with
      the filetype, the server's configuration and a fallback syntax
      file.
- [ ] VS Code: an extension with a TextMate grammar (also for Shiki,
      Sublime and GitHub) and `vscode-languageclient`.
- [x] A resolved model (`SumSpec.Model`), then hover and completion.
- [x] Rename, within the document (`SumSpec.Lsp.Rename`).
- [x] Code folding in the language server.
- [ ] Rename across files: a base's name used by the specs that import it.
- [x] Preserve blank lines between groups of top-level definitions.
- [x] Comment-preserving formatting through `sumspec fmt` and the language server.
- [x] Move handwritten formatter layouts into `test/format/` golden tests.
- [x] Align paths in each `__uses` block in formatted and canonical output.
- [x] Preserve compact annotation lists and align multiline annotations.
- [x] Align inline guards in adjacent one-line events.
- [x] Align annotations on simple sum variants.
- [x] Align annotations across multiline product fields.
- [x] Align arrows in groups of one-line transitions and guards.
- [x] Wrap long input lists with leading commas and compact bindings.
- [x] Preserve valid layouts and check formatting in CI for the examples and Parvaz specs.
- [ ] {Optional, later} A tree-sitter grammar.

### Versioning
- [x] Allow breaking changes during beta and publish 0.x as pre-releases.
- [ ] Release the first beta (0.1.0.0): date it in `CHANGES.md`, then run **Build SumSpec**
      with publishing enabled.

### Later (`spec/proposals.md`)
Not part of v1. Each one changes the semantics, so it needs a spec
update before any code:
- [x] `=>` (shared construction path).
- [ ] Naming an element (`Todos[id]#t`).
- [x] Alternatives in a pattern (`Page.{Home | Logs}`).
- [x] Branches on a shared path (`:: App => A -> B => C -> D`), with `/`
      chaining shared paths.
- [x] Consecutive sources sharing a target or guard group (`=> A => B -> C`).
- [x] Branches on a guard, with an optional `// otherwise` fallback.
- [x] Annotations (`__annotations`), also on transitions: names
      checked, arguments opaque.
- [x] Layered specs (core and UI): `__imports`, qualified names, events
      that dispatch base events (`>>`) or react to them (see "Layered
      specs" in `spec/sumspec.md`).
- [x] Named guards (`__guards`), including parameterless predicates,
      module and base imports, diagnostics and editor support.
- [x] Stateless modules (`__module` and `__uses`), shared type identity,
      qualified constants and patterns, and editor support.
- [ ] Layered specs, more: occurrences and the "never dispatched"
      warning, several dispatches, shared bases, transitive
      dispatch, `as`, splitting the drone example (see "Layered specs,
      more" in `spec/proposals.md`).
- [x] A dispatch's source implies its event's sources: an error when the
      source can hold in some state where the event can't happen, not
      only a warning when it excludes every source of the event. Read by
      variants; the event's guards are taken to hold.
- [x] Parvaz core: `parvaz/parvaz-core.sumspec`, the domain of
      `parvaz.sumspec` as a base spec (see `parvaz/NOTES.md`).
- [x] Parvaz UI: `parvaz/parvaz-ui.sumspec`, a layer over the core (see
      `parvaz/NOTES.md`).
- [x] Keyed projections using a key read from base state, such as the
      mission the run flies (see `spec/proposals2.md`).
- [x] `__from`: projections, a layer's types that read a part of a base's
      state and are never written (see "Projections" in
      `spec/sumspec.md`). Presentation goes on them, in the layer.
- [x] `__from` takes its own `type_path` rule.
- [x] Variant payload selection in `__from` paths (see `spec/proposal3.md`).
- [x] Declare shared paths in one optional `__paths` header.
- [ ] Element keys in a named path, through parameters
      (`__paths { Sel(at) = core.Core / core.Missions[at] }`, used as
      `Sel(at) =>`).
- [ ] Move Parvaz's presentation annotations (`@status`, `@view`,
      `@region`) from the core's types to the UI's projections.
- [ ] Computed projections (`:=`, Part B in `spec/efsm-gaps.md`): a value
      worked out from the base's data, such as a count or a route's length.
- [x] Insert a bound product as a whole keyed list element.
- [x] A target adds or removes one element of a keyed list, instead of
      writing the whole list (`Missions'`).
- [ ] The overlap check reads `x == V` and `x != V` on a sum with payloads,
      as it does on an enumeration.
- [x] `__default`: a type's default (`About __default Closed`,
      `Zoom = Int __default 16`), checked against the type; a part
      `__init` or a new state leaves out takes it. Replaces `@default`.
- [x] Declare constants in one optional `__consts` header.
- [ ] With literal patterns, a constant may also stand where a pattern
      goes (`Settings(DefaultPort)`; see `spec/literal-patterns.md`).
- [x] Group named state patterns in one optional `__patterns` header.
      Expand uses such as `Setting(v)` before checking. See "Named patterns"
      in `spec/sumspec.md` and the Parvaz examples.
- [x] A layer uses a base's patterns (`core.ReadyToFly`), their bodies
      qualified as the base's events are. Its paths stay local.
- [ ] Warn about an unused named pattern. Its body is checked
      only through its uses.
- [ ] Dependent types and generic types.
- [x] Arguments through a named product: a variant or a newtype that holds
      a named product takes the product's factors directly, one level
      only (see "Arguments in state patterns" in `spec/sumspec.md`).
      Preferred over variant refinement and a type `__alias`.
- [ ] Variant refinement (`PMode.ShowMission = ...`): on hold, see
      "Arguments in state patterns" in `spec/sumspec.md`.
- [ ] Several events with one transition (`g, h :: Y -> Z`).
- [ ] `<-` shorthand.
- [x] Named constants (`__consts { BatteryLowThreshold = BatteryCharge(15) }`): in
      v1 as comparison sides in guards (see "Named constants" in
      `spec/sumspec.md`).
- [x] Bare binding (`Attempts(#n)`): in v1 (see "Bare binding" in
      `spec/sumspec.md`).
- [x] Bind a keyed list and test a key in one source pattern (`L#xs[k]`).
- [x] Read a bound list’s length in guards (`xs.len`).
- [x] Membership in guards (`i in ids`): in v1 (see "Membership" in
      `spec/sumspec.md`).
- [x] Equality on every type (`==` and `!=` on products, lists and sums
      with payloads): in v1 (see "Comparing values" in `spec/sumspec.md`).
- [x] Arithmetic in targets (`Attempts(n + 1)`, `Attempts(0)`,
      `Attempts(n * 2)`, inside a head that holds one value): in v1 (see "Computed values" in
      `spec/sumspec.md`).
- [ ] Arithmetic in guards, with the same expressions (see "Arithmetic,
      more" in `spec/proposals.md`).
- [ ] Literal patterns in sources, guards and inputs (see "Literal
      patterns" in `spec/proposals.md`); decide whether a literal may be
      a variant's payload directly, as a value in a target already is.
- [ ] default on List, e.g: `Items = [Mode] __default [On, Off, Off]` or `__default []` as an
      empty list as default
- [ ] accept `__from` in newtype after type-body too, just like `__default` and annotations

## Workflow diagram overview

- [x] Export one grouped Mermaid diagram per spec and add pan, zoom, and
      workflow links to the offline report.
