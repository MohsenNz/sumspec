import { expect, test } from "@playwright/test";
import fc from "fast-check";

const action = fc.oneof(
  fc.constant({ kind: "add" }),
  fc.record({ kind: fc.constant("toggle"), index: fc.nat({ max: 15 }) }),
  fc.constant({ kind: "clear" }),
);

const journey = fc.array(action, { minLength: 1, maxLength: 12 });
const expectInBrowser = expect.configure({ timeout: 1_000 });

test("items left equals the number of active todos after every action", async ({ page }) => {
  test.setTimeout(90_000);

  const input = page.getByRole("textbox", { name: "New todo" });
  const list = page.getByRole("list", { name: "Todos" });
  const itemsLeft = page.getByRole("status");
  const clearCompleted = page.getByRole("button", { name: "Clear completed" });

  async function expectCounts(todos) {
    const active = todos.filter((todo) => !todo.completed).length;
    const label = active === 1 ? "item" : "items";
    await expectInBrowser(list.getByRole("listitem")).toHaveCount(todos.length);
    await expectInBrowser(list.getByRole("checkbox", { checked: false })).toHaveCount(active);
    await expectInBrowser(itemsLeft).toHaveText(`${active} ${label} left`);
  }

  await fc.assert(
    fc.asyncProperty(journey, async (actions) => {
      await page.goto("/");
      let todos = [];
      await expectCounts(todos);

      for (const [step, action] of actions.entries()) {
        switch (action.kind) {
          case "add": {
            const title = `Todo ${step + 1}`;
            await input.fill(title);
            await input.press("Enter");
            todos.push({ title, completed: false });
            break;
          }
          case "toggle": {
            if (todos.length === 0) continue;
            const todo = todos[action.index % todos.length];
            await list.getByRole("checkbox", { name: todo.title, exact: true }).click();
            todo.completed = !todo.completed;
            break;
          }
          case "clear":
            await clearCompleted.click();
            todos = todos.filter((todo) => !todo.completed);
            break;
        }

        await expectCounts(todos);
      }
    }),
    {
      numRuns: 25,
      seed: process.env.FC_SEED === undefined ? undefined : Number(process.env.FC_SEED),
      path: process.env.FC_PATH,
    },
  );
});
