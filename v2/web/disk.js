// Files for the program, kept in a set of open files of the browser.
//
// A browser lets a program that does not wait for anything read and write only files that were opened
// before. So there are always some spare ones. What a file is called stands at its beginning, and
// after that comes what is in it.

/** How much of each file is for its name. As much as a disk writes at once. */
const HEAD = 4096;
const MARK = 0x5741_5846_494c_4531n; // WAXFILE1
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

/** The beginning of a file with this name, or of one that is spare. */
function head(name, order, made) {
  const bytes = new Uint8Array(HEAD);
  const view = new DataView(bytes.buffer);
  const text = encoder.encode(name);
  if (text.length > LONGEST) throw new Trouble("NAMETOOLONG");
  view.setBigUint64(0, MARK);
  view.setBigUint64(16, order);
  view.setBigUint64(24, made);
  view.setUint32(LENGTH, text.length);
  bytes.set(text, LENGTH + 4);
  view.setBigUint64(8, sum(bytes));
  return bytes;
}

/** What `head` was given, or null if the file is spare or its beginning was only half written. */
function readHead(bytes) {
  const view = new DataView(bytes.buffer);
  const length = view.getUint32(LENGTH);
  if (view.getBigUint64(0) !== MARK || length === 0 || length > LONGEST) return null;
  if (view.getBigUint64(8) !== sum(bytes)) return null;
  const name = decoder.decode(bytes.subarray(LENGTH + 4, LENGTH + 4 + length));
  return { name, order: view.getBigUint64(16), made: view.getBigUint64(24) };
}

/** FNV-1a of all that counts after the checksum itself, in 64 bits. */
function sum(bytes) {
  let hash = 0xcbf2_9ce4_8422_2325n;
  const end = LENGTH + 4 + new DataView(bytes.buffer).getUint32(LENGTH);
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
  #order = 0n;

  /**
   * Takes files that are open, with the methods of a `FileSystemSyncAccessHandle`. `more` opens so many
   * new ones.
   */
  constructor(handles, more) {
    this.more = more;
    for (const handle of handles) {
      const bytes = new Uint8Array(HEAD);
      const size = handle.getSize();
      const about = size >= HEAD && handle.read(bytes, { at: 0 }) === HEAD ? readHead(bytes) : null;
      if (about === null) {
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
      this.files.set(about.name, new File(this, handle, about, size - HEAD));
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
      this.#name(file);
      // Otherwise the power could go, and a later file be there without an earlier one.
      file.sync();
    } catch (error) {
      this.spare.push(handle);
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
      // From here on it has the new name, whatever happens.
      file.sync();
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
    file.name = null;
    file.size = 0;
    if (file.users === 0) this.spare.push(file.handle);
  }

  close() {
    for (const { handle } of this.files.values()) handle.close();
    for (const handle of this.spare) handle.close();
    this.files.clear();
    this.spare = [];
  }

  #name(file) {
    const bytes = head(file.name, file.order, file.made);
    if (trying(() => file.handle.write(bytes, { at: 0 })) !== HEAD) throw new Trouble("NOSPC");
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
