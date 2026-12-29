import { Calls, Team, WaxError, json } from "./dist/calls.js";
import { called } from "./name.js";

export { Team, WaxError };

// Written out one by one, so that tools that pack a page find them.
const FILES = {
  wasm: new URL("./dist/wax.wasm", import.meta.url),
  relaxed: new URL("./dist/wax-relaxed.wasm", import.meta.url),
  model: new URL("./dist/model.waxm", import.meta.url),
};
const NAMES = { wasm: "wax.wasm", relaxed: "wax-relaxed.wasm", model: "model.waxm" };

export class Wax extends Calls {
  #worker;
  #waiting = new Map();
  #last = 0;
  #isClosed = false;
  /** Why the worker is of no use any more, if so. */
  #broken;
  #sees = () => this.#task("seen", isSeen()).catch(() => {});

  /** Use `Wax.open`, which says if the store cannot be opened. */
  constructor(name, progress) {
    super((request) => this.#send(request), () => {
      throw new WaxError("invalid", "in a browser, the address of a Wax server is needed, such as https://wax.example.com");
    });
    this.name = name;
    this.#worker = new Worker(new URL("./worker.js", import.meta.url), { type: "module", name: "wax" });
    this.#worker.addEventListener("message", ({ data: { id, reply, progress: loaded } }) => {
      if (loaded) return progress?.(loaded);
      const { resolve, reject } = this.#waiting.get(id);
      this.#waiting.delete(id);
      if (reply.error) reject(new WaxError(reply.error.kind, reply.error.message));
      else resolve(reply.ok);
      return undefined;
    });
    this.#worker.addEventListener("error", (event) => {
      this.#broken = new WaxError("ended", event.message || "worker.js cannot be loaded");
      for (const { reject } of this.#waiting.values()) reject(this.#broken);
      this.#waiting.clear();
    });
    globalThis.document?.addEventListener("visibilitychange", this.#sees);
  }

  static async open(name, { memory = false, files, progress } = {}) {
    called(name);
    const base = files && new URL(files, location.href);
    const where = Object.entries(FILES).map(([key, url]) => [key, `${base ? new URL(NAMES[key], base) : url}`]);
    const wax = new Wax(name, progress);
    try {
      await wax.#task("begin", {
        name: memory ? null : name,
        files: Object.fromEntries(where),
        isSeen: isSeen(),
        isPhone: globalThis.matchMedia?.("(pointer: coarse)").matches ?? false,
      });
    } catch (error) {
      wax.#leave();
      throw error;
    }
    return wax;
  }

  static async remove(name) {
    const folder = called(name);
    if (!navigator.locks) throw new WaxError("unsupported", "this browser has no locks, or the page is not secure");
    // A page that was just closed may still have it for a moment.
    const enough = new AbortController();
    const busy = new WaxError("busy", "the store is open, here or in another tab");
    const timer = setTimeout(() => enough.abort(busy), 1000);
    await navigator.locks.request(`wax:${name}`, { signal: enough.signal }, async () => {
      clearTimeout(timer);
      const top = await navigator.storage.getDirectory();
      const all = await top.getDirectoryHandle("wax", { create: true });
      for (let tries = 0; ; tries++) {
        try {
          return await all.removeEntry(folder, { recursive: true });
        } catch (error) {
          if (error.name === "NotFoundError") return undefined;
          if (tries === 20) throw error;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }
      }
    });
  }

  async close() {
    if (this.#isClosed) return;
    this.#isClosed = true;
    // What was asked before is still done.
    while (this.#waiting.size > 0) await Promise.allSettled([...this.#waiting.values()].map((w) => w.promise));
    if (!this.#broken) await this.#task("end");
    this.#leave();
  }

  #leave() {
    globalThis.document?.removeEventListener("visibilitychange", this.#sees);
    this.#worker.terminate();
  }

  async #send(request) {
    if (this.#isClosed) throw new WaxError("invalid", "the store is closed");
    const { do: what, patience } = request;
    return this.#task("ask", { what, text: json(request), patience });
  }

  #task(task, value) {
    if (this.#broken) return Promise.reject(this.#broken);
    const id = ++this.#last;
    const waiting = {};
    waiting.promise = new Promise((resolve, reject) => Object.assign(waiting, { resolve, reject }));
    this.#waiting.set(id, waiting);
    this.#worker.postMessage({ id, task, value });
    return waiting.promise;
  }
}

function isSeen() {
  return globalThis.document?.visibilityState !== "hidden";
}
