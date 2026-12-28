import { Calls, WaxError } from "./dist/calls.js";
import { called } from "./name.js";

export { WaxError };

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

  /** Use `Wax.open`, which says if the store cannot be opened. */
  constructor(name, progress) {
    super((request) => this.#send(request));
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
  }

  static async open(name, { memory = false, files, progress } = {}) {
    if (typeof name !== "string" || name === "") throw new TypeError("a store needs a name");
    const base = files && new URL(files, location.href);
    const where = Object.entries(FILES).map(([key, url]) => [key, `${base ? new URL(NAMES[key], base) : url}`]);
    const wax = new Wax(name, progress);
    try {
      await wax.#task("begin", { name: memory ? null : name, files: Object.fromEntries(where) });
    } catch (error) {
      wax.#worker.terminate();
      throw error;
    }
    return wax;
  }

  static async remove(name) {
    await navigator.locks.request(`wax:${name}`, { ifAvailable: true }, async (lock) => {
      if (!lock) throw new WaxError("busy", "the store is open, here or in another tab");
      const top = await navigator.storage.getDirectory();
      const all = await top.getDirectoryHandle("wax", { create: true });
      await all.removeEntry(called(name), { recursive: true }).catch((error) => {
        if (error.name !== "NotFoundError") throw error;
      });
    });
  }

  async close() {
    if (this.#isClosed) return;
    this.#isClosed = true;
    // What was asked before is still done.
    while (this.#waiting.size > 0) await Promise.allSettled([...this.#waiting.values()].map((w) => w.promise));
    if (!this.#broken) await this.#task("end");
    this.#worker.terminate();
  }

  async #send(request) {
    if (this.#isClosed) throw new WaxError("invalid", "the store is closed");
    return this.#task("ask", request);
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
