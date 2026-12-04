# SumSpec-driven browser tests for TodoMVC

This example runs a [declarative TodoMVC journey](journeys/add-toggle-clear.json) through Playwright. The journey follows the events in the [UI spec](../../example/todo-ui.sumspec) and its imported [core spec](../../example/todo-core.sumspec). The browser app keeps its todos in memory, so each test starts from a fresh state.

## Run the example

From the repository root, use the project's Nix development environment to check the spec, including its import. Install Node.js 22 or later and make it available on your PATH for the npm commands.

```sh
nix develop -c cabal run sumspec -- check example/todo-ui.sumspec
nix develop -c npm --prefix e2e/todomvc ci
nix develop -c npm --prefix e2e/todomvc exec -- playwright install chromium
nix develop -c npm --prefix e2e/todomvc test
```

Playwright starts the local server on `127.0.0.1:4173` and stops it after the tests. On Linux, if Chromium reports missing system libraries, see the [Playwright browser dependencies guide](https://playwright.dev/docs/browsers#install-system-dependencies).

## Write a journey

The JSON fixture records the expected state after opening the page in `initial`, then lists events in order in `steps`. Add an `expect` checkpoint after any event. For example, after typing “Buy milk” and submitting it, checking its box should complete the todo and leave zero active items.

```json
{
  "event": "toggleClicked",
  "todo": "Buy milk",
  "expect": {
    "itemsLeft": 0,
    "todos": { "Buy milk": "Completed" }
  }
}
```

At each checkpoint, `todos` lists every expected row by its unique title and SumSpec completion variant. `itemsLeft` sets the expected active count, and `newTodo` checks the input text when present. The browser assigns fresh todo IDs on submit, so the fixture refers to each row by title.

The [Playwright adapter](tests/todos.spec.js) maps events to browser actions and states to visible assertions. It includes the event name in each reported test step. SumSpec checks the application spec and its imports. Playwright executes the companion JSON, whose expectations are written from the spec.

The separate blank-title test submits through the enabled Add todo button, checks that the list stays empty, then submits a valid title through the same button. The [app](todos.js) reads the form field on submit, which corresponds to `startTyping(fieldValue)` followed by `submitTodo(freshId)` in the model.

## Verify that a test catches a regression

In a scratch copy of the example, remove `if (title === "") return;` from `todos.js`. Run `npm test -- --grep "rejects an empty title"` from that copy after installing its dependencies. Playwright should report one row where the test expects zero. Restore the guard and rerun the suite to verify that both tests pass.

## Run the property test

The [property test](property/items-left.spec.js) runs 25 generated journeys in Chromium. Each journey starts on a fresh page and mixes adding todos, toggling existing rows, and clearing completed rows. A small model follows those [core transitions](../../example/todo-core.sumspec#L51). After each action, the test checks that the displayed count and number of unchecked rows agree with the model's active todo count.

After installing the dependencies and Chromium as above, run this from the repository root.

```sh
nix develop -c npm --prefix e2e/todomvc run test:property
```

If a property fails, fast-check reports a smaller failing sequence and prints a seed and path. Substitute those values to replay it.

```sh
FC_SEED='<seed>' FC_PATH='<path>' nix develop -c npm --prefix e2e/todomvc run test:property
```
