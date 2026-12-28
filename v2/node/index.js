import { spawn } from "node:child_process";
import { resolve as absolute } from "node:path";
import { Calls, WaxError, camel } from "./calls.js";
import { command } from "./command.js";

export { WaxError };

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

export class Wax extends Calls {
  #command;
  #isClosed = false;

  /** Use `Wax.open`, which says if the store cannot be opened. */
  constructor(folder) {
    super((request) => this.#send(request));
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

  async #send(request) {
    if (this.#isClosed) throw new WaxError("invalid", "the store is closed");
    return this.#command.call(request);
  }

  #call(what, more = {}) {
    return this.#send({ do: what, ...more });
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
}

function sharing({ folder, code, name, devices = [], trouble = null }) {
  return { folder, code, name, devices: devices.map(device), trouble };
}

function device({ at, ...rest }) {
  return { ...camel(rest), at: new Date(at) };
}
