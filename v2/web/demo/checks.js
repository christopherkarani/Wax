// What Wax promises, tried out in the browser that shows this page.
import { Wax } from "../index.js";
import { memories, questions } from "./examples.js";

const NAME = "demo checks";

/** Runs `what` with an empty store, and deletes it. */
async function withStore(what) {
  let wax;
  try {
    await Wax.remove(NAME);
    wax = await Wax.open(NAME);
    return await what(wax);
  } catch (error) {
    // Such as in a private window.
    if (error.kind === "unsupported" || error.name === "SecurityError") {
      return [null, "This browser keeps no files for this page."];
    }
    throw error;
  } finally {
    await wax?.close();
    if (wax) await Wax.remove(NAME);
  }
}

const middle = (times, part = 0.5) => times.toSorted((a, b) => a - b)[Math.floor(times.length * part)];

async function meaning() {
  const wax = await Wax.open(NAME, { memory: true });
  await wax.rememberAll(memories);
  await wax.settle();
  let [first, firstThree] = [0, 0];
  for (const [question, wanted] of questions) {
    const { hits } = await wax.recall(question, { limit: 3 });
    const place = hits.findIndex((hit) => hit.memory.text === memories[wanted]);
    if (place === 0) first += 1;
    if (place >= 0) firstThree += 1;
  }
  await wax.close();
  const said = `Of 20 questions in other words, the right memory came first for ${first}, and among the first three for ${firstThree}.`;
  return [first >= 16 && firstThree >= 18, said];
}

/** Everything in the files of a store, to look for words in it. */
async function files(name) {
  const all = await (await navigator.storage.getDirectory()).getDirectoryHandle("wax");
  const texts = [];
  for await (const handle of (await all.getDirectoryHandle(encodeURIComponent(name))).values()) {
    texts.push(new TextDecoder("latin1").decode(await (await handle.getFile()).arrayBuffer()));
  }
  return texts;
}

const forgets = () =>
  withStore(async (wax) => {
    const id = await wax.remember("The safe opens with QUARTZ-7731.");
    await wax.remember("The rent is due on the first.");
    await wax.settle();
    await wax.close();
    const holds = async () => (await files(NAME)).some((text) => text.includes("QUARTZ"));
    const before = await holds();
    const again = await Wax.open(NAME);
    await again.forget(id);
    await again.close();
    const after = await holds();
    return [before && !after, `Its words were ${before ? "" : "not "}in the files before, and are ${after ? "still there" : "nowhere"} after.`];
  });

const together = () =>
  withStore(async (one) => {
    const other = await Wax.open(NAME);
    const save = (wax, name) => Promise.all(Array.from({ length: 25 }, (_, i) => wax.remember(`${name} says ${i}`)));
    await Promise.all([save(one, "One"), save(other, "The other")]);
    const { current } = await one.stats();
    await one.close();
    await other.remember("I go on alone.");
    const { current: after } = await other.stats();
    await other.close();
    return [current === 50 && after === 51, `Both saved at the same time, and ${current} of 50 memories are there. When one was closed, the other went on.`];
  });

/** Another page inside this one saves without a pause, and is taken away in the middle of it. */
const killed = () =>
  withStore(async (wax) => {
    await wax.close();
    const confirmed = [];
    const hear = ({ data }) => data?.confirmed && confirmed.push(...data.confirmed);
    addEventListener("message", hear);
    for (let round = 0; round < 5; round++) {
      const frame = document.createElement("iframe");
      frame.src = `writer.html#${round}`;
      frame.hidden = true;
      document.body.append(frame);
      const enough = confirmed.length + 6;
      const end = performance.now() + 20_000;
      while (confirmed.length < enough && performance.now() < end) await new Promise((r) => setTimeout(r, 7));
      await new Promise((r) => setTimeout(r, 13 * round));
      frame.remove();
    }
    removeEventListener("message", hear);
    const again = await Wax.open(NAME);
    const there = new Set((await again.memories({ limit: 100_000 })).map((memory) => memory.text));
    const damaged = await again.check();
    await again.close();
    const lost = confirmed.filter((text) => !there.has(text)).length;
    return [
      confirmed.length > 0 && lost === 0 && damaged === 0,
      `Closed 5 times in the middle of saving. Of ${confirmed.length} saves that were confirmed, ${lost} are lost.`,
    ];
  });

async function speed(note) {
  const wax = await Wax.open(NAME, { memory: true });
  const [who, did, what, where] = [
    ["Priya", "Tomás", "Mina", "Leo", "Farah", "Ravi", "Sofia", "Jonas", "Aiko", "Omar"],
    ["moved", "fixed", "ordered", "lost", "found", "painted", "sold"],
    ["the old bicycle", "the second invoice", "the kitchen table", "the garden gate", "the backup drive"],
    ["in Lisbon", "at the office", "at the cabin", "in Nairobi", "in the cellar", "in Oslo"],
  ];
  const pick = (list, i) => list[i % list.length];
  const text = (i) => `${pick(who, i)} ${pick(did, i * 3)} ${pick(what, i * 7)} ${pick(where, i * 5)}, number ${i}.`;
  const count = 1000;
  let start = performance.now();
  await wax.rememberAll(Array.from({ length: count }, (_, i) => text(i)));
  for (let done = false; !done; ) {
    done = await wax.settle(500);
    note(`The model has read ${count - (await wax.stats()).unread} of ${count.toLocaleString()}.`);
  }
  const reading = performance.now() - start;
  const times = [];
  for (let i = 0; i < 60; i++) {
    start = performance.now();
    await wax.recall(`what did ${pick(who, i)} do with ${pick(what, i * 3)}?`);
    times.push(performance.now() - start);
  }
  await wax.close();
  const each = (reading / count).toFixed(1);
  const said = `${count.toLocaleString()} memories: ${each} ms to save and read each. A question takes ${middle(times).toFixed(0)} ms, and 95% take less than ${middle(times, 0.95).toFixed(0)} ms.`;
  return [middle(times) <= 100, said];
}

export const checks = [
  { title: "Finds by meaning", about: "Saves 40 facts and asks 20 questions that use other words.", run: meaning },
  { title: "Forgets for good", about: "Looks for the words of a forgotten memory in every file.", run: forgets },
  { title: "Several tabs at once", about: "Two pages save to one store at the same time.", run: together },
  { title: "Closed in the middle of saving", about: "Takes a page away while it saves, five times.", run: killed },
  { title: "Speed", about: "Saves 1,000 made-up memories and asks 60 questions.", run: speed },
];
