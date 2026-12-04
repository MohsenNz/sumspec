const form = document.querySelector("#new-todo");
const titleInput = document.querySelector("#title");
const list = document.querySelector("ul");
const status = document.querySelector('[role="status"]');
const clearButton = document.querySelector("#clear-completed");

let todos = [];

function updateCount() {
  const itemsLeft = todos.filter((todo) => !todo.completed).length;
  status.textContent = itemsLeft === 1 ? "1 item left" : `${itemsLeft} items left`;
}

function render() {
  const rows = todos.map((todo) => {
    const row = document.createElement("li");
    const label = document.createElement("label");
    const checkbox = document.createElement("input");
    checkbox.type = "checkbox";
    checkbox.checked = todo.completed;
    checkbox.addEventListener("change", () => {
      todo.completed = checkbox.checked;
      updateCount();
    });
    label.append(checkbox, " ", todo.title);
    row.append(label);
    return row;
  });
  list.replaceChildren(...rows);

  updateCount();
}

form.addEventListener("submit", (event) => {
  event.preventDefault();
  const title = titleInput.value;
  if (title === "") return;

  todos.push({ title, completed: false });
  titleInput.value = "";
  render();
  titleInput.focus();
});

clearButton.addEventListener("click", () => {
  todos = todos.filter((todo) => !todo.completed);
  render();
});
