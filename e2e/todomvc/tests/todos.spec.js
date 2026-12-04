import { readFileSync } from "node:fs";
import { expect, test } from "@playwright/test";

const journey = JSON.parse(
  readFileSync(new URL("../journeys/add-toggle-clear.json", import.meta.url), "utf8"),
);

test(journey.name, async ({ page }, testInfo) => {
  testInfo.annotations.push({ type: "SumSpec", description: journey.spec });
  await page.goto("/");
  const title = page.getByRole("textbox", { name: "New todo" });
  const list = page.getByRole("list", { name: "Todos" });
  const rows = list.getByRole("listitem");
  const itemsLeft = page.getByRole("status");
  const checkbox = (name) => list.getByRole("checkbox", { name, exact: true });

  const actions = new Map([
    ["startTyping", (step) => title.fill(step.title)],
    ["submitTodo", () => title.press("Enter")],
    ["toggleClicked", (step) => checkbox(step.todo).click()],
    ["clearClicked", () => page.getByRole("button", { name: "Clear completed" }).click()],
  ]);

  async function expectState(state) {
    if (state.newTodo !== undefined) {
      await expect(title).toHaveValue(state.newTodo);
    }
    const { itemsLeft: count, todos } = state;
    const itemLabel = count === 1 ? "item" : "items";
    await expect(itemsLeft).toHaveText(`${count} ${itemLabel} left`);
    await expect(rows).toHaveCount(Object.keys(todos).length);
    for (const [name, completion] of Object.entries(todos)) {
      expect(["Active", "Completed"]).toContain(completion);
      const todo = checkbox(name);
      await expect(todo).toBeVisible();
      await expect(todo).toBeChecked({ checked: completion === "Completed" });
    }
  }

  await test.step("__init", () => expectState(journey.initial));
  for (const [index, step] of journey.steps.entries()) {
    await test.step(`${index + 1}. ${step.event}`, async () => {
      const action = actions.get(step.event);
      if (!action) throw new Error(`Unknown TodoMVC journey event: ${step.event}`);
      await action(step);
      if (step.expect) await expectState(step.expect);
    });
  }
});

test("submitTodo rejects an empty title", async ({ page }) => {
  await page.goto("/");
  const title = page.getByRole("textbox", { name: "New todo" });
  const rows = page.getByRole("list", { name: "Todos" }).getByRole("listitem");
  const itemsLeft = page.getByRole("status");
  const addTodo = page.getByRole("button", { name: "Add todo" });

  await test.step('The t != "" guard leaves the list and count unchanged', async () => {
    await expect(addTodo).toBeEnabled();
    await addTodo.click();
    await expect(rows).toHaveCount(0);
    await expect(itemsLeft).toHaveText("0 items left");
  });

  await test.step("A valid title still submits through the same button", async () => {
    await title.fill("Buy milk");
    await addTodo.click();
    await expect(rows).toHaveCount(1);
    await expect(page.getByRole("checkbox", { name: "Buy milk" })).toBeVisible();
    await expect(itemsLeft).toHaveText("1 item left");
  });
});
