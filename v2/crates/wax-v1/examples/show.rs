//! Shows what is in a store of Wax 1.

fn main() -> Result<(), wax_v1::Error> {
    for path in std::env::args_os().skip(1) {
        println!("{}", path.display());
        let done = wax_v1::read(path.as_ref(), now(), |found| {
            println!("{found:?}");
            Ok::<_, wax_v1::Error>(())
        });
        if let Err(why) = done {
            println!("{why}");
        }
    }
    Ok(())
}

fn now() -> i64 {
    std::time::UNIX_EPOCH.elapsed().map_or(0, |t| t.as_millis() as i64)
}
