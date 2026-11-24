# SumSpec: proposed features

Gaps found while auditing the Parvaz specs against `sumspec-spec-v1.md` (2026-11). Each
names the problem it solves, a sketch of the syntax, and what the checker would gain.
Ordered by value to the Parvaz specs.

## 1. Keyed projections using a key from base state (Done)

Implemented in v1. Parvaz's run panel reads mission measurements through
`core.Missions[core.Run.Active / core.At]`. The projection is absent when
the key path cannot be read or the list has no matching entry. See
[Keys from base state](spec-v1.md#projections-__from).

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

## 3. A sum narrowed to some variants, as a type (No)

**Problem.** The old spec wrote `StopReason(Commanded | BatteryLow)` as a payload; the
rewrite needed a separate `ReturnReason` sum, a second type for the same values.

**Sketch.** Reuse the alternatives syntax as a type:

```
| Interrupted (StopReason.{Commanded | BatteryLow} * RouteEntry)
```

A value is a `StopReason`: it compares with one and maps to one target type.

**Checker gains.** A target writing another variant there is an error.

## 4. Annotation arguments the checker reads (No)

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

## 5. Blocked-with-a-reason guards (No)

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

## 6. List literals and element insert/delete (Done)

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
