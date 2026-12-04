# SumSpec-driven browser tests for TodoMVC

This example turns a journey through the existing [TodoMVC UI spec](../../example/todo-ui.sumspec) and its imported [core spec](../../example/todo-core.sumspec) into two Playwright tests. The small browser app keeps its todos in memory, so each test starts from a fresh state.

## Run the example

From the repository root, use the project's Nix development environment to check the spec, including its import. Install Node.js 22 or later and make it available on your PATH for the npm commands.

```sh
nix develop -c cabal run sumspec -- check example/todo-ui.sumspec
nix develop -c npm --prefix e2e/todomvc ci
nix develop -c npm --prefix e2e/todomvc exec -- playwright install chromium
nix develop -c npm --prefix e2e/todomvc test
```

Playwright starts the local server on `127.0.0.1:4173` and stops it after the tests. On Linux, if Chromium reports missing system libraries, see the [Playwright browser dependencies guide](https://playwright.dev/docs/browsers#install-system-dependencies).

## From transitions to assertions

Read the initial state, pick a reachable sequence of events, and translate the target state after each event into something a browser user can observe. The [Playwright tests](tests/todos.spec.js) name the transitions in their steps so a failure points back to the relevant part of the spec.

```text
┌──────────────────────────────────────┬─────────────────────────────────────────────┐
│ SumSpec behavior                     │ Browser action and assertion                │
├──────────────────────────────────────┼─────────────────────────────────────────────┤
│ UI __init sets NewTodo.Blank. Core   │ Open the page. Expect an empty input, zero  │
│ __init sets Todos([]) and            │ rows, and zero items left.                  │
│ ItemsLeft(0).                        │                                             │
├──────────────────────────────────────┼─────────────────────────────────────────────┤
│ startTyping supplies a title.        │ Enter and submit two titles. Expect each    │
│ submitTodo clears the input and      │ new row to be unchecked, the input to       │
│ dispatches core.addTodo, which       │ clear, and the count to reach two.          │
│ inserts an active item and           │                                             │
│ increments ItemsLeft.                │                                             │
├──────────────────────────────────────┼─────────────────────────────────────────────┤
│ toggleClicked dispatches             │ Check and uncheck a row. Expect the         │
│ core.toggleTodo. The two branches    │ checkbox and the count to follow both       │
│ move between Active and Completed    │ branches.                                   │
│ and update ItemsLeft by one.         │                                             │
├──────────────────────────────────────┼─────────────────────────────────────────────┤
│ clearClicked dispatches              │ Clear with one completed and one active     │
│ core.clearCompleted, which removes   │ row. Expect only the active row to remain   │
│ only completed items and preserves   │ and the count to stay at one.               │
│ ItemsLeft.                           │                                             │
├──────────────────────────────────────┼─────────────────────────────────────────────┤
│ The submitTodo guard requires t !=   │ Submit a blank field through the enabled    │
│ "".                                  │ Add todo button. Expect zero rows and zero  │
│                                      │ items left. Then submit a valid title       │
│                                      │ through the same button and expect it to    │
│                                      │ appear.                                     │
└──────────────────────────────────────┴─────────────────────────────────────────────┘
```

The [app](todos.js) reads the form field on submit. At the model level, this is the sequence `startTyping(fieldValue)` then `submitTodo(freshId)`, including when the field is empty. The field can hold a draft between submits, and the app uses a new object for each accepted item. The browser assertions cover the visible effects of that sequence.

The SumSpec checker validates the model. The browser tests use hand-written expectations derived from that model, and Playwright checks them against the running app through the form, checkboxes, and visible count.

## Verify that a test catches a regression

In a scratch copy of the example, remove `if (title === "") return;` from `todos.js`. Run `npm test -- --grep "rejects an empty title"` from that copy after installing its dependencies. Playwright should report one row where the test expects zero. Restore the guard and rerun the suite to verify that both tests pass.
