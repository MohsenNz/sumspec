# SumSpec: proposed features

Gaps found while auditing the Parvaz specs against `sumspec-spec-v1.md` (2026-11). Each
names the problem it solves, a sketch of the syntax, and what the checker would gain.
Ordered by value to the Parvaz specs.

## 1. Keyed projections using a key from base state

Keyed projections in v1 read a key from a sibling factor in the layer
(see "Projections" in `spec-v1.md`). The run's mission needs a key from
the base's state.

**Sketch.** Allow a path into a variant to supply the key, for example
`core.Missions[core.Run.Active / core.At]`. Define when the projection
is available if the run is idle or the key has no matching element.

**Checker gains.** It checks the path to the key, its type against the
list's declared key type, and the projection body against the element.

## 2. Computed values

**Problem.** Values worked out from state (RouteSummary from a Plot, the log through its
filters, BatteryReserve from BatteryCharge) are neither projections, which don't compute,
nor written state. Today they live in comments or ad-hoc annotations.

**Sketch.**

```
RouteSummary __computed from core.Plot
  = RouteLength * SprayLength * EstimatedTime * Passes
```

**Checker gains.** It treats them like projections: no target writes them, a new state
leaves them out, their variants count as reached. Their value stays opaque.

## 3. A sum narrowed to some variants, as a type

**Problem.** The old spec wrote `StopReason(Commanded | BatteryLow)` as a payload; the
rewrite needed a separate `ReturnReason` sum, a second type for the same values.

**Sketch.** Reuse the alternatives syntax as a type:

```
| Interrupted (StopReason.{Commanded | BatteryLow} * RouteEntry)
```

A value is a `StopReason`: it compares with one and maps to one target type.

**Checker gains.** A target writing another variant there is an error.

## 4. Annotation arguments the checker reads

**Problem.** Annotation arguments are free text, so `@when` paths broke silently (missing
`core.`, unclear where they are read from).

**Sketch.** `__annotations` declares an argument's kind:

```
__annotations {
  @when <pattern>     -- read where the annotation sits
  @step <number>
}
```

**Checker gains.** It resolves `<pattern>` arguments like guards and reports typos and
unknown variants.

## 5. Blocked-with-a-reason guards

**Problem.** The old `@unless` meant "shown, disabled, with a reason"; a guard removes the
transition instead. Kotlin's Offered / Blocked(reason) / Absent split has no source in the
spec.

**Sketch.** A second guard kind: the transition doesn't apply, but its control is drawn
disabled with the named reason:

```
leaveManualAircraft
  :: InPlan(PlanPage.ManualAircraft) //? not Armed : AircraftArmed
  -> InPlan(PlanPage.JustMap)
```

**Checker gains.** Reasons are listed and checked; overlap and dispatch rules read it as a
guard.

## 6. List literals and element insert/delete

Implemented in v1. `L([])` sets a named list to empty, as `goToLogs`
does for `LogTagFilter`. `+L[k](...)` inserts an element at an absent
key, and `-L[k]` deletes an element at a present key. Parvaz uses these
operations in `addMission`, `copyMission`, `deleteMission`, and
`removeDevice`.

See the language rules for [empty list values](spec-v1.md#empty-list-values)
and [inserting and deleting elements](spec-v1.md#inserting-and-deleting-elements),
and the [implementation plan](list-updates.md). The language also supports
[bulk deletion](spec-v1.md#bulk-deletion) and
[reachability for concrete enum keys](spec-v1.md#key-tests-and-reachability).
Parvaz's log capacity is an implementation choice.
