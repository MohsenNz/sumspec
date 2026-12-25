# Transition fragments

Named guards are implemented. The other three proposals remain hypothetical.

## 1. Named guards (`__guards`) (Done)

Implemented in v1. See [Named guards](sumspec.md#named-guards-__guards).

Extract reusable conditions, similar to named patterns.

```sumspec
__guards {
  validPayment(active, id, paid, amount) =
    active == id and paid == amount

  partialPayment(active, id, paid, amount, due) =
    validPayment(active, id, paid, amount) and paid < due
}
```

Usage:

```sumspec
// partialPayment(active, id, paid, amount, due)
-> ...
```

Useful for sharing business rules across events and modules.

## 2. Named targets (`__targets`)

Extract reusable state updates.

```sumspec
__targets {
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

Usage:

```sumspec
// paid < due
-> ApplyPayment(id, due, paid)
```

Alternatively, we could extend existing `__patterns` to support computed values and multiple factors.

## 3. Multiple sources with a shared guard and target

This directly addresses the duplication in `confirmAttempt` in [a.sumspec](../example/a.sumspec#L239).

```sumspec
confirmAttempt
  .\ AttemptId, PaidAmount(#paid)
   . id       , _
  :: Commerce

  => Basket.Open(Remaining(#due) * TenderSlot.InFlight(#active))
   * Attempts[id](TenderAmount(#amount) * AttemptStatus.Sent)

  => Basket.Open(Remaining(#due) * TenderSlot.Unresolved(#active))
   * Attempts[id](TenderAmount(#amount) * AttemptStatus.Unknown)

  // active == id and paid == amount and paid < due
  -> Basket.Open
      ( Remaining(due - paid)
      * MaxSplit(due - paid - 10000)
      * Funding.Partial
      * TenderSlot.Available
      )
   * Attempts[id](AttemptStatus.Confirmed(PaidAmount(paid)))
```

Both sources share the following guard and target. The checker ensures that every value used by the guard and target is bound with compatible types in every source.

This requires no new keywords.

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
| `__targets` | State updates | Medium | High |
| Multiple sources | Guard and target within an event | Low | None |
| `__rules` | Complete transformations | High | High |

## My recommendation

I'd introduce them incrementally:

1. **Multiple sources with a shared guard and target.** Solves an existing problem elegantly.
2. **Named guards (done).** Makes business rules reusable.
3. **Extend `__patterns`.** Support computed values and multiple factors, avoiding a separate `__targets` concept.
4. **Defer `__rules`** until we encounter convincing use cases.

This would give SumSpec considerable expressive power while keeping its fundamental model of types, patterns and transitions small.
