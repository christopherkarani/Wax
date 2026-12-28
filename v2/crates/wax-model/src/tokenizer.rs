//! BERT's uncased word-piece tokenizer.

use std::collections::HashMap;
use unicode_normalization::UnicodeNormalization;
use unicode_properties::{GeneralCategory as G, GeneralCategoryGroup, UnicodeGeneralCategory};

pub const UNKNOWN: u16 = 100;
pub const START: u16 = 101;
pub const END: u16 = 102;
/// Longer words become one unknown piece, as in the original tokenizer.
const LONGEST_WORD: usize = 100;

/// A piece and the bytes of the original text it came from.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Piece {
    pub id: u16,
    pub start: u32,
    pub end: u32,
}

pub struct Tokenizer {
    first: HashMap<Box<str>, u16>,
    rest: HashMap<Box<str>, u16>,
    names: Vec<Box<str>>,
    longest: usize,
}

impl Tokenizer {
    /// `vocab` lists one piece per line. The line number is the piece's ID.
    pub fn new(vocab: &str) -> Self {
        let mut t = Self { first: HashMap::new(), rest: HashMap::new(), names: Vec::new(), longest: 0 };
        for (id, line) in vocab.lines().enumerate() {
            let line = line.trim_end();
            t.names.push(line.into());
            t.longest = t.longest.max(line.len());
            match line.strip_prefix("##") {
                Some(rest) if !rest.is_empty() => t.rest.insert(rest.into(), id as u16),
                _ => t.first.insert(line.into(), id as u16),
            };
        }
        t
    }

    pub fn len(&self) -> usize {
        self.names.len()
    }
    pub fn is_empty(&self) -> bool {
        self.names.is_empty()
    }
    pub fn name(&self, id: u16) -> &str {
        self.names.get(id as usize).map_or("[UNK]", |n| n)
    }

    /// Whether a piece has a letter or digit, and is not only a sign such as a comma.
    pub fn is_word(&self, id: u16) -> bool {
        self.name(id).chars().any(char::is_alphanumeric)
    }

    /// Splits text into pieces, without the start and end markers.
    ///
    /// # Panics
    /// If the text is 4 GB or more.
    pub fn pieces(&self, text: &str) -> Vec<Piece> {
        assert!(u32::try_from(text.len()).is_ok(), "a text of 4 GB or more");
        let mut out = Vec::with_capacity(text.len() / 4 + 4);
        let mut word = Word::default();
        for (at, c) in text.char_indices() {
            let end = at + c.len_utf8();
            if c == '\0' || c == '\u{FFFD}' || is_control(c) {
                continue;
            }
            if is_space(c) {
                self.flush(&mut word, &mut out);
                continue;
            }
            if is_cjk(c) {
                self.flush(&mut word, &mut out);
                // Some of these are only another way to write a more common one.
                c.nfd().for_each(|c| word.push(c, at, end));
                self.flush(&mut word, &mut out);
                continue;
            }
            if c.is_ascii() {
                if c.is_ascii_punctuation() {
                    self.flush(&mut word, &mut out);
                    word.push(c, at, end);
                    self.flush(&mut word, &mut out);
                } else {
                    word.push(c.to_ascii_lowercase(), at, end);
                }
                continue;
            }
            for c in std::iter::once(c).nfd().filter(|&c| !is_mark(c)).flat_map(char::to_lowercase) {
                if is_punctuation(c) {
                    self.flush(&mut word, &mut out);
                    word.push(c, at, end);
                    self.flush(&mut word, &mut out);
                } else {
                    word.push(c, at, end);
                }
            }
        }
        self.flush(&mut word, &mut out);
        out
    }

    /// Matches the longest known piece again and again until the word is used up.
    fn flush(&self, word: &mut Word, out: &mut Vec<Piece>) {
        if word.text.is_empty() {
            return;
        }
        let whole = Piece { id: UNKNOWN, start: word.spans[0].1, end: word.spans[word.spans.len() - 1].2 };
        let keep = out.len();
        if word.spans.len() > LONGEST_WORD {
            out.push(whole);
        } else {
            let mut from = 0;
            while from < word.spans.len() {
                let start = word.spans[from].0 as usize;
                let map = if from == 0 { &self.first } else { &self.rest };
                let found = (from + 1..=word.spans.len()).rev().find_map(|to| {
                    let end = word.spans.get(to).map_or(word.text.len(), |s| s.0 as usize);
                    if end - start > self.longest {
                        return None;
                    }
                    map.get(&word.text[start..end]).map(|&id| (to, id))
                });
                let Some((to, id)) = found else {
                    out.truncate(keep);
                    out.push(whole);
                    break;
                };
                out.push(Piece { id, start: word.spans[from].1, end: word.spans[to - 1].2 });
                from = to;
            }
        }
        word.text.clear();
        word.spans.clear();
    }
}

#[derive(Default)]
struct Word {
    text: String,
    /// For each letter: where it starts in `text`, and the bytes of the original it came from.
    spans: Vec<(u32, u32, u32)>,
}
impl Word {
    fn push(&mut self, c: char, start: usize, end: usize) {
        self.spans.push((self.text.len() as u32, start as u32, end as u32));
        self.text.push(c);
    }
}

fn is_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r') || (!c.is_ascii() && c.is_whitespace())
}
fn is_control(c: char) -> bool {
    if matches!(c, '\t' | '\n' | '\r') {
        return false;
    }
    if c.is_ascii() {
        return c.is_ascii_control();
    }
    c.general_category_group() == GeneralCategoryGroup::Other
}
fn is_mark(c: char) -> bool {
    !c.is_ascii() && c.general_category() == G::NonspacingMark
}
fn is_punctuation(c: char) -> bool {
    c.is_ascii_punctuation() || c.general_category_group() == GeneralCategoryGroup::Punctuation
}
fn is_cjk(c: char) -> bool {
    matches!(c as u32,
        0x4E00..=0x9FFF | 0x3400..=0x4DBF | 0x20000..=0x2A6DF | 0x2A700..=0x2B73F
        | 0x2B740..=0x2B81F | 0x2B920..=0x2CEAF | 0xF900..=0xFAFF | 0x2F800..=0x2FA1F)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn toy() -> Tokenizer {
        Tokenizer::new("[PAD]\nun\n##aff\n##able\n!\ncafe\n中\na\n##b")
    }

    #[test]
    fn pieces_point_back_at_the_original_text() {
        let t = toy();
        let text = "Unaffable!  CAFÉ 中a";
        let got: Vec<(u16, &str)> =
            t.pieces(text).iter().map(|p| (p.id, &text[p.start as usize..p.end as usize])).collect();
        assert_eq!(got, [(1, "Un"), (2, "aff"), (3, "able"), (4, "!"), (5, "CAFÉ"), (6, "中"), (7, "a")]);
    }

    #[test]
    fn a_word_with_no_match_or_too_long_is_one_unknown_piece() {
        let t = toy();
        assert_eq!(
            t.pieces("unx a"),
            [Piece { id: UNKNOWN, start: 0, end: 3 }, Piece { id: 7, start: 4, end: 5 }]
        );
        let long = "a".repeat(101);
        assert_eq!(t.pieces(&long), [Piece { id: UNKNOWN, start: 0, end: 101 }]);
        assert!(t.pieces(" \n\t\u{200b}").is_empty());
    }

    /// The real word list, from Wax 1.
    fn real() -> Tokenizer {
        let path = "/../../../Sources/WaxBertTokenizer/Resources/bert_tokenizer_vocab.txt";
        Tokenizer::new(&std::fs::read_to_string([env!("CARGO_MANIFEST_DIR"), path].concat()).unwrap())
    }

    #[test]
    fn every_character_is_split_as_it_always_was() {
        let t = real();
        let ids: Vec<u8> = ('\0'..=char::MAX)
            .flat_map(|c| t.pieces(&format!("a{c}b {c}")).into_iter().map(|p| p.id).chain([0]))
            .flat_map(u16::to_le_bytes)
            .collect();
        // If this fails, a compiler or library now treats some letters differently, and saved codes
        // no longer match new ones: change `READING` in model.rs.
        assert_eq!(wax_core::checksum(&ids), 0xB2335DFCE29A18F6);
    }

    #[test]
    fn rare_forms_of_common_characters_are_the_common_one() {
        let t = real();
        let name = |s: &str| t.pieces(s).iter().map(|p| t.name(p.id).to_owned()).collect::<Vec<_>>();
        assert_eq!(name("\u{F963}\u{FA19}"), ["北", "神"]);
    }
}
