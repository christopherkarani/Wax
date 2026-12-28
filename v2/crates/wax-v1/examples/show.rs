//! Shows what is in a store of Wax 1.

fn main() -> Result<(), wax_v1::Error> {
    for path in std::env::args_os().skip(1) {
        let mut n = 0;
        let left = wax_v1::read(path.as_ref(), now(), |m| {
            n += 1;
            println!("{m:?}");
            Ok::<_, wax_v1::Error>(())
        });
        println!("{}: {n} memories, {left:?}", path.display());
    }
    Ok(())
}

fn now() -> i64 {
    std::time::UNIX_EPOCH.elapsed().map_or(0, |t| t.as_millis() as i64)
}
