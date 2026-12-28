// What runs beside the page: the store itself, or a line to the page that has it.
//
// A browser lets only one page open these files. When a program is open in several tabs, the first one
// has the store, and does what the others ask. Once it is closed, another one takes over.
import { Disk, inMemory } from "./disk.js";
import { called } from "./name.js";
import { Program } from "./program.js";

/** How long the program may go on by itself before it looks whether somebody asked for something. */
const MOMENT = 40;
/** How long nobody must have asked for anything before it goes on by itself. */
const PAUSE = 30;
/** How often it looks for what is over by now. */
const OFTEN = 60_000;

/** What can be asked again if nobody knows whether it was done, because it changes nothing. */
const HARMLESS = new Set(
  ["recall", "brief", "rules", "suggestions", "get", "history", "list", "spaces", "stats", "settle", "check"],
);

const wait = (time) => new Promise((resolve) => setTimeout(resolve, time));

class Refusal extends Error {
  constructor(kind, message) {
    super(message);
    this.kind = kind;
  }
}

/** One store, with its files and the program. */
class Store {
  #name;
  #sources;
  #disk;
  #program;
  /** What was asked is done one after the other. */
  #turn = Promise.resolve();
  #timer;
  #isClosed = false;

  /** Without a name, everything is gone when it is closed. */
  constructor(name, sources) {
    this.#name = name;
    this.#sources = sources;
  }

  open() {
    return this.#next(() => this.#start());
  }

  /** `begins` is called when nobody but this can say any more whether it was done. */
  async call(request, begins = () => {}) {
    const ask = (request) =>
      this.#next(async () => {
        if (!this.#program) await this.#start();
        begins();
        const reply = this.#ask(request);
        await this.#disk?.refill();
        return reply;
      });
    if (request.do !== "settle") return ask(request);
    // In parts, so that others get their turn.
    const end = performance.now() + (request.patience ?? 0);
    for (;;) {
      const left = Math.max(0, end - performance.now());
      const reply = await ask({ do: "settle", patience: Math.floor(Math.min(MOMENT, left)) });
      if (reply.error || reply.ok.settled || left === 0) return reply;
    }
  }

  close() {
    this.#isClosed = true;
    clearTimeout(this.#timer);
    return this.#next(() => this.#stop());
  }

  #next(what) {
    const done = this.#turn.then(what);
    this.#turn = done.catch(() => {});
    return done;
  }

  async #start() {
    const { code, model } = await this.#sources();
    this.#disk = this.#name === null ? new Disk([], inMemory) : await open(this.#name);
    try {
      await this.#disk.refill();
      this.#program = await Program.start(code, model);
      const refused = this.#program.open(this.#disk);
      if (refused) throw new Refusal(refused.kind, refused.message);
    } catch (error) {
      this.#stop();
      throw error;
    }
    this.#later(0);
  }

  #stop() {
    clearTimeout(this.#timer);
    try {
      this.#program?.close();
    } finally {
      this.#program = undefined;
      this.#disk?.close();
      this.#disk = undefined;
    }
  }

  #ask(request) {
    try {
      return this.#program.call(request);
    } catch (error) {
      // Such as no memory left. What was saved is safe, and the next request starts anew.
      this.#program = undefined;
      this.#stop();
      return { error: { kind: "mistake", message: `something is wrong in Wax itself; please report it: ${error}` } };
    } finally {
      // Often the next request comes right after this one, and that should not have to wait.
      this.#later(PAUSE);
    }
  }

  /** Has the model read what is new, and does what else there is to do, whenever nothing is asked. */
  #later(time) {
    clearTimeout(this.#timer);
    if (this.#isClosed || !this.#program) return;
    this.#timer = setTimeout(
      () =>
        this.#next(async () => {
          if (this.#isClosed || !this.#program) return;
          const reply = this.#ask({ do: "settle", patience: MOMENT });
          await this.#disk?.refill();
          // If a request is waiting, it goes first.
          this.#later(reply.ok?.settled === false ? 0 : OFTEN);
        }),
      time,
    );
  }
}

/** The folder in the browser where the files of a store are. */
async function folder(name) {
  let top;
  try {
    top = await navigator.storage.getDirectory();
  } catch (error) {
    throw new Refusal("unsupported", `this browser keeps no files for this page: ${error.message}`);
  }
  const all = await top.getDirectoryHandle("wax", { create: true });
  return all.getDirectoryHandle(called(name), { create: true });
}

async function open(name) {
  const place = await folder(name);
  const files = [];
  for await (const file of place.values()) files.push(file);
  let last = files.reduce((most, file) => Math.max(most, Number(file.name)), 0);
  const access = async (handle) => {
    // The page that had it before may not be quite gone yet.
    for (let tries = 0; ; tries++) {
      try {
        return await handle.createSyncAccessHandle();
      } catch (error) {
        if (error.name === "QuotaExceededError") throw error;
        if (tries === 40) throw new Refusal("busy", `the files of the store are in use: ${error.message}`);
        await wait(50);
      }
    }
  };
  const all = async (handles) => {
    const done = await Promise.allSettled(handles.map(access));
    const failed = done.find((one) => one.status === "rejected");
    if (!failed) return done.map((one) => one.value);
    for (const one of done) one.value?.close();
    throw failed.reason;
  };
  const create = () => place.getFileHandle(`${++last}`, { create: true });
  const more = async (count) => all(await Promise.all(Array.from({ length: count }, create)));
  return new Disk(await all(files), more);
}

const me = crypto.randomUUID();
/** What was asked here and has no answer yet. */
const waiting = new Map();
let store;
/** Whether the store is here and open. */
let isHere = false;
/** The line to other pages with the same store. */
let line;
let lock;
const leaving = new AbortController();
let left = () => {};

async function begin({ name, files }) {
  const sources = () => load(files);
  if (name === null) {
    store = new Store(null, sources);
    await store.open();
    isHere = true;
    return;
  }
  if (!navigator.locks) throw new Refusal("unsupported", "this browser has no locks, or the page is not secure");
  lock = `wax:${name}`;
  line = new BroadcastChannel(lock);
  line.addEventListener("message", ({ data }) => hear(data));
  const take = () => host(name, sources);
  // Either the store is here once this is over, or another page has it.
  const isFree = await new Promise((resolve, reject) => {
    const first = navigator.locks.request(lock, { ifAvailable: true }, async (free) => {
      if (!free) return resolve(false);
      const over = await take();
      resolve(true);
      await over.promise;
    });
    first.catch(reject);
  });
  if (!isFree) queue(take);
}

/** Waits until the page that has the store is gone, and takes over. */
async function queue(take) {
  while (!leaving.signal.aborted) {
    try {
      await navigator.locks.request(lock, { signal: leaving.signal }, async () => (await take()).promise);
    } catch (error) {
      if (leaving.signal.aborted) return;
      for (const [id, { reject }] of waiting) {
        waiting.delete(id);
        reject(error);
      }
      await wait(1000);
    }
  }
}

/** Opens the store here. The lock is to be kept until what this gives back is over. */
async function host(name, sources) {
  store = new Store(name, sources);
  await store.open();
  isHere = true;
  line.postMessage({ here: me });
  again();
  const promise = new Promise((resolve) => {
    left = resolve;
  });
  return { promise };
}

/** Asks for what is waiting once more, because whoever was asked is gone. */
function again() {
  for (const [id, one] of waiting) {
    if (!one.begun || HARMLESS.has(one.request.do)) {
      one.begun = false;
      send(id, one);
    } else {
      waiting.delete(id);
      one.reject(new Refusal("ended", "the page that had the store was closed, so this may be done or not"));
    }
  }
}

function ask(request) {
  const id = crypto.randomUUID();
  return new Promise((resolve, reject) => {
    const one = { request, resolve, reject, begun: false };
    waiting.set(id, one);
    send(id, one);
  });
}

function send(id, one) {
  if (!isHere) {
    // If no page has the store yet, it is asked again once one has.
    line.postMessage({ from: me, id, request: one.request });
    return;
  }
  const answer = (what) => (value) => {
    waiting.delete(id);
    what(value);
  };
  store.call(one.request).then(answer(one.resolve), answer(one.reject));
}

/** What others have asked. They do so again when a page takes over, and it may have heard them already. */
const heard = new Set();

function hear({ here, from, to, id, request, begun, reply }) {
  if (here) again();
  if (to === me && waiting.has(id)) {
    const one = waiting.get(id);
    if (begun) one.begun = true;
    if (reply) {
      waiting.delete(id);
      one.resolve(reply);
    }
  }
  if (request && isHere && !heard.has(id)) {
    heard.add(id);
    if (heard.size > 10_000) heard.delete(heard.values().next().value);
    const answer = (more) => line.postMessage({ to: from, id, ...more });
    store.call(request, () => answer({ begun: true })).then(
      (reply) => answer({ reply }),
      (error) => answer({ reply: refusal(error) }),
    );
  }
}

async function end() {
  leaving.abort();
  isHere = false;
  await store?.close();
  line?.close();
  left();
}

async function load({ wasm, relaxed, model }) {
  const get = async (url) => {
    const reply = await fetch(url);
    if (!reply.ok) throw new Refusal("io", `${url} cannot be loaded: ${reply.status}`);
    return reply;
  };
  const code = async () => {
    const reply = await get(WebAssembly.validate(RELAXED) ? relaxed : wasm);
    return WebAssembly.compile(await reply.arrayBuffer());
  };
  // By far the largest part, so this is what the page can show.
  const file = async () => {
    const reply = await get(model);
    const size = reply.headers.has("content-encoding") ? 0 : Number(reply.headers.get("content-length"));
    const parts = [];
    let loaded = 0;
    for (const reader = reply.body.getReader(); ; ) {
      const { done, value } = await reader.read();
      if (done) break;
      parts.push(value);
      loaded += value.length;
      postMessage({ progress: { loaded, total: size || null } });
    }
    const all = new Blob(parts);
    // Whoever has to keep to a size may have packed it with gzip.
    const [one, two] = new Uint8Array(await all.slice(0, 2).arrayBuffer());
    if (one !== 0x1f || two !== 0x8b) return all.arrayBuffer();
    return new Response(all.stream().pipeThrough(new DecompressionStream("gzip"))).arrayBuffer();
  };
  const [program, bytes] = await Promise.all([code(), file()]);
  return { code: program, model: bytes };
}

/** A program with one of the instructions that some browsers do not have: (i8x16.relaxed_swizzle ...) */
const RELAXED = new Uint8Array([
  0, 97, 115, 109, 1, 0, 0, 0, 1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 15, 1, 13, 0, 65, 1, 253, 15, 65, 2, 253, 15,
  253, 128, 2, 11,
]);

function refusal(error) {
  const kind = error.kind ?? (error.name === "QuotaExceededError" ? "full" : "io");
  return { error: { kind, message: error.message ?? `${error}` } };
}

const tasks = { begin, end, ask };

addEventListener("message", async ({ data: { id, task, value } }) => {
  let reply;
  try {
    reply = (await tasks[task](value)) ?? { ok: {} };
  } catch (error) {
    reply = refusal(error);
  }
  postMessage({ id, reply });
});
