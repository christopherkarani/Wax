// What runs beside the page: the store itself, or a line to the page that has it.
//
// A browser lets only one page open these files. When a program is open in several tabs, the first one
// has the store, and does what the others ask. Once it is closed, another one takes over.
import { MODEL } from "./dist/model.js";
import { Disk, inMemory } from "./disk.js";
import { called } from "./name.js";
import { Program } from "./program.js";

/** How long the program may go on before it looks whether somebody asked for something. */
const MOMENT = 40;
/** How long nobody must have asked for anything before it goes on by itself. */
const PAUSE = 30;
/** How often it looks for what is over by now. */
const OFTEN = 60_000;
/** How often it looks whether there is something to share with other devices. */
const SOON = 10_000;
/** How long a server may take for a small thing that somebody waits for, and for a large one. */
const PATIENCE = 20_000;
const LONG = 600_000;
/** How long one request may take if nobody waits for it but the other stores that share. */
const EACH = 30_000;

/** What may need a server. Only one of these is done at a time. */
const SHARES = new Set(
  ["share", "join_sharing", "sync", "stop_sharing", "begin_team", "join_team", "leave_team", "renew_team"],
);

/** What can be asked again if nobody knows whether it was done, because it changes nothing. */
const HARMLESS = new Set([
  ...["recall", "brief", "rules", "suggestions", "get", "history", "list", "spaces", "stats", "settle", "check"],
  ...["sharing", "sync", "teams", "invitation", "shared_with"],
]);

const wait = (time) => new Promise((resolve) => setTimeout(resolve, time));

class Refusal extends Error {
  constructor(kind, message) {
    super(message);
    this.kind = kind;
  }
}

/** The store was closed before it could do what it was asked for, so somebody else has to. */
class Closed extends Error {}

/** One store, with its files and the program. */
class Store {
  #name;
  #parts;
  #disk;
  #program;
  /** What was asked is done one after the other. */
  #turn = Promise.resolve();
  /** The same for what needs a server, which others do not have to wait for. */
  #talk = Promise.resolve();
  #hangUp = new AbortController();
  /** Ends what it shares by itself, because somebody asked for something like that. */
  #giveWay;
  /** When messages were last let in. */
  #heard = 0;
  #timer;
  #sharing;
  #isClosed = false;
  #wasOpen = false;

  /** Without a name, everything is gone when it is closed. */
  constructor(name, parts) {
    this.#name = name;
    this.#parts = parts;
  }

  open() {
    return this.#next(() => this.#start());
  }

  /**
   * `text` is the request as JSON, and the rest is what matters here of what is in it. `begins` is called when
   * nobody but this can say any more whether it was done.
   */
  async call({ what, text, patience }, begins = () => {}) {
    const ask = (text) => this.#go((program) => program.call(text), { begins });
    if (SHARES.has(what)) {
      this.#giveWay?.abort();
      const reply = await this.#converse(() => ask(text), what === "sync" ? patience : PATIENCE);
      if (reply.ok) this.share();
      return reply;
    }
    if (what !== "settle") return ask(text);
    // In parts, so that others get their turn.
    const end = performance.now() + patience;
    for (;;) {
      const left = Math.max(0, end - performance.now());
      const reply = await ask(settle(Math.min(MOMENT, left)));
      if (reply.error || reply.ok.settled || left === 0) return reply;
    }
  }

  close() {
    this.#isClosed = true;
    clearTimeout(this.#timer);
    this.#hangUp.abort();
    return this.#next(() => this.#stop());
  }

  /** Has the program do something once it is its turn, or only `program`, if it is still the same. */
  #go(what, { begins = () => {}, program } = {}) {
    return this.#next(async () => {
      if (this.#isClosed) throw new Closed();
      if (program && program !== this.#program) throw new Refusal("ended", "something was wrong in Wax itself");
      if (!this.#program) await this.#start();
      // If there were too few files the last time, there may be more now.
      await this.#refill();
      begins();
      const reply = this.#try(what);
      await this.#refill();
      return reply;
    });
  }

  /** Does something that may need a server, and brings what that and the program have to say to each other. */
  #converse(begin, patience, { each = patience, signals = [] } = {}) {
    const done = this.#talk.then(async () => {
      let reply = await begin();
      const program = this.#program;
      const end = performance.now() + patience;
      while (reply.send) {
        const left = Math.min(each, end - performance.now());
        const heard = await deliver(reply.send, left, [this.#hangUp.signal, ...signals]);
        reply = await this.#go(() => program.hear(heard), { program });
      }
      return reply;
    });
    this.#talk = done.catch(() => {});
    return done;
  }

  /** Shares what is new by itself, now and every few seconds. In a `hurry`, it does not look whether it is time. */
  share(hurry = false) {
    clearTimeout(this.#sharing);
    if (this.#isClosed || !this.#program) return;
    const giveWay = new AbortController();
    this.#giveWay = giveWay;
    const signals = [giveWay.signal];
    this.#converse(() => this.#go((program) => program.share(hurry)), LONG, { each: EACH, signals })
      .catch(() => {})
      .finally(() => {
        if (this.#giveWay !== giveWay || this.#isClosed) return;
        this.#sharing = setTimeout(() => this.share(), SOON);
      });
  }

  #next(what) {
    const done = this.#turn.then(async () => {
      // Without a pause like this, no message comes in as long as there is something to do.
      if (performance.now() - this.#heard > MOMENT) {
        await wait(0);
        this.#heard = performance.now();
      }
      return what();
    });
    this.#turn = done.catch(() => {});
    return done;
  }

  /** What was done stays done if there can be no more files, and most of what is asked needs none. */
  async #refill() {
    await this.#disk?.refill().catch(() => {});
  }

  async #start() {
    if (this.#name === null && this.#wasOpen) {
      throw new Refusal("ended", "something was wrong in Wax itself, and what was only in memory is gone");
    }
    const [code, model] = await Promise.all([this.#parts.code(), this.#parts.model()]);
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
    this.#wasOpen = true;
    this.#later(0);
    this.#sharing = setTimeout(() => this.share(), SOON);
  }

  #stop() {
    clearTimeout(this.#timer);
    clearTimeout(this.#sharing);
    try {
      this.#program?.close();
    } finally {
      this.#program = undefined;
      this.#disk?.close();
      this.#disk = undefined;
    }
  }

  #try(what) {
    try {
      return what(this.#program);
    } catch (error) {
      // Such as no memory left. What was saved is safe, and the next request starts anew.
      this.#program = undefined;
      this.#stop();
      return { error: { kind: "internal", message: `something is wrong in Wax itself; please report it: ${error}` } };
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
          const reply = this.#try((program) => program.call(settle(MOMENT)));
          await this.#refill();
          // If a request is waiting, it goes first.
          this.#later(reply.ok?.settled === false ? 0 : OFTEN);
        }),
      time,
    );
  }
}

function settle(patience) {
  return JSON.stringify({ do: "settle", patience: Math.floor(patience) });
}

/** Brings what the program has to say to a server, and gives back what that replies, or why it does not. */
async function deliver({ method, url, headers, body }, time, signals) {
  const stop = new AbortController();
  const timer = setTimeout(() => stop.abort(), Math.max(0, time));
  const end = () => stop.abort();
  for (const signal of signals) {
    if (signal.aborted) end();
    signal.addEventListener("abort", end);
  }
  try {
    const reply = await fetch(url, {
      method,
      headers,
      body,
      signal: stop.signal,
      cache: "no-store",
      credentials: "omit",
      // What shows a server that this may be asked for is not for anybody else.
      redirect: "error",
      referrerPolicy: "no-referrer",
    });
    const about = ["etag", "wax-room"].map((name) => `${reply.headers.get(name) ?? ""}\n`).join("");
    return { status: reply.status, about, body: new Uint8Array(await reply.arrayBuffer()) };
  } catch (error) {
    const why = stop.signal.aborted ? "it does not answer" : `this browser cannot reach it: ${error.message}`;
    return { status: 0, body: new TextEncoder().encode(why) };
  } finally {
    clearTimeout(timer);
    for (const signal of signals) signal.removeEventListener("abort", end);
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
  const handles = await all(files);
  try {
    return new Disk(handles, more);
  } catch (error) {
    for (const handle of handles) handle.close();
    throw error;
  }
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
/** Lets go of the store. */
let left = () => {};
/** Settled once this page has let go of the lock, and does not want it any more. */
let released;
/** Whether somebody sees the page, and whether it is on a phone or a tablet. */
let isSeen;
let isPhone;

async function begin(given) {
  ({ isSeen, isPhone } = given);
  const parts = new Parts(given.files);
  if (given.name === null) {
    store = new Store(null, parts);
    await store.open();
    isHere = true;
    return;
  }
  if (!navigator.locks) throw new Refusal("unsupported", "this browser has no locks, or the page is not secure");
  lock = `wax:${given.name}`;
  line = new BroadcastChannel(lock);
  line.addEventListener("message", ({ data }) => hear(data));
  const take = () => host(given.name, parts);
  // Either the store is here once this is over, or another page has it.
  const isFree = await new Promise((resolve, reject) => {
    released = navigator.locks.request(lock, { ifAvailable: true }, async (free) => {
      if (!free) return resolve(false);
      const over = await take();
      resolve(true);
      await over.promise;
    });
    released.catch(reject);
  });
  released = released.then(() => queue(take));
  if (isFree) return;
  want();
  // To have it at hand. If it cannot be loaded now, it is tried again when it is needed.
  parts.code().catch(() => {});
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
async function host(name, parts) {
  store = new Store(name, parts);
  await store.open();
  if (leaving.signal.aborted) {
    await store.close();
    return {};
  }
  isHere = true;
  line.postMessage({ here: true });
  again();
  const promise = new Promise((resolve) => {
    left = resolve;
  });
  return { promise };
}

/**
 * A phone stops pages that nobody sees, and then nobody else could get at the store. So the page that is
 * seen asks for it, and gets it from one that is not.
 */
function want() {
  if (isPhone && isSeen && !isHere) line?.postMessage({ wants: true });
}

function seen(value) {
  isSeen = value;
  if (isSeen) want();
  else if (isHere) line?.postMessage({ unseen: true });
  // Others may have something new for whoever looks at the page now, and a phone may soon stop one that nobody sees.
  if (isHere) store.share(true);
}

async function handOver() {
  isHere = false;
  await store.close();
  left();
}

/** Asks for what is waiting once more, because whoever was asked is gone. */
function again() {
  for (const [id, one] of waiting) {
    if (!one.begun || HARMLESS.has(one.request.what)) {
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
    if (value instanceof Closed) return;
    waiting.delete(id);
    what(value);
  };
  store.call(one.request).then(answer(one.resolve), answer(one.reject));
}

/** What others have asked. They do so again when a page takes over, and it may have heard them already. */
const heard = new Set();

function hear({ here, wants, unseen, from, to, id, request, begun, reply }) {
  if (here) again();
  if (here || unseen) want();
  if (wants && isHere && !isSeen) handOver();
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
      // Whoever asked does so again when another page has the store, or this one has it once more.
      (error) => (error instanceof Closed ? heard.delete(id) : answer({ reply: refusal(error) })),
    );
  }
}

async function end() {
  leaving.abort();
  isHere = false;
  await store?.close();
  line?.close();
  left();
  await released;
}

/** What Wax is made of: the program and the model. */
class Parts {
  #urls;
  #code;

  constructor(urls) {
    this.#urls = urls;
  }

  /**
   * The compiled program. It is kept, because by the time that this page takes over, there may be no
   * network, or a newer version that does not fit the rest of the page.
   */
  code() {
    this.#code ??= this.#compile().catch((error) => {
      this.#code = undefined;
      throw error;
    });
    return this.#code;
  }

  async #compile() {
    const { wasm, relaxed } = this.#urls;
    const reply = await get(WebAssembly.validate(RELAXED) ? relaxed : wasm);
    return WebAssembly.compile(await reply.arrayBuffer());
  }

  /** The bytes of the model. It is large, so the browser keeps it for all pages of this origin. */
  async model() {
    const place = `https://wax.invalid/${MODEL}`;
    // There is no such thing in some private windows.
    const cache = await globalThis.caches?.open("wax").catch(() => undefined);
    const kept = await cache?.match(place).catch(() => undefined);
    if (kept) return kept.arrayBuffer();
    const model = await this.#load();
    const sum = new Uint8Array(await crypto.subtle.digest("SHA-256", model));
    if (Array.from(sum, (byte) => byte.toString(16).padStart(2, "0")).join("") !== MODEL) {
      throw new Refusal("io", `${this.#urls.model} is not what this version of Wax needs. Load the page again`);
    }
    cache?.put(place, new Response(model)).catch(() => {});
    return model;
  }

  async #load() {
    const reply = await get(this.#urls.model);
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
  }
}

async function get(url) {
  const reply = await fetch(url);
  if (!reply.ok) throw new Refusal("io", `${url} cannot be loaded: ${reply.status}`);
  return reply;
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

const tasks = { begin, end, ask, seen };

addEventListener("message", async ({ data: { id, task, value } }) => {
  let reply;
  try {
    reply = (await tasks[task](value)) ?? { ok: {} };
  } catch (error) {
    reply = refusal(error);
  }
  postMessage({ id, reply });
});
