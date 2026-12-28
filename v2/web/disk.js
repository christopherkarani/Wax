// Files for the program, kept in a set of open files of the browser.
//
// A browser lets a program that does not wait for anything read and write only files that were opened
// before. So there are always some spare ones. What a file is called stands at its beginning, twice, and
// after that comes what is in it.

/** How much there is for one copy of the name. A disk writes so much at once. */
const PAGE = 4096;
const HEAD = 2 * PAGE;
const MARK = 0x5741_5846_494c_4532n; // WAXFILE2
/** All but the last letter, which is another one if this version cannot read the file. */
const KIND = MARK >> 8n;
/** Where the length of the name is, after the mark, the checksum, the order and the time. */
const LENGTH = 32;
const LONGEST = 1024;

/** How many spare files there are at least. */
const SPARE = 16;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

/** Something went wrong with a file, in the words of WASI. */
export class Trouble extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

/** Something is wrong with a store, in the words of Wax. */
class Damage extends Error {
  constructor(kind, message) {
    super(message);
    this.kind = kind;
  }
}

/** One page of the beginning of a file. If it has no name, the file is only used until it is closed. */
function head({ name, order, made }) {
  const bytes = new Uint8Array(PAGE);
  const view = new DataView(bytes.buffer);
  const text = encoder.encode(name ?? "");
  if (text.length > LONGEST) throw new Trouble("NAMETOOLONG");
  view.setBigUint64(0, MARK);
  view.setBigUint64(16, order);
  view.setBigUint64(24, made);
  view.setUint32(LENGTH, text.length);
  bytes.set(text, LENGTH + 4);
  view.setBigUint64(8, sum(bytes));
  return bytes;
}

/** What `head` was given, or null if this is something else, or damaged. */
function readHead(bytes) {
  const view = new DataView(bytes.buffer, bytes.byteOffset);
  const length = view.getUint32(LENGTH);
  if (view.getBigUint64(0) !== MARK || length > LONGEST || view.getBigUint64(8) !== sum(bytes)) return null;
  const name = decoder.decode(bytes.subarray(LENGTH + 4, LENGTH + 4 + length)) || null;
  return { name, order: view.getBigUint64(16), made: view.getBigUint64(24) };
}

/** The newer one of the two at the beginning of a file, and whether they are not the same. */
function readHeads(handle) {
  const bytes = new Uint8Array(HEAD);
  if (handle.read(bytes, { at: 0 }) !== HEAD) throw new Trouble("IO");
  const pages = [bytes.subarray(0, PAGE), bytes.subarray(PAGE)];
  const [one, two] = pages.map(readHead);
  const about = one && two ? (two.order > one.order ? two : one) : (one ?? two);
  const isOther = pages.some((page) => {
    const mark = new DataView(page.buffer, page.byteOffset).getBigUint64(0);
    return mark >> 8n === KIND && mark !== MARK;
  });
  return { about, isUneven: !one || !two || one.order !== two.order, isOther };
}

/** FNV-1a of all that counts after the checksum itself, in 64 bits. */
function sum(bytes) {
  let hash = 0xcbf2_9ce4_8422_2325n;
  const end = LENGTH + 4 + new DataView(bytes.buffer, bytes.byteOffset).getUint32(LENGTH);
  for (let i = 16; i < end; i++) hash = BigInt.asUintN(64, (hash ^ BigInt(bytes[i])) * 0x100_0000_01b3n);
  return hash;
}

/** A file. It stays usable while somebody has it open, even if it is deleted. */
class File {
  users = 0;

  constructor(disk, handle, { name, order, made }, size) {
    Object.assign(this, { disk, handle, name, order, made, size });
  }

  read(bytes, at) {
    if (at >= this.size) return 0;
    const wanted = bytes.subarray(0, this.size - at);
    const done = trying(() => this.handle.read(wanted, { at: HEAD + at }));
    if (done !== wanted.length) throw new Trouble("IO");
    return done;
  }

  write(bytes, at) {
    const done = trying(() => this.handle.write(bytes, { at: HEAD + at }));
    this.size = Math.max(this.size, at + done);
    if (done !== bytes.length) throw new Trouble("NOSPC");
    return done;
  }

  resize(size) {
    trying(() => this.handle.truncate(HEAD + size));
    this.size = size;
  }

  sync() {
    trying(() => this.handle.flush());
  }

  close() {
    this.users -= 1;
    if (this.users > 0 || this.name !== null) return;
    // Something may have been written after it was deleted.
    trying(() => wipe(this.handle));
    this.disk.gone.delete(this);
    this.disk.spare.push(this.handle);
  }
}

function trying(what) {
  try {
    return what();
  } catch (error) {
    throw new Trouble(error?.name === "QuotaExceededError" ? "NOSPC" : "IO");
  }
}

/**
 * All files of a store. Folders are only kept in mind, because Wax makes those that it needs each time.
 * That also frees what SQLite locks with a folder when a page is closed in between.
 */
export class Disk {
  files = new Map();
  folders = new Set([""]);
  spare = [];
  /** Those that are deleted, but still in use. */
  gone = new Set();
  #order = 0n;

  /**
   * Takes files that are open, with the methods of a `FileSystemSyncAccessHandle`. `more` opens so many
   * new ones. Throws if there is something in a file, but nobody can say what file it is. Then it has
   * changed nothing.
   */
  constructor(handles, more) {
    this.more = more;
    const all = handles.map((handle) => {
      const size = handle.getSize();
      const { about = null, isUneven, isOther } = size < HEAD ? {} : readHeads(handle);
      // A file gets its name before anything is written into it. So if there is no more than that, the
      // power went meanwhile. If there is more, it must not be lost.
      if (isOther) throw new Damage("newer", "the store was made by a newer version of Wax");
      if (about === null && size > HEAD) {
        throw new Damage("storage", "a file of the store is damaged at its beginning. Nothing was changed");
      }
      return { handle, size, about, isUneven };
    });
    for (const { handle, size, about, isUneven } of all) {
      if (about === null || about.name === null) {
        this.#clear(handle);
        continue;
      }
      // A new file took the name of another one, and the page was closed before that was cleared.
      const other = this.files.get(about.name);
      if (other && other.order > about.order) {
        this.#clear(handle);
        continue;
      }
      if (other) this.#clear(other.handle);
      if (about.order > this.#order) this.#order = about.order;
      const file = new File(this, handle, about, size - HEAD);
      if (isUneven) this.#mend(file);
      this.files.set(about.name, file);
      for (let up = parent(about.name); up !== ""; up = parent(up)) this.folders.add(up);
    }
  }

  /** Opens more files if few are left. To be called whenever there is time to wait. */
  async refill() {
    // Forgetting something can write every file anew before the old ones go.
    const missing = Math.max(SPARE, this.files.size + 4) - this.spare.length;
    if (missing > 0) this.spare.push(...(await this.more(missing)));
  }

  create(name) {
    if (!this.folders.has(parent(name))) throw new Trouble("NOENT");
    const handle = this.spare.pop();
    if (handle === undefined) throw new Trouble("NFILE");
    // This tells one store from another, so it must not change, and no two may be the same.
    const made = BigInt(Date.now()) * 1_000_000n + BigInt(crypto.getRandomValues(new Uint32Array(1))[0] % 1_000_000);
    const file = new File(this, handle, { name, order: ++this.#order, made }, 0);
    try {
      // This is on the disk before anything else is.
      this.#name(file);
    } catch (error) {
      this.spare.push(handle);
      // It may have the name by now.
      trying(() => wipe(handle));
      throw error;
    }
    this.files.set(name, file);
    return file;
  }

  rename(from, to) {
    const file = this.files.get(from);
    if (!file) throw new Trouble("NOENT");
    if (!this.folders.has(parent(to))) throw new Trouble("NOENT");
    if (this.folders.has(to)) throw new Trouble("ISDIR");
    if (from === to) return;
    const before = file.order;
    Object.assign(file, { name: to, order: ++this.#order });
    try {
      this.#name(file);
    } catch (error) {
      Object.assign(file, { name: from, order: before });
      throw error;
    }
    this.files.delete(from);
    if (this.files.has(to)) this.remove(to);
    this.files.set(to, file);
  }

  /** Nothing of what is in it stays on the disk. */
  remove(name) {
    const file = this.files.get(name);
    if (!file) throw new Trouble(this.folders.has(name) ? "ISDIR" : "NOENT");
    trying(() => wipe(file.handle));
    this.files.delete(name);
    Object.assign(file, { name: null, size: 0 });
    if (file.users === 0) {
      this.spare.push(file.handle);
      return;
    }
    this.gone.add(file);
    // Whatever is written into it from now on is of no use to anybody later.
    this.#name(file);
  }

  close() {
    for (const { handle } of [...this.files.values(), ...this.gone]) handle.close();
    for (const handle of this.spare) handle.close();
    this.files.clear();
    this.gone.clear();
    this.spare = [];
  }

  /** Writes what a file is called. One copy is always whole, whenever the power goes. */
  #name(file) {
    this.#write(file, 0);
    // From here on it has the new name, whatever happens.
    file.sync();
    this.#write(file, PAGE);
    file.sync();
  }

  /** Makes both copies of the name the same again. If that fails, one is enough. */
  #mend(file) {
    try {
      this.#write(file, 0);
      this.#write(file, PAGE);
    } catch (error) {
      if (!(error instanceof Trouble)) throw error;
    }
  }

  #write(file, at) {
    if (trying(() => file.handle.write(head(file), { at })) !== PAGE) throw new Trouble("NOSPC");
  }

  #clear(handle) {
    wipe(handle);
    this.spare.push(handle);
  }
}

function wipe(handle) {
  handle.truncate(0);
  handle.flush();
}

/** The folder that something is in. */
export function parent(name) {
  return name.slice(0, Math.max(0, name.lastIndexOf("/")));
}

/** A file that is only in memory. */
class MemoryFile {
  #bytes = new Uint8Array(0);
  #size = 0;

  getSize() {
    return this.#size;
  }

  read(to, { at }) {
    const part = this.#bytes.subarray(at, Math.min(this.#size, at + to.length));
    to.set(part);
    return part.length;
  }

  write(from, { at }) {
    const end = at + from.length;
    if (end > this.#bytes.length) {
      const larger = new Uint8Array(Math.max(end, 2 * this.#bytes.length));
      larger.set(this.#bytes.subarray(0, this.#size));
      this.#bytes = larger;
    }
    this.#bytes.set(from, at);
    this.#size = Math.max(this.#size, end);
    return from.length;
  }

  truncate(size) {
    // What was there must not come back when it grows again.
    if (size < this.#size) this.#bytes.fill(0, size, this.#size);
    if (size === 0) this.#bytes = new Uint8Array(0);
    else if (size > this.#bytes.length) this.write(new Uint8Array(size - this.#size), { at: this.#size });
    this.#size = size;
  }

  flush() {}
  close() {}
}

/** Opens files that are gone with the page. */
export async function inMemory(count) {
  return Array.from({ length: count }, () => new MemoryFile());
}
