// The program itself, with one store.
import { System } from "./wasi.js";

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { ignoreBOM: true });

/** The folder of the store on its [disk](./disk.js), which has nothing else. */
const STORE = "/store";

export class Program {
  #do;
  #system;

  /** `code` is the compiled program, and `model` the bytes of the model file. */
  static async start(code, model, log = console.error) {
    const system = new System(log);
    const { exports } = await WebAssembly.instantiate(code, system.imports());
    system.memory = exports.memory;
    exports._initialize();
    const program = new Program();
    program.#do = exports;
    program.#system = system;
    program.#write(exports.wax_model_room(model.byteLength), new Uint8Array(model));
    program.#read(exports.wax_load_model());
    return program;
  }

  /** Opens the store on this disk, or makes one if there is none. Gives back a refusal, if any. */
  open(disk) {
    this.#system.use(disk);
    this.#ask(STORE);
    return this.#read(this.#do.wax_open()).error;
  }

  /**
   * Takes a request as JSON, and gives back the reply as an object. If this throws, the program is broken
   * and has to be started again.
   *
   * If it needs a server, the reply has a `send`: a request for that, whose own reply is to be given to `hear`.
   * Until there is a real reply, nothing else that needs a server can be called.
   */
  call(request) {
    this.#ask(request);
    return this.#letter(this.#do.wax_call());
  }

  /** Shares what is new, if it is time for that, or in a `hurry`. The reply is like that of `call`. */
  share(hurry) {
    return this.#letter(this.#do.wax_share(hurry ? 1 : 0));
  }

  /** What a server replied, or a status of 0 and why there is no reply. */
  hear({ status, about = "", body }) {
    const begin = encoder.encode(about);
    const at = this.#do.wax_room(begin.length + body.length);
    this.#write(at, begin);
    this.#write(at + begin.length, body);
    return this.#letter(this.#do.wax_hear(status, begin.length));
  }

  close() {
    this.#do.wax_close();
  }

  /** How many bytes of memory it has. */
  get size() {
    return this.#do.memory.buffer.byteLength;
  }

  #letter(at) {
    const reply = this.#read(at);
    if (reply.send && reply.send.body !== null) {
      const start = this.#do.wax_body() >>> 0;
      reply.send.body = new Uint8Array(this.#do.memory.buffer.slice(start, start + reply.send.body));
    }
    return reply;
  }
  #ask(text) {
    const bytes = encoder.encode(text);
    this.#write(this.#do.wax_room(bytes.length), bytes);
  }
  #write(at, bytes) {
    new Uint8Array(this.#do.memory.buffer, at >>> 0, bytes.length).set(bytes);
  }
  #read(at) {
    const length = this.#do.wax_reply_length();
    return JSON.parse(decoder.decode(new Uint8Array(this.#do.memory.buffer, at >>> 0, length)));
  }
}
