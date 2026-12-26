# Changes

Every release of `sumspec`, newest first, with the language version it
implements. See `VERSIONING.md` for how versions are numbered.

## Unreleased

Language version 1.0, in development. [Beta releases](VERSIONING.md#before-the-first-stable-release)
may break existing specs or change their meaning.

### Language

- Share a target or a group of guarded targets across consecutive sources
  under a shared path (`:: App => A => B -> C`). Names used in the shared
  ending must have the same type in every source.

- Define reusable predicates in `__guards` after `__patterns`. Call them
  locally or through `__uses` and `__imports`. Write parentheses for
  every call, including `ready()`.

- Share types, constants and named patterns in a stateless `__module`.
  Use `__uses { ids "todo-types.sumspec" }` before `__imports`. Applications
  and layers can use the same types under different qualifiers.

- **Breaking change** Arrange sections in this order, skipping unused
  optional blocks. Applications start with `__version`, `__uses`, `__imports`,
  `__annotations`,
  `__atomics`, `__events` and `__init`. Put state type definitions next,
  followed by `__inputs`, `__consts`, `__paths`, `__patterns`, `__guards`
  and event definitions. Forward references still work.

- **Breaking change** Move `__path` declarations into a single `__paths`
  block and `__const` declarations into a single `__consts` block.
  Drop the prefix on each entry, as in `__paths { Editor = App / Page.Editor }`
  and `__consts { Max = Count(10) }`. References stay the same.

- **Breaking change** Move all `__pattern` declarations into a single
  `__patterns { ... }` block before event definitions. Drop the
  prefix on each entry, as in `__patterns { Ready = App(Link.Up) }`.
  Pattern uses stay the same.

- Declare reusable event input types in an optional `__inputs` block.
  These types may be outside the root state.

- Keyed list inserts accept a whole product binding, as in
  `+Todos[id](todo)`, as well as individual factors.

- Write event inputs as `rename .\ TodoId, Title . id, t`. Give each
  input a name or `_`. Inside inputs, `#name` binds nested values only.
  Dispatch them in order with `>> core.rename(id, t)`. Reactions can
  omit the inputs or repeat the full signature.

- Every type defined outside the blocks must be part of the root state.
  Move products used only to group event inputs into `__inputs`, or
  pass their factors as separate inputs.

- A source can bind a whole keyed list and require a key with `L#xs[k]`.
- Guards can read the length of a bound list as `xs.len`.

- Several guarded branches can share one source, including inside a
  shared path. An optional final `// otherwise` branch follows one or
  more explicit guards and applies when none of them hold.
- Projection paths can select a sum variant's payload, as in
  `__from base.Root / base.Session.Open`. A projection is absent while
  the selected variant is inactive.
- A keyed projection can read its key from base state, as in
  `core.Missions[core.Run.Active / core.At]`. It is absent when the key
  path cannot be read or the list has no matching entry.
- Bulk deletion `-L[each](P)` removes matching elements.
- Reachability can follow concrete enum keys through keyed list updates
  and warn about a later source or guard with an impossible key test.

- Keyed lists support `+L[k](...)` for insertion and `-L[k]` for
  deletion in targets. The checker requires the source or guard to
  establish that the key is absent or present, respectively.

- Empty list values such as `Todos([])` set a named list to empty in a
  target or in `__init`. They work with ordered and keyed lists.

- Keyed projections let `__from core.Core / core.Missions[core.At]`
  read one mission using the `core.At` factor beside the projection.
  The checker validates the key type, the sibling factor, and the
  projection body against the list's element type. Parvaz uses this
  for the selected-mission view.
- Defaults: `About __default Closed = Closed | Open Panel` and
  `Zoom = Int __default 16` give the value a part of a type takes when
  `__init` or a new state leaves it out, or writes it bare. Without a
  default a part is built from its parts (a product's factors, a sum's
  variants, a newtype's base), and a list or an atomic is any value. It
  goes after the type's name, or after a newtype's body, before the
  annotations. The value is a literal, a variant (a path into an inline
  payload) or a constant of the type, and the checker checks it fits; a
  product, a list, an atomic with no base and a projection take none.
  The reachability warnings read defaults: a variant only a missing
  default reached is now reported, and in a layer a base's part may
  hold any of its values. It replaces the opaque `@default` annotation,
  which the examples and the Parvaz specs no longer use.
- A layer uses its bases' named patterns, qualified like their types:
  `core.ReadyToFly` stands for the base's `ReadyToFly`, its body's
  names qualified too (`core.AircraftLink.Connected(...)`). It goes
  where a pattern goes, takes its arguments as the base's does, and a
  layer's own pattern may use it. A base's named paths stay local: a
  path goes before `=>`, on a type of the base, which a layer can't
  write. `parvaz-ui` uses the core's `ReadyToFly` and `Armed` instead of
  copies of them.
- A dispatching transition's source and guard imply a source of the
  event it fires: `>> core.stop`, with `stop :: Link.Up -> Link.Down`,
  needs `core.Link.Up` in the source or a guard. Read by variants, as
  the overlap check reads them: a sum left open passes when the event
  has a source for each variant, a projection's variants are its base
  part's, and the event's guards are taken to hold. It is an error;
  the warning about a dispatch whose source excludes every source of
  the event is now this error. `parvaz-ui` saves an edited plot only
  while the mission is NotStarted and no run is active.
- Named paths such as `__paths { Editor = App / Page.Plan / PlanPage.Plot }`
  expand before `=>`. A path may use another path. The checker
  reports a name that isn't new, a path defined twice, a cycle, a path
  where a pattern goes and a pattern before `=>`; an error in a path is
  reported at the use, pointing into it.
- A projection's path joins its types with `/`:
  `__from core.Core / core.AircraftLink`, instead of
  `__from core.Core(core.AircraftLink)`.
- Projections: `HomeAircraft __from core.Core(core.AircraftLink) = Disconnected | Connected (core.BatteryReserve * Battery)`
  makes a layer's type read a part of a base's state instead of holding
  its own value. The path is a chain of the base's types, from the base's
  root, or from where an enclosing projection reads. The body fits the
  source: some of a product's factors, every variant of a sum, a keyed
  list's element. No target or `__init` writes a projection; sources and
  guards read it like any state, and a layer's presentation annotations
  go on it. The checker reports a path that isn't a chain of the base's
  types or starts in the wrong place, a body that doesn't fit, a write,
  `__from` in a spec without imports, and `__from` after the annotations.
- In `__patterns`, `Setting(v) = App(PlotEditor(core.Plot.Drawn(core.RouteSettings(v))))`
  names a state pattern with parameters, and `Setting(v)` uses it, the
  arguments separated by commas (`Selected(at, MissionState.Stopped)`).
  A use stands for the body with each parameter replaced by its
  argument, and is expanded before checking, in sources, targets,
  guards, inputs, dispatches and `__init`; a pattern without parameters
  whose body is a chain of paths is also a shared path (`Ed => a -> b`).
  The checker reports a name that isn't new, a pattern defined twice, a
  repeated or unused parameter, a body that names a value or uses a name
  that isn't a parameter, a cycle, a use with the wrong number of
  arguments, a comma after a head that isn't a pattern, and a pattern
  that can't be a shared path. An error in an expansion is reported at
  the use, pointing into the body. A layer uses its bases' patterns
  under qualified names. `parvaz/parvaz-core.sumspec` uses them.
- Arguments through a named product: a variant carrying one named product
  (`| Drawn PlotDrawn`), or a newtype of one (`B = D`, `D = G * H`), takes
  the product's factors directly, one level deep: `Plot.Drawn(Boundary)`
  for `Plot.Drawn(PlotDrawn(Boundary))`, `B(G * H)` for `B(D(G * H))`. A
  lone name stands for the whole value or a factor, by its type. The long
  form stays valid; the short one was an error.
- Layered specs: a spec may import base specs, `__imports { core
  "todo-core.sumspec" }`, and write everything the base declares with the
  qualifier, one token (`core.Todos`, `core.toggleTodo`). The layer's root
  holds the base's root as a factor (`App = Filter * core.Core`); its
  sources and guards read the base's state through it, and no target or
  `__init` writes inside it. A transition fires a base event after its
  target, in the same step, `-> ... >> core.rename(id, t)`, giving the
  event's inputs; a layer reacts to a base event with transitions for its
  name (`core.clearCompleted :: ...`), which happen whenever it does. The
  checker reports a file that can't be read, doesn't parse or has errors,
  an import cycle, a file reached through two imports, an unknown
  qualifier or base name, a root without the base's root, a write inside
  the base's state, and a dispatch or reaction that doesn't fit the base
  event, and a dispatch from a source where the event may not happen.
  It warns about a reaction that can apply in the same state as a
  transition firing its event. `example/todo-core.sumspec` and
  `example/todo-ui.sumspec` split TodoMVC into a core and a UI.
- Element paths over several elements, with the word `each`:
  `L[each in xs]` is every element of the keyed list type `L` whose key
  is in the list `xs`; on the source side each must exist and match.
  `L[each]` is every element that matches; the others keep their values.
  `#x` after `each` names each one's key (`L[each #x in xs]`,
  `L[each #x]`), and the target writes those elements `L[x](...)`. It's
  written on the source side or in a shared path, once per transition,
  never on the target or in a guard. `example/git.sumspec`'s
  `mergeConflicted` (which takes the conflicting paths as input),
  `commit` and `mergeAbort` use it, each in one transition with the rest
  of its effect, and no longer warn, and the warning
  about a transition that doesn't say which element suggests it.
- Computed values in targets: a target may set a value computed from the
  names the transition gives, literals and named constants, with `+`,
  `-`, `*` and parentheses (`Attempts(n * 2 + 1)`). A computed value is
  always the whole argument of a head that holds one value: a newtype
  (`Attempts(n + 1)`), a variant carrying one type
  (`Link.Failed(n + 1)`) or an element (`Scores[id](s * 2)`), never a
  factor or a whole side. Such a head takes no factors, so `*` between
  values under it is a multiplication. A plain literal or constant is a
  value too (`Attempts(0)`, `Count(Start)`), also in `__init`, which
  names no value; a lone constant may stand as a factor, as a name does.
  Every name and constant has the type the head holds, every literal
  fits it, and an operator needs an `__int` or a `__float` (or a newtype
  of one). A computed value is an error in a source, an input or a
  guard.
  `example/todomvc.sumspec` counts the items left when a todo is added.
- Guards: `// condition` after a transition's source and before `->`.
  The condition is built from patterns with `not`, `and`, `or` and
  parentheses (`not` binds tightest). A guard is read where the source
  is: after a shared path (`App =>`) its patterns are arguments of that
  path, and without one they describe the source's own type, so a guard
  sees as much of the state as the source does, and `=>` widens it. It
  binds no value, but may use a name the transition binds. The overlap
  warning for transitions of one event now also reads
  guards: two transitions with guards that exclude each other do not
  overlap, and so do comparisons of a name with a literal or variant
  (`c < 15` and `c >= 15`).
- In `__consts`, `BatteryLowThreshold = BatteryCharge(15)` or
  `MinimumFix = GPSFix.Fix3D` defines a fixed value with a name, used as
  either side of a comparison in a guard (`c <= BatteryLowThreshold`).
  The body is a type with one literal in parentheses, or a variant
  without a payload; the literal fits the type as in a comparison.
  A constant has the type it names, so `c` must be a `BatteryCharge`.
  It is a value, not a type: never a factor, payload, pattern, input or
  list element. It shares its name space with the types. The overlap
  warning reads a constant as its value.
- Equality on every type: `==` and `!=` now compare products, lists and
  sums with payloads, by structure, so `in` works on any list. A list
  compares in order, and a keyed list by its keys, in any order. A
  variant without a payload is a value of any sum (`x == Shape.Square`).
  `< <= > >=` still need a number or an enumeration.
- Membership in guards: `x in ys` holds when a value is an item of a list
  value, and `not (x in ys)` when it isn't. The right side is a name of a
  list type, keyed or not; the left side is a name, a literal, a variant
  or a constant of the element type. A key is tested with an element
  path: `// Todos[k]` and `// not Todos[k]`. The overlap warning takes
  the same membership or element path, true and false, to exclude each
  other, and two element paths with differently named keys can pick
  different elements, so they no longer exclude each other. `in`, like `not`, `and` and `or`, is now refused as a value name
  in a condition.
- Bare binding: `Head(#n)` names the one value inside a newtype, a
  variant carrying one type or an element that isn't a product, without
  writing its type. `Attempts(#n)` means `Attempts(Int#n)`, and all the
  rules for names apply. A newtype of a newtype binds the next value.
- Comparisons in guards: `== != < <= > >=` between a name the
  transition binds, a literal (integer `15`, decimal `1.5`, string
  `"abc"`) and a variant (`GPSFix.Fix3D`). Two values compare only if
  they have the same type; `< <= > >=` need an `__int`, a `__float` or a
  sum without payloads, which is ordered by its variants, first smallest.
  `==` and `!=` also take `__text` and an atomic with no base.
- Primitive types: `__int`, `__float` and `__text` are the built-in base
  types. An atomic gets one as its base in `__atomics`
  (`Port = __int`, `Name = __text`); a bare atomic (`Timestamp`) stays
  opaque. It is still a leaf: it takes no arguments, and can be an
  event's input or a list's key type. A primitive is written only there,
  and an atomic takes no annotations (a type that needs more is a newtype
  of it). Literals and operations come with guards. `example/todomvc.sumspec`
  gives `Count` and `Text` a base this way.
- Shared path: `=>` writes a path both sides of a transition share
  once, `Files[p] => FileState.Staged -> FileState.Modified` for
  `Files[p](FileState.Staged) -> Files[p](FileState.Modified)`. A
  shared path is a path or an element path, with no arguments, prime
  or naming; shared paths chain with `/` (`X / Y => A -> B`), and after
  the last one each side may be several factors
  (`Page.Plan => PMode.JustMap * Missions -> ...`).
- Alternatives: `S.{A | B}` in a source or a guard pattern picks some
  variants of the sum at `S`: `Flight.{Arming | Flying} -> ...`. Each
  alternative is written from `S`, may take arguments and hold more
  alternatives (`Flying(FPhase.{Approaching | Holding})`). A source is
  checked as one transition per alternative, a guard pattern as an `or`.
  There are at least two, each written once; none binds a value; a
  target, an input and `__init` have none. `example/drone.sumspec`'s
  `flightFailed` uses it.
- Branches: several transitions under the same shared paths write them
  once, then one branch per transition, each starting with `=>`:
  `:: Files[p]`, then `=> FileState.Untracked -> FileState.Staged` and
  `=> FileState.Modified -> FileState.Staged`. Each branch is a
  transition of its own, with its own names; the input is visible in
  all. A transition without a shared path has no branches.
- An event is defined once: its name and input, then all its
  transitions, each starting with `::`:
  `press :: A -> B`, then `:: C -> D` on the next line. Writing an
  event's name again is an error. The input is written once, and its
  names are visible in every transition.
- Initial state: `__init :: P` gives the state the app starts in, once
  per spec. Its head type is the root, the type of every state, so `App`
  is no longer required or special (`example/git.sumspec` drops
  `App = Repository` for `__init :: Repository.Uninitialized`). `P` is a
  whole new state: no prime, name or element path in it.
- Events: the lowercase name before `::` is an event, listed in
  `__events` (was `__txs`); each `event :: source -> target` is one of
  its transitions. An event may have several transitions, and they share
  its input. Naming convention: imperative for commands (`toggleTodo`),
  past tense for occurrences (`linkLost`).
- The two sides of a transition are states of the same type: they're
  headed by the same type name (`Page.Home -> Page.Plan`, not
  `Page.Home -> Missions`).
- A prime doesn't go inside a new state (`Page -> Page.Plan(PMode')`):
  nothing there has an old value to change. Write `PMode`, which may
  have any value there, or leave it out.
- Event inputs: an event may take an input, written once after its
  name (`toggleTodo .\ TodoId . _ :: ...`). The input is a type pattern, so it
  can name its parts: `select .\ Ref(Id#i * Name#n) . _ :: ...`.
- Named values: `P#x` names the value a pattern matches inside an input or
  on the source side, and `x` uses it. On the source side a name is an
  equality guard; on the target side it sets the value.
- Keyed lists: `[T by K]` is a list whose elements are identified by a
  unique key of type `K`, which belongs to the list, not to the element:
  `Todos = [Todo by TodoId]`. Any type can be an element
  (`Files = [FileState by Path]`).
- Element paths: `L[x]` is the element of the keyed list type `L` whose
  key equals the named value `x`, written where `L` is expected, with
  the element's arguments after it:
  `Projects[p](Todos[t](Completion.Active))`. Paths nest, so an element
  of an outer list can be picked. An element that isn't a product takes
  one argument headed by its type (`Files[p](FileState.Staged)`). An
  element takes no prime.
- In a list without a key, an element is picked by comparing a key
  factor with a named input: `toggleTodo .\ TodoId . id :: Todo(id * ...)`.
- A list goes only as the whole body of a type definition
  (`Points = [Point]`), so every list has a type name. A list isn't a
  factor, a payload or a pattern, and its element is a type name
  (`Row = [Cell]`, `Grid = [Row]`). A list type takes no arguments.
- The examples use these: `example/todomvc.sumspec` and `example/git.sumspec` have keyed
  lists (`Todos`, `Files`, `Branches`) and element paths, and
  `example/drone.sumspec` names its lists (`Points`, `MissionSummaries`).
- Annotations: `@name args` is metadata for the target, which gives it
  its meaning. The names a spec uses are listed in an `__annotations`
  block. An annotation goes after a type's name (or a newtype's body),
  after a variant, after a product member, or after a transition's
  target. Its arguments are opaque text up to the end of the line, a
  comment, or one of `@ = | * ::` outside brackets; brackets may span
  lines. `example/drone.sumspec` uses `@control`, `@default`,
  `@status` and `@effect`.

### Tool

- Align file paths after the longest qualifier in each `__uses` block
  in formatted and canonical output.

- The formatter aligns annotations across multiline product fields and
  lines up continuation annotations under the first `@` when they fit
  within 85 columns.

- Align `//` alongside `::` and `->` in adjacent one-line events.
  Guarded groups allow alignment padding through column 86.

- The Haskell AST replaces `branchFrom` with `branchSources`. Iterate
  over its nonempty list of sources when reading a branch. Wrap the old
  argument list in a singleton when constructing a single-source branch.
- Go to definition on a value shared by several sources shows all its
  bindings. References and rename include each binding and the shared uses.

- Parse, format and check named guards. The language server supports guard
  completion, hover, navigation, references, symbols and local rename.
  Diagrams and transition checks use the expanded conditions.

- Parse, format and check modules independently or as dependencies.
  The language server resolves module names for navigation, hover,
  completion, references and highlighting.

- The formatter keeps one-line annotation lists together when they fit,
  even inside multiline declarations and events.
  Multiline annotation lists align under the first `@` on declarations
  and event targets. When they would exceed 85 columns, the formatter
  moves the whole list below the annotated item.

- The formatter aligns the first annotation on each annotated variant in
  expanded sums with no payloads or aligned payloads when the rows fit
  within 85 columns.

- The formatter aligns arrows in consecutive one-line transitions and
  guards. Blank lines, standalone comments and multiline entries separate
  alignment groups.

- The formatter preserves one blank line between groups of definitions
  and aligns each group independently.

- GitHub marks all 0.x tool releases as beta pre-releases.

- Put inputs below the event name in multiline definitions.
- Align multiple event inputs and bindings in separate rows. When the rows
  exceed 85 columns, use leading commas for inputs and keep the bindings
  on one line if they fit.
- The language server recognizes whole input bindings in completion and navigation.

- The formatter preserves manual alignment of trailing comments.

- The formatter adds a space before nested and source bindings, as
  in `Id #id`. Bare bindings such as `Count(#n)` stay compact. The checker
  accepts both `Id#id` and `Id #id` without a spacing warning.

- Formatting preserves valid multiline definitions while enforcing spacing,
  alignment and wrapping. CI checks the examples and current Parvaz specs.
- Expanded constructors put the opening parenthesis beside the first
  argument. Multiline initial states put `__init` on its own line.
- Wrapped guards align `and` and `or` with the first condition. The formatter
  keeps a blank line between separate comment paragraphs.
- The formatter groups consecutive one-line `:: Source -> Target` transitions
  and separates other transitions with one empty line.
- Under a shared path, the formatter groups one-line `=>` branches and
  separates multiline branches with an empty line.

- Added `sumspec fmt FILE`, with `--write` for in-place formatting and
  `--check` for CI, and whole-document formatting in the language server.

- Event hover and model output show the full input signature. The
  language server resolves bindings from each input, including uses
  in dispatch arguments.

- The language specification now lives at [`spec/sumspec.md`](spec/sumspec.md).
- GitHub Releases provides downloadable SumSpec binaries for Linux x86-64
  and Apple Silicon macOS.
- `sumspec diagram FILE --format mermaid` exports a grouped whole-spec diagram.
  The offline HTML report includes a pannable, zoomable overview with links to
  workflow and event details. Whole-spec SVG and DOT exports are also available.
- `sumspec diagram FILE` discovers state workflows and creates an offline HTML
  report with embedded diagrams. Use `--scope` to export a single complete
  workflow as SVG, Mermaid, or DOT.
- The language server highlights the definition and uses of the symbol under
  the cursor in the current document.
- The language server provides folding ranges for multiline header blocks,
  definitions and consecutive line comments.
- The language server resolves and highlights types and variants in
  base-state projection key paths.
- The checker gives filter-specific errors for values and list updates
  inside bulk deletion filters.
- The language server completes `__consts`, and its hover shows a
  constant as `Name = Type(value)`.
- Named paths: `DefPath`/`PathDef`, `pathDefs`, the model's `modelPaths`;
  the language server indexes and hovers paths, and completes `__paths`.
  `typeDefFrom` is a list of names.
- The language server renames a type, variant, constant, event, annotation,
  value or named pattern in the document (`textDocument/rename`, with
  `prepareRename`). A name defined in a base spec, a qualified name and a
  qualifier are refused; so is a new name of the wrong shape or one that
  clashes with a type, constant, pattern, event or annotation.
- Projections: `TypeDef` has `typeDefFrom`; the printer, the model render
  and the language server's index and hover show the path.
- Named patterns: the library has `SumSpec.Expand` (`expandSpec`,
  `patternOrigin`), and the model the patterns (`modelPatterns`). The
  language server indexes a pattern and its uses (definition,
  references, outline, semantic tokens as a macro), completes pattern
  names and `__patterns`, and shows a use's expansion on hover.
- `sumspec check` reads the base specs a spec imports, relative to it,
  and checks each on its own first. The library has `SumSpec.Load`
  (`loadSpec`, `loadImports`) and `checkSpecWith`, and the model the
  bases (`modelWith`).
- The language server reads a document's bases from disk: diagnostics
  check against them, go to definition and hover reach into a base's
  file, completion offers a base's names after its qualifier, and a
  qualifier is highlighted as a namespace.
- `sumspec check`: a type declared in `__atomics` and also defined (an
  error) is now the atomic everywhere after that error, as in the
  language server: it has no variants, takes no arguments, is no list
  and compares as its base. Before, paths, arguments and `in` read the
  definition instead.
- The flake builds `sumspec` (`nix profile install .`, `nix run . --
  check FILE`), with its dependencies from the Nix binary cache.
- `sumspec lsp`: a language server over stdio. It publishes every parse
  error, or else every error and warning of the checker, as a document
  is opened, edited and saved. It gives the outline (types with their
  variants, atomics, constants, events, `__init`), go to definition and
  references for types, variants, events, annotations, constants and
  values (`x` to its `#x`), and semantic highlighting that tells a type
  from a variant in a path. These work on the definitions that parse
  while others don't. Neovim support is a plugin of its own,
  [sumspec.nvim](https://github.com/MohsenNz/sumspec.nvim): the
  filetype, the server's configuration, a fallback syntax file and
  spell checking in comments only.
- The language server shows a hover for each name: a type's definition,
  the sum a variant belongs to, a constant's value, an event's input and
  number of transitions, a value's type, with the comments written above
  or beside the definition (an annotation's comment in `__annotations`,
  an event's in `__events`). It completes annotations after `@`, the
  variants of a sum after `Path.` (only paths the checker accepts), the
  events not yet listed inside `__events`, and otherwise types,
  constants and the values the transition names, also on a line that
  doesn't parse yet.
- The language server's semantic highlighting gives the arguments of an
  annotation no tokens, since they are opaque text (a comment inside
  them still has one), so the editor colours them as one unit. Before,
  strings, numbers, operators and the words of a guard in them were
  coloured as if they meant something.
- The library has a resolved model of a spec, `SumSpec.Model`: every
  type with its shape, each variant with the sum it belongs to,
  constants, events, annotations and the root type, and how a path
  resolves. It's lenient, so it works on a spec that doesn't type-check
  or holds only the definitions that parse; code generators can read a
  spec through it.
- The parser goes on after a definition that doesn't parse: it skips to
  the next line that starts in the first column and reads on, so
  `sumspec parse`, `sumspec check` and the language server report every
  broken definition at once, not only the first. An error in the
  version header or the header blocks still stops the parse. An
  annotation with a bracket left open is reported at that bracket, the
  outermost one, and the definitions after it keep their positions.
- Checker messages give generic examples (`T(n + 1)`, `L = [T]`,
  `L = [T by K]`, `__init :: T`) instead of names from one particular
  spec (`Attempts`, `Points`, `Todos`).
- The parser, printer and checker read computed values in targets. The
  canonical form writes only the parentheses the structure needs
  (`Attempts(n * 2 + 1)`, `Attempts(a - (b + 1))`).
- The example specs have the `.sumspec` extension
  (`example/drone.sumspec`, `example/todomvc.sumspec`,
  `example/git.sumspec`), like the test corpora, so editors can detect
  them.
- The parser, printer and checker read annotations. The canonical form
  puts a type's annotations after its name and writes each
  annotation's arguments on one line. The checker reports an annotation
  not listed in `__annotations` and a name listed twice there. A header
  block written twice, or a missing `__atomics` or `__events`, is
  reported by name.
- The parser, printer and checker read event inputs, named values,
  keyed lists, element paths and `__init`.
- Warnings for a variant the app never reaches from `__init`, and for
  two transitions of one event, on the same type, whose sources can
  match the same state (`example/todomvc.sumspec` warns about `deleteTodo` and
  `clearCompleted`). `example/git.sumspec` splits two events in two
  instead: `merge` and `mergeConflicted`, as which outcome happens
  depends on the files' contents, which the model doesn't hold; and
  `rebaseContinue` and `rebaseFinished`, as a guard can't test that no
  commits remain yet. `example/drone.sumspec` gains `selectMission`,
  `editMission`, `startFlight`, `takeOff`, `flightFailed`, `landed` and
  `dismissFailure`, so every variant is reached; its `PMode.Flight`
  now carries `Flight`.
- The parser, printer and checker read `=>`; the canonical form keeps
  it, and the checker checks the expanded form, reporting a problem in
  a shared path once. The examples use it: git's `Files[p]` and
  `Repository.Initialized` events, todomvc's `Todos[id]`, `App` and
  `Screen.WithTodos` events, and drone's `Page.Plan` events.
- The parser, printer and checker read alternatives. A warning about a
  transition from a source with alternatives points at the alternative
  it comes from.
- The parser, printer and checker read `/` and branches. The canonical
  form puts one branch on the line of its shared paths, and several one
  per line, each `=>` under the `::`. A warning about a transition
  points at its source, after `=>`, so branches are told apart. git's
  `Files[p]` and `Repository.Initialized` events and todomvc's
  `addTodo` and `toggleTodo` use branches.
- A warning for a transition that can never happen: its source needs a
  variant that is never reached, or its type is one no state holds.
- The checker reports a missing or repeated `__init` (in place of the
  missing `App`), and a prime, naming, name or element path in it. The
  warnings about list elements walk from the root.
- `sumspec check` warns about a space before a prime (`A '`).
- The checker reports:
  - an input whose type is unknown, and an event defined twice;
  - unknown names, names given twice or on the target side, and names
    of the wrong type;
  - an unknown key type;
  - for element paths: a type that isn't a list, a list without a key,
    a path through a variant (suggesting `Ring.Points(Points[i])`), a
    key of the wrong type, arguments that don't fit the element, a
    prime, a naming, and a path in the input;
  - a list written anywhere but as a whole type definition, and
    arguments after a list type.
- Warnings: the checker reports parts of a valid spec that are less
  precise than they could be, marked `warning:`; `sumspec check` exits
  with 0 when there are only warnings. The first warning: a transition
  inside a list element that doesn't say which element it changes. It
  suggests an element path (`Files[id](...)`), and a key for a named
  list that has none.

## 0.1.0.0 (beta, not released yet)

Language version 1.0, in development.

### Language

- First definition of the language, version 1.0, in `spec/sumspec.md` and
  `spec/grammar.ebnf`:
  - type definitions: sums, products, newtypes and lists, with inline
    payloads nested to any depth;
  - transitions, with several signatures per transition;
  - state patterns: paths into sums, arguments, and partial products
    (factors may be left out);
  - source and target: on the source side a left-out part may have any
    value; on the target side a left-out or unprimed part keeps its
    value, a primed part (`A'`) gets a new value, and a part whose
    variant changes is a new state;
  - the `__atomics` and `__txs` headers, the `App` entry point, and
    `--` line comments;
  - the optional `__version 1.0` header; no header means 1.0.
- Example specs: `example/drone.sumspec`, `example/todomvc.sumspec`, `example/git.sumspec`.

### Tool

- Parser with error messages that show the line and column.
- Type checker that reports every error, sorted by position.
- CLI: `sumspec parse FILE` and `sumspec check FILE`.
- Golden tests for the parser and the checker.
