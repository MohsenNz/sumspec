import { expect, test } from "@playwright/test";

test("add, toggle, and clear todos", async ({ page }) => {
  await page.goto("/");
  const title = page.getByRole("textbox", { name: "New todo" });
  const list = page.getByRole("list", { name: "Todos" });
  const rows = list.getByRole("listitem");
  const itemsLeft = page.getByRole("status");
  const milk = list.getByRole("checkbox", { name: "Buy milk" });
  const oats = list.getByRole("checkbox", { name: "Buy oats" });

  await test.step("__init starts with an empty list and a blank input", async () => {
    await expect(rows).toHaveCount(0);
    await expect(itemsLeft).toHaveText("0 items left");
    await expect(title).toHaveValue("");
  });

  await test.step("submitTodo clears the input and dispatches core.addTodo", async () => {
    await title.fill("Buy milk");
    await title.press("Enter");
    await expect(milk).toBeVisible();
    await expect(milk).not.toBeChecked();
    await expect(title).toHaveValue("");
    await expect(itemsLeft).toHaveText("1 item left");

    await title.fill("Buy oats");
    await title.press("Enter");
    await expect(oats).toBeVisible();
    await expect(oats).not.toBeChecked();
    await expect(itemsLeft).toHaveText("2 items left");
  });

  await test.step("core.toggleTodo updates completion and the count in both directions", async () => {
    await milk.check();
    await expect(milk).toBeChecked();
    await expect(itemsLeft).toHaveText("1 item left");

    await milk.uncheck();
    await expect(milk).not.toBeChecked();
    await expect(itemsLeft).toHaveText("2 items left");

    await milk.check();
    await expect(milk).toBeChecked();
    await expect(itemsLeft).toHaveText("1 item left");
  });

  await test.step("core.clearCompleted removes only completed rows", async () => {
    await page.getByRole("button", { name: "Clear completed" }).click();
    await expect(milk).toHaveCount(0);
    await expect(rows).toHaveCount(1);
    await expect(oats).toBeVisible();
    await expect(oats).not.toBeChecked();
    await expect(itemsLeft).toHaveText("1 item left");
  });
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
