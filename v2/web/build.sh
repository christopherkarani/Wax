#!/usr/bin/env bash
# Builds Wax for browsers into web/dist: the program, the model, and the calls that the Node package has too.
#
# Needs Rust with its target wasm32-wasip1, clang, and the C library for WASI. On Ubuntu:
#   rustup target add wasm32-wasip1
#   sudo apt-get install clang llvm wasi-libc
set -euo pipefail
cd "$(dirname "$0")"

target=wasm32-wasip1
export CC_wasm32_wasip1=${CC_wasm32_wasip1:-clang} AR_wasm32_wasip1=${AR_wasm32_wasip1:-llvm-ar}
export CFLAGS_wasm32_wasip1="${CFLAGS_wasm32_wasip1:---target=wasm32-wasi -isystem /usr/include/wasm32-wasi} -msimd128"
folder=${CARGO_TARGET_DIR:-../target}
rm -rf dist
mkdir dist

# The second one has instructions that every browser has had only since 2026. With them, the model reads
# much faster, above all on a Mac or a phone.
for kind in simd128 simd128,+relaxed-simd; do
  export CARGO_TARGET_WASM32_WASIP1_RUSTFLAGS="-C target-feature=+$kind -C strip=symbols
    -C link-arg=-L${WASI_LIB:-/usr/lib/wasm32-wasi} -C link-arg=-lwasi-emulated-mman
    -C link-arg=-lwasi-emulated-getpid -C link-arg=-lwasi-emulated-signal
    -C link-arg=-lwasi-emulated-process-clocks"
  # Each has a folder of its own, so that neither throws away what the other has built.
  cargo build --release --target $target --package wax-web --target-dir "$folder/web-$kind"
  name=wax.wasm
  [[ $kind == simd128 ]] || name=wax-relaxed.wasm
  cp "$folder/web-$kind/$target/release/wax_web.wasm" "dist/$name"
done

cargo run --release --quiet --package wax-model --bin pack-model -- \
  ../../Sources/WaxVectorSearchE5/Resources/e5-small-v2.mlmodelc \
  ../../Sources/WaxBertTokenizer/Resources/bert_tokenizer_vocab.txt \
  ../crates/wax-model/data/e5-small-v2.lean dist/model.waxm
# So that a page never gets a model that is not the one of its program.
echo "export const MODEL = \"$(openssl dgst -sha256 -r dist/model.waxm | cut -d " " -f 1)\";" > dist/model.js
cp ../node/calls.js ../node/calls.d.ts ../../LICENSE dist/
python3 ../release/licenses.py $target dist/LICENSE-THIRD-PARTY.txt
ls -l dist
