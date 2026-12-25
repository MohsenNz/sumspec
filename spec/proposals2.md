# Transition fragments

## 2. Multiple factors and computed values in `__patterns`

Let a named pattern join several factors with `*` at the top level and
use parameters in computed values. For example, a payment updates both
the basket and the corresponding attempt.

```sumspec
__patterns {
  ApplyPayment(id, due, paid) =
    Basket.Open
      ( Remaining(due - paid)
      * MaxSplit(due - paid - 10000)
      * Funding.Partial
      * TenderSlot.Available
      )
    * Attempts[id](AttemptStatus.Confirmed(PaidAmount(paid)))
}
```

In `confirmAttempt`, the event binds `id` and `paid`, and the source binds
`due`. The target can then use all three.

```sumspec
// partialPayment(active, id, paid, amount, due)
-> ApplyPayment(id, due, paid)
```

As with an element key (`Attempts[id]`), a parameter used in a computation
(`due - paid`) takes a single value name as its argument. The pattern body
introduces no bindings.

The checker still validates the expansion where it appears. For example,
`ApplyPayment(id, due, paid)` is valid in a target but fails in a source
because it computes values. A pattern such as
`Ready = Funding.Partial * TenderSlot.Available` can appear on either side
where both factors are in scope.

## 3. Multiple sources with a shared guard and target

Implemented in [Several sources with one ending](sumspec.md#several-sources-with-one-ending).
See `confirmAttempt` in [a.sumspec](../example/a.sumspec#L247).

## 4. Named transition rules (`__rules`)

Extract complete source-to-target transformations.

```sumspec
__rules {
  Increment = Count(#n) -> Count(n + 1)

  Decrement = Count(#n) // n > 0 -> Count(n - 1)

  Toggle =
    Enabled -> Disabled
    Disabled -> Enabled
}
```

These could eventually live in modules and be applied explicitly by application events.

This is the most powerful option, but also introduces the most complexity.

## Comparison

| Solution | Reuses | Complexity | Module potential |
|---|---|---|---|
| `__guards` | Conditions | Low | High |
| Extended `__patterns` | Groups of state factors and computed updates | Medium | High |
| Multiple sources | Guard and target within an event | Low | None |
| `__rules` | Complete transformations | High | High |

## My recommendation

I'd introduce them incrementally:

1. **Multiple sources with a shared guard and target (done).** Reuses an ending within an event.
2. **Named guards (done).** Makes business rules reusable.
3. **Extend `__patterns`.** Let events share updates using the same expansion rules as other named patterns.
4. **Defer `__rules`** until we encounter convincing use cases.

This would give SumSpec considerable expressive power while keeping its fundamental model of types, patterns and transitions small.
