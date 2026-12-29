// In a real browser: Chromium, or what `WAX_BROWSER` says, firefox or webkit.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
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
  if (kind !== "webkit") {
    const context = await browser.newContext(options);
    t.after(() => context.close());
    return context;
  }
  // This one gives files only to pages whose browser has a folder.
  const folder = mkdtempSync(join(tmpdir(), "wax-"));
  const context = await playwright.webkit.launchPersistentContext(folder, options);
  t.after(async () => {
    await context.close();
    rmSync(folder, { recursive: true, force: true });
  });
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

/** Waits until something is true in a page, for as long as sharing by itself may take. */
async function until(page, isTrue, given) {
  // `page.waitForFunction` takes a promise for true, whatever comes of it.
  for (const end = Date.now() + 40_000; !(await page.evaluate(isTrue, given)); ) {
    assert.ok(Date.now() < end, `this is still not true: ${isTrue}`);
    await new Promise((resolve) => setTimeout(resolve, 200));
  }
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

test("a mistake of the caller harms nothing", async (t) => {
  const page = await tab(await context(t), "test", { memory: true });
  const said = await page.evaluate(async () => {
    const kind = (promise) => promise.then(() => "fine", (error) => `${error.name} ${error.kind}`);
    await wax.remember("The cat is called Miso.");
    const self = {};
    self.self = self;
    const kinds = [
      await kind(wax.recall("cat", { limit: 5n })),
      await kind(wax.remember("x", { meta: self })),
      await kind(wax.remember("y", { meta: { f() {}, b: 1, a: new Proxy({ c: 2 }, {}) } })),
      await kind(Wax.open("")),
      await kind(Wax.open("\ud800")),
      await kind(Wax.open("long".repeat(100))),
      await kind(Wax.remove(5)),
    ];
    const memories = (await wax.memories()).map((m) => [m.text, JSON.stringify(m.meta)]);
    await wax.close();
    return { kinds, memories };
  });
  const invalid = "WaxError invalid";
  const type = "TypeError undefined";
  assert.deepEqual(said.kinds, [invalid, invalid, "fine", type, type, type, type]);
  assert.deepEqual(said.memories, [["y", '{"b":1,"a":{"c":2}}'], ["The cat is called Miso.", said.memories[1][1]]]);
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

test("goes on without a network", async (t) => {
  const c = await context(t);
  const first = await tab(c);
  const second = await tab(c);
  await first.evaluate(() => wax.remember("The cat is called Miso."));
  await c.setOffline(true);
  await first.close();
  const found = await second.evaluate(async () => {
    await wax.remember("The dog is called Bruno.");
    return (await wax.recall("what is the name of the dog?")).hits.map((hit) => hit.text);
  });
  assert.deepEqual(found.sort(), ["The cat is called Miso.", "The dog is called Bruno."]);
});

/** Tabs on a phone, which `see` shows and hides. */
async function phone(t) {
  const c = await context(t);
  await c.addInitScript(() => {
    globalThis.matchMedia = () => ({ matches: true });
    let state = "visible";
    Object.defineProperty(document, "visibilityState", { get: () => state });
    globalThis.see = (is) => {
      state = is ? "visible" : "hidden";
      document.dispatchEvent(new Event("visibilitychange"));
    };
  });
  return c;
}

/** Which tab has the store. */
function who(page) {
  return page.evaluate(
    async () => (await navigator.locks.query()).held.find((lock) => lock.name === "wax:test")?.clientId,
  );
}

/** Waits until another one has it than `before`. */
async function change(page, before) {
  for (let i = 0; i < 200; i++) {
    const now = await who(page);
    if (now && now !== before) return now;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  return assert.fail("the store stays where it is");
}

test("on a phone, the tab that is seen has the store", async (t) => {
  const c = await phone(t);
  const first = await tab(c);
  const one = await who(first);
  const second = await tab(c);
  assert.equal(await who(first), one, "both are seen");
  const settled = second.evaluate(() => wax.settle());
  const saving = second.evaluate(async () => {
    for (let i = 0; i < 40; i++) await wax.remember(`Note ${i}`);
  });
  await first.evaluate(() => see(false));
  const two = await change(first, one);
  await Promise.all([settled, saving]);
  await first.evaluate(() => wax.remember("The one in the background can still ask."));
  // And back.
  await first.evaluate(() => see(true));
  await second.evaluate(() => see(false));
  await change(first, two);
  for (const page of [first, second]) assert.equal(await page.evaluate(async () => (await wax.stats()).ever), 41);
  await second.evaluate(() => wax.close());
  await first.evaluate(() => wax.close());
});

/** Saves more than can be read in the time of a test. */
const save = (page) =>
  page.evaluate(async () => {
    const words = "boat rent peanut kitchen letter garden Tuesday invoice bicycle window concert lemon".split(" ");
    const text = (i) => Array.from({ length: 200 }, (_, n) => words[(i * 7 + n * (i + 5)) % words.length]).join(" ");
    await wax.rememberAll(Array.from({ length: 1000 }, (_, i) => `${i} ${text(i)}`));
  });

test("nobody waits for others who wait for longer", async (t) => {
  const page = await tab(await context(t));
  await save(page);
  const [time, settled] = await page.evaluate(async () => {
    const long = wax.settle(8000);
    await new Promise((resolve) => setTimeout(resolve, 300));
    const begun = performance.now();
    await wax.stats();
    return [performance.now() - begun, await long];
  });
  assert.equal(settled, false, "that was too quick to tell anything");
  assert.ok(time < 4000, `it took ${time} ms`);
});

test("on a phone, the store can go back while somebody waits for it", async (t) => {
  const c = await phone(t);
  const first = await tab(c);
  const one = await who(first);
  const second = await tab(c);
  await save(first);
  const settled = second.evaluate(() => wax.settle(6000));
  await new Promise((resolve) => setTimeout(resolve, 300));
  await first.evaluate(() => see(false));
  const two = await change(first, one);
  await first.evaluate(() => see(true));
  await second.evaluate(() => see(false));
  await change(first, two);
  assert.equal(typeof (await settled), "boolean");
  assert.equal(await second.evaluate(async () => (await wax.stats()).ever), 1000);
  await second.evaluate(() => wax.close());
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

/** A Wax server, if `cargo build --release -p wax-server` has made one, and its address. */
async function server(t) {
  const folder = mkdtempSync(join(tmpdir(), "wax-server-"));
  const target = process.env.CARGO_TARGET_DIR ?? fileURLToPath(new URL("../../target", import.meta.url));
  const child = spawn(join(target, "release/wax-server"), ["--listen", "127.0.0.1:0"], {
    env: { ...process.env, WAX_SERVER_DATABASE: join(folder, "server.db") },
    stdio: ["ignore", "pipe", "inherit"],
  });
  t.after(async () => {
    child.kill();
    await once(child, "exit");
    rmSync(folder, { recursive: true, force: true });
  });
  const [line] = await once(createInterface(child.stdout), "line");
  // Another host than that of the page, as far as a browser is concerned.
  return line.replace("Listening on ", "");
}

test("shares with another browser through a server", async (t) => {
  const address = await server(t);
  const [one, two] = [await tab(await context(t)), await tab(await context(t))];
  const code = await one.evaluate(async (address) => {
    globalThis.ids = await wax.rememberAll(["The boat is red.", "The door code is QUARTZ-7731."]);
    const { server, folder, code } = await wax.share(address, "Laptop");
    if (server !== address || folder !== null) throw new Error("it is not shared through the server");
    const { sent } = await wax.sync();
    if (sent !== 2) throw new Error(`${sent} were sent`);
    return code;
  }, address);
  const texts = await two.evaluate(
    async ({ address, code }) => {
      await wax.join(address, code, "Phone");
      await wax.sync();
      return (await wax.memories()).map((m) => m.text).toSorted();
    },
    { address, code },
  );
  assert.deepEqual(texts, ["The boat is red.", "The door code is QUARTZ-7731."]);
  // From now on by themselves.
  await one.evaluate(() => wax.forget(ids.ids[1]));
  await two.evaluate(() => wax.remember("Bruno is a dog."));
  const both = JSON.stringify(["Bruno is a dog.", "The boat is red."]);
  const alike = (both) => wax.memories().then((all) => JSON.stringify(all.map((m) => m.text).toSorted()) === both);
  for (const page of [one, two]) {
    await until(page, alike, both);
  }
  const knows = async () => {
    const { devices, trouble } = await wax.sharing();
    return devices.length === 2 && devices.some((d) => d.name === "Phone") && trouble === null;
  };
  await until(one, knows, null);
  // The last one takes everything away.
  await one.evaluate(() => wax.stopSharing());
  await two.evaluate(() => wax.stopSharing());
  const three = await one.evaluate(
    ({ address, code }) => wax.join(address, code, "Laptop").catch((error) => error.message),
    { address, code },
  );
  assert.match(three, /nothing is shared through this server/);
});

test("a team remembers together", async (t) => {
  const address = await server(t);
  const contexts = [await context(t), await context(t)];
  const [ana, ben] = [await tab(contexts[0]), await tab(contexts[1])];
  const invitation = await ana.evaluate(async (address) => {
    const key = await wax.remember("The shed key is under the blue pot.", { space: "beds" });
    await wax.remember("Ana is moving house.");
    globalThis.garden = await wax.beginTeam("Garden", "Ana", address);
    await wax.shareWith(garden, key);
    globalThis.key = key;
    return garden.invitation();
  }, address);
  await ben.evaluate(async (invitation) => {
    globalThis.garden = await wax.joinTeam(invitation, "Ben");
    await garden.remember("The hose leaks at the tap.");
  }, invitation);
  // From now on by themselves.
  const have = (many) => garden.memories().then((all) => all.length === many);
  for (const page of [ana, ben]) await until(page, have, 2);
  const ask = async () => {
    await wax.settle();
    await garden.settle();
    const { hits } = await wax.recall("where is the key of the shed?");
    return hits.map(({ memory: { text, who, by, team } }) => [text, who, by, team]);
  };
  const [first] = await ben.evaluate(ask);
  assert.deepEqual(first, ["The shed key is under the blue pot.", "member", "Ana", "Garden"]);
  // The next time, the team is there again.
  await ben.close();
  const again = await tab(contexts[1]);
  assert.equal((await again.evaluate(() => wax.recall("where is the key of the shed?"))).hits[0].memory.by, "Ana");
  await ana.evaluate(() => wax.forget(key));
  await again.evaluate(async () => void ([globalThis.garden] = await wax.teams()));
  await until(again, have, 1);
  const left = await again.evaluate(async () => {
    const told = await wax.leaveTeam(garden);
    return [told, (await wax.teams()).length, (await wax.recall("what is wrong with the hose?")).hits.length];
  });
  assert.deepEqual(left, [true, 0, 0]);
});

test("nobody waits for a server that does not answer", async (t) => {
  let isSlow = false;
  let asked = 0;
  const slow = createServer((request, response) => {
    response.setHeader("access-control-allow-origin", "*");
    response.setHeader("access-control-allow-headers", request.headers["access-control-request-headers"] ?? "*");
    response.setHeader("access-control-allow-methods", "GET, PUT, DELETE");
    if (request.method === "OPTIONS") return response.writeHead(204).end();
    asked++;
    if (isSlow) return undefined;
    if (request.method === "PUT") return request.resume().on("end", () => response.writeHead(201, { etag: '"1"' }).end());
    return response.writeHead(404).end(JSON.stringify({ error: "nothing", may_begin: true }));
  });
  slow.listen(0, "127.0.0.1");
  await once(slow, "listening");
  t.after(() => {
    slow.closeAllConnections();
    slow.close();
  });
  const page = await tab(await context(t));
  const address = `http://localhost:${slow.address().port}`;
  const wrong = await page.evaluate((address) => wax.join(address, "x", "A").catch((e) => e.message), address);
  assert.match(wrong, /mistake in the code/);
  assert.match(
    await page.evaluate(() => wax.share("folder", "A").catch((e) => e.message)),
    /address of a Wax server/,
  );
  await page.evaluate((address) => wax.share(address, "A"), address);
  isSlow = true;
  const before = asked;
  const [time, found, done] = await page.evaluate(async () => {
    const sync = wax.sync(3000);
    await new Promise((resolve) => setTimeout(resolve, 500));
    const start = performance.now();
    await wax.remember("The boat is red.");
    const { hits } = await wax.recall("what colour is the boat?");
    return [performance.now() - start, hits.length, await sync];
  });
  assert.ok(asked > before);
  assert.ok(time < 1500, `it took ${time} ms`);
  assert.deepEqual([found, done], [1, null]);
  await page.evaluate(() => {
    wax.sync(1000).catch(() => {});
    return wax.close();
  });
});
