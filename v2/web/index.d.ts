import { Calls } from "./dist/calls.js";
export * from "./dist/calls.js";

export interface Options {
  /** Keep nothing. Everything is gone when the store is closed. */
  memory?: boolean;
  /**
   * The address of a folder with `wax.wasm`, `wax-relaxed.wasm` and `model.waxm`, if they are not where
   * this package has them, in `dist`. The model may be packed with gzip.
   */
  files?: string | URL;
  /**
   * Called while the model is loaded, which is 34 MB the first time, and nothing later. `total` is null if
   * the server does not say how much it is.
   */
  progress?: (done: { loaded: number; total: number | null }) => void;
}

/**
 * A store of memories in this browser. Nothing leaves it unless it is shared through a server.
 *
 * ```js
 * const wax = await Wax.open("notes");
 * await wax.remember("The rent is due on the first.");
 * const { hits } = await wax.recall("when do I have to pay for the flat?");
 * ```
 */
export class Wax extends Calls {
  private constructor(name: string);
  readonly name: string;

  /**
   * Opens the store with this name, or makes one if there is none. It belongs to the origin of the page,
   * and every tab of it can have the same one open. A name is a text of at most 255 letters, or fewer
   * if it has others than those of English.
   */
  static open(name: string, options?: Options): Promise<Wax>;
  /** Deletes a store and all that is in it, for good. No tab may have it open. */
  static remove(name: string): Promise<void>;
  /** Waits for what was asked before, and closes the store. */
  close(): Promise<void>;
}
