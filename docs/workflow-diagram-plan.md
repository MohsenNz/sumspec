# SumSpec workflow diagrams

Status: implemented. Stakeholder review pending.

## Goal

Give business stakeholders a diagram they can review before an agent builds the application. A reviewer should be able to see what starts a workflow, what actions move it forward or backward, and what conditions affect the outcome. Feedback goes back into the SumSpec file so the next export reflects the revised behavior.

## First release

Generate a shareable report from a checked spec in one command. Discover workflows from state paths affected by transitions, and group related branches and outcomes into a diagram for each workflow. Use fully qualified paths internally so repeated types, variants, and list paths remain distinguishable. Draw states as nodes and events as arrows. Show the starting state when the spec determines one. For workflows that begin when an item is created, show the creation event when the spec establishes the item's first state.

The first demo should show the completion lifecycle of a single TodoMVC item. `toggleTodo` moves it from Active to Completed and back. Its scope is one selected item in a keyed list, so the diagram should read “Completion of one todo” and avoid implying that the entire list changes. Use an additional, small approval workflow as a review example to demonstrate a conditional action and a return path. [TodoMVC example](../example/todomvc.sumspec)

Proposed default command:

```sh
sumspec diagram example/todomvc.sumspec
```

This writes `todomvc-diagrams.html` in the current directory and prints its path. The report opens in a browser and contains a short index and one diagram per discovered workflow. Each diagram is embedded as SVG so the file can be shared and opened offline. For the TodoMVC report, the first candidates are screen, filter, and per-item completion. Confirm the grouping against the spec during the prototype. Keep effects that span multiple workflows visible in each affected diagram, with their shared event name and any relevant conditions.

For cases where someone wants a single diagram to embed in documentation, expose a focused export:

```sh
sumspec diagram example/todomvc.sumspec --scope App/Filter --format mermaid > todo-filter.mmd
```

`[*]` identifies the workflow of a representative item in a list. The report lists scope identifiers and an unknown scope prints the available ones. TodoMVC's completion scope is `App/Screen.WithTodos/Todos[*]/Todo/Completion`. The full report shows its known edges and lists unspecified list changes. Its focused export fails because a complete lifecycle cannot be drawn from those writes.

## What the diagram should convey

- Use readable state and event names derived from identifiers. Let the pilot confirm whether custom wording is needed before designing a label configuration format.
- Include guards that affect a visible transition. Convert simple guards to readable phrases when the meaning is unambiguous and preserve the source expression otherwise. Keep `otherwise` tied to the guard group it belongs to.
- Include the context of cross-state guards and explain the scope in the diagram title or a short caption. One event can update several parts of the application. Its arrow describes the selected part and represents only the effects shown.
- Preserve lifecycle events that create or remove the selected state when they can be represented accurately. For example, confirm what adding and clearing completed todos do to the list item's lifecycle before adding entry or exit arrows to the TodoMVC diagram.
- Carry the source location for each edge for troubleshooting and review. In the default report, flag any workflow that could not be drawn faithfully and include the event, location, and reason. If no diagram can be drawn, return an error. For an explicitly selected scope, return an error when its behavior cannot be shown faithfully.

## Architecture and renderer choice

Generate the first release directly from the checked SumSpec file. Reuse SumSpec's resolution and expansion logic to extract a renderer-independent workflow representation with states, events, conditions, and source locations. Use that representation to build the offline HTML report. This keeps the meaning of a transition in SumSpec and gives the renderer the information it needs to draw it.

Graphviz renders the HTML report's embedded SVG in one invocation of the SumSpec command. The Nix package provides Graphviz, and Cabal builds use `dot` from `PATH`. Mermaid is available as a focused text export for documentation. [Graphviz SVG output](https://graphviz.org/docs/outputs/svg/) · [Mermaid state diagrams](https://mermaid.ai/open-source/syntax/stateDiagram.html)

Revisit an XState export if reviewers want to click an event and see what happens. Treat it as an executable export with its own correctness checks. For example, XState takes the first matching guard in an ordered list, while SumSpec can warn about overlapping branches without defining which one wins. An XState export would need to preserve SumSpec's behavior for supported transitions and report cases it cannot translate faithfully. [XState guard ordering](https://stately.ai/docs/xstate/v5/guards#multiple-guarded-transitions) · [SumSpec transition rules](../spec/spec-v1.md#several-transitions-for-one-event)

## Implementation steps

1. **Prototype the review artifact.** Sketch the TodoMVC and approval diagrams by hand. Put the start, main path, conditional path, and return path where the spec defines them. Use the sketches to test SVG rendering and packaging, then check that the result is readable at slide size. Agree on the minimum elements a business reviewer needs before building the extractor.
2. **Discover workflows.** In the new CLI command, reuse `loadSpec` and `checkSpecWith`. Send parse and check diagnostics to stderr and exit before generating output when there are errors. Reuse the model and named pattern and path expansion to identify affected state paths and group branches by workflow. Where the checker already computes equivalent transition facts, extract reusable logic as needed to avoid a second interpretation of SumSpec. Keep this work independent of the LSP. [CLI](../app/Main.hs) · [Loader](../src/SumSpec/Load.hs) · [Model](../src/SumSpec/Model.hs) · [Expansion](../src/SumSpec/Expand.hs) · [Checker](../src/SumSpec/Check.hs)
3. **Project transitions onto that workflow.** Build a small renderer-independent representation of states, start or lifecycle markers, and edges with event, guard, context, and source location. Start with concrete variant changes and keyed item updates needed for TodoMVC. Resolve shared paths and guarded branches before projecting. Handle a transition that affects several state parts as one event and keep each selected outcome paired with its conditions. Use the spec's initialization, defaults, and lifecycle rules only where they determine a concrete result. Add targeted diagnostics for valid constructs the first exporter cannot represent, including layered effects that cannot yet be combined faithfully. [Language specification](../spec/spec-v1.md)
4. **Render and export.** Generate deterministic renderer input with stable internal IDs and escaped display labels. Render the diagrams to SVG and embed them in one HTML report with an index. Verify that the report opens offline, preserves separate branches between the same states, and remains readable at slide size. Route scope and rendering errors to stderr. Publish the default command and the focused export example in the README. Record the tool change under Unreleased in `CHANGES.md`.
5. **Verify correctness.** Add focused cases for a reversible transition, guarded branches including `otherwise`, repeated variant names at different paths, keyed updates and lifecycle changes, cross-scope effects, and a scope whose behavior cannot be exported faithfully. Exercise the CLI with a bad spec and an unknown scope. Compare the rendered TodoMVC and approval diagrams with their source and run the repository checks with `nix develop -c cabal test`.
6. **Run a business review.** Give two business or product reviewers the SVG without showing them SumSpec. Ask each reviewer to identify an allowed action, a condition that changes the outcome, and how to return to an earlier state. Include one deliberately missing business rule in the approval example and see if they spot it. Add the rule in the spec, regenerate the diagram, and ask a reviewer to confirm the new behavior. Use that feedback to prioritize the next change.

## Release criteria

- `sumspec diagram FILE` discovers workflows and produces a shareable report. A developer can regenerate it after editing the spec or export one workflow with `--scope`.
- The TodoMVC export shows the reversible action on one item. The approval export shows a condition in language a reviewer can explain.
- The report explicitly identifies workflows it could not draw. A focused export fails if the selected workflow cannot be drawn faithfully.
- Reviewers can use the report to answer the behavior questions and discuss a rule change without opening the spec.

The whole-spec overview is available as one Mermaid flowchart and as a pan-and-zoom view in the offline report. The overview groups state workflows and associates them with shared events. Type relationship diagrams, swimlanes, and in-editor previews remain proposals.
