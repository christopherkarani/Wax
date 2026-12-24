import Foundation

/// Scrubs host-captured text before Wax stores it.
///
/// Automatic capture (host hooks, transcript import) stores text nobody typed
/// into `remember`, so it must honor the user's opt-out and avoid persisting
/// obvious credentials:
/// - `<private>…</private>` spans are removed, tags included. An unclosed
///   `<private>` drops everything after it, so a missing close tag can never
///   leak the tail.
/// - Obvious secrets (`TOKEN=…`, `--password …`, `scheme://user:password@host`,
///   `Authorization: Bearer …`, well-known key prefixes) are replaced with `[redacted]`.
///
/// Pure and deterministic; no I/O. Hermes captures with the same filter in Python,
/// `wax_memory_privacy.py`. Both run the cases in the plugin's
/// `tests/privacy_filter_cases.json`: change a pattern in both, and add a case.
package enum PrivateContentFilter {
    package static let redactionMarker = "[redacted]"

    /// Remove private spans, then redact secrets.
    package static func scrub(_ text: String) -> String {
        redactSecrets(stripPrivate(text))
    }

    /// Remove `<private>` spans (case-insensitive). Unclosed spans drop the tail.
    package static func stripPrivate(_ text: String) -> String {
        guard text.range(of: "<private", options: .caseInsensitive) != nil else {
            return text
        }
        var output = ""
        var remainder = Substring(text)
        while let open = remainder.range(of: "<private>", options: .caseInsensitive) {
            output += remainder[remainder.startIndex..<open.lowerBound]
            let afterOpen = remainder[open.upperBound...]
            guard let close = afterOpen.range(of: "</private>", options: .caseInsensitive) else {
                return output
            }
            remainder = afterOpen[close.upperBound...]
        }
        output += remainder
        return output
    }

    /// A quoted value, which may hold escaped quotes.
    private static let quoted = #"(?:"[^"\\]*(?:\\[\s\S][^"\\]*)*"|'[^'\\]*(?:\\[\s\S][^'\\]*)*')"#
    /// A value up to the next space. A quote ends it unless more of the value follows.
    private static let word = #"[^\s"']+(?:["'](?![\s"',;:)}\]>]|$)[^\s"']+)*"#
    /// A value after a key. One that is redacted already stays as it is.
    private static let value = #"(?:\[redacted\]|"# + quoted + #"|["']?"# + word + ")"
    /// What a credential is called, or what its name ends with.
    private static let name = #"(?:password|passwd|passphrase|secret|token|[_-](?:pass|pwd)"#
        + #"|(?:api|auth|access|private|secret|encryption)[_-]?key)"#
    /// Between a name and its value: `=`, `:`, `:=`, `==` or `=>`, but not the `::` of a scope.
    private static let assign = #"\\*["']?\s*(?:[:=]={1,2}|=>|=|:(?!:))\s*"#
    /// Space between the words of a command, which can go on after a backslash.
    private static let gap = #"(?:\s|\\\n)+"#
    /// The rest of a command, up to where the same command starts again.
    private static let curl = #"\bcurl\b(?:\\\n|(?!\bcurl\b)[^\n])*?\s(?:-[A-Za-z]{0,10}[uU]\s*|--(?:proxy-)?user(?:=|"# + gap + "))"
    private static let mysql = #"\b(?:mysql|mariadb)(?:\\\n|(?!\b(?:mysql|mariadb))[^\n])*?\s-p"#

    private static let secretPatterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            // Authorization headers. First, because `token: Bearer abc` is also a name and a value.
            (
                #"(?i)\b(authorization["']?\s*:\s*["']?(?:bearer|basic|token)\s+)[A-Za-z0-9._~+/=-]+"#,
                "$1" + redactionMarker
            ),
            (#"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{16,}"#, "$1" + redactionMarker),
            // ENV_NAME=value where the uppercase name looks like a credential, also as a JSON key.
            (
                #"\b((?=[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY"#
                    + #"|CREDENTIAL|_(?:PASS|PWD)(?![A-Z0-9_])))[A-Z0-9_]+"# + assign + ")" + value,
                "$1" + redactionMarker
            ),
            // password=value / "api_key": "value" / dbPassword: value in any case.
            ("(?i)(" + name + assign + ")" + value, "$1" + redactionMarker),
            // --password value
            (
                #"(?i)(?<!\S)(--?[\w-]*?"# + name + gap + ")(?:" + quoted + #"|(?![\-|\&;<>\\])"# + word + ")",
                "$1" + redactionMarker
            ),
            // scheme://user:password@host, but not the port in http://host:80?mail=a@b
            (
                #"(://[^\s:/@"']*:)(?!\d{1,5}[?#,;<>()\[\]])[^\s/"']+@"#,
                "$1" + redactionMarker + "@"
            ),
            // curl -u 'user:password', then curl -u user:password
            ("(" + curl + #"(["'])[^\s:"']+:)[^\n]*?(?=\2)"#, "$1" + redactionMarker),
            ("(" + curl + #"["']?[^\s:"']+:)"# + value, "$1" + redactionMarker),
            // mysql -ppassword, sshpass -p password
            ("(" + mysql + #"|\bsshpass\s+-p\s*)"# + value, "$1" + redactionMarker),
            // Well-known key prefixes.
            (#"\bsk-[A-Za-z0-9_-]{16,}"#, redactionMarker),
            (#"\bgh[pousr]_[A-Za-z0-9]{20,}"#, redactionMarker),
            (#"\bgithub_pat_[A-Za-z0-9_]{20,}"#, redactionMarker),
            (#"\bxox[abposr]-[A-Za-z0-9-]{10,}"#, redactionMarker),
            (#"\bAKIA[0-9A-Z]{16}\b"#, redactionMarker),
            (#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#, redactionMarker),
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    /// Replace obvious credentials with ``redactionMarker``.
    ///
    /// The regex engine gives up on some very long values. What it did not read could hold a
    /// credential, so the marker then replaces the whole text.
    package static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var current = text
        for (regex, template) in secretPatterns {
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            var found = false, gaveUp = false
            regex.enumerateMatches(in: current, options: .reportCompletion, range: range) { match, flags, _ in
                found = found || match != nil
                gaveUp = gaveUp || flags.contains(.internalError)
            }
            guard !gaveUp else { return redactionMarker }
            guard found else { continue }
            current = regex.stringByReplacingMatches(
                in: current,
                options: [],
                range: range,
                withTemplate: template
            )
        }
        return current
    }
}
