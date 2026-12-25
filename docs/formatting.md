# Formatting SumSpec files

Use `sumspec fmt FILE` to preview formatted source or `sumspec fmt --write FILE`
to update the file in place. Your editor's **Format Document** command uses
the same rules through the SumSpec language server.

The parser enforces [declaration order](../spec/sumspec.md#declaration-order).
Move misplaced declarations before formatting. The formatter keeps the
order you choose within each section.

## Spacing and grouping

The formatter uses two spaces per indentation level and wraps long lines
at 85 characters where possible. It preserves token spelling, parentheses,
comments and opaque annotation arguments. It keeps one empty line between
comment paragraphs.

Trailing comments normally have two spaces before `--`. You can add
spaces to align them by hand. The formatter preserves that padding and
leaves unaligned comments alone.

```sumspec
LogTag       -- the part of the app that wrote it
  = Link     -- the link opening, failing, closing
  | Mavlink  -- the app's exchange with the aircraft
  | Crash    -- the app stopped
```

Each atomic type and each event name in `__events` gets its own line.
The formatter indents definitions in `__inputs`, `__patterns`, `__paths` and
`__consts` by two spaces and uses the same grouping rules as at the top level.

Adjacent single-line definitions of the same kind form a group. Leave a
blank line between definitions to start a new group. The formatter
collapses multiple blank lines to one. Comments, changes of kind and
multiline definitions also start new groups. Leading comments stay next
to the definition they describe.

Within a group, the formatter aligns compatible definitions when the
longest and shortest names differ by at most six characters and the
aligned lines fit within 85 characters.

```sumspec
Sessions = [Session by TokenId]
Session  = Live | Expired

Roles = [RolePermissions by PanelRoleId]
```

## Types and constructors

The formatter keeps valid single-line and multiline layouts. For example,
both `Completion = Active | Completed` and the following form are valid.

```sumspec
Completion
  = Active
  | Completed
```

Sums with payloads always expand. The same six-character alignment rule
applies to the names of variants that carry payloads.

```sumspec
Batch
  = Idle
  | Receiving Feed
  | Received  Feed
  | Pending
  | Applied   Feed
```

In an expanded sum with at least two annotated variants, the formatter
aligns the first `@` on each annotated row. A sum without payloads leaves
two spaces after the longest annotated name. With aligned payloads, the
formatter leaves one space after the longest annotated row's payload.
Unannotated variants do not set the column.

```sumspec
Sheet
  = Closed
  | Help            @view shopping_help
  | ReceiptPreview  @view receipt_preview

Panel
  = Open Info   @view detail @size large
  | Busy Status @view waiting
```

The six-character limit applies only to payload alignment. The formatter
skips annotation alignment if payloads cannot align, a variant spans
multiple lines, or padding would push a line past 85 characters.

When constructor arguments span multiple lines, the opening parenthesis
starts a new line beside the first argument. The remaining `*` operators
and closing parenthesis line up with it. A multiline initial state puts
`__init` on its own line.

```sumspec
__init
  :: Commerce
      ( Lookup.Unread
      * Basket.Empty
      * Attempts([])
      )
```

## Annotation lists

Keep a one-line annotation list together when its line fits within 85
columns, even if the surrounding declaration or event spans several lines.
A list written on its own line can stay there.

```sumspec
show
  :: App
  -> Visible @view detail @size large
```

When a list already spans lines or needs to wrap, put the first annotation beside
the item it describes and line up the remaining `@` signs underneath it.
This applies to type headers, variants, product members, newtypes, lists
and event targets, including targets with a dispatch.

```sumspec
Sheet
  = Help @view shopping_help
         @placement bottom
  | Closed

Title = Text @label title
             @style bold
```

If any annotation would extend past column 85, put the entire list on
separate lines, indented four spaces from the parent row. A comment
between the parent and the first annotation also forces this layout.

```sumspec
Sheet
  = Help
      @view shopping_help
      @description "Show instructions for scanning items and completing a purchase."
  | Closed
```

## Events and transitions

Keep a single input inline only when the whole event is on one line.
In a multiline event, put the input and binding on their own line below
the event name. For multiple inputs, align the patterns and their names
in two rows when both fit within 85 columns.

```sumspec
pick .\ Id . id :: Selection.None -> Selection.Some(id)

reset
  .\ Token . _
  :: State.On
  -> State.Off

move
  .\ Position, Position
   . from    , to
  :: Cursor(from) -> Cursor(to)
```

If either aligned row exceeds 85 columns, put each input on its own
line with a leading comma after the first input. Keep the bindings
together without padding. If they still exceed 85 columns, give each
binding its own line with the same leading commas.

```sumspec
saveAttempt
  .\ AttemptId
   , CheckoutId
   , LineSnapshot
   , Provider
   , TenderAmount(#amount)
   , ProviderContext
   . id, owner, snapshot, provider, _, context
  :: Commerce -> Commerce
```

Use one space before a nested or source pattern binding, as in
`Id #id` and `Row(Title #title * Status #status)`. Keep `#` attached to
the name. A bare binding inside parentheses stays compact, as in `Count(#n)`.

For adjacent one-line events with matching input layouts, the formatter
aligns `::`, `//` and `->`. If the group includes an inline guard, alignment
padding may extend a line to column 86. The six-character name limit still
applies.

```sumspec
setupComplete  :: App => SetupView.Waiting  // ops.CustomerReady -> SetupView.Complete
revealShopping :: App => SetupView.Complete // ops.CustomerReady -> SetupView.Direct
```

The formatter aligns `->` within consecutive one-line `:: Source -> Target`
transitions and within consecutive one-line `// condition -> Target` guards.
A blank line, a standalone comment or a multiline entry starts a new group.
If padding would push any line past 85 characters, the group keeps single
spaces before its arrows. One empty line separates other transitions.

```sumspec
advance
  :: Draft   -> Pending
  :: Pending -> Approved

  :: Order => Approved -> Shipped

review
  :: Pending
  // amount > 100 -> Escalated
  // otherwise    -> Approved
```

When a shared path has multiple `=>` branches, each branch starts on a new
line. Consecutive one-line branches stay together. One empty line separates
branches if either spans multiple lines.

```sumspec
advance
  :: Order
  => Draft
  // amount > 0
  -> Pending

  => Pending -> Approved
  => Approved -> Shipped
```

In a wrapped guard, `and` and `or` line up with the first condition after
`//`. A single annotation on a separate line uses the same indentation
as `->`.

```sumspec
close
  :: Basket.Open
  // ids.len > 0
     and due > 0
     and not Writeoffs[checkout]
  -> Basket.Empty
  @control button
```

## Checking formatting

Run `sumspec fmt --check FILE` to check a file without changing it.
The command exits with status 1 if the file needs formatting or has a
syntax error. Parsing and type checking accept other layouts.

This repository's CI checks the tracked specs in [example/](../example/)
and [parvaz/](../parvaz/).
