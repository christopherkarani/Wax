// What is left after a tab is closed, or the power goes, at any moment.
//
// It writes down everything that a busy store does to its files. Then it opens what there was on the disk
// after so many of these steps, again and again, and looks whether something is missing.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { before, test } from "node:test";
import { Disk, inMemory } from "../disk.js";
import { Program } from "../program.js";

/** How many moments to try. More of them, or others, with `WAX_CRASHES=1000 WAX_SEED=7`. */
const MOMENTS = Number(process.env.WAX_CRASHES ?? 60);
const SEED = Number(process.env.WAX_SEED ?? 1);

function random(seed) {
  let state = seed * 0x9e3779b1 + 1;
  return (below) => {
    state = Math.imul(state ^ (state >>> 15), 0x2c1b3c6d) + 0x6d2b79f5;
    return ((state ^ (state >>> 14)) >>> 0) % below;
  };
}

const steps = [];

/** Opens files that write down what is done to them. */
async function recorded(count) {
  const files = await inMemory(count);
  return files.map((file) => {
    const write = (step) => {
      steps.push({ file, ...step });
      return apply(file, step);
    };
    return {
      getSize: () => file.getSize(),
      read: (to, { at }) => file.read(to, { at }),
      write: (from, { at }) => write({ at, bytes: from.slice() }),
      truncate: (size) => write({ size }),
      flush: () => write({ isFlush: true }),
      close() {},
    };
  });
}

function apply(file, { at, bytes, size, isFlush }) {
  if (isFlush) return undefined;
  return bytes ? file.write(bytes, { at }) : file.truncate(size);
}

/** The files after so many steps. If the power went, any of what was not flushed may be missing, or half there. */
async function leave(count, power) {
  const files = new Map();
  for (const step of steps.slice(0, count)) {
    if (!files.has(step.file)) files.set(step.file, { left: (await inMemory(1))[0], loose: [] });
    const { left, loose } = files.get(step.file);
    if (!power) apply(left, step);
    else if (step.isFlush) loose.splice(0).forEach((one) => apply(left, one));
    else loose.push(step);
  }
  for (const { left, loose } of files.values()) {
    for (const step of loose) {
      const chance = power(4);
      if (chance === 1 && step.bytes) {
        // Disks write at least 512 bytes at once.
        const end = 512 * power(Math.ceil(step.bytes.length / 512));
        apply(left, { ...step, bytes: step.bytes.subarray(0, end) });
      } else if (chance > 0) apply(left, step);
    }
  }
  return [...files.values()].map(({ left }) => left);
}

function holds(file, text) {
  const bytes = Buffer.alloc(file.getSize());
  file.read(bytes, { at: 0 });
  return bytes.includes(text);
}

let program;
const call = (request) => program.call(JSON.stringify(request));
/** What was confirmed, and after how many steps: texts that must be there, and some that must be gone. */
const sure = [];

before(async () => {
  const file = (name) => readFileSync(new URL(`../dist/${name}`, import.meta.url));
  program = await Program.start(await WebAssembly.compile(file("wax-relaxed.wasm")), file("model.waxm"));

  const disk = new Disk([], recorded);
  await disk.refill();
  assert.equal(program.open(disk), undefined);
  const ask = async (request) => {
    const reply = call(request);
    assert.equal(reply.error, undefined);
    await disk.refill();
    return reply.ok;
  };
  const save = async (texts) => {
    const { ids } = await ask({ do: "remember", memories: texts.map((text) => ({ text })) });
    sure.push({ step: steps.length, texts, ids });
  };

  for (let i = 0; i < 12; i++) await save([`Note ${i}: ${"word ".repeat(i * 40)}end`]);
  await ask({ do: "settle", patience: 100 });
  // Enough for a file of the index.
  for (let i = 0; i < 4; i++) await save(Array.from({ length: 280 }, (_, k) => `n${i * 280 + k}`));
  await save(["The safe opens with QUARTZ-7731."]);
  while (!(await ask({ do: "settle", patience: 1000 })).settled);
  assert.equal((await ask({ do: "stats" })).segments, 1);
  const secret = sure.at(-1).ids[0];
  const { complete } = await ask({ do: "forget", ids: [secret] });
  sure.at(-1).forgotten = { step: steps.length, complete };
  const [note] = sure[3].ids;
  await ask({ do: "correct", id: note, text: "Note 3 is another one now." });
  sure[3].corrected = steps.length;
  for (let i = 0; i < 6; i++) await save([`Later ${i}`]);
  while (!(await ask({ do: "settle", patience: 1000 })).settled);
  program.close();
});

async function look(count, power) {
  const files = await leave(count, power);
  const where = `after ${count} of ${steps.length} steps`;
  for (const { forgotten } of sure) {
    if (!forgotten?.complete || forgotten.step > count) continue;
    assert.ok(!files.some((f) => holds(f, "QUARTZ")), `what was forgotten is on the disk ${where}`);
  }
  const disk = new Disk(files, inMemory);
  await disk.refill();
  assert.equal(program.open(disk), undefined, where);
  const get = (id) => call({ do: "get", id }).ok.memory;
  let last;
  for (const { step, texts, ids, forgotten, corrected } of sure) {
    const isSure = step <= count;
    last = isSure ? texts.at(-1) : last;
    for (const [i, id] of ids.entries()) {
      // Of many, the first and the last ones will do.
      if (i > 2 && i < ids.length - 2) continue;
      const memory = get(id);
      if (isSure) assert.ok(memory, `${texts[i]} is missing ${where}`);
      if (!memory) continue;
      if (memory.text === null) assert.ok(forgotten, where);
      else assert.equal(memory.text, texts[i], where);
      if (forgotten?.step <= count) assert.equal(memory.text, null, where);
      if (corrected <= count) assert.equal(memory.current, false, where);
    }
    // All of one save, or nothing.
    assert.equal(new Set(ids.map((id) => get(id) !== null)).size, 1, `a save was cut in half ${where}`);
  }
  // The index may have lost something, but it is made again.
  call({ do: "check" });
  const answer = call({ do: "recall", question: "Note 0: end", limit: 1, patience: 200 });
  assert.equal(answer.error, undefined, where);
  if (last?.startsWith("Later")) assert.equal(answer.ok.hits[0].entry.text, "Note 0: end", where);
  const id = call({ do: "remember", memories: [{ text: "Life goes on." }] }).ok.ids[0];
  assert.equal(get(id).text, "Life goes on.", where);
  program.close();
}

/** Every fourth while the store is being made, which takes few steps. */
function moment(pick, i) {
  return pick(i % 4 === 0 ? 50 : steps.length + 1);
}

test("a tab may be closed at any moment", async () => {
  const pick = random(SEED);
  for (let i = 0; i < MOMENTS; i++) await look(moment(pick, i), null);
});

test("the power may go at any moment", async () => {
  const pick = random(SEED + 1000);
  for (let i = 0; i < MOMENTS; i++) await look(moment(pick, i), pick);
});

/** A store with one memory, in files that stay. */
async function small() {
  let files = [];
  const more = async (count) => {
    const some = await inMemory(count);
    files.push(...some);
    return some;
  };
  const disk = new Disk([], more);
  await disk.refill();
  assert.equal(program.open(disk), undefined);
  assert.equal(call({ do: "remember", memories: [{ text: "The cat is called Miso." }] }).error, undefined);
  program.close();
  files = files.filter((file) => file.getSize() > 0);
  return { files, log: files.find((file) => holds(file, "store/log.db\0")) };
}

function flip(file, at) {
  const byte = new Uint8Array(1);
  file.read(byte, { at });
  file.write(byte.map((b) => b ^ 0x10), { at });
}

test("a file whose name is damaged is not lost", async () => {
  for (const [first, at] of [[0, 3], [0, 9], [0, 24], [0, 40], [4096, 3], [4096, 40]]) {
    const { files, log } = await small();
    flip(log, first + at);
    // More than once, because the first time mends it.
    for (const next of [0, 4096 - first]) {
      const disk = new Disk(files, inMemory);
      await disk.refill();
      assert.equal(program.open(disk), undefined);
      assert.equal(call({ do: "list" }).ok.memories[0].text, "The cat is called Miso.");
      program.close();
      flip(log, next + 24);
    }
  }
  const { files, log } = await small();
  const sizes = () => files.map((file) => file.getSize());
  const before = sizes();
  flip(log, 24);
  flip(log, 4096 + 24);
  assert.throws(() => new Disk(files, inMemory), { kind: "storage" });
  flip(log, 4096 + 24);
  // The last letter of the mark.
  flip(log, 7);
  assert.throws(() => new Disk(files, inMemory), { kind: "newer" });
  assert.deepEqual(sizes(), before);
});
