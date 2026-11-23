# List literals and keyed updates

Implementation plan for [proposal #6](proposals2.md#6-list-literals-and-element-insertdelete). Land the two steps in order. Each step updates the language reference, grammar, implementation, examples, and tests together.

## Step 1. Empty list values

`[]` constructs the empty value of the expected named list type. It works for ordered and keyed lists, including through newtypes. Write the list type around the literal, so the checker can identify the list in a product. For example, `Todos([])` may be the whole target, an argument of a target, or part of `__init`.

```sumspec
__init :: Core(Todos([]) * ItemsLeft(0))

goToLogs :: Page.Home
         -> Page.Logs(LogsPage(LogLevelFilter.All * LogTagFilter([])))
         @control menu_item
```

An explicit empty value replaces the whole list, whether the target keeps the surrounding state or enters a new one. Omitted lists keep the existing rules for omitted parts. `[]` is a value form for targets and `__init`. Reject it on sources, event inputs, and guards, and under a non-list type. Leave list defaults, constants, nonempty literals, and general list expressions for later.

1. Add the empty value to `spec-v1.md` and `grammar.ebnf`. Keep `[T]` and `[T by K]` as type syntax.
2. Add a position-bearing AST form, parse it alongside the existing bracketed forms, and print it as `[]`. Check the expected type at the named list wrapper. In reachability, mark the list type as present without making any of its element variants reachable from this value.
3. Update `example/todo-core.sumspec` and the Parvaz `goToLogs` transition. Add parse and formatting round trips and checker goldens for both list kinds, a list newtype, `__init`, replacement of an existing value, and invalid type or placement.

## Step 2. Insert and delete one keyed element

Use prefix signs in targets. An unsigned element path continues to update an existing element in place.

```sumspec
addMission NewMission(At#at * MissionName#n * Plot#p)
  :: Missions // not Missions[at]
  -> +Missions[at](n * p * GroundMeasurements(Distance(0) * Area(0) * RouteProgress(0)))

deleteMission At#at
  :: Core
  => Run.Idle * Missions[at]
  -> -Missions[at]

removeDevice DeviceId#id
  :: Core
  => Devices * LinkSession * AircraftLink * LastDevice
  // Devices[id] and not Armed
  -> -Devices[id] * LinkSession' * AircraftLink' * LastDevice'
```

### Update rules

- `+L[k](...)` constructs a fresh element at absent key `k`. Interpret the payload using the list's element type and the existing new-state rules. Omitted parts take defaults or may have any value under those rules. A bare `+L[k]` leaves the entire payload to those same rules. A prime inside the fresh element is invalid. The mission example relies on `MissionState` defaulting to `NotStarted` and writes the zero measurements explicitly.
- `-L[k]` removes the entry at present key `k` and takes no payload. Both operations preserve every other entry. The key is an in-scope named value of the list's declared key type. These forms use the same list and key resolution as `L[k]` and require a single key, so `L[each ...]` is outside this feature.
- Require an explicit precondition on the same list occurrence and key binding. A positive source element path or a positive guard can establish presence. A guard such as `not L[k]` can establish absence. Check that the required fact holds on every guard alternative, and report a missing fact at the update. For the first pass, use matching paths and key bindings. Treat a negated element payload test such as `not L[k](Mode.On)` as insufficient to establish absence, since the element may be present in another state. A fact about another list occurrence or another key binding is insufficient.
- An update works on a list that already exists in the source state. Reject it in `__init`, on the source or in a guard, and in a target subtree that constructs a new containing state. Apply the existing restrictions on writes to projections and imported base state. Count the update as a write to the list's type for side matching and product checking. In this version, reject another write to that same list occurrence in the same target, including a whole-list replacement or a second element update. Other product factors can still be set in the same target.

### Code and verification

1. Write these rules into `spec-v1.md` and `grammar.ebnf`. Recognize the prefix operation at the start of a target item. Cover nested target factors and preserve parsing of signed numbers and infix arithmetic.
2. Carry the operation, its position, and its element path through parsing, formatting, pattern expansion, and the LSP name index. Reuse element-path resolution in the checker. Check key presence or absence after expanding shared paths and named patterns so the source, guard, and write can be compared in the same context. Treat insertion as reaching a fresh element's variants. Deletion reaches no new element variants.
3. Update Parvaz `addMission`, `copyMission`, `deleteMission`, and `removeDevice`. For `copyMission`, bind the original mission's plot from its source entry, bind the new key separately, and check that the new key is absent. Preserve the source entry. Update a reference example, for example `example/todo-core.sumspec`, to exercise keyed updates too.
4. Add parse and formatting round trips and checker goldens for the examples above, shared paths, nested target factors, and a guard that guarantees the required fact in every alternative. Include rejection cases for a missing or wrong-key precondition, a negated payload predicate used as proof of absence, a wrong key or payload type, a deletion payload, a conflicting write, an unkeyed list, a new containing state, and invalid placement. Exercise name resolution on the list and key in editor tests.

## Completion criteria

For each step, record the language change under **Unreleased** in `CHANGES.md`, reconcile the list-update entries in `TODO.md` and the earlier action-clause sketch in `efsm-gaps.md`, and check the corresponding syntax in `sumspec.nvim`. Run `nix develop -c cabal build all` and `nix develop -c cabal test`. Review changed goldens and run `sumspec check` on the touched Parvaz specs.

Track cross-transition key reasoning separately. The current reachability pass tracks types and variants. Proving a later guard impossible requires tracking key presence for the same list occurrence and key value. Parvaz `logged` also remains separate. It appends to an ordered, unkeyed list and evicts the oldest entry at capacity.
