import assert from "node:assert/strict";
import { execFile, spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { command } from "../command.js";
import { Wax, WaxError } from "../index.js";

// An agent may run these tests.
for (const name of ["CLAUDECODE", "CODEX_THREAD_ID", "CODEX_CI"]) delete process.env[name];

async function store(t) {
  const folder = mkdtempSync(join(tmpdir(), "wax é "));
  const wax = await Wax.open(join(folder, "memory.wax"));
  t.after(async () => {
    await wax.close();
    rmSync(folder, { recursive: true, force: true });
  });
  return { wax, folder };
}

test("remembers and finds", async (t) => {
  const { wax } = await store(t);
  const rent = await wax.remember("The rent is due on the first. 🏠", { space: "home", meta: { from: ["a letter"] } });
  await wax.rememberAll(["Mira is allergic to peanuts.", { text: "The tests pass now.", who: "agent" }]);
  const answer = await wax.recall("when do I have to pay for the flat?", { explain: true });
  const [best] = answer.hits;
  assert.equal(answer.complete, true);
  assert.deepEqual([best.memory.id, best.text], [rent, "The rent is due on the first. 🏠"]);
  assert.deepEqual([best.memory.space, best.memory.meta], ["home", { from: ["a letter"] }]);
  assert.ok(best.why.some((w) => w.found === "rent"));
  const { hits } = await wax.recall("tests", { who: "agent" });
  assert.deepEqual(hits.map((h) => h.memory.who), ["agent"]);
  assert.equal((await wax.recall("rent", { spaces: ["home"], limit: 1 })).hits.length, 1);
  // Someone cut a text in the middle of a character.
  const cut = await wax.remember("Look 🏠".slice(0, -1));
  assert.equal((await wax.get(cut)).text, "Look \ufffd");
  // These end a line in JavaScript.
  const lines = "One\u2028two\u2029three\r\nfour\rfive";
  assert.equal((await wax.get(await wax.remember(lines))).text, lines);
});

test("knows when it was", async (t) => {
  const { wax } = await store(t);
  const at = new Date("2024-02-29T12:30:00.123+03:00");
  const old = await wax.remember("The boat is red.", { at });
  const later = await wax.remember("The boat is blue.");
  assert.deepEqual((await wax.get(old)).at, at);
  assert.deepEqual((await wax.recall("boat", { until: new Date("2024-03-01") })).hits.map((h) => h.memory.id), [old]);
  assert.deepEqual((await wax.recall("boat", { since: at.getTime() + 1 })).hits.map((h) => h.memory.id), [later]);
  await assert.rejects(wax.remember("x", { at: new Date("nonsense") }), TypeError);
});

test("corrects and forgets", async (t) => {
  const { wax } = await store(t);
  const first = await wax.remember("The door code is 1234.");
  const second = await wax.correct(first, "The door code is 9876.");
  assert.deepEqual((await wax.history(first)).map((m) => m.replaces), [null, first]);
  assert.deepEqual((await wax.memories()).map((m) => m.id), [second]);
  assert.equal((await wax.memories({ ended: true })).length, 2);
  const gone = await wax.forget(second);
  assert.deepEqual([new Set(gone.ids), gone.complete], [new Set([first, second]), true]);
  assert.equal((await wax.get(first)).text, null);
  assert.equal(await wax.get("00000000-0000-0000-0000-000000000000"), null);
});

test("keeps notes that a model wrote", async (t) => {
  const { wax } = await store(t);
  assert.deepEqual([await wax.nextNote(), await wax.notesWanted()], [null, 0]);
  const said = [`We paint the hull green. ${"The weather is good. ".repeat(150)}`, "It is painted now."];
  const at = new Date("2026-03-02");
  const saved = await wax.rememberAll(said.map((text) => ({ text, space: "boat", thread: "1", at })));
  const wanted = await wax.nextNote();
  assert.deepEqual([wanted.space, wanted.messages], ["boat", 2]);
  assert.match(wanted.prompt, /We paint the hull green\./);
  assert.equal(await wax.saveNote(wanted), null);
  const note = await wax.saveNote(await wax.nextNote(), "- The hull is green.");
  assert.deepEqual([(await wax.get(note)).who, (await wax.get(note)).text], ["note", "The hull is green."]);
  assert.equal((await wax.forget(saved.ids[1])).notes, 1);
  assert.equal((await wax.get(note)).text, null);
});

test("writes briefs that begin with the rules", async (t) => {
  const { wax } = await store(t);
  const asked = await wax.remember("The boat leaks. Always run the tests first.", { space: "boat" });
  const [rule] = await wax.rules();
  assert.deepEqual([rule.memory.id, rule.parts, rule.marked], [asked, ["Always run the tests first."], false]);
  const brief = await wax.brief("what is wrong with the boat?", { tokens: 500, ahead: 0 });
  assert.match(brief.text, /The boat leaks\./);
  assert.deepEqual(brief.sources.map((s) => s.rule), [true, false]);
  assert.deepEqual((await wax.brief("the boat", { rules: [] })).sources.map((s) => s.rule), [false]);
  assert.equal((await wax.brief("the boat", { rules: [], wide: true })).sources.length, 1);
  await wax.setRule(asked, false);
  assert.deepEqual(await wax.rules("boat"), []);
  const wish = await wax.remember("The user wants short answers.", { who: "agent", rule: true });
  assert.deepEqual((await wax.suggestions()).map((m) => m.id), [wish]);
  assert.deepEqual(await wax.suggestions("boat"), []);
  const agreed = await wax.setRule(wish, true);
  assert.notEqual(agreed, wish);
  assert.equal((await wax.rules())[0].memory.id, agreed);
  assert.deepEqual(await wax.suggestions(), []);
});

test("goes through pages and looks after itself", async (t) => {
  const { wax } = await store(t);
  const all = Array.from({ length: 12 }, (_, i) => ({ text: `Note ${i}`, key: `${i}` }));
  assert.equal((await wax.rememberAll(all)).new, 12);
  assert.equal((await wax.rememberAll([all[3]])).new, 0);
  const page = await wax.memories({ limit: 5 });
  assert.equal(page[0].text, "Note 11");
  assert.equal((await wax.memories({ before: page.at(-1), limit: 1 }))[0].text, "Note 6");
  assert.deepEqual(await wax.spaces(), [{ name: "", current: 12 }]);
  assert.equal(await wax.settle(30_000), true);
  const stats = await wax.stats();
  assert.deepEqual([stats.current, stats.unread, stats.trouble, await wax.check()], [12, 0, null, 0]);
  assert.ok(stats.logBytes > 0);
});

test("brings in conversations", async (t) => {
  const { wax, folder } = await store(t);
  const chats = join(folder, "projects", "boat");
  mkdirSync(chats, { recursive: true });
  const line = { type: "user", uuid: "1", sessionId: "s", cwd: "/code/boat", message: { content: "Paint it red." } };
  writeFileSync(join(chats, "s.jsonl"), `${JSON.stringify(line)}\n`);
  const done = await wax.importClaudeCode(join(folder, "projects"));
  assert.deepEqual([done.conversations, done.new, done.tooLong], [1, 1, 0]);
  assert.equal((await wax.importCodex(chats)).conversations, 0);
  assert.equal((await wax.importWax1([join(chats, "none.wax")])).failed.length, 1);
});

test("says what is wrong", async (t) => {
  const { wax } = await store(t);
  await assert.rejects(wax.correct("nonsense", "x"), (e) => e instanceof WaxError && e.kind === "invalid");
  await assert.rejects(Wax.open(fileURLToPath(import.meta.url)), { name: "WaxError", kind: "not_a_store" });
  await wax.close();
  await assert.rejects(wax.stats(), /closed/);
});

test("answers many at once, and all of them before it closes", async (t) => {
  const { wax } = await store(t);
  const all = Array.from({ length: 200 }, (_, i) => wax.remember(`Boat ${i}`).then(() => wax.recall(`boat ${i}`)));
  await Promise.all(all.slice(0, 100));
  const late = Array.from({ length: 50 }, () => wax.stats());
  await Promise.all([wax.close(), ...late]);
  await Promise.allSettled(all);
});

test("goes on after the command was stopped", { skip: process.platform === "win32" }, async (t) => {
  const { folder } = await store(t);
  const here = process.cwd();
  t.after(() => process.chdir(here));
  process.chdir(folder);
  const wax = await Wax.open("-its own");
  t.after(() => wax.close());
  await wax.remember("Still there.");
  process.chdir(here);
  const slow = wax.settle(60_000);
  spawnSync("pkill", ["-9", "-f", `store=${wax.folder}`]);
  await slow.catch((e) => assert.equal(e.kind, "ended"));
  while (!(await wax.stats().catch(() => null)));
  assert.equal((await wax.memories())[0].text, "Still there.");
});

test("two devices remember the same", async (t) => {
  const { wax, folder } = await store(t);
  const { wax: other } = await store(t);
  const shared = join(folder, "shared");
  await wax.remember("The boat is called Seabird.");
  assert.equal(await wax.sharing(), null);
  const { code } = await wax.share(shared, "Desk");
  await assert.rejects(other.join(shared, "hello", "Lap"), WaxError);
  await other.join(shared, code, "Lap");
  await wax.sync();
  const id = await other.remember("The harbour closes at ten.");
  await other.sync();
  await wax.sync();
  for (const one of [wax, other]) {
    const texts = (await one.memories()).map((m) => m.text).sort();
    assert.deepEqual(texts, ["The boat is called Seabird.", "The harbour closes at ten."]);
  }
  await other.forget(id);
  const done = await other.sync();
  assert.ok(done.clean && done.devices[0].here && done.devices[1].toForget > 0);
  assert.ok(Date.now() - done.devices[1].at < 60_000);
  await wax.sync();
  assert.equal((await wax.memories()).length, 1);
  await other.removeDevice(done.devices[1].id);
  assert.deepEqual((await other.sharing()).devices.map((d) => d.name), ["Lap"]);
  await other.stopSharing();
  assert.equal(await other.sharing(), null);
});

test("a team remembers together", async (t) => {
  const { wax: ana, folder } = await store(t);
  const { wax: ben } = await store(t);
  const place = join(folder, "garden");
  const shed = await ana.remember("The shed key is under the blue pot.", { space: "beds" });
  await ana.remember("Ana is moving house.");
  const garden = await ana.beginTeam("Garden", "Ana", place);
  assert.deepEqual([garden.name, garden.me, await garden.memories()], ["Garden", "Ana", []]);
  const { ids } = await ana.shareWith(garden, shed);
  assert.deepEqual((await ana.sharedWith(shed)).map((m) => [m.id, m.team]), [[ids[0], "Garden"]]);
  await garden.sync();

  await assert.rejects(ben.joinTeam("hello", "Ben", place), WaxError);
  const theirs = await ben.joinTeam(await garden.invitation(), "Ben", place);
  await theirs.remember("The hose leaks at the tap.");
  await theirs.sync();
  await garden.sync();
  assert.ok((await theirs.settle()) && (await ben.settle()));
  assert.deepEqual((await ben.teams()).map((t) => [t.name, t.me]), [["Garden", "Ben"]]);
  const question = "where is the key of the shed?";
  const { memory } = (await ben.recall(question, { limit: 1 })).hits[0];
  assert.deepEqual([memory.who, memory.by, memory.team, memory.space], ["member", "Ana", "Garden", "beds"]);
  assert.deepEqual((await ben.recall(question, { onlyOwn: true })).hits, []);
  assert.match((await ben.brief(question)).text, /Teammate "Ana": The shed key/);
  assert.deepEqual((await garden.memories()).map((m) => m.by), ["Ben", "Ana"]);
  assert.deepEqual((await garden.sharing()).devices.map((d) => d.name), ["Ana", "Ben"]);

  await ana.forget(shed);
  await garden.sync();
  assert.equal((await theirs.sync()).erased, 1);
  assert.notEqual(await garden.renew(join(folder, "again")), await theirs.invitation());
  assert.equal(await ben.leaveTeam(theirs), true);
  assert.deepEqual(await ben.teams(), []);
  await assert.rejects(theirs.memories(), WaxError);
});

test("two devices share through a server", async (t) => {
  const program = join(dirname(command()), process.platform === "win32" ? "wax-server.exe" : "wax-server");
  if (!existsSync(program)) return t.skip("there is no wax-server");
  // This comes first, because Windows deletes no folder with a file that is in use.
  let server;
  t.after(async () => {
    if (!server) return;
    server.kill();
    await once(server, "exit");
  });
  const { wax, folder } = await store(t);
  const { wax: other } = await store(t);
  await assert.rejects(wax.share("http://127.0.0.1:1", "Desk"), { kind: "server" });
  server = spawn(program, ["--listen", "127.0.0.1:0", "--database", join(folder, "server.db")]);
  const address = `${(await once(server.stdout, "data"))[0]}`.trim().split(" ").at(-1);
  await wax.remember("The boat is called Seabird.");
  const { code, server: where, folder: none } = await wax.share(address, "Desk");
  assert.deepEqual([where, none], [address, null]);
  await wax.sync();
  await other.join(address, code, "Lap");
  assert.equal((await other.sync()).new, 1);
  assert.equal((await other.memories())[0].text, "The boat is called Seabird.");
});

test("does not keep a program from ending", async (t) => {
  const { folder } = await store(t);
  const index = new URL("../index.js", import.meta.url).href;
  const program = `import { Wax } from ${JSON.stringify(index)};
    const wax = await Wax.open(process.argv[1]);
    await wax.remember("Hello.");
    await wax.remember("Hello.", { meta: { big: 1n } }).catch(() => {});
    console.log((await wax.stats()).current);`;
  const args = ["--input-type=module", "-e", program, join(folder, "other.wax")];
  const said = await new Promise((resolve, reject) =>
    execFile(process.execPath, args, { timeout: 20_000 }, (e, out) => (e ? reject(e) : resolve(out))),
  );
  assert.equal(said.trim(), "1");
});

test("has the wax command", () => {
  const launcher = fileURLToPath(new URL("../bin/wax.js", import.meta.url));
  const run = (...args) => spawnSync(process.execPath, [launcher, ...args], { encoding: "utf8" });
  assert.match(run("--version").stdout, /^wax 2\./);
  assert.notEqual(run("nonsense").status, 0);
  assert.match(command(), /wax/);
});
