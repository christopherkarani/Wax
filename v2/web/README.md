# Wax for the browser (in development)

Memory for AI agents, inside a web page. The store, the search and the model that reads the texts all
run in the browser of whoever has the page open. Nothing leaves it unless you ask for that.

```js
import { Wax } from "waxmcp-web";

const wax = await Wax.open("notes");
await wax.remember("The rent is due on the first.");

const { hits } = await wax.recall("when do I have to pay for the flat?");
console.log(hits[0].text);
```

What a store can do is the same as in [the Node package](../node), except that it does not import
conversations, and shares with other devices only through a [Wax server](../crates/wax-server), not through a folder:

```js
const { code } = await wax.share("https://wax.example.com", "Phone");
```

The same goes for teams, in which several people share some of their memories:

```js
const garden = await wax.beginTeam("Garden shop", "Ana", "https://wax.example.com");
await wax.shareWith(garden, id);
console.log(await garden.invitation()); // for wax.joinTeam(invitation, "Ben")
```

## Good to know

- The page loads 1.8 MB of program (packed) and 34 MB of model, once. `Wax.open` takes a `progress`
  function to show it. After that the browser has the model, and an open page needs no network any more.
- It needs Chrome or Edge 108, Firefox 113 or Safari 16.4, or a later one. The page has to come from
  `https` or from `localhost`.
- Everything runs in a worker, so the page stays quick. The model reads new texts when nothing else is
  asked. On an ordinary computer a question takes about 20 ms, and a new text about 20 ms for every ten
  words. Browsers from 2026 on have instructions that make this quicker.
- A save is on the disk when its promise resolves, even if the tab is closed right after.
- Several tabs can have the same store open. One of them has the files, and the others ask it. If it is
  closed in the middle of something that changes the store, the promise of whoever asked for that can
  fail with the kind `ended`, because nobody can say whether it was done.
- Phones stop tabs that nobody sees. So there the store moves to the tab that is seen. If a tab is stopped
  before it could let go of the store, the others wait until it goes on or is closed.
- A store belongs to the origin of the page. A browser may delete it when the disk is full, and Safari
  does when nobody has used the page for seven days. Ask for
  [`navigator.storage.persist()`](https://developer.mozilla.org/en-US/docs/Web/API/StorageManager/persist)
  if it matters.
- With `Wax.open(name, { memory: true })` nothing is kept, which also works where a page may not have files,
  such as in some private windows.

- A page that shares does so every ten seconds for as long as it is open, and once more when it is left. What it sends
  is encrypted. If the page has a `Content-Security-Policy`, its `connect-src` has to have the address of the server.

## Work on it

```sh
./build.sh          # makes dist, and says at the top what it needs
node serve.js       # shows a page to try it with, at http://localhost:8080/demo/
node --test         # needs Playwright for the tests in a browser
```

`disk.js` keeps the files, `wasi.js` is all that the program has of a system, `program.js` runs it, and
`worker.js` shares it between tabs. `test/crash.test.js` looks what is left after a crash at any step of a
busy store. `WAX_CRASHES=1000 WAX_SEED=7` has it try more of them, and others.
