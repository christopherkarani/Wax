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

const CALL = Symbol("call");

/** What can be done with a store of the user as well as with that of a team. */
class Memories {
  async remember(text, options = {}) {
    const { ids } = await this.rememberAll([{ ...options, text }]);
    return ids[0];
  }

  async rememberAll(memories) {
    const all = Array.from(memories, (m) => {
      const { text, who, space, thread, at, key, meta, until, rule } = typeof m === "string" ? { text: m } : m;
      return { text, who, space, thread, at: ms(at), key, meta, until: ms(until), rule };
    });
    return this[CALL]("remember", { memories: all });
  }

  async recall(question, { limit, explain, ...where } = {}) {
    const reply = await this[CALL]("recall", { question, limit, explain, ...looking(where) });
    const bytes = encoder.encode(question);
    const hits = reply.hits.map(({ entry, score, timely, passage, why = [] }) => {
      const text = encoder.encode(entry.text ?? "");
      return {
        memory: memory(entry),
        score,
        timely,
        text: part(text, passage),
        why: why.map((w) => ({ ...w, asked: part(bytes, w.asked), found: part(text, w.found) })),
      };
    });
    return { ...reply, hits };
  }

  async brief(question = "", { tokens = 2000, rules, ahead, wide, ...where } = {}) {
    const how = { tokens, rules, ahead, wide };
    const reply = await this[CALL]("brief", { question, ...how, ...looking(where) });
    return { ...reply, sources: reply.sources.map(source) };
  }

  async memories({ space, before, ended, limit } = {}) {
    const reply = await this[CALL]("list", { space, before: before?.seq, ended, limit });
    return reply.memories.map(memory);
  }

  async spaces() {
    return (await this[CALL]("spaces")).spaces;
  }

  async stats() {
    return camel(await this[CALL]("stats"));
  }

  async settle(patience = 60_000) {
    return (await this[CALL]("settle", { patience: Math.max(0, Math.round(patience)) })).settled;
  }

  async sharing() {
    const reply = await this[CALL]("sharing");
    return reply.sharing && sharing(reply.sharing);
  }

  async sync(patience = 60_000) {
    const { done, ...rest } = await this[CALL]("sync", { patience: Math.max(0, Math.round(patience)) });
    return done ? { ...rest, devices: rest.devices.map(device) } : null;
  }

  async removeDevice(id) {
    await this[CALL]("remove_device", { id });
  }
}

/** What can be asked of a store, wherever it is. */
export class Calls extends Memories {
  #send;
  #folder;

  /**
   * `send` takes a request and gives back a promise of the reply. `folder` makes a path that means the same to
   * whoever gets the request, or throws if there are no folders.
   */
  constructor(send, folder) {
    super();
    this.#send = send;
    this.#folder = folder;
  }

  async [CALL](what, more = {}) {
    return this.#send({ do: what, ...more });
  }

  async correct(id, text, { who } = {}) {
    return (await this[CALL]("correct", { id, text, who })).id;
  }

  async forget(...ids) {
    return this[CALL]("forget", { ids: ids.flat() });
  }

  async rules(...spaces) {
    const { rules } = await this[CALL]("rules", { spaces: spaces.flat() });
    return rules.map(source);
  }

  async suggestions(...spaces) {
    const { memories } = await this[CALL]("suggestions", { spaces: spaces.flat() });
    return memories.map(memory);
  }

  async setRule(id, rule) {
    return (await this[CALL]("set_rule", { id, rule })).id;
  }

  async nextNote() {
    return (await this[CALL]("next_note")).note;
  }

  async notesWanted() {
    return (await this[CALL]("notes_wanted")).wanted;
  }

  async saveNote(wanted, answer) {
    return (await this[CALL]("save_note", { ticket: wanted.ticket, answer: answer ?? null })).id;
  }

  async get(id) {
    const reply = await this[CALL]("get", { id });
    return reply.memory && memory(reply.memory);
  }

  async history(id) {
    return (await this[CALL]("history", { id })).memories.map(memory);
  }

  async check() {
    return (await this[CALL]("check")).damaged;
  }

  async share(where, name) {
    return sharing(await this[CALL]("share", { ...this.#through(where), name }));
  }

  async join(where, code, name) {
    return sharing(await this[CALL]("join_sharing", { ...this.#through(where), code, name }));
  }

  async stopSharing() {
    return (await this[CALL]("stop_sharing")).told;
  }

  async teams() {
    return (await this[CALL]("teams")).teams.map((t) => this.#team(t));
  }

  async beginTeam(name, me, where) {
    return this.#team((await this[CALL]("begin_team", { name, me, ...this.#through(where) })).team);
  }

  async joinTeam(invitation, me, folder, { anyway = false } = {}) {
    const at = folder === undefined || folder === null ? undefined : this.#folder(folder);
    return this.#team((await this[CALL]("join_team", { invitation, me, folder: at, anyway })).team);
  }

  async leaveTeam(team, { anyway = false } = {}) {
    return (await this[CALL]("leave_team", { team: team.number, anyway })).told;
  }

  async shareWith(team, ids, { space } = {}) {
    return this[CALL]("share_with", { team: team.number, ids: [ids].flat(), space });
  }

  async sharedWith(id) {
    return (await this[CALL]("shared_with", { id })).memories.map(memory);
  }

  #team(team) {
    return new Team(team, (what, more) => this[CALL](what, more), (where) => this.#through(where));
  }

  #through(where) {
    return /^https?:\/\//i.test(where) ? { server: `${where}` } : { folder: this.#folder(where) };
  }
}

/** Some people who share memories. */
export class Team extends Memories {
  #call;
  #through;

  constructor({ number, name, me }, call, through) {
    super();
    Object.assign(this, { number, name, me });
    this.#call = call;
    this.#through = through;
  }

  async [CALL](what, more = {}) {
    return this.#call(what, { ...more, team: this.number });
  }

  async invitation() {
    return (await this[CALL]("invitation")).invitation;
  }

  async renew(where) {
    return (await this[CALL]("renew_team", this.#through(where))).invitation;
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

function looking({ spaces, who, thread, notThread, since, until, patience, onlyOwn }) {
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
    only_own: onlyOwn,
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
