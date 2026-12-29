/**
 * Who said something. A member is somebody else in a team of the user, and nothing can be saved as said by one.
 * A note is what a language model wrote about a conversation, which only `saveNote` saves.
 */
export type Who = "user" | "agent" | "tool" | "document" | "member" | "note";

/** What to ask a language model, so that Wax can remember in few words what took many. */
export interface WantedNote {
  /** Goes with the answer. */
  ticket: string;
  /** The whole request. It needs no other instructions, and the model needs no tools for it. */
  prompt: string;
  /** Where it was said, and how many messages it is about. */
  space: string;
  messages: number;
}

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
  /** The team that it belongs to, or null if it is the user's own. */
  team: string | null;
  /** Which member of the team saved it. */
  by: string | null;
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
  /** Leave out what the user's teams have, which is found as well otherwise. */
  onlyOwn?: boolean;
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
  /**
   * It was said at a time that the question names, such as "last week", or soon after. So it may come before what has a
   * higher score.
   */
  timely: boolean;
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

/** What went wrong. */
export class WaxError extends Error {
  constructor(kind: string, message: string);
  /** One word for programs, such as `invalid`. */
  readonly kind: string;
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
  /**
   * What it says of itself cannot be read now. Then its name is made up, and it may still have all that it was
   * asked to forget.
   */
  unreadable: boolean;
}

/** How a store is shared with other devices. */
export interface Sharing {
  /** The folder that the devices share, or null if they use a server. */
  folder: string | null;
  /** The address of the Wax server that they use, or null. */
  server: string | null;
  /**
   * What another device needs to join. Whoever has it can read the memories. Null if Claude Code or Codex runs
   * this program: an agent must neither see it nor change what is shared.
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
  /** How often others were told to forget something. */
  told: number;
  /** Files that have to wait for others, which may still be on their way. */
  waiting: number;
  /** Files that cannot be read yet. */
  unreadable: number;
  /** Files that nobody could read for a long time. They must be damaged, and the user can delete them. */
  damaged: string[];
  /** Nothing that is forgotten here is in the folder or on the server any more. */
  clean: boolean;
  devices: Device[];
}

/** What can be done with a store of the user as well as with that of a team. */
declare class Memories {
  protected constructor();

  /** Saves a text, and gives back its id. It is on disk by then. */
  remember(text: string, options?: Omit<NewMemory, "text">): Promise<string>;
  /** Saves many texts at once, all or none. Much quicker than one by one. */
  rememberAll(memories: Iterable<NewMemory | string>): Promise<{ ids: string[]; new: number }>;

  /** Finds the memories that fit a question. */
  recall(question: string, options?: Where & { limit?: number; explain?: boolean }): Promise<Answer>;
  /**
   * Packs what fits a question into about so many tokens, for a language model to read. Without a
   * question, it says how the latest conversations ended.
   *
   * It begins with what the user asked for from now on, in all spaces where the question looks, or only
   * in those that `rules` names. Dates are those of this computer, or of a clock so many minutes
   * `ahead` of UTC.
   *
   * A `wide` brief tells a little of everything instead of only what fits best, such as for how a
   * project went or in what order things were done. Without it, the words of the question decide.
   */
  brief(
    question?: string,
    options?: Where & { tokens?: number; rules?: string[]; ahead?: number; wide?: boolean },
  ): Promise<Brief>;

  /** The memories, the newest first. For the next page, pass the last one as `before`. */
  memories(options?: { space?: string; before?: Memory; ended?: boolean; limit?: number }): Promise<Memory[]>;
  spaces(): Promise<{ name: string; current: number }[]>;
  stats(): Promise<Stats>;

  /** Waits until everything that was saved can be found. False if that takes more milliseconds. */
  settle(patience?: number): Promise<boolean>;

  /** How the store is shared, or null if it is not. */
  sharing(): Promise<Sharing | null>;
  /** Shares what is new now. Null if that takes more milliseconds. Then the next time goes on from there. */
  sync(patience?: number): Promise<Synced | null>;
  /**
   * Takes a device off the list, such as one that is lost. It keeps its memories and the code, so this keeps nobody
   * out of a team. `Team.renew` does.
   */
  removeDevice(id: string): Promise<void>;
}

/** What can be asked of a store, wherever it is. */
export class Calls extends Memories {
  protected constructor();

  /** Replaces the text of a memory, and gives back the new id. The old text stays in its history. */
  correct(id: string, text: string, options?: { who?: Who }): Promise<string>;
  /**
   * Erases memories and every version of them, for good. `complete` is false if another program is
   * still using files with codes of these texts in them, which go as soon as nothing uses them. `notes`
   * is how many notes were erased too, because they were made from these memories.
   */
  forget(...ids: string[]): Promise<{ ids: string[]; complete: boolean; notes: number }>;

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

  /**
   * What to ask a language model next, if anything needs a note: something long that was said in one
   * conversation, of which nobody has said anything for half an hour, or that is already much longer. A
   * question about months of work finds far more with such notes than without.
   *
   * What the user said goes to that model, so do this only if the user wants it. The same is not asked again
   * for ten minutes, and not for a week if nothing came of it twice.
   */
  nextNote(): Promise<WantedNote | null>;
  /** How many are wanted now. */
  notesWanted(): Promise<number>;
  /**
   * Saves what the model answered, and gives back the id of the note. Null if there was nothing to note, or if
   * something that it was about was forgotten or corrected in the meantime. A note is erased as soon as anything
   * goes that the model was shown for it.
   *
   * Without an answer, the same can be asked again at once. This is for when the model was not there.
   */
  saveNote(wanted: WantedNote, answer?: string | null): Promise<string | null>;

  get(id: string): Promise<Memory | null>;
  /** Every version of a memory, the oldest first. */
  history(id: string): Promise<Memory[]>;
  /** Looks for damage in the index, and says in how many files there is some. They are made again. */
  check(): Promise<number>;

  /**
   * Shares the store with other devices, through a Wax server if `where` is an address such as
   * `https://wax.example.com`. If the server wants a key, it goes in front: `https://key@wax.example.com`. What
   * goes there is encrypted.
   *
   * Outside of browsers, `where` may also be a folder that is empty or not there yet, and that a service such as
   * Dropbox or Syncthing brings to other devices.
   *
   * Every other device needs the same address or folder, and the code, to `join`. From then on, what is new is
   * shared by itself while the store is open.
   */
  share(where: string, name: string): Promise<Sharing>;
  /** Makes this store and one that another device shares the same. Both keep all they have. */
  join(where: string, code: string, name: string): Promise<Sharing>;
  /**
   * The memories stay here, in the folder and on the other devices. A server deletes what it has if there is no
   * other device. False if it is out of reach now, and hears of this later while the store is open.
   */
  stopSharing(): Promise<boolean>;
  /** The teams that the user is in. */
  teams(): Promise<Team[]>;
  /**
   * Begins a team, whose members share memories. `me` is what the others call the user, and `where` is a Wax server
   * or a folder of the team's own, as for `share`.
   *
   * Nothing of the user's is in it until `shareWith` puts it there. Whoever is to join needs the `invitation` of the
   * team.
   */
  beginTeam(name: string, me: string, where: string): Promise<Team>;
  /**
   * Only a team that shares through a folder needs one here: where that folder is on this computer.
   *
   * If the user is in this team already and the invitation takes it to another place, this fails with an error of the
   * kind "moves", unless the user wants that `anyway`: somebody who was kept out of the team can make such an
   * invitation too.
   */
  joinTeam(invitation: string, me: string, folder?: string | null, options?: { anyway?: boolean }): Promise<Team>;
  /**
   * Erases what the team has on this device. The others keep it. If something that the user did in it has not reached
   * them, this fails with an error of the kind "unsent", and the user stays in it, unless it is to be left `anyway`.
   * False if its server is out of reach now, and still has this device on its list.
   */
  leaveTeam(team: Team, options?: { anyway?: boolean }): Promise<boolean>;
  /**
   * Gives a team a copy of some of the user's own memories. They have the name of their space there too, or another
   * one if you give it. Once the user forgets one of them, it goes away for the whole team.
   */
  shareWith(
    team: Team,
    ids: string | string[],
    options?: { space?: string },
  ): Promise<{ ids: string[]; new: number }>;
  /** The copies that teams have of one of the user's own memories. */
  sharedWith(id: string): Promise<Memory[]>;
}

/**
 * Some people who share memories. This finds and changes only what the team has, while the store finds that along with
 * what is the user's own.
 *
 * What the members save is `who` "member" to each other, and `by` says which one. To correct or forget one of these
 * memories, use the store. That is then so for everybody in the team. What is saved here as a rule is only a
 * suggestion to the others. An id is good on this device only, for as long as the user is in the team.
 */
export class Team extends Memories {
  private constructor();
  readonly number: number;
  readonly name: string;
  /** What the others call the user. */
  readonly me: string;

  /**
   * What someone needs to join. Whoever has it can read all that is in the team. Refused if Claude Code or Codex runs
   * this program: only the user can decide who joins.
   */
  invitation(): Promise<string>;
  /**
   * Has the team go on without some of its members: in another folder, or on a server, which can be the same one.
   * Everybody who is to stay needs the new invitation that this gives back. The others keep what they have, but get
   * nothing new.
   */
  renew(where: string): Promise<string>;
}
