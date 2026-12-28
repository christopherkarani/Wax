// What the program needs of a system: files, clocks and random numbers. It is made for WASI preview 1,
// of which this is as much as Wax uses. Every function gives back 0, or the number of an error.
//
// https://github.com/WebAssembly/WASI/blob/main/legacy/preview1/docs.md
import { Disk, Trouble, parent } from "./disk.js";

const ERRORS = { ACCES: 2, BADF: 8, EXIST: 20, INVAL: 28, IO: 29, ISDIR: 31, NAMETOOLONG: 37, NFILE: 41 };
Object.assign(ERRORS, { NOENT: 44, NOSPC: 51, NOSYS: 52, NOTDIR: 54, NOTEMPTY: 55, SPIPE: 70 });

const [CHARACTERS, FOLDER, FILE] = [2, 3, 4];
/** The first number that is not taken: before it come the usual three and the folder of all others. */
const [ROOT, FIRST] = [3, 4];
const [CREATE, ONLY_FOLDER, ONLY_NEW, EMPTY] = [1, 2, 4, 8];
const APPEND = 1;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export class System {
  /** What is open: a file and where in it one is, or a folder. */
  #open;
  #said = "";

  /** `log` gets what the program says when something is wrong with it. */
  constructor(log) {
    this.log = log;
    this.use(new Disk([]));
  }

  /** From now on, the files are those of this [disk](./disk.js). */
  use(disk) {
    this.disk = disk;
    this.#open = new Map([[ROOT, { folder: "" }]]);
  }

  /** What to give to the program. Its `memory` has to be set once it is there. */
  imports() {
    const names = Object.getOwnPropertyNames(System.prototype).filter((name) => /^[a-z]+_/.test(name));
    // None of the numbers is below zero, but JavaScript is given those above 2 GB as if they were.
    const plain = (given) => given.map((one) => (typeof one === "number" ? one >>> 0 : one));
    const wasi = names.map((name) => [name, (...given) => this.#answer(() => this[name](...plain(given)))]);
    // How far the clocks here are ahead of UTC, in seconds.
    const ahead = (at) => Math.round(-new Date(at * 1000).getTimezoneOffset() * 60) || 0;
    return { wasi_snapshot_preview1: Object.fromEntries(wasi), wax: { ahead } };
  }

  #answer(what) {
    try {
      return what() ?? 0;
    } catch (error) {
      if (error instanceof Trouble) return ERRORS[error.code];
      throw error;
    }
  }

  // The memory moves when it grows, so nothing of this can be kept.
  get #view() {
    return new DataView(this.memory.buffer);
  }
  #bytes(at, length) {
    return new Uint8Array(this.memory.buffer, at, length);
  }
  #lists(at, count) {
    const view = this.#view;
    return Array.from({ length: count }, (_, i) =>
      this.#bytes(view.getUint32(at + 8 * i, true), view.getUint32(at + 8 * i + 4, true)),
    );
  }
  #get(number) {
    const open = this.#open.get(number);
    if (!open) throw new Trouble("BADF");
    return open;
  }
  #file(number) {
    const open = this.#get(number);
    if (!open.file) throw new Trouble("ISDIR");
    return open;
  }
  /** The full name of a path that starts at an open folder. */
  #path(number, at, length) {
    const { folder } = this.#get(number);
    if (folder === undefined) throw new Trouble("NOTDIR");
    const parts = folder === "" ? [] : folder.split("/");
    for (const part of decoder.decode(this.#bytes(at, length)).split("/")) {
      if (part === "..") parts.pop();
      else if (part !== "" && part !== ".") parts.push(part);
    }
    return parts.join("/");
  }

  fd_read(number, lists, count, done) {
    const open = this.#file(number);
    let all = 0;
    for (const to of this.#lists(lists, count)) {
      const read = open.file.read(to, open.at);
      open.at += read;
      all += read;
      if (read < to.length) break;
    }
    this.#view.setUint32(done, all, true);
  }

  fd_write(number, lists, count, done) {
    let all = 0;
    if (number === 1 || number === 2) {
      for (const from of this.#lists(lists, count)) {
        this.#say(decoder.decode(from));
        all += from.length;
      }
    } else {
      const open = this.#file(number);
      if (open.appends) open.at = open.file.size;
      for (const from of this.#lists(lists, count)) {
        const written = open.file.write(from, open.at);
        open.at += written;
        all += written;
      }
    }
    this.#view.setUint32(done, all, true);
  }

  #say(text) {
    const lines = (this.#said + text).split("\n");
    this.#said = lines.pop();
    for (const line of lines) if (line !== "") this.log(line);
  }

  fd_seek(number, offset, from, to) {
    const open = this.#file(number);
    const start = [0, open.at, open.file.size][from];
    const at = start + Number(offset);
    if (start === undefined || !(at >= 0)) throw new Trouble("INVAL");
    open.at = at;
    this.#view.setBigUint64(to, BigInt(at), true);
  }

  fd_close(number) {
    this.#get(number).file?.close();
    this.#open.delete(number);
  }

  fd_sync(number) {
    this.#get(number).file?.sync();
  }

  fd_filestat_set_size(number, size) {
    this.#file(number).file.resize(Number(size));
  }

  fd_filestat_get(number, to) {
    if (number < ROOT) return this.#about(to, CHARACTERS);
    const { file } = this.#get(number);
    this.#about(to, file ? FILE : FOLDER, file);
  }

  fd_fdstat_get(number, to) {
    const { file, appends } = number < ROOT ? {} : this.#get(number);
    this.#bytes(to, 24).fill(0);
    const view = this.#view;
    view.setUint8(to, number < ROOT ? CHARACTERS : file ? FILE : FOLDER);
    view.setUint16(to + 2, appends ? APPEND : 0, true);
    // It may do everything.
    view.setBigUint64(to + 8, ~0n, true);
    view.setBigUint64(to + 16, ~0n, true);
  }

  fd_fdstat_set_flags(number, flags) {
    this.#get(number).appends = (flags & APPEND) !== 0;
  }

  fd_prestat_get(number, to) {
    if (number !== ROOT) throw new Trouble("BADF");
    const view = this.#view;
    view.setUint32(to, 0, true);
    view.setUint32(to + 4, 1, true);
  }

  fd_prestat_dir_name(number, to, length) {
    if (number !== ROOT || length < 1) throw new Trouble("BADF");
    this.#bytes(to, 1)[0] = "/".charCodeAt(0);
  }

  fd_readdir(number, to, length, start, done) {
    const { folder } = this.#get(number);
    if (folder === undefined) throw new Trouble("NOTDIR");
    const inside = (names) => [...names].filter((name) => name !== "" && parent(name) === folder);
    // What is deleted meanwhile must not make this skip others, so the list stays as it is.
    const open = this.#get(number);
    if (start === 0n || !open.list) {
      const all = [...inside(this.disk.folders), ...inside(this.disk.files.keys())];
      open.list = all.map((name) => [encoder.encode(name.slice(folder && folder.length + 1)), name]);
    }
    let at = 0;
    for (let i = Number(start); i < open.list.length && at < length; i++) {
      const [name, full] = open.list[i];
      const entry = new Uint8Array(24 + name.length);
      const view = new DataView(entry.buffer);
      view.setBigUint64(0, BigInt(i + 1), true);
      view.setUint32(16, name.length, true);
      view.setUint8(20, this.disk.folders.has(full) ? FOLDER : FILE);
      entry.set(name, 24);
      // If the last one does not fit in full, the program asks for it again with more room.
      const part = entry.subarray(0, length - at);
      this.#bytes(to + at, part.length).set(part);
      at += part.length;
    }
    this.#view.setUint32(done, at, true);
  }

  path_open(number, _follow, path, length, how, _rights, _inherited, flags, to) {
    const name = this.#path(number, path, length);
    const open = {};
    if (this.disk.folders.has(name)) {
      if (how & (CREATE | EMPTY)) throw new Trouble("ISDIR");
      open.folder = name;
    } else {
      if (how & ONLY_FOLDER) throw new Trouble(this.disk.files.has(name) ? "NOTDIR" : "NOENT");
      open.file = this.disk.files.get(name);
      if (open.file && how & CREATE && how & ONLY_NEW) throw new Trouble("EXIST");
      if (!open.file && !(how & CREATE)) throw new Trouble("NOENT");
      open.file ??= this.disk.create(name);
      if (how & EMPTY && open.file.size > 0) open.file.resize(0);
      open.file.users += 1;
      open.at = 0;
      open.appends = (flags & APPEND) !== 0;
    }
    let free = FIRST;
    while (this.#open.has(free)) free++;
    this.#open.set(free, open);
    this.#view.setUint32(to, free, true);
  }

  path_filestat_get(number, _follow, path, length, to) {
    const name = this.#path(number, path, length);
    if (this.disk.folders.has(name)) return this.#about(to, FOLDER);
    const file = this.disk.files.get(name);
    if (!file) throw new Trouble("NOENT");
    this.#about(to, FILE, file);
  }

  #about(to, kind, file) {
    this.#bytes(to, 64).fill(0);
    const view = this.#view;
    view.setUint8(to + 16, kind);
    view.setBigUint64(to + 24, 1n, true);
    if (!file) return;
    view.setBigUint64(to + 8, file.made, true);
    view.setBigUint64(to + 32, BigInt(file.size), true);
    for (const time of [40, 48, 56]) view.setBigUint64(to + time, file.made, true);
  }

  path_filestat_set_times() {}

  path_readlink() {
    // There are no links.
    throw new Trouble("INVAL");
  }

  path_create_directory(number, path, length) {
    const name = this.#path(number, path, length);
    if (this.disk.folders.has(name) || this.disk.files.has(name)) throw new Trouble("EXIST");
    if (!this.disk.folders.has(parent(name))) throw new Trouble("NOENT");
    this.disk.folders.add(name);
  }

  path_remove_directory(number, path, length) {
    const name = this.#path(number, path, length);
    if (!this.disk.folders.has(name)) throw new Trouble(this.disk.files.has(name) ? "NOTDIR" : "NOENT");
    const isInside = (other) => other.startsWith(`${name}/`);
    if ([...this.disk.folders].some(isInside) || [...this.disk.files.keys()].some(isInside)) {
      throw new Trouble("NOTEMPTY");
    }
    this.disk.folders.delete(name);
  }

  path_rename(from, fromAt, fromLength, to, toAt, toLength) {
    this.disk.rename(this.#path(from, fromAt, fromLength), this.#path(to, toAt, toLength));
  }

  path_unlink_file(number, path, length) {
    this.disk.remove(this.#path(number, path, length));
  }

  clock_time_get(clock, _precision, to) {
    this.#view.setBigUint64(to, clock === 0 ? now() : steady(), true);
  }

  random_get(to, length) {
    for (let at = 0; at < length; at += 65_536) {
      crypto.getRandomValues(this.#bytes(to + at, Math.min(65_536, length - at)));
    }
  }

  environ_sizes_get(count, size) {
    this.#view.setUint32(count, 0, true);
    this.#view.setUint32(size, 0, true);
  }

  environ_get() {}

  /** The program only uses this to wait a few milliseconds, and nothing else can be done meanwhile. */
  poll_oneoff(waits, events, count, done) {
    const view = this.#view;
    if (count !== 1 || view.getUint8(waits + 8) !== 0) throw new Trouble("NOSYS");
    const [clock, time] = [view.getUint32(waits + 16, true), view.getBigUint64(waits + 24, true)];
    const time_is = clock === 0 ? now : steady;
    const end = view.getUint16(waits + 40, true) & 1 ? time : time_is() + time;
    while (time_is() < end);
    this.#bytes(events, 32).fill(0);
    view.setBigUint64(events, view.getBigUint64(waits, true), true);
    view.setUint32(done, 1, true);
  }

  proc_exit(code) {
    throw new Error(`the program ended with ${code}`);
  }
}

/** In nanoseconds, as WASI has it. */
function now() {
  return BigInt(Date.now()) * 1_000_000n;
}
function steady() {
  return BigInt(Math.round(performance.now() * 1000)) * 1000n;
}
