import Foundation

/// Scrubs host-captured text before Wax stores it.
///
/// Automatic capture (host hooks, transcript import) stores text nobody typed
/// into `remember`, so it must honor the user's opt-out and avoid persisting
/// obvious credentials:
/// - `<private>…</private>` spans are removed, tags included. An unclosed
///   `<private>` drops everything after it, so a missing close tag can never
///   leak the tail.
/// - Obvious secrets (`TOKEN=…`, `Authorization: Bearer …`, well-known key
///   prefixes) are replaced with `[redacted]`.
///
/// Pure and deterministic; no I/O.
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

    private static let secretPatterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            // ENV_NAME=value where the uppercase name looks like a credential.
            (
                #"\b([A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY|CREDENTIALS?)[A-Z0-9_]*)(\s*[=:]\s*)("[^"]*"|'[^']*'|[^\s"']+)"#,
                "$1$2" + redactionMarker
            ),
            // password=value / api_key: value in any case (exact words only).
            (
                #"(?i)\b(password|passwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token)(\s*[=:]\s*)("[^"]*"|'[^']*'|[^\s"']+)"#,
                "$1$2" + redactionMarker
            ),
            // Authorization headers.
            (#"(?i)\b(authorization\s*:\s*(?:bearer|basic|token)\s+)[A-Za-z0-9._~+/=-]+"#, "$1" + redactionMarker),
            (#"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{16,}"#, "$1" + redactionMarker),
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
    package static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var current = text
        for (regex, template) in secretPatterns {
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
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
