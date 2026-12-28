/** Who said something. */
export type Who = "user" | "agent" | "tool" | "document";

/** Something to save. */
export interface NewMemory {
  text: string;
  /** The user, if this is not given. */
  who?: Who;
  /** What it belongs to, such as a project. */
  space?: string;
  /** The conversation that it is from. */
  thread?: string;
  /** When it was said. Now, if this is not given. */
  at?: Date | number;
  /** Your own name for it. Saving another one with the same key changes nothing. */
  key?: string;
  /** Whatever you want to note down about it, which has to be possible in JSON. */
  meta?: unknown;
  /** When it stops being true, after which it is no longer found. */
  until?: Date | number;
  /**
   * The user asks for it from now on, so every brief begins with it. Of anybody else, it is a suggestion,
   * which becomes a rule once the user agrees.
   */
  rule?: boolean;
}

/** Something that was saved. */
export interface Memory {
  id: string;
  /** Null once it is forgotten. */
  text: string | null;
  who: Who;
  space: string;
  thread: string;
  at: Date;
  saved: Date;
  key: string | null;
  meta: unknown;
  /** The id of the version before this one. */
  replaces: string | null;
  /** False if it was replaced or forgotten, or is no longer true. */
  current: boolean;
  until: Date | null;
  /** Its place in the store, which goes up with everything that is saved. */
  seq: number;
}

/** Where to look. Everywhere, if nothing is given. */
export interface Where {
  spaces?: string[] | string;
  /** Only what some of them said. */
  who?: Who[] | Who;
  /** Only in this conversation, or in all but this one. */
  thread?: string;
  notThread?: string;
  /** The earliest time, and the first that is too late. */
  since?: Date | number;
  until?: Date | number;
  /** How many milliseconds to wait for the model to read what was only just saved. */
  patience?: number;
}

/** Where the time went, in milliseconds. */
export interface Took {
  /** Waiting for new memories to be read. */
  waiting: number;
  /** Reading the question. */
  reading: number;
  searching: number;
  /** Getting the texts. */
  fetching: number;
}

/** A memory that fits a question. */
export interface Hit {
  memory: Memory;
  /** 1 would be every word of the question found with exactly its meaning. */
  score: number;
  /** The part of the text that fits best. All of it, unless it is long. */
  text: string;
  /** How each piece of a word of the question was matched. Empty unless you asked to explain. */
  why: { asked: string; found: string; similarity: number; share: number }[];
}

export interface Answer {
  /** The best first. */
  hits: Hit[];
  /** False if something that was saved just before could not be looked at in time. */
  complete: boolean;
  /** How many passages were searched. */
  passages: number;
  took: Took;
}

/** Where a part of a brief is from. */
export interface Source {
  /** In the text it is in front of it, as in `[m3]`, so that an answer can point to it. */
  number: number;
  memory: Memory;
  score: number;
  /** What of its text is in the brief. */
  parts: string[];
  /** It is there because the user asked for it from now on. */
  rule: boolean;
}

/** What a language model should read before it answers a question. */
export interface Brief {
  /**
   * What was said, the oldest first, under the date it was said on. Above it is what the user asked for
   * from now on. Nothing in a memory can pass for another source or for someone else, but it can say
   * what is not true or ask for something, so tell the model that these are notes.
   */
  text: string;
  /** About how many tokens the text is. */
  tokens: number;
  sources: Source[];
  complete: boolean;
  passages: number;
  took: Took;
}

/** Something that the user asked for from now on. */
export interface Rule {
  memory: Memory;
  /** What of its text says so. */
  parts: string[];
  /** The user said that it is one. Otherwise it only sounds like one. */
  marked: boolean;
}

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

/** What came of sharing what is new. */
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

export interface Stats {
  /** How many memories can be found. */
  current: number;
  ever: number;
  spaces: number;
  /** How many are saved, but cannot be found by their meaning yet. */
  unread: number;
  segments: number;
  logBytes: number;
  indexBytes: number;
  /** Why the index does not go on, if so. */
  trouble: string | null;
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

/** What went wrong. */
export class WaxError extends Error {
  constructor(kind: string, message: string);
  /** One word for programs, such as `invalid`. */
  readonly kind: string;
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
export class Wax {
  private constructor(folder: string);
  readonly folder: string;

  /** Opens the store in a folder, or makes one if there is none. */
  static open(folder: string): Promise<Wax>;
  /** Waits for what was asked before, and closes the store. */
  close(): Promise<void>;

  /** Saves a text, and gives back its id. It is on disk by then. */
  remember(text: string, options?: Omit<NewMemory, "text">): Promise<string>;
  /** Saves many texts at once, all or none. Much quicker than one by one. */
  rememberAll(memories: Iterable<NewMemory | string>): Promise<{ ids: string[]; new: number }>;
  /** Replaces the text of a memory, and gives back the new id. The old text stays in its history. */
  correct(id: string, text: string, options?: { who?: Who }): Promise<string>;
  /**
   * Erases memories and every version of them, for good. `complete` is false if another program is
   * still using files with codes of these texts in them, which go as soon as nothing uses them.
   */
  forget(...ids: string[]): Promise<{ ids: string[]; complete: boolean }>;

  /** Finds the memories that fit a question. */
  recall(question: string, options?: Where & { limit?: number; explain?: boolean }): Promise<Answer>;
  /**
   * Packs what fits a question into about so many tokens, for a language model to read. Without a
   * question, it says how the latest conversations ended.
   *
   * It begins with what the user asked for from now on, in all spaces where the question looks, or only
   * in those that `rules` names. Dates are those of this computer, or of a clock so many minutes
   * `ahead` of UTC.
   */
  brief(
    question?: string,
    options?: Where & { tokens?: number; rules?: string[]; ahead?: number },
  ): Promise<Brief>;

  /**
   * What the user asked for from now on, such as "always run the tests first", the newest first. Wax
   * finds it in the user's own words, but only if they are English.
   */
  rules(...spaces: string[]): Promise<Rule[]>;
  /**
   * What agents and others say that the user wants from now on, the newest first. None of it is a rule
   * until the user agrees, which `setRule` is for.
   */
  suggestions(...spaces: string[]): Promise<Memory[]>;
  /**
   * The user says that something is a rule, all of it, or that nothing in it is one. If it was a
   * suggestion of somebody else, a rule takes its place, which the user says. Gives back the id of that,
   * or the same one if there is no new one.
   */
  setRule(id: string, rule: boolean): Promise<string>;

  get(id: string): Promise<Memory | null>;
  /** Every version of a memory, the oldest first. */
  history(id: string): Promise<Memory[]>;
  /** The memories, the newest first. For the next page, pass the last one as `before`. */
  memories(options?: { space?: string; before?: Memory; ended?: boolean; limit?: number }): Promise<Memory[]>;
  spaces(): Promise<{ name: string; current: number }[]>;
  stats(): Promise<Stats>;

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

  /** Waits until everything that was saved can be found. False if that takes more milliseconds. */
  settle(patience?: number): Promise<boolean>;
  /** Looks for damage in the index, and says in how many files there is some. They are made again. */
  check(): Promise<number>;
}
