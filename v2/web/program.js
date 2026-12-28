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
   */
  call(request) {
    this.#ask(request);
    return this.#read(this.#do.wax_call());
  }

  close() {
    this.#do.wax_close();
  }

  /** How many bytes of memory it has. */
  get size() {
    return this.#do.memory.buffer.byteLength;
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
