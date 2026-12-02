// A small todo list: type a todo, press Add (or Enter), and it joins the list; the count below updates.
const form = document.getElementById("todo-form");
const input = document.getElementById("todo-input");
const list = document.getElementById("todo-list");
const count = document.getElementById("count");

function render(items) {
  list.innerHTML = "";
  for (const text of items) {
    const li = document.createElement("li");
    li.textContent = text;
    list.appendChild(li);
  }
  count.textContent = items.length + (items.length === 1 ? " item" : " items");
}

const items = [];
form.addEventListener("submit", (event) => {
  event.preventDefault();
  const text = input.value.trim();
  if (!text) return;
  items.push(text);
  input.value = "";
  render(items);
});
