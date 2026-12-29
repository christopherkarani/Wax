//! Keeping passwords and keys out of what is saved without anybody asking for it.
//!
//! This goes by names, such as `password=`, by commands that take a password, and by how
//! well-known keys look. What it finds is a matter of judgement: a secret in the middle of a
//! sentence may stay, and a harmless word after `token:` may go.
//!
//! Everything here takes time in proportion to the text, whatever is in it, because agents write
//! long texts and nobody looks at them before they get here.

use regex::Regex;
use std::{ops::Range, sync::LazyLock};

/// What stands where a secret was.
const GONE: &str = "[redacted]";
/// Nothing that belongs to one secret is longer, except for a block with a key in it. In bytes.
const LONGEST: usize = 4096;

/// A text without what is between `<private>` and `</private>`, and with [`GONE`] in place of what
/// looks like a password or a key. If a `<private>` is not closed, nothing after it is kept.
/// Whether there seems to be a password or a key in a text, or something else that nobody should see. This knows how
/// many of them look, but not all.
pub fn has_secrets(text: &str) -> bool {
    without_secrets(text.to_owned()) != text
}

pub(crate) fn without_secrets(text: String) -> String {
    let text = without_private(text);
    let mut found = Vec::new();
    named(&text, &mut found);
    commands(&text, &mut found);
    known(&text, &mut found);
    if found.is_empty() {
        return text;
    }
    found.sort_unstable_by_key(|r| (r.start, r.end));
    let (mut kept, mut at) = (String::with_capacity(text.len()), 0);
    for r in found {
        if r.start >= at {
            kept += &text[at..r.start];
            kept += GONE;
        }
        at = at.max(r.end);
    }
    kept + &text[at..]
}

fn without_private(text: String) -> String {
    static TAG: LazyLock<Regex> = LazyLock::new(|| regex("(?i)<(/?)private>"));
    let (mut kept, mut from) = (String::new(), Some(0));
    for tag in TAG.captures_iter(&text) {
        let whole = tag.get_match();
        match from {
            Some(f) if tag[1].is_empty() => {
                kept += &text[f..whole.start()];
                from = None;
            }
            None if !tag[1].is_empty() => from = Some(whole.end()),
            _ => {}
        }
    }
    match from {
        Some(0) => text,
        Some(f) => kept + &text[f..],
        None => kept,
    }
}

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("the patterns here are right")
}

/// How a secret is called.
#[derive(Clone, Copy, PartialEq)]
enum Name {
    /// Something that people think up, so it may be a word.
    Password,
    /// Something that a computer makes up.
    Key,
}

/// Finds what is given to a name, such as in `password: x`, `"apiKey": "x"` or `--token x`.
fn named(text: &str, found: &mut Vec<Range<usize>>) {
    static NAMES: LazyLock<Regex> = LazyLock::new(|| {
        let keys = "secret|token|credentials?|(?:api|auth|access|private|secret|encryption)[ _-]?key";
        regex(&format!("(?i)(password|passwd|passphrase|passcode|pass|pwd)|{keys}"))
    });
    for m in NAMES.captures_iter(text) {
        let (whole, name) = (m.get_match(), if m.get(1).is_some() { Name::Password } else { Name::Key });
        let part = |b: u8| b.is_ascii_alphanumeric() || b == b'_' || b == b'-';
        let before = text.as_bytes()[..whole.start()].iter().rev().take(64).take_while(|b| part(**b)).count();
        let after = text.as_bytes()[whole.end()..].iter().take(64).take_while(|b| part(**b)).count();
        let word = &text[whole.start() - before..whole.end() + after];
        let (front, back) = (&word[..before], &word[word.len() - after..]);
        let short = matches!(&*whole.as_str().to_ascii_lowercase(), "pass" | "pwd");
        if (short && !front.is_empty() && !front.ends_with(['_', '-'])) || !names_a_value(word, back) {
            continue;
        }
        let rest = whole.end() + after;
        let Some((sign, at)) = sign(text, rest, whole.start() - before) else { continue };
        let Some((value, quoted)) = value(text, at) else { continue };
        let given = Given { name, word, sign, value: &text[value.clone()], quoted, short };
        if given.is_secret() {
            let phrase = whole.as_str().eq_ignore_ascii_case("passphrase") && !quoted && sign == Sign::Colon;
            let end = match phrase {
                // Several words are the point of it.
                true => value.start + up_to(&text[value.start..], |c| c == '\n'),
                false => value.end,
            };
            found.push(value.start..end);
        }
    }
}

/// Whether a word with the name of a secret in it is about the secret itself, and not about where
/// it is or how long. `back` is what comes after the name.
fn names_a_value(word: &str, back: &str) -> bool {
    if back.is_empty() || back.len() < 3 && back.bytes().all(|b| b.is_ascii_digit()) {
        return true;
    }
    let is_variable = !word.bytes().any(|b| b.is_ascii_lowercase()) && back.starts_with('_');
    let about = [
        "LIMIT", "COUNT", "FILE", "PATH", "DIR", "NAME", "URL", "URI", "ID", "TTL", "EXPIRY", "EXPIRES",
        "LENGTH", "TYPE", "FIELD", "ENV", "BUDGET", "SIZE", "REGEX", "PATTERN", "HEADER", "MIN", "MAX",
    ];
    is_variable && !back.rsplit('_').next().is_some_and(|last| about.contains(&last))
}

/// What stands between a name and its value.
#[derive(Clone, Copy, PartialEq)]
enum Sign {
    /// `=` with nothing around it, `=>` or `:=`.
    Equals,
    /// `=` with spaces around it.
    SpacedEquals,
    Colon,
    /// `==` or `===`.
    Compares,
    /// `--password x`
    Space,
    /// `| password | x |`
    Table,
    /// `the password is x`
    Is,
}

/// The sign after a name that ends at `at`, and where the value may begin.
fn sign(text: &str, at: usize, start: usize) -> Option<(Sign, usize)> {
    let skip = |at: usize, what: &[char]| at + text[at..].len() - text[at..].trim_start_matches(what).len();
    // In JSON the name is in quotes, perhaps within another text, and in Markdown it may be bold.
    let closed = skip(at, &['\\']);
    let closed = skip(closed, &['"', '\'', '`', '*']);
    let spaced = skip(closed, &[' ', '\t']);
    let rest = &text[spaced..];
    let signs = [
        ("===", Sign::Compares),
        ("==", Sign::Compares),
        (":=", Sign::Equals),
        ("=>", Sign::Equals),
        ("=", if spaced > closed { Sign::SpacedEquals } else { Sign::Equals }),
        ("::", Sign::Is),
        (":", Sign::Colon),
        ("|", Sign::Table),
        ("is ", Sign::Is),
    ];
    if let Some((s, sign)) = signs.into_iter().find(|(s, _)| rest.starts_with(s)) {
        let cell = || text[..start].trim_end_matches([' ', '*', '`']).ends_with('|');
        if s == "::" || (s == "is " && spaced == closed) || (sign == Sign::Table && !cell()) {
            return None;
        }
        let mut at = skip(spaced + s.len(), &['*']);
        at = skip(at, &[' ', '\t']);
        // On the next line, if there is nothing else there.
        if sign == Sign::Colon && text[at..].starts_with(['\n', '\r']) {
            let next = skip(at, &['\r', '\n', ' ', '\t']);
            let line = text[next..].lines().next().unwrap_or("");
            if line.contains(char::is_whitespace) || line.len() < 6 || !looks_random(line) {
                return None;
            }
            at = next;
        }
        return Some((sign, skip(at, &['*'])));
    }
    // An option of a command, whose value may be on the next line after a backslash.
    let gap = skip(at, &[' ', '\t', '\\', '\n', '\r']);
    (text[start..].starts_with('-') && closed == at && gap > at && !text[at..gap].starts_with(['\n', '\r']))
        .then_some((Sign::Space, gap))
}

/// The value that begins at `at`, and whether it is in quotes.
fn value(text: &str, at: usize) -> Option<(Range<usize>, bool)> {
    let rest = &text[at..];
    let quote = rest.chars().next().filter(|c| matches!(c, '"' | '\'' | '`'));
    if let Some(q) = quote {
        let mut escaped = false;
        for (i, c) in rest.char_indices().skip(1).take_while(|(i, _)| *i < LONGEST) {
            match c {
                _ if escaped => escaped = false,
                '\\' => escaped = true,
                c if c == q => return Some((at..at + i + 1, true)),
                _ => {}
            }
        }
    }
    let from = quote.map_or(0, char::len_utf8);
    let end = from + word(&rest[from..]);
    (end > from).then_some((at..at + end, false))
}

/// How much of a text there is before some character, or before what one secret may be long.
fn up_to(text: &str, end: impl Fn(char) -> bool) -> usize {
    text.char_indices().find(|(i, c)| end(*c) || *i >= LONGEST).map_or(text.len(), |(i, _)| i)
}

/// How long the word is that a text begins with. A quote ends it, unless more of it follows.
fn word(text: &str) -> usize {
    let mut chars = text.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        let ends = |c: char| c.is_whitespace() || "\"',;:)}]>".contains(c);
        let quote_ends = matches!(c, '"' | '\'' | '`') && chars.peek().is_none_or(|(_, next)| ends(*next));
        if c.is_whitespace() || quote_ends || i >= LONGEST {
            return i;
        }
    }
    text.len()
}

/// Letters together with digits or signs, as in what a computer or a careful person thinks up.
fn looks_random(value: &str) -> bool {
    let value = value.trim_matches(|c: char| ".,;:!?*`\"')(".contains(c));
    let letters = value.chars().any(char::is_alphabetic);
    value.len() >= 6 && letters && value.chars().any(|c| !c.is_alphabetic() && !"-'’/.".contains(c))
}

struct Given<'a> {
    name: Name,
    /// The whole word that the name is part of.
    word: &'a str,
    sign: Sign,
    value: &'a str,
    quoted: bool,
    /// The name is only `pass` or `pwd`, which also mean something else.
    short: bool,
}
impl Given<'_> {
    fn is_secret(&self) -> bool {
        let inner = if self.quoted { &self.value[1..self.value.len() - 1] } else { self.value };
        let around = |c: char| ",;*`\"'\\".contains(c);
        let bare = inner.trim_start_matches(around).trim_end_matches(|c| around(c) || ".)!?}".contains(c));
        if bare.is_empty()
            || inner.starts_with(GONE)
            || stands_for_one(bare)
            || (!self.quoted && is_code(bare, self.sign))
        {
            return false;
        }
        let letters = bare.chars().all(|c| c.is_alphabetic() || "-'’/.".contains(c));
        if self.names_itself(bare) {
            return false;
        }
        let digits = bare.bytes().all(|b| b.is_ascii_digit() || b",._".contains(&b));
        if letters && !self.quoted && is_plain_word(bare) {
            return false;
        }
        if self.short && !self.word.contains(['_', '-']) {
            // `PWD=/tmp`, `pass: 12, fail: 0`
            return looks_random(bare) && !bare.starts_with(['/', '~', '.', '$']);
        }
        // A name of several words comes from a settings file, and not from a sentence.
        let setting = self.word.trim_start_matches('-').contains(['_', '-']);
        match self.sign {
            Sign::Compares => self.quoted,
            Sign::Table | Sign::Is => looks_random(bare),
            // `--credentials /etc/keys.json`
            _ if letters && self.name == Name::Key && bare.starts_with(['/', '~', '.']) => false,
            _ if self.quoted => true,
            _ if digits => self.name == Name::Password || bare.len() > 7,
            Sign::Space => !bare.starts_with(['-', '|', '&', ';', '<', '>', '\\']),
            _ if !letters || self.name == Name::Password || setting => true,
            // `token: abc` in a sentence or a declaration, `token = value` in a program.
            sign => sign == Sign::Equals,
        }
    }
}

impl Given<'_> {
    /// Whether the value is only a name again, as in `password=password` and `api_key: "my_api_key"`.
    fn names_itself(&self, value: &str) -> bool {
        let (word, value) = (self.word.to_ascii_lowercase(), value.to_ascii_lowercase());
        let is_name = value.bytes().all(|b| b.is_ascii_lowercase() || b"_-".contains(&b));
        let names = ["password", "passwd", "secret", "token", "credential", "key"];
        let has_name = value.split(['_', '-']).any(|v| names.contains(&v.trim_end_matches('s')));
        is_name && (value == word.trim_start_matches('-') || has_name)
    }
}

/// Whether a value only says where the secret would be: `<token>`, `$TOKEN`, `${{ x }}`, `***`.
fn stands_for_one(value: &str) -> bool {
    let name = |v: &str| !v.is_empty() && v.bytes().all(|b| b.is_ascii_uppercase() || b == b'_');
    value.starts_with(['<', '{', '['])
        || value.contains("${")
        || value.starts_with("$(")
        || value.starts_with("%(")
        || value
            .strip_prefix('$')
            .is_some_and(|v| name(v) || v.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'))
        || value.chars().all(|c| "*.•xX-_#…".contains(c))
        || value.to_ascii_lowercase().starts_with("your")
}

/// Whether a value is a piece of a program that gets the secret from somewhere: `useToken()`,
/// `process.env.TOKEN`, `args[0]`.
fn is_code(value: &str, sign: Sign) -> bool {
    let start = value.trim_start_matches(['&', '!', '@']);
    let name = start.bytes().take_while(|b| b.is_ascii_alphanumeric() || b"_$.".contains(b)).count();
    let (name, rest) = start.split_at(name);
    if !name.starts_with(|c: char| c.is_ascii_alphabetic() || "_$".contains(c)) {
        return false;
    }
    let path = name.contains('.') && !name.ends_with('.') && !name.bytes().any(|b| b.is_ascii_digit());
    // A password may have a bracket in it too, but hardly one that closes. The rest of a call may
    // also be in the next words.
    let goes_on = rest.len() == 1 || rest.ends_with(',') || sign == Sign::SpacedEquals;
    let call = rest.starts_with('(') && (rest.contains(')') || goes_on)
        || rest.starts_with('[') && (rest.contains(']') || rest[1..].starts_with(['"', '\'']) || goes_on)
        || rest.starts_with("->")
        || rest.starts_with('<') && rest.contains('>');
    call || (path && (rest.is_empty() || rest.starts_with(['?', ';', ',', ')', '\\'])))
}

/// Words that say something about a secret, or what type it has.
fn is_plain_word(value: &str) -> bool {
    const WORDS: &str = " null nil none true false undefined string str text bool boolean int integer number any \
        unknown void object bytes data required optional missing invalid valid expired empty hidden wrong \
        same new old needed set unset flag option argument arg parameter param value values field variable header \
        name type is are was were be been has have must should can cannot could will would may might not no yes and \
        or to for in on at of by from with without if when where while then than that this these those it its the a \
        an as so but instead before after until unless because only just always never also see use uses used using \
        do does did get gets make makes your my our their his her ";
    let value = value.to_lowercase();
    WORDS.split(' ').any(|w| !w.is_empty() && w == value) || value.starts_with("option<")
}

/// Finds what commands take as a password in another way.
fn commands(text: &str, found: &mut Vec<Range<usize>>) {
    /// Up to where the same line, or the next command in it, begins. Ends of lines after a backslash
    /// do not count.
    static LINES: LazyLock<Regex> = LazyLock::new(|| {
        regex(r"(?i)\b(?:curl|mysql|mariadb|sshpass|redis-cli|docker|podman|psql|smbclient)")
    });
    static CURL: LazyLock<Regex> = LazyLock::new(|| {
        regex(r#"\s(?:-[A-Za-z]{0,10}[uU]\s*|--(?:proxy-)?user(?:=|(?:\s|\\\n)+))(["']?)[^\s:"']+:"#)
    });
    static MYSQL: LazyLock<Regex> = LazyLock::new(|| regex(r"\s-p"));
    static PASS: LazyLock<Regex> = LazyLock::new(|| regex(r"\s-p\s*"));
    static LOGIN: LazyLock<Regex> = LazyLock::new(|| regex(r"\slogin\s(?:.*?\s)??-p\s+"));
    static REDIS: LazyLock<Regex> = LazyLock::new(|| regex(r"\s-a\s+"));
    let mut starts = LINES.find_iter(text).peekable();
    while let Some(m) = starts.next() {
        let next = starts.peek().map_or(text.len(), |n| n.start());
        let mut end = m.end();
        for line in text[m.end()..next].split_inclusive('\n') {
            end += line.len();
            if !line.trim_end_matches(['\n', '\r']).ends_with('\\') {
                break;
            }
        }
        let rest = &text[m.end()..end];
        let by = match &*m.as_str().to_ascii_lowercase() {
            "curl" => &CURL,
            "mysql" | "mariadb" => &MYSQL,
            "sshpass" => &PASS,
            "docker" | "podman" => &LOGIN,
            "redis-cli" => &REDIS,
            _ => continue,
        };
        for c in by.captures_iter(rest) {
            let at = m.end() + c.get_match().end();
            let quote = c.get(1).map_or("", |q| q.as_str());
            if !quote.is_empty() {
                // The name and the password are in quotes together.
                found.push(at..at + up_to(&text[at..end], |c| c == '\n' || quote.starts_with(c)));
            } else if !text[at..].starts_with(char::is_whitespace)
                && let Some((value, _)) = value(text, at)
            {
                found.push(value);
            }
        }
    }
}

/// Finds what can only be a secret by the look of it.
fn known(text: &str, found: &mut Vec<Range<usize>>) {
    static KEYS: LazyLock<Regex> = LazyLock::new(|| {
        let all = [
            r"\bsk-[A-Za-z0-9_-]{16,}",
            r"\b[srp]k_(?:live|test)_[A-Za-z0-9]{10,}",
            r"\bwhsec_[A-Za-z0-9+/=]{16,}",
            r"\bgh[pousr]_[A-Za-z0-9]{20,}",
            r"\bgithub_pat_[A-Za-z0-9_]{20,}",
            r"\bgl[a-z]{2,5}-[A-Za-z0-9_-]{20,}",
            r"\bxox[abeposr]-[A-Za-z0-9-]{10,}",
            r"\bxapp-[A-Za-z0-9-]{10,}",
            r"\bhooks\.slack\.com/(?:services|workflows)/[A-Za-z0-9/_-]{10,}",
            r"\bdiscord(?:app)?\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]{10,}",
            r"\bA(?:KIA|SIA)[0-9A-Z]{16}\b",
            r"\bAIza[A-Za-z0-9_-]{30,}",
            r"\bya29\.[A-Za-z0-9_-]{20,}",
            r"\bnpm_[A-Za-z0-9]{30,}",
            r"\bpypi-[A-Za-z0-9_-]{30,}",
            r"\bhf_[A-Za-z0-9]{30,}",
            r"\bSG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}",
            r"\bdckr_[a-z]{3}_[A-Za-z0-9_-]{20,}",
            r"\bdop_v1_[a-f0-9]{30,}",
            r"\bshp(?:at|ca|pa|ss)_[a-fA-F0-9]{30,}",
            r"\blin_api_[A-Za-z0-9]{30,}",
            r"\bsbp_[a-f0-9]{30,}",
            r"\bAGE-SECRET-KEY-1[0-9A-Z]{50,}",
            r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]*",
            r"-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|\z)",
        ];
        regex(&all.join("|"))
    });
    /// The secret is in the group.
    static AROUND: LazyLock<[Regex; 3]> = LazyLock::new(|| {
        [
            regex(
                r#"(?i)\bauthorization["'`*]*\s*:\s*["'`*]*\s*(?:bearer|basic|token)\s+([A-Za-z0-9._~+/=-]+)"#,
            ),
            regex(r"(?i)\bbearer\s+([A-Za-z0-9._~+/=-]{16,})"),
            // scheme://user:password@host
            regex(r#"://[^\s:/@"']*:([^\s/"']+)@"#),
        ]
    });
    static PORT: LazyLock<Regex> = LazyLock::new(|| regex(r"^\d{1,5}[?#,;<>()\[\]]"));
    found.extend(KEYS.find_iter(text).map(|m| m.range()));
    for around in &*AROUND {
        let all = around.captures_iter(text).filter_map(|c| c.get(1));
        // What has only small letters is a word, as in `Authorization: Bearer token`, and in
        // http://host:80?mail=a@b there is only a port.
        let secret = all.filter(|m| !PORT.is_match(m.as_str()) && !stands_for_one(m.as_str()));
        found.extend(secret.map(|m| m.range()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[test]
    fn known_cases() {
        #[derive(serde::Deserialize)]
        struct Case {
            name: String,
            input: String,
            expected: String,
        }
        let all: Vec<Case> = serde_json::from_str(include_str!("../tests/secrets.json")).unwrap();
        assert!(all.len() > 50);
        let mut wrong = 0;
        for c in all {
            let got = without_secrets(c.input.clone());
            if got != c.expected {
                println!("{}\n  from {}\n  got  {got}\n  want {}", c.name, c.input, c.expected);
                wrong += 1;
            }
        }
        assert_eq!(wrong, 0);
    }

    #[test]
    fn as_people_and_agents_write_them() {
        // The secret in each is in double brackets. An ellipsis stands for forty letters and digits, so
        // that nobody takes one of these for a real key.
        let secret = [
            "**Password:** ⟦hunter2⟧",
            "- **API key**: ⟦a8f5f167f44f4964e6c998dee827110c⟧",
            "`password`: ⟦`hunter2`⟧",
            "| password | ⟦hunter2⟧ |",
            "| user | ann |\n| password | ⟦hunter2⟧ |",
            "API key: ⟦abcd1234efgh⟧",
            "my api key is ⟦abcd1234efgh⟧ thanks",
            "The password is ⟦hunter2!⟧",
            "pass: ⟦hunter2⟧",
            "pwd: ⟦s3cret!⟧",
            "passphrase: ⟦correct horse battery staple⟧\nnext",
            "password: ⟦hunter⟧",
            "The password:\n⟦hunter2⟧\nThanks",
            "docker login -u ann -p ⟦hunter2⟧ ghcr.io",
            "redis-cli -h cache -a ⟦hunter2⟧ ping",
            "GITHUB_TOKEN_PROD=⟦abcdef⟧",
            "password1=⟦hunter2⟧",
            "if password == ⟦\"hunter2\"⟧:",
            "const apiKey = ⟦\"abc-def\"⟧;",
            "\"client_secret\": ⟦\"a b\"⟧,",
            "stripe ⟦sk_live_…⟧ here",
            "⟦AIza…⟧",
            "⟦glpat-…⟧",
            "⟦npm_…⟧",
            "⟦hf_…⟧",
            "⟦ASIAABCDEFGHIJKLMNOP⟧",
            "⟦SG.….…⟧",
            "⟦eyJ….eyJ….abc-DEF_123⟧",
            "https://⟦hooks.slack.com/services/T000/B000/…⟧",
            "⟦-----BEGIN PGP PRIVATE KEY BLOCK-----\nabc\n-----END PGP PRIVATE KEY BLOCK-----⟧ ok",
            "Header: `Authorization: Bearer ⟦abc.def⟧`",
        ];
        // And nothing here is one.
        let plain = [
            "if (token === null) return",
            "const token = useToken()",
            "let token = response.token;",
            "token: process.env.API_TOKEN",
            "interface User { password: string; token?: string }",
            "MAX_TOKENS=4096 TOKEN_LIMIT=5 PASSWORD_FILE=/run/secrets/db",
            "The secret: always write tests first.",
            "Pass the --token flag to the command.",
            "The password is wrong, and the token is expired.",
            "Set the password: it must have 8 characters.",
            "Use password=$DB_PASSWORD and token=${TOKEN} or api_key=<your key>",
            "tests: 12 pass: 11 fail: 1",
            "PWD=/home/ann",
            "The API key is stored in the keychain.",
            "token: abc in the grammar",
            "password: ********",
            "the tokens: 2000 of them",
            "Here is how to set the token:\n1. Open the page",
            "| password | the one from the vault |",
            "docker run -p 8080:80 nginx",
            "Monkey: banana, keyboard: qwerty, tokenizer: fast",
            "a key insight: this works",
            "'Token': res[\"access\"] and password = request.form['password']",
            "$token = $server->create($_POST, $x)",
            "find(token=token) or connect(api_key=\"my_api_key\", password='password')",
            "api_key: process.env.DATA\\_API\\_KEY,",
            "{\\\"api_key\\\": \\\"$api_key\\\"}",
            "token: `Bearer ${get('TOKEN')}`",
            "certbot --dns-google-credentials /tmp/credentials.json",
        ];
        let mut wrong = 0;
        for t in secret {
            let t = t.replace('…', &"a1B2c3D4e5".repeat(4));
            let (a, rest) = t.split_once('⟦').unwrap();
            let (gone, b) = rest.split_once('⟧').unwrap();
            let (got, want) = (without_secrets(format!("{a}{gone}{b}")), format!("{a}{GONE}{b}"));
            if got != want {
                println!("got  {got:?}\nwant {want:?}");
                wrong += 1;
            }
        }
        for t in plain {
            let got = without_secrets(t.to_owned());
            if got != t {
                println!("got  {got:?}\nwant {t:?}");
                wrong += 1;
            }
        }
        assert_eq!(wrong, 0);
    }

    #[test]
    fn long_texts_stay_whole_and_do_not_take_forever() {
        for text in [
            "The key to this is that nobody passes a secret. ".repeat(40_000),
            "let token = next(&mut tokens); // 'a' \"b\"\n".repeat(40_000),
        ] {
            assert!(without_secrets(text.clone()) == text, "{}", &text[..40]);
        }
        for unit in [
            "curl -s ",
            "password",
            "a:",
            "'\\",
            "\"",
            "mysql -",
            "x=",
            "://",
            "--token ",
            "<private>",
            "://a:b",
            "password=\"",
            "docker login ",
            "bearer ",
            "eyJabcdefghijk.",
            "-----BEGIN PRIVATE KEY-----",
            "| token ",
            "curl -u a:'",
            "secret:\n",
            "passphrase: ",
            "token \\\n",
        ] {
            let start = Instant::now();
            without_secrets(unit.repeat((2 << 20) / unit.len()));
            assert!(start.elapsed().as_secs() < 5, "{unit:?} {:?}", start.elapsed());
        }
    }
}
