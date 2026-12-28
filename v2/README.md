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

## Build

The model file is made from the copy that Wax 1 ships:

```sh
cd v2
cargo run --release --bin pack-model -- \
  ../Sources/WaxVectorSearchE5/Resources/e5-small-v2.mlmodelc \
  ../Sources/WaxBertTokenizer/Resources/bert_tokenizer_vocab.txt \
  crates/wax-model/data/e5-small-v2.lean \
  models/e5-small-v2.waxm
cargo test --release
```
