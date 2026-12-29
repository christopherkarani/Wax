# Wax for Node (in development)

Memory for AI agents, on your own computer. Save what was said, and find it again by what it means.
Nothing leaves the computer.

```js
import { Wax } from "waxmcp";

const wax = await Wax.open("memory.wax");
await wax.remember("The rent is due on the first.");

const { hits } = await wax.recall("when do I have to pay for the flat?");
console.log(hits[0].text);
```

To give a language model what it needs to answer a question, ask for a brief of so many tokens:

```js
const question = "when do I have to pay for the flat?";
const brief = await wax.brief(question, { tokens: 2000 });
const prompt = `Notes:\n\n${brief.text}\nQuestion: ${question}`;
```

A brief begins with what the user asked for from now on, such as "always answer in French". Then comes
what fits the question, with who said it and when. Each part has a number, such as `[m3]`, and
`brief.sources` tells which memory that is.

Tell Wax who said something, and where it belongs, and it finds more:

```js
await wax.rememberAll([
  { text: "Which paint did we choose?", space: "boat", thread: "monday" },
  { text: "The dark blue one.", who: "agent", space: "boat", thread: "monday" },
]);
```

`forget` erases a text for good, from the index too. `correct` replaces it and keeps the history.

You can ask for many things at once, and several programs can have the same store open. An open store
does not keep your program from ending. The package runs the `wax` command, which you also get as
`npx waxmcp`, to give the same memory to Claude Code, Codex and other agents. The model that reads the
texts is English.

## Work on it

```sh
cargo build --release      # in v2, makes the command
node --test
node scripts/pack.js dist  # packages for computers like this one, or for all with ../release
```
