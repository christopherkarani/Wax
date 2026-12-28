export * from "./calls.js";
import { Calls } from "./calls.js";

export interface Imported {
  conversations: number;
  messages: number;
  /** How many of the messages were not in the store yet. */
  new: number;
  tooLong: number;
  /** Files that are written in a way that Wax does not know. */
  unread: number;
}

/** What was brought in from stores of Wax 1. */
export interface Moved {
  stores: number;
  /** The stores that could not be read, and why. */
  failed: { store: string; why: string }[];
  memories: number;
  new: number;
  /** How many were brought in earlier, and are now forgotten here too. */
  withdrawn: number;
  forgotten: number;
  over: number;
  unreadable: number;
  tooLong: number;
  private: number;
}

/**
 * A store of memories, in a folder on this computer. Several programs may have the same one open.
 *
 * ```js
 * const wax = await Wax.open("memory.wax");
 * await wax.remember("The rent is due on the first.");
 * const { hits } = await wax.recall("when do I have to pay for the flat?");
 * ```
 */
export class Wax extends Calls {
  private constructor(folder: string);
  readonly folder: string;

  /** Opens the store in a folder, or makes one if there is none. */
  static open(folder: string): Promise<Wax>;
  /** Waits for what was asked before, and closes the store. */
  close(): Promise<void>;

  /** Saves the conversations that Claude Code keeps in a folder, usually `.claude/projects` at home. */
  importClaudeCode(folder: string): Promise<Imported>;
  /** The same for Codex, which usually keeps them in `.codex` at home. */
  importCodex(folder: string): Promise<Imported>;
  /** Saves what Wax 1 remembers: in these files, or else in the usual place. They are not changed. */
  importWax1(stores?: string[]): Promise<Moved>;
}
