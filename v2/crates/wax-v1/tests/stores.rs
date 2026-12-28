//! Reads stores that released versions of Wax 1 wrote. Both hold the same: a hundred notes of which
//! number 7 was forgotten, a long diary after note 59, and a note with emoji and accents at the end.

use std::{
    fs,
    path::{Path, PathBuf},
};
use wax_v1::{Error, Found, From1, Memory, Why, read};

const NOW: i64 = 1_800_000_000_000;

fn unzipped(version: &str) -> Vec<u8> {
    let zipped = fs::read(format!("{}/tests/{version}.wax.gz", env!("CARGO_MANIFEST_DIR"))).unwrap();
    assert_eq!(zipped[..3], [0x1F, 0x8B, 8]);
    let name = if zipped[3] & 8 == 8 { zipped[10..].iter().position(|&b| b == 0).unwrap() + 1 } else { 0 };
    miniz_oxide::inflate::decompress_to_vec(&zipped[10 + name..zipped.len() - 8]).unwrap()
}

/// A file with this in it, in a folder of its own.
fn file(name: &str, bytes: &[u8]) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("wax-v1-{}-{name}", std::process::id()));
    fs::create_dir_all(&folder).unwrap();
    fs::write(folder.join("memory.wax"), bytes).unwrap();
    folder.join("memory.wax")
}

/// The memories, and how many were forgotten, are over and cannot be read.
fn all(path: &Path) -> Result<(Vec<Memory>, [usize; 3]), Error> {
    let (mut all, mut left) = (Vec::new(), [0; 3]);
    read(path, NOW, |found| {
        match found {
            Found::Memory(m) => all.push(m),
            Found::Gone(_, why) => left[why as usize] += 1,
        }
        Ok::<_, Error>(())
    })?;
    Ok((all, left))
}

/// What is gone, by the text that it had in another copy of the store.
fn gone<'a>(path: &Path, before: &'a [Memory]) -> Vec<(&'a str, Why)> {
    let mut gone = Vec::new();
    read(path, NOW, |found| {
        if let Found::Gone(Some(key), why) = found {
            gone.extend(before.iter().find(|m| m.key == key).map(|m| (&*m.text, why)));
        }
        Ok::<_, Error>(())
    })
    .unwrap();
    gone
}

#[test]
fn reads_what_released_versions_wrote() {
    for version in ["0.1.47", "0.1.54"] {
        let bytes = unzipped(version);
        let path = file(version, &bytes);
        let (found, left) = all(&path).unwrap();
        assert_eq!(left, [1, 0, 0], "{version}");
        assert_eq!(found.len(), 101);
        let mut texts = found.iter().map(|m| m.text.as_str());
        for i in (0..60).filter(|&i| i != 7) {
            let text = texts.next().unwrap();
            assert!(text.starts_with(&format!("Note {i} about the ")), "{text}");
            assert!(text.ends_with(&format!(", code K{}.", 1000 + i)), "{text}");
        }
        let diary = texts.next().unwrap();
        for i in 0..120 {
            assert!(
                diary.contains(&format!("Paragraph {i} of the travel diary mentions harbour number {i} "))
            );
        }
        for i in 60..100 {
            assert!(texts.next().unwrap().starts_with(&format!("Note {i} about the ")));
        }
        assert_eq!(texts.next(), Some("Emoji 👩‍🔬 and accents: Zoë naïve façade, 東京."));
        assert!(found.iter().all(|m| m.from == From1::Agent && m.user.is_none()));
        // It is a test of a store that was made in autumn 2026.
        assert!(found.iter().all(|m| (1_750_000_000_000..NOW).contains(&m.at)));
        assert!(fs::read(&path).unwrap() == bytes, "it is not changed");
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }
}

/// What two stores hold that the Swift library of Wax 1 wrote: one that was closed, and one whose
/// program ended without closing it.
#[test]
fn leaves_out_what_wax_1_would_not_show() {
    let path = file("everything", &unzipped("everything"));
    let (found, left) = all(&path).unwrap();
    // A place that was forgotten and a fact that was; the first height of the mast, where the boat
    // lay before, and a memory that was only kept for a while.
    assert_eq!(left, [2, 3, 0]);
    let got: Vec<(From1, Option<&str>, Option<&str>, &str)> =
        found.iter().map(|m| (m.from, m.user.as_deref(), m.project.as_deref(), &*m.text)).collect();
    let (boat, alice) = (Some("boat"), Some("alice"));
    let saved = [
        // Wax 1 had written the date after "yesterday".
        (From1::User, None, boat, "I sailed to Texel yesterday and the wind was kind."),
        (From1::Agent, None, Some("/Users/sailor/code/boat"), "You need a new anchor before the summer."),
        // Nothing tells whether it was the user or an agent who corrected this.
        (From1::Agent, None, None, "The mast is 12 metres high."),
        // Where she lives was forgotten.
        (From1::Agent, None, None, "My sister Anna . She likes tea. We meet on Sundays."),
        (From1::Agent, None, None, "The user is a carpenter"),
        (From1::Agent, alice, Some("shed"), "Alice keeps her oars in the shed."),
        (From1::Agent, alice, None, "Alice is afraid of geese."),
    ];
    assert_eq!(got[..7], saved);
    let handoff = "Moved the sail plan into its own module.\n\nStill to do:\n- Rename the mast types\n- Run the wind tests";
    let facts = [
        (From1::Agent, None, boat, handoff),
        (From1::Agent, None, None, "The user's x handle is @sailor"),
        (From1::Agent, None, None, "boat has length in metres 9.5"),
        // It is not in Hoorn any more.
        (From1::Agent, None, None, "boat lies in Enkhuizen"),
        (From1::Agent, None, None, "boat built on 2001-09-09 01:46"),
        (From1::Agent, None, None, "boat is insured yes"),
    ];
    assert_eq!(got[7..], facts);
    // The middle of the day on which the user is said to have said it.
    assert_eq!(found[0].at, 1_692_705_600_000);
    assert_eq!(found[7].session.as_deref(), Some("5b6c1c1e-7f1f-4f5e-8a68-0c5cf5b5a001"));
    fs::remove_dir_all(path.parent().unwrap()).unwrap();

    let path = file("unfinished", &unzipped("unfinished"));
    let (found, left) = all(&path).unwrap();
    assert_eq!(left, [2, 2, 0]);
    assert!(found[..7].iter().map(|m| &*m.text).eq(saved.iter().map(|s| s.3)));
    assert_eq!(found[7].text, "Written just before the lights went out.");
    assert_eq!(found.len(), 8);
    fs::remove_dir_all(path.parent().unwrap()).unwrap();
}

/// Two copies of a store, before and after something was forgotten and corrected in it.
#[test]
fn names_what_is_gone_since() {
    let (one, two) = (file("earlier", &unzipped("earlier")), file("later", &unzipped("later")));
    let (before, after) = (all(&one).unwrap().0, all(&two).unwrap().0);
    let changes = [
        ("The harbour opens at seven.", Why::Forgotten),
        ("The sail is red.", Why::Over),
        ("boat lies in Hoorn", Why::Over),
    ];
    assert_eq!(gone(&two, &before), changes);
    assert_eq!(gone(&one, &before), []);
    let find =
        |all: &[Memory], begins: &str| all.iter().find(|m| m.text.starts_with(begins)).unwrap().clone();
    // Its name stays the same when words are cut out of it.
    let (whole, cut) = (find(&before, "My sister"), find(&after, "My sister"));
    assert_eq!((&*whole.text, whole.cut), ("My sister Anna lives in Delft. She likes tea.", None));
    assert_eq!((&*cut.text, cut.cut.is_some()), ("My sister Anna . She likes tea.", true));
    assert_eq!(whole.key, cut.key);
    assert_eq!(find(&after, "The shed").until, Some(4_102_444_800_000));
    assert_eq!(find(&before, "The sail").from, From1::User);
    // It says so of the user, but it was saved by an agent.
    assert_eq!(find(&before, "The agent says").from, From1::Agent);
    let new: Vec<&str> =
        after.iter().filter(|m| before.iter().all(|b| b.key != m.key)).map(|m| &*m.text).collect();
    assert_eq!(new, ["The sail is blue.", "The new ferry has two decks.", "boat lies in Enkhuizen"]);
    for path in [one, two] {
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }
}

/// Whatever is wrong with a file, it is told apart from a store that is just empty, and nothing
/// that is damaged is taken for a memory.
#[test]
fn survives_damaged_stores() {
    let good = unzipped("everything");
    let path = file("damaged", &good);
    let (whole, _) = all(&path).unwrap();
    let known = |m: &Memory| whole.contains(m);
    let look = |bytes: &[u8]| {
        fs::write(&path, bytes).unwrap();
        let found = all(&path);
        if let Ok((found, _)) = &found {
            assert!(found.iter().all(known));
        }
        found
    };
    assert!(matches!(look(b""), Err(Error::Other)));
    assert!(matches!(look(b"SQLite format 3\0"), Err(Error::Other)));
    // Only one of the two pages at the beginning, whichever it is.
    for page in 0..2 {
        let mut bytes = good.clone();
        bytes[page * 4096 + 40] ^= 1;
        assert_eq!(look(&bytes).unwrap().0.len(), whole.len());
    }
    let mut bytes = good.clone();
    (bytes[40], bytes[4096 + 40]) = (!bytes[40], !bytes[4096 + 40]);
    assert!(matches!(look(&bytes), Err(Error::Damaged(_))));
    // One of the texts. It is in the log too, which comes first, and later in the index.
    let mut bytes = good.clone();
    let at = (0..bytes.len()).filter(|&n| bytes[n..].starts_with(b"of geese")).nth(1).unwrap();
    bytes[at] = b'O';
    let (found, left) = look(&bytes).unwrap();
    assert_eq!((found.len(), left), (whole.len() - 1, [2, 3, 1]));
    // The end of the file is missing, or something else follows it.
    let used = good.len();
    for cut in [1, 64, 65, 5000, 100_000] {
        _ = look(&good[..used - cut]);
    }
    assert_eq!(look(&[&good[..], &[7; 100_000]].concat()).unwrap().0.len(), whole.len());
    // Bits that flip anywhere but in the empty log.
    let mut n = 1_u64;
    let end = good.len() as u64;
    let parts = [0..300, 4096..4396, end - 70_000..end];
    for _ in 0..300 {
        n = n.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let part = &parts[(n >> 20) as usize % 3];
        let at = part.start + (n >> 33) % (part.end - part.start);
        let mut bytes = good.clone();
        bytes[at as usize] ^= 1 << ((n >> 25) & 7);
        _ = look(&bytes);
    }
    fs::remove_dir_all(path.parent().unwrap()).unwrap();
}
