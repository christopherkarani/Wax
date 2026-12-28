// In a real browser: Chromium, or what `WAX_BROWSER` says, firefox or webkit.
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { after, before, test } from "node:test";
import { serve } from "../serve.js";

const playwright = createRequire(import.meta.url)("playwright");
const kind = process.env.WAX_BROWSER ?? "chromium";

let browser;
let site;

before(async () => {
  site = await serve();
  browser = await playwright[kind].launch();
});
after(async () => {
  await browser?.close();
  site?.server.close();
});

/** A browser of its own for this test, that knows nothing yet. */
async function context(t, options) {
  const context = await browser.newContext(options);
  t.after(() => context.close());
  return context;
}

/** A tab with a store open, as `wax`. */
async function tab(context, name = "test", options = {}) {
  const page = await context.newPage();
  page.on("pageerror", (error) => assert.fail(error));
  await page.goto(`${site.address}test/`);
  await page.evaluate(
    async ({ name, options }) => {
      const { Wax } = await import("/index.js");
      Object.assign(globalThis, { Wax, wax: await Wax.open(name, options) });
    },
    { name, options },
  );
  return page;
}

test("remembers and finds", async (t) => {
  const page = await tab(await context(t));
  const found = await page.evaluate(async () => {
    const text = "\ufeffThe rent is due on the first. 🏠";
    const id = await wax.remember(text, { space: "home", meta: { from: ["a letter"] } });
    await wax.rememberAll(["Mira is allergic to peanuts.", { text: "The tests pass now.", who: "agent" }]);
    const { hits, complete } = await wax.recall("when do I have to pay for the flat?", { explain: true });
    const [best] = hits;
    return [complete, best.memory.id === id, best.text === text, best.memory.space, best.memory.meta, hits.length];
  });
  assert.deepEqual(found, [true, true, true, "home", { from: ["a letter"] }, 3]);
  const words = await page.evaluate(async () => (await wax.recall("rent", { explain: true, limit: 1 })).hits[0].why);
  assert.equal(words[0].found, "rent");
});

test("corrects, and forgets for good", async (t) => {
  const page = await tab(await context(t));
  const said = await page.evaluate(async () => {
    const first = await wax.remember("The door code is QUARTZ-7731.");
    const second = await wax.correct(first, "The door code is VELVET-2208.");
    const versions = (await wax.history(first)).map((m) => m.text);
    await wax.settle();
    const done = await wax.forget(second);
    return { versions, complete: done.complete, left: (await wax.stats()).current };
  });
  assert.deepEqual(said.versions, ["The door code is QUARTZ-7731.", "The door code is VELVET-2208."]);
  assert.deepEqual([said.complete, said.left], [true, 0]);
  await page.evaluate(() => wax.close());
  const files = await page.evaluate(async () => {
    const top = await (await navigator.storage.getDirectory()).getDirectoryHandle("wax");
    const texts = [];
    for await (const handle of (await top.getDirectoryHandle("test")).values()) {
      texts.push(new TextDecoder("latin1").decode(await (await handle.getFile()).arrayBuffer()));
    }
    return [texts.some((t) => t.includes("log.db")), texts.some((t) => /QUARTZ|VELVET/.test(t))];
  });
  assert.deepEqual(files, [true, false]);
});

test("tells what the user asked for, and when", async (t) => {
  const page = await tab(await context(t, { timezoneId: "Asia/Tokyo" }));
  const brief = await page.evaluate(async () => {
    await wax.remember("Always answer in French.");
    await wax.remember("The boat is red.", { at: new Date("2024-02-29T16:30:00Z") });
    const { text } = await wax.brief("what colour is the boat?", { tokens: 300 });
    return { text, rules: (await wax.rules()).map((r) => r.parts) };
  });
  assert.deepEqual(brief.rules, [["Always answer in French."]]);
  // It is the first of March in Tokyo.
  assert.match(brief.text, /Always answer in French[^]*1 Mar 2024[^]*The boat is red/);
});

test("says what is wrong", async (t) => {
  const page = await tab(await context(t));
  const kinds = await page.evaluate(async () => {
    const kind = (promise) => promise.then(() => null, (error) => `${error.name} ${error.kind}`);
    return [
      await kind(wax.forget("nonsense")),
      await kind(wax.remember("")),
      await kind(Wax.remove("test")),
      await kind(Wax.open("other", { files: "/nowhere/" })),
      await kind(wax.close().then(() => wax.stats())),
    ];
  });
  assert.deepEqual(kinds, ["WaxError invalid", "WaxError invalid", "WaxError busy", "WaxError io", "WaxError invalid"]);
});

test("keeps everything until it is removed", async (t) => {
  const c = await context(t);
  const name = "Ä/b. c?";
  const first = await tab(c, name);
  await first.evaluate(() => wax.remember("The cat is called Miso."));
  await first.close();
  const second = await tab(c, name);
  const texts = () => second.evaluate(async () => (await wax.memories()).map((m) => m.text));
  assert.deepEqual(await texts(), ["The cat is called Miso."]);
  await second.evaluate(async (name) => {
    await wax.close();
    await Wax.remove(name);
    globalThis.wax = await Wax.open(name);
  }, name);
  assert.deepEqual(await texts(), []);
});

test("keeps nothing if asked to", async (t) => {
  const c = await context(t);
  const page = await tab(c, "test", { memory: true });
  const found = await page.evaluate(async () => {
    await wax.remember("Nobody will know.");
    return (await wax.recall("what will they know?")).hits.length;
  });
  assert.equal(found, 1);
  await page.close();
  const next = await tab(c);
  assert.equal(await next.evaluate(async () => (await wax.stats()).ever), 0);
});

test("several tabs have the same store", async (t) => {
  const c = await context(t);
  const tabs = [await tab(c), await tab(c), await tab(c)];
  const saves = tabs.map((page, i) =>
    page.evaluate(async (i) => {
      for (let k = 0; k < 10; k++) await wax.remember(`Tab ${i} says ${k}`);
    }, i),
  );
  await Promise.all(saves);
  for (const page of tabs) assert.equal(await page.evaluate(async () => (await wax.stats()).current), 30);
  // The others go on when the one that has it is closed, even in the middle of things.
  const asked = tabs[1].evaluate(async () => {
    const answers = [];
    for (let k = 0; k < 40; k++) answers.push((await wax.recall(`what does tab ${k % 3} say?`)).hits.length);
    return answers;
  });
  await tabs[2].evaluate(() => wax.recall("tab"));
  await tabs[0].close();
  const answers = await asked;
  assert.ok(answers.length === 40 && answers.every((n) => n > 0));
  await tabs[1].evaluate(() => wax.close());
  await tabs[2].evaluate(() => wax.remember("The last one is still here."));
  assert.equal(await tabs[2].evaluate(async () => (await wax.stats()).current), 31);
});

test("nothing that was confirmed is lost when a tab is closed", async (t) => {
  const c = await context(t);
  const confirmed = [];
  await c.exposeFunction("confirm", (text) => confirmed.push(text));
  for (let round = 0; round < 6; round++) {
    const page = await tab(c);
    const saving = page.evaluate(async (round) => {
      for (let i = 0; ; i++) {
        const texts = Array.from({ length: 1 + (i % 3) }, (_, k) => `Round ${round}, save ${i}, part ${k}`);
        await wax.rememberAll(texts);
        texts.forEach((text) => globalThis.confirm(text));
      }
    }, round);
    saving.catch(() => {});
    const enough = confirmed.length + 5;
    while (confirmed.length < enough) await new Promise((resolve) => setTimeout(resolve, 5));
    await new Promise((resolve) => setTimeout(resolve, 37 * round));
    await page.close();
  }
  const page = await tab(c);
  const { texts, damaged } = await page.evaluate(async () => {
    const memories = await wax.memories({ limit: 1000 });
    return { texts: memories.map((m) => m.text), damaged: await wax.check() };
  });
  assert.equal(damaged, 0);
  assert.equal(new Set(texts).size, texts.length);
  assert.deepEqual(confirmed.filter((text) => !texts.includes(text)), []);
});
