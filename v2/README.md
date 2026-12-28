# Wax 2 (in development)

Memory for AI agents: one store, on your device, that finds what was said. Wax 2 is a new
implementation in Rust with thin bindings for each language. Wax 1, in the rest of this repository,
stays the released version until Wax 2 replaces it.

| Crate | What it does |
| --- | --- |
| `wax-model` | Runs the small text model on the CPU, with the same output on every processor |
| `wax-core` | Codes, the index and search, with no files, clock or network |
| `wax-store` | The log in SQLite, and the index files beside it |
| `wax` | Puts them together: remember, recall, correct, forget |
| `wax-ffi` | The same as a C library, with JSON in and JSON out |
| `wax-cli` | The `wax` command, for people, scripts and AI agents |

## Build

```sh
cd v2
cargo test --release
```

## Try it

```sh
cargo build --release -p wax-cli
target/release/wax remember "The deploy key is in the blue vault."
target/release/wax recall "where is the key for deploying?"
```

To give Claude Code the same memory:

```sh
claude mcp add --scope user wax -- "$PWD/target/release/wax" mcp
```

The model is made from the copy that Wax 1 ships, and becomes part of the program.
