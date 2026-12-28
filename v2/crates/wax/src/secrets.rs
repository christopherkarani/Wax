//! Keeping passwords and keys out of what is saved without anybody asking for it.

use fancy_regex::Regex;
use std::sync::LazyLock;

/// What stands where a secret was.
const GONE: &str = "[redacted]";

/// A text without what is between `<private>` and `</private>`, and with [`GONE`] in place of
/// everything that looks like a password or a key. If a `<private>` is not closed, nothing after it
/// is kept.
///
/// This goes by names, such as `password=`, and by how well-known keys begin. A secret in the middle
/// of a sentence is not noticed.
pub(crate) fn without_secrets(mut text: String) -> String {
    static ANY: LazyLock<Regex> = LazyLock::new(|| {
        let names =
            "private|pass|pwd|secret|token|key|credential|authorization|bearer|://|curl|mysql|mariadb";
        regex(&format!("(?i){names}|sk-|gh[pousr]_|github_pat_|xox|akia"))
    });
    // Most texts have nothing of the kind, and this one look is quick.
    if !ANY.is_match(&text).unwrap_or(true) {
        return text;
    }
    text = without_private(&text);
    for (secret, instead) in SECRETS.iter() {
        // What takes too long to look through could hold a secret, so nothing of it is kept.
        match secret.try_replacen(&text, 0, instead.as_str()) {
            Ok(new) => text = new.into_owned(),
            Err(_) => return GONE.to_owned(),
        }
    }
    text
}

fn without_private(text: &str) -> String {
    static OPEN: LazyLock<Regex> = LazyLock::new(|| regex("(?i)<private>"));
    static CLOSE: LazyLock<Regex> = LazyLock::new(|| regex("(?i)</private>"));
    let (mut kept, mut rest) = (String::with_capacity(text.len()), text);
    while let Ok(Some(open)) = OPEN.find(rest) {
        kept += &rest[..open.start()];
        rest = &rest[open.end()..];
        rest = CLOSE.find(rest).ok().flatten().map_or("", |close| &rest[close.end()..]);
    }
    kept + rest
}

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("the patterns here are right")
}

/// What to look for, in this order, and what to put in its place.
static SECRETS: LazyLock<Vec<(Regex, String)>> = LazyLock::new(|| {
    // A quoted value, which may hold escaped quotes.
    let quoted = r#"(?:"[^"\\]*(?:\\[\s\S][^"\\]*)*"|'[^'\\]*(?:\\[\s\S][^'\\]*)*')"#;
    // A value up to the next space. A quote ends it unless more of the value follows.
    let word = r#"[^\s"']+(?:["'](?![\s"',;:)}\]>]|$)[^\s"']+)*"#;
    // A value after a name. One that is gone already stays as it is.
    let value = format!(r#"(?:\[redacted\]|{quoted}|["']?{word})"#);
    // What a secret is called, or what its name ends with.
    let name = "(?:password|passwd|passphrase|secret|token|[_-](?:pass|pwd)\
        |(?:api|auth|access|private|secret|encryption)[_-]?key)";
    let variable = "[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY\
        |CREDENTIAL|_(?:PASS|PWD)(?![A-Z0-9_]))";
    // Between a name and its value: `=`, `:`, `:=`, `==` or `=>`, but not the `::` of a scope.
    let is = r#"\\*["']?\s*(?:[:=]={1,2}|=>|=|:(?!:))\s*"#;
    // Space between the words of a command, which can go on after a backslash.
    let gap = r"(?:\s|\\\n)+";
    // The rest of a command, up to where the same command starts again.
    let curl = format!(
        r"\bcurl\b(?:\\\n|(?!\bcurl\b)[^\n])*?\s(?:-[A-Za-z]{{0,10}}[uU]\s*|--(?:proxy-)?user(?:=|{gap}))"
    );
    let mysql = r"\b(?:mysql|mariadb)(?:\\\n|(?!\b(?:mysql|mariadb))[^\n])*?\s-p";
    let after = |before: String| (before, format!("${{1}}{GONE}"));
    let whole = |key: &str| (key.to_owned(), GONE.to_owned());
    let all = [
        // First, because `token: Bearer abc` is also a name and a value.
        after(r#"(?i)\b(authorization["']?\s*:\s*["']?(?:bearer|basic|token)\s+)[A-Za-z0-9._~+/=-]+"#.into()),
        after(r"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{16,}".into()),
        after(format!(r"\b((?={variable})[A-Z0-9_]+{is}){value}")),
        after(format!("(?i)({name}{is}){value}")),
        // --password value
        after(format!(r"(?i)(?<!\S)(--?[\w-]*?{name}{gap})(?:{quoted}|(?![\-|\&;<>\\]){word})")),
        // scheme://user:password@host, but not the port in http://host:80?mail=a@b
        (r#"(://[^\s:/@"']*:)(?!\d{1,5}[?#,;<>()\[\]])[^\s/"']+@"#.to_owned(), format!("${{1}}{GONE}@")),
        // curl -u 'user:password', and then curl -u user:password
        after(format!(r#"({curl}(["'])[^\s:"']+:)[^\n]*?(?=\2)"#)),
        after(format!(r#"({curl}["']?[^\s:"']+:){value}"#)),
        // mysql -ppassword, sshpass -p password
        after(format!(r"({mysql}|\bsshpass\s+-p\s*){value}")),
        // How well-known keys begin.
        whole(r"\bsk-[A-Za-z0-9_-]{16,}"),
        whole(r"\bgh[pousr]_[A-Za-z0-9]{20,}"),
        whole(r"\bgithub_pat_[A-Za-z0-9_]{20,}"),
        whole(r"\bxox[abposr]-[A-Za-z0-9-]{10,}"),
        whole(r"\bAKIA[0-9A-Z]{16}\b"),
        whole(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"),
    ];
    all.into_iter().map(|(secret, instead)| (regex(&secret), instead)).collect()
});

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
        for c in all {
            assert_eq!(without_secrets(c.input), c.expected, "{}", c.name);
        }
    }

    #[test]
    fn long_texts_do_not_take_forever() {
        let start = Instant::now();
        for unit in
            ["curl -s ", "password", "a:", "'\\", "\"", "mysql -", "x=", "://", "--token ", "<private>"]
        {
            without_secrets(unit.repeat((1 << 20) / unit.len()));
        }
        assert!(start.elapsed().as_secs() < 10);
    }
}
