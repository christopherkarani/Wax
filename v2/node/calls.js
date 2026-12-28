const encoder = new TextEncoder();
// Without this, one that a text begins with would be lost.
const decoder = new TextDecoder("utf-8", { ignoreBOM: true });

export class WaxError extends Error {
  constructor(kind, message) {
    super(message);
    this.name = "WaxError";
    this.kind = kind;
  }
}

/** A request as JSON. */
export function json(request) {
  try {
    return JSON.stringify(request);
  } catch (error) {
    throw new WaxError("invalid", `this has something that cannot be saved: ${error.message}`);
  }
}

/** What can be asked of a store, wherever it is. */
export class Calls {
  #send;
  #folder;

  /**
   * `send` takes a request and gives back a promise of the reply. `folder` makes a path that means the same to
   * whoever gets the request, or throws if there are no folders.
   */
  constructor(send, folder) {
    this.#send = send;
    this.#folder = folder;
  }

  async #call(what, more = {}) {
    return this.#send({ do: what, ...more });
  }

  async remember(text, options = {}) {
    const { ids } = await this.rememberAll([{ ...options, text }]);
    return ids[0];
  }

  async rememberAll(memories) {
    const all = Array.from(memories, (m) => {
      const { text, who, space, thread, at, key, meta, until, rule } = typeof m === "string" ? { text: m } : m;
      return { text, who, space, thread, at: ms(at), key, meta, until: ms(until), rule };
    });
    return this.#call("remember", { memories: all });
  }

  async correct(id, text, { who } = {}) {
    return (await this.#call("correct", { id, text, who })).id;
  }

  async forget(...ids) {
    return this.#call("forget", { ids: ids.flat() });
  }

  async recall(question, { limit, explain, ...where } = {}) {
    const reply = await this.#call("recall", { question, limit, explain, ...looking(where) });
    const bytes = encoder.encode(question);
    const hits = reply.hits.map(({ entry, score, passage, why = [] }) => {
      const text = encoder.encode(entry.text ?? "");
      return {
        memory: memory(entry),
        score,
        text: part(text, passage),
        why: why.map((w) => ({ ...w, asked: part(bytes, w.asked), found: part(text, w.found) })),
      };
    });
    return { ...reply, hits };
  }

  async brief(question = "", { tokens = 2000, rules, ahead, ...where } = {}) {
    const reply = await this.#call("brief", { question, tokens, rules, ahead, ...looking(where) });
    return { ...reply, sources: reply.sources.map(source) };
  }

  async rules(...spaces) {
    const { rules } = await this.#call("rules", { spaces: spaces.flat() });
    return rules.map(source);
  }

  async suggestions(...spaces) {
    const { memories } = await this.#call("suggestions", { spaces: spaces.flat() });
    return memories.map(memory);
  }

  async setRule(id, rule) {
    return (await this.#call("set_rule", { id, rule })).id;
  }

  async get(id) {
    const reply = await this.#call("get", { id });
    return reply.memory && memory(reply.memory);
  }

  async history(id) {
    return (await this.#call("history", { id })).memories.map(memory);
  }

  async memories({ space, before, ended, limit } = {}) {
    const reply = await this.#call("list", { space, before: before?.seq, ended, limit });
    return reply.memories.map(memory);
  }

  async spaces() {
    return (await this.#call("spaces")).spaces;
  }

  async stats() {
    return camel(await this.#call("stats"));
  }

  async settle(patience = 60_000) {
    return (await this.#call("settle", { patience: Math.max(0, Math.round(patience)) })).settled;
  }

  async check() {
    return (await this.#call("check")).damaged;
  }

  async share(where, name) {
    return sharing(await this.#call("share", { ...this.#through(where), name }));
  }

  async join(where, code, name) {
    return sharing(await this.#call("join_sharing", { ...this.#through(where), code, name }));
  }

  async sharing() {
    const reply = await this.#call("sharing");
    return reply.sharing && sharing(reply.sharing);
  }

  async sync(patience = 60_000) {
    const { done, ...rest } = await this.#call("sync", { patience: Math.max(0, Math.round(patience)) });
    return done ? { ...rest, devices: rest.devices.map(device) } : null;
  }

  async removeDevice(id) {
    await this.#call("remove_device", { id });
  }

  async stopSharing() {
    return (await this.#call("stop_sharing")).told;
  }

  #through(where) {
    return /^https?:\/\//i.test(where) ? { server: `${where}` } : { folder: this.#folder(where) };
  }
}

function sharing({ folder = null, server = null, code, name, devices = [], trouble = null }) {
  return { folder, server, code, name, devices: devices.map(device), trouble };
}

function device({ at, ...rest }) {
  return { ...camel(rest), at: new Date(at) };
}

/** A time as Wax wants it. */
function ms(at) {
  if (at === undefined || at === null) return undefined;
  const time = Math.floor(Number(at));
  if (!Number.isSafeInteger(time)) throw new TypeError("this is not a time");
  return time;
}

function looking({ spaces, who, thread, notThread, since, until, patience }) {
  // One name by itself is an easy mistake.
  const list = (names) => (typeof names === "string" ? [names] : names);
  return {
    spaces: list(spaces),
    who: list(who),
    thread,
    not_thread: notThread,
    since: ms(since),
    until: ms(until),
    patience,
  };
}

/** Places in a text are counted in bytes. */
function part(bytes, [start, end]) {
  return decoder.decode(bytes.subarray(start, end));
}

function memory({ at, saved, until, ...rest }) {
  return { ...rest, at: new Date(at), saved: new Date(saved), until: until === null ? null : new Date(until) };
}

function source({ entry, parts, ...rest }) {
  const text = encoder.encode(entry.text ?? "");
  return { ...rest, memory: memory(entry), parts: parts.map((p) => part(text, p)) };
}

export function camel(object) {
  const name = (key) => key.replace(/_(.)/g, (_, letter) => letter.toUpperCase());
  return Object.fromEntries(Object.entries(object).map(([key, value]) => [name(key), value]));
}
