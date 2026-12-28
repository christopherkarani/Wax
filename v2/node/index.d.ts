export * from "./calls.js";
import { Calls } from "./calls.js";

/** A device with a copy of the store. */
export interface Device {
  id: string;
  name: string;
  here: boolean;
  /** When it last had news to tell. */
  at: Date;
  /** How many memories are here that it does not have yet. */
  behind: number;
  /** How often it was asked to forget something that it may still have. */
  toForget: number;
}

/** How a store is shared with other devices. */
export interface Sharing {
  folder: string;
  /**
   * What another device needs to join. Whoever has it and the folder can read the memories. Null if Claude
   * Code or Codex runs this program: an agent must neither see it nor change what is shared.
   */
  code: string | null;
  /** What this device is called. */
  name: string;
  /** As far as is known here, this one first. */
  devices: Device[];
  /** What went wrong the last time, if something did. */
  trouble: string | null;
}

/** What came of sharing what is new since this was last asked, whether by itself or not. */
export interface Synced {
  /** Memories that came from other devices. */
  new: number;
  sent: number;
  /** Memories that another device was told to forget, and that are erased here now too. */
  erased: number;
  /** Files that have to wait for others, which may still be on their way. */
  waiting: number;
  /** Files that cannot be read yet. */
  unreadable: number;
  /** Files that nobody could read for a long time. They must be damaged, and the user can delete them. */
  damaged: string[];
  /** Nothing that is forgotten here is in the folder any more. */
  clean: boolean;
  devices: Device[];
}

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

  /**
   * Shares the store through a folder that is empty or not there yet, and that a service such as Dropbox
   * or Syncthing brings to other devices. Everything in it is encrypted. Every other device needs the
   * folder and the code to `join`. From then on, what is new is shared by itself while the store is open.
   */
  share(folder: string, name: string): Promise<Sharing>;
  /** Makes this store and one that another device shares the same. Both keep all they have. */
  join(folder: string, code: string, name: string): Promise<Sharing>;
  /** How the store is shared, or null if it is not. */
  sharing(): Promise<Sharing | null>;
  /** Shares what is new now. Null if that takes more milliseconds. Then the next time goes on from there. */
  sync(patience?: number): Promise<Synced | null>;
  /** Takes a device off the list, such as one that is lost. It keeps its memories and the code. */
  removeDevice(id: string): Promise<void>;
  /** The memories stay here, in the folder and on the other devices. */
  stopSharing(): Promise<void>;
}
