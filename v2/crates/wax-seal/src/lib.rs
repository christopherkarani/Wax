//! Seals the files that Wax puts in a shared folder. Whoever keeps the folder sees how many files
//! there are, about how large they are and when they came, and nothing of what is in them. Nobody can
//! change a file, or give it the name of another, without that being noticed.
//!
//! All of it hangs on a [`Code`], which the user takes from one device to another. The cipher is
//! XChaCha20-Poly1305. Every folder has a key of its own, made from the code and the id of the folder.

use chacha20poly1305::{
    XChaCha20Poly1305, XNonce,
    aead::{Aead, KeyInit, Payload},
};
use hkdf::Hkdf;
use sha2::{Digest, Sha256};
use std::fmt;

const MAGIC: &[u8; 8] = b"WAXSEAL1";
const NONCE: usize = 24;
const TAG: usize = 16;
/// The size of every file is a multiple of this, so that it does not say how long a text is.
const BLOCK: usize = 4096;
/// Without letters that are easily taken for a digit or for one another.
const LETTERS: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
/// 128 bits that nobody can guess, and 12 to notice a mistake in typing them.
const LONG: usize = 28;

/// What it takes to read a shared folder. Write it as text for the user to keep: seven groups of four
/// letters and digits.
#[derive(Clone, PartialEq, Eq)]
pub struct Code([u8; 16]);

impl Code {
    #[allow(clippy::new_without_default, reason = "every new one is different")]
    pub fn new() -> Self {
        let mut code = [0; 16];
        getrandom::fill(&mut code).expect("the system gives random numbers");
        Self(code)
    }
    pub fn from_bytes(bytes: [u8; 16]) -> Self {
        Self(bytes)
    }
    pub fn bytes(&self) -> &[u8; 16] {
        &self.0
    }

    /// Reads a code as a person may have typed it. `None` if there is a mistake in it.
    pub fn parse(text: &str) -> Option<Self> {
        let (mut all, mut long) = (0u128, 0);
        let mut check = 0;
        for c in text.chars().filter(|c| !c.is_whitespace() && !matches!(c, '-' | '–' | '—')) {
            let c = match c.to_ascii_uppercase() {
                'O' => '0',
                'I' | 'L' => '1',
                c => c,
            };
            let value = LETTERS.iter().position(|&l| l as char == c)? as u32;
            match long {
                // 25 letters have 125 of the bits. The next one has the last three, and begins the rest.
                0..25 => all = all << 5 | value as u128,
                25 => (all, check) = (all << 3 | (value >> 2) as u128, value & 3),
                26..LONG => check = check << 5 | value,
                _ => return None,
            }
            long += 1;
        }
        let code = Self(all.to_be_bytes());
        (long == LONG && check == code.check()).then_some(code)
    }

    /// Where a Wax server keeps the files of whoever has this code. It says nothing about the code.
    pub fn place(&self) -> [u8; 16] {
        self.derive(b"wax server 1: place")
    }
    /// What shows a Wax server that somebody has this code. With it, files can be deleted, but not read.
    pub fn token(&self) -> [u8; 32] {
        self.derive(b"wax server 1: token")
    }
    fn derive<const LONG: usize>(&self, what: &[u8]) -> [u8; LONG] {
        let mut made = [0; LONG];
        Hkdf::<Sha256>::new(None, &self.0).expand(what, &mut made).expect("that is short");
        made
    }

    fn check(&self) -> u32 {
        let d = Sha256::new().chain_update("wax code").chain_update(self.0).finalize();
        (d[0] as u32) << 4 | d[1] as u32 >> 4
    }
}
impl fmt::Display for Code {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (all, check) = (u128::from_be_bytes(self.0), self.check());
        for i in 0..LONG {
            let value = match i {
                0..25 => (all >> (123 - 5 * i)) as u32,
                25 => (all as u32 & 7) << 2 | check >> 10,
                _ => check >> (5 * (LONG - 1 - i)),
            };
            if i > 0 && i % 4 == 0 {
                f.write_str("-")?;
            }
            write!(f, "{}", LETTERS[value as usize & 31] as char)?;
        }
        Ok(())
    }
}
/// It does not belong in a log.
impl fmt::Debug for Code {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Code(…)")
    }
}

/// What something comes to if it is put through SHA-256 together with an id. Nobody can choose either so that a certain
/// result comes out.
pub fn digest(what: &str, id: &[u8; 16]) -> [u8; 32] {
    Sha256::new().chain_update("wax id").chain_update(id).chain_update(what).finalize().into()
}

/// Seals and opens the files of one folder.
pub struct Seal {
    cipher: XChaCha20Poly1305,
    proof: [u8; 16],
}

/// Why a file cannot be opened.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Broken {
    /// It is not one of ours, or a later version made it.
    Unknown,
    /// Not all of it is there yet, something changed it, or it was sealed with another code.
    Damaged,
}

/// How many of the first bytes of a file tell it from every other one, also of the same name.
pub const MARK: usize = MAGIC.len() + NONCE;

impl Seal {
    pub fn new(code: &Code, folder: &[u8; 16]) -> Self {
        let from = Hkdf::<Sha256>::new(Some(folder), &code.0);
        let (mut key, mut proof) = ([0; 32], [0; 16]);
        from.expand(b"wax shared folder 1: key", &mut key).expect("32 bytes are few");
        from.expand(b"wax shared folder 1: proof", &mut proof).expect("16 bytes are few");
        Self { cipher: XChaCha20Poly1305::new(&key.into()), proof }
    }

    /// The same for everybody who has the right code. Anybody may see it: it says nothing about the code.
    pub fn proof(&self) -> [u8; 16] {
        self.proof
    }

    /// The file to write under this name.
    pub fn close(&self, name: &str, what: &[u8]) -> Vec<u8> {
        let mut nonce = [0; NONCE];
        getrandom::fill(&mut nonce).expect("the system gives random numbers");
        let around = MAGIC.len() + NONCE + TAG;
        let size = (around + what.len() + 1).next_multiple_of(BLOCK);
        let mut msg = Vec::with_capacity(size - around);
        msg.extend_from_slice(what);
        msg.push(1);
        msg.resize(size - around, 0);
        let sealed = self.cipher.encrypt(&XNonce::from(nonce), Payload { msg: &msg, aad: name.as_bytes() });
        [MAGIC, &nonce[..], &sealed.expect("it is far from too long")].concat()
    }

    /// What is in a file with this name.
    pub fn open(&self, name: &str, file: &[u8]) -> Result<Vec<u8>, Broken> {
        // A file that is still on its way may have any beginning.
        if file.len() < BLOCK || !file.len().is_multiple_of(BLOCK) {
            return Err(Broken::Damaged);
        }
        let file = file.strip_prefix(MAGIC).ok_or(Broken::Unknown)?;
        let (nonce, msg) = file.split_first_chunk::<NONCE>().ok_or(Broken::Damaged)?;
        let opened = self.cipher.decrypt(&XNonce::from(*nonce), Payload { msg, aad: name.as_bytes() });
        let mut what = opened.map_err(|_| Broken::Damaged)?;
        let end = what.iter().rposition(|&b| b != 0).ok_or(Broken::Damaged)?;
        what.truncate(end);
        Ok(what)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_code_survives_being_typed() {
        for i in 0..500u128 {
            let code = if i == 0 { Code([0; 16]) } else { Code::new() };
            let text = code.to_string();
            assert_eq!(text.len(), 34);
            assert_eq!(Code::parse(&text), Some(code.clone()));
            let typed = text.to_lowercase().replace('-', " ").replace('0', "o").replace('1', "l");
            assert_eq!(Code::parse(&typed), Some(code));
        }
        assert_eq!(Code([255; 16]).to_string(), "ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZXZ4");
        assert_eq!(format!("{:?}", Code::new()), "Code(…)");
    }

    #[test]
    fn a_server_is_told_the_same_by_everyone_with_the_code() {
        let hex = |b: &[u8]| b.iter().map(|b| format!("{b:02x}")).collect::<String>();
        // Files are kept under these, so they must never change.
        let code = Code([1; 16]);
        assert_eq!(hex(&code.place()), "b0704d0b6c66b63863658afe6db37c74");
        assert_eq!(hex(&code.token()), "379967fe6e03fb7f503ecd51b7bc06abace639fe7bce8bc71328ce8fd8437b63");
        assert_ne!(Code([2; 16]).place(), code.place());
    }

    #[test]
    fn a_mistake_in_a_code_is_noticed() {
        let text = Code::new().to_string();
        assert_eq!(Code::parse(""), None);
        assert_eq!(Code::parse(&text[1..]), None);
        assert_eq!(Code::parse(&(text.clone() + "0")), None);
        assert_eq!(Code::parse(&text.replace('-', "U")), None);
        // A wrong letter gets through once in 4,096 times.
        let wrong = (0..text.len()).filter(|&i| &text[i..=i] != "-").flat_map(|i| {
            let text = &text;
            LETTERS
                .iter()
                .map(move |&l| format!("{}{}{}", &text[..i], l as char, &text[i + 1..]))
                .filter(move |t| t != text)
        });
        assert!(wrong.filter(|t| Code::parse(t).is_some()).count() < 5);
    }

    #[test]
    fn only_the_same_code_folder_and_name_open_a_file() {
        let (code, folder) = (Code::new(), [7; 16]);
        let seal = Seal::new(&code, &folder);
        for long in [0, 1, 4046, 4047, 4048, 4049, 100_000] {
            let what: Vec<u8> = (0..long).map(|i| (i % 3) as u8).collect();
            let file = seal.close("a", &what);
            assert_eq!(file.len(), (long as usize + 49).next_multiple_of(4096));
            assert_eq!(seal.open("a", &file).as_ref(), Ok(&what));
            assert_eq!(seal.open("b", &file), Err(Broken::Damaged));
            assert_eq!(Seal::new(&code, &[8; 16]).open("a", &file), Err(Broken::Damaged));
            assert_eq!(Seal::new(&Code::new(), &folder).open("a", &file), Err(Broken::Damaged));
            assert_ne!(seal.close("a", &what), file);
        }
        assert_eq!(seal.proof(), Seal::new(&code, &folder).proof());
        assert_ne!(seal.proof(), Seal::new(&code, &[8; 16]).proof());
        assert_ne!(seal.proof(), Seal::new(&Code::new(), &folder).proof());
    }

    #[test]
    fn a_changed_file_is_noticed() {
        let seal = Seal::new(&Code::new(), &[0; 16]);
        let file = seal.close("a", b"something");
        for at in (0..file.len()).step_by(5).chain([8, 31, 32, 4095]) {
            let mut f = file.clone();
            f[at] ^= 1;
            let why = if at < 8 { Broken::Unknown } else { Broken::Damaged };
            assert_eq!(seal.open("a", &f), Err(why));
        }
        for end in [0, 7, 40, 4095] {
            assert_eq!(seal.open("a", &file[..end]), Err(Broken::Damaged));
        }
        assert_eq!(seal.open("a", &[&file[..], &[0; 4096]].concat()), Err(Broken::Damaged));
    }
}
