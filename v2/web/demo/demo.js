import { Wax } from "../index.js";
import { checks } from "./checks.js";
import { memories, questions } from "./examples.js";

const $ = (id) => document.getElementById(id);
const SHOWN = 30;
let wax;

function item(...parts) {
  const li = document.createElement("li");
  li.append(...parts);
  return li;
}
function element(name, text, more = {}) {
  return Object.assign(document.createElement(name), { textContent: text, ...more });
}

const WHO = { user: "You", agent: "An agent", tool: "A tool", document: "A document" };
const day = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });

async function show() {
  const [stats, all, rules] = await Promise.all([wax.stats(), wax.memories({ limit: SHOWN }), wax.rules()]);
  const more = stats.current > all.length ? `, the latest ${all.length}` : "";
  $("count").textContent = `${stats.current.toLocaleString()} ${stats.current === 1 ? "memory" : "memories"}${more}`;
  $("fill").hidden = stats.current > 0;
  $("memories").replaceChildren(
    ...all.map((memory) => {
      const said = element("div", memory.text);
      said.append(element("small", `${WHO[memory.who]}, ${day.format(memory.at)}`));
      const forget = element("button", "Forget", { type: "button", className: "plain" });
      forget.addEventListener("click", () => act(forget, () => wax.forget(memory.id)));
      return item(said, forget);
    }),
  );
  $("rules").replaceChildren(...rules.map((rule) => item(rule.parts.join(" "))));
  if (rules.length === 0) $("rules").append(item(element("span", "None yet.", { className: "quiet" })));
}

/** Does something that changes the store, and shows what is there now. */
async function act(button, what) {
  button.disabled = true;
  try {
    await what();
    await show();
  } catch (error) {
    $("state").textContent = error.message;
  } finally {
    button.disabled = false;
  }
}

async function ask(question) {
  $("question").value = question;
  const { hits, took } = await wax.recall(question, { limit: 6, patience: 5000 });
  const time = `Found in ${(took.reading + took.searching + took.fetching).toFixed(0)} ms`;
  const waited = took.waiting > 50 ? `, after reading for ${(took.waiting / 1000).toFixed(1)} s what was only just saved` : "";
  $("took").textContent = hits.length
    ? `${time}${waited}. The bars compare how well each one fits.`
    : "There is nothing in here yet.";
  // The first need not have the most, if the question names a time.
  const most = Math.max(...hits.map((hit) => hit.score));
  $("hits").replaceChildren(
    ...hits.map((hit) => {
      const bar = element("span", "", { className: "bar", title: hit.score.toFixed(2) });
      const fill = element("i", "");
      fill.style.width = `${Math.round(Math.max(0, hit.score / most) * 100)}%`;
      bar.append(fill);
      return item(element("span", hit.text), bar);
    }),
  );
  $("brief").textContent = (await wax.brief(question, { tokens: 400 })).text || "Nothing.";
}

function listen() {
  $("ask").addEventListener("submit", (event) => {
    event.preventDefault();
    act(event.submitter ?? $("ask").querySelector("button"), () => ask($("question").value));
  });
  $("save").addEventListener("submit", (event) => {
    event.preventDefault();
    act($("save").querySelector("button"), async () => {
      await wax.remember($("text").value, { who: $("who").value });
      $("text").value = "";
    });
  });
  $("fill").addEventListener("click", () =>
    act($("fill"), () => wax.rememberAll(memories.map((text, i) => ({ text, key: `example ${i}` })))),
  );
  $("tries").append(
    ...[0, 1, 3, 13, 17].map((i) => {
      const button = element("button", questions[i][0], { type: "button" });
      button.addEventListener("click", () => act(button, () => ask(button.textContent)));
      return button;
    }),
  );
  $("run").addEventListener("click", () => act($("run"), run));
}

async function run() {
  $("results").replaceChildren();
  for (const check of checks) {
    const mark = element("b", "Running");
    const text = element("div", check.title);
    const said = element("small", check.about);
    text.append(said);
    const line = item(mark, text);
    $("results").append(line);
    let result;
    try {
      result = await check.run((note) => (said.textContent = note));
    } catch (error) {
      result = [false, `${error}`];
    }
    const [passed, note] = result;
    line.className = passed === null ? "" : passed ? "good" : "bad";
    mark.textContent = passed === null ? "Skipped" : passed ? "Passed" : "Failed";
    said.textContent = note;
  }
}

async function start() {
  const bar = $("progress");
  const progress = ({ loaded, total }) => {
    bar.hidden = false;
    if (total) bar.value = loaded / total;
    $("state").textContent = `Loading the model that reads your texts: ${Math.round(loaded / 1e6)} of ${Math.round((total ?? 34e6) / 1e6)} MB`;
  };
  let place = "Your memories stay in this browser, on this device.";
  try {
    wax = await Wax.open("notes", { progress });
  } catch (error) {
    if (error.kind !== "unsupported") throw error;
    wax = await Wax.open("notes", { memory: true, progress });
    place = "This browser keeps no files for this page, so everything is gone when you close it.";
  }
  bar.hidden = true;
  $("state").textContent = place;
  listen();
  await show();
  for (const part of document.querySelectorAll("[inert]")) part.inert = false;
}

start().catch((error) => {
  $("progress").hidden = true;
  $("state").textContent = `Wax cannot start here: ${error.message}`;
});
