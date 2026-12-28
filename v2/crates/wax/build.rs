//! Makes the model file that goes into the program, from the files of Wax 1.

use std::{env, fs, path::Path};

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    if env::var_os("CARGO_FEATURE_BUNDLED_MODEL").is_none() {
        return;
    }
    let here = env::var("CARGO_MANIFEST_DIR").unwrap();
    let file = |p: &str| {
        let p = Path::new(&here).join(p);
        println!("cargo::rerun-if-changed={}", p.display());
        p
    };
    let read = |p: &str| fs::read(file(p)).unwrap_or_else(|e| panic!("{p}: {e}"));
    let data = wax_model::pack::from_core_ml(
        &file("../../../Sources/WaxVectorSearchE5/Resources/e5-small-v2.mlmodelc"),
        &read("../../../Sources/WaxBertTokenizer/Resources/bert_tokenizer_vocab.txt"),
        &read("../wax-model/data/e5-small-v2.lean"),
    );
    let out = Path::new(&env::var("OUT_DIR").unwrap()).join("e5-small-v2.waxm");
    fs::write(out, data.expect("the model files of Wax 1 are whole")).unwrap();
}
