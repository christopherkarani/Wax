import { spawn } from "node:child_process";
import { resolve as absolute } from "node:path";
import { command } from "./command.js";

export class WaxError extends Error {
  constructor(kind, message) {
    super(message);
    this.name = "WaxError";
    this.kind = kind;
  }
}

/** The wax command at work on one store. It gets a request on each line, and answers each with a line. */
class Command {
  #store;
  #child;
  #waiting = new Map();
  #last = 0;
  #isClosing = false;

  constructor(store) {
    this.#store = store;
  }

  call(request) {
    // It may have been stopped from outside, and nothing is lost by starting it again.
    this.#child ??= this.#start();
    const child = this.#child;
    const id = ++this.#last;
    const line = `${JSON.stringify({ ...request, call: id })}\n`;
    return new Promise((resolve, reject) => {
      this.#waiting.set(id, { resolve, reject, child });
      this.#hold(child, true);
      child.stdin.write(line);
    });
  }

  close() {
    const child = this.#child;
    if (!child) return Promise.resolve();
    this.#isClosing = true;
    this.#hold(child, true);
    return new Promise((resolve) => {
      child.once("close", resolve);
      // It answers what was asked before, and ends.
      child.stdin.end();
    });
  }

  #start() {
    const child = spawn(command(), [`--store=${this.#store}`, "call"], { windowsHide: true });
    let complaint = "";
    let trouble;
    child.stderr.setEncoding("utf8").on("data", (text) => {
      complaint = (complaint + text).slice(-4000);
    });
    const answer = (line) => {
      const { call: id, ok, error } = JSON.parse(line);
      if (id === undefined) {
        // The store cannot be opened.
        trouble = error;
        return;
      }
      const waiting = this.#waiting.get(id);
      this.#waiting.delete(id);
      if (this.#waiting.size === 0 && !this.#isClosing) this.#hold(child, false);
      if (error) waiting?.reject(new WaxError(error.kind, error.message));
      else waiting?.resolve(ok);
    };
    // Not with `node:readline`, for which a line also ends at other characters that a text may have.
    let begun = [];
    child.stdout.setEncoding("utf8").on("data", (text) => {
      const [end, ...lines] = text.split("\n");
      begun.push(end);
      for (const line of lines) {
        answer(begun.join(""));
        begun = [line];
      }
    });
    const ended = (why) => {
      if (this.#child === child) this.#child = undefined;
      for (const [id, waiting] of this.#waiting) {
        if (waiting.child !== child) continue;
        this.#waiting.delete(id);
        const { kind, message } = trouble ?? { kind: "ended", message: complaint.trim() || why };
        waiting.reject(new WaxError(kind, message));
      }
    };
    // Writing to one that has ended fails here as well, and `close` comes after it.
    child.stdin.on("error", () => {});
    child.on("error", (error) => ended(error.message));
    child.on("close", (code, signal) => ended(`the wax command ended with ${signal ?? code}`));
    return child;
  }

  /** While nothing is asked, the program may end although the store is open. */
  #hold(child, isHeld) {
    for (const part of [child, child.stdin, child.stdout, child.stderr]) {
      if (isHeld) part.ref?.();
      else part.unref?.();
    }
  }
}

export class Wax {
  #command;
  #isClosed = false;

  /** Use `Wax.open`, which says if the store cannot be opened. */
  constructor(folder) {
    // The program may go to another folder before the command is started again.
    this.folder = absolute(folder);
    this.#command = new Command(this.folder);
  }

  static async open(folder) {
    const wax = new Wax(folder);
    await wax.spaces();
    return wax;
  }

  async close() {
    this.#isClosed = true;
    await this.#command.close();
  }

  async #call(what, more = {}) {
    if (this.#isClosed) throw new WaxError("invalid", "the store is closed");
    return this.#command.call({ do: what, ...more });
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
    const bytes = Buffer.from(question);
    const hits = reply.hits.map(({ entry, score, passage, why = [] }) => {
      const text = Buffer.from(entry.text ?? "");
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

  async importClaudeCode(folder) {
    return camel(await this.#call("import_claude_code", { folder }));
  }

  async importCodex(folder) {
    return camel(await this.#call("import_codex", { folder }));
  }

  async importWax1(stores) {
    return camel(await this.#call("import_wax_1", { stores }));
  }

  async share(folder, name) {
    return sharing(await this.#call("share", { folder: absolute(folder), name }));
  }

  async join(folder, code, name) {
    return sharing(await this.#call("join_sharing", { folder: absolute(folder), code, name }));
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
    await this.#call("stop_sharing");
  }

  async settle(patience = 60_000) {
    return (await this.#call("settle", { patience: Math.max(0, Math.round(patience)) })).settled;
  }

  async check() {
    return (await this.#call("check")).damaged;
  }
}

function sharing({ folder, code, name, devices = [], trouble = null }) {
  return { folder, code, name, devices: devices.map(device), trouble };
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
  return bytes.subarray(start, end).toString();
}

function memory({ at, saved, until, ...rest }) {
  return { ...rest, at: new Date(at), saved: new Date(saved), until: until === null ? null : new Date(until) };
}

function source({ entry, parts, ...rest }) {
  const text = Buffer.from(entry.text ?? "");
  return { ...rest, memory: memory(entry), parts: parts.map((p) => part(text, p)) };
}

function camel(object) {
  const name = (key) => key.replace(/_(.)/g, (_, letter) => letter.toUpperCase());
  return Object.fromEntries(Object.entries(object).map(([key, value]) => [name(key), value]));
}
