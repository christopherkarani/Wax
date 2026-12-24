import Foundation
import Wax

/// File paths a memory is about (`wax.files`), stored repo-relative when the
/// write's working directory resolves to a git root.
///
/// Matching is by path, not by search: a memory tagged `Sources/Foo.swift`
/// matches a lookup for `/Users/me/repo/Sources/Foo.swift` whether or not
/// the lookup could relativize, because either side may be the suffix of the
/// other at a path-component boundary.
package enum MemoryFileTags {
    /// Most paths one memory can carry. More are dropped, not rejected.
    package static let maxPaths = 16
    /// Longest single path kept, in UTF-8 bytes.
    package static let maxPathBytes = 512

    /// Normalizes one path. Nil when nothing usable is left.
    ///
    /// Strips `file://`, makes absolute paths under `repoRoot` relative to it,
    /// drops `./` and trailing slashes, and collapses repeated separators.
    package static func normalize(_ raw: String, repoRoot: String?) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("file://") {
            path = String(path.dropFirst("file://".count))
        }
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        if let root = repoRoot.map(trimmedRoot), !root.isEmpty, path.hasPrefix("/") {
            if path == root {
                return nil
            }
            if path.hasPrefix(root + "/") {
                path = String(path.dropFirst(root.count + 1))
            }
        }
        while path.hasPrefix("./") {
            path = String(path.dropFirst(2))
        }
        while path.count > 1, path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        guard !path.isEmpty, path != ".", path != "/", !path.contains("\n") else { return nil }
        guard path.utf8.count <= maxPathBytes else { return nil }
        return path
    }

    /// Normalized, de-duplicated, capped list in input order.
    package static func normalize(_ raw: [String], repoRoot: String?) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for value in raw {
            guard let path = normalize(value, repoRoot: repoRoot), seen.insert(path).inserted else { continue }
            paths.append(path)
            if paths.count == maxPaths { break }
        }
        return paths
    }

    /// Metadata value for `wax.files`: one path per line. Nil for no paths.
    package static func encode(_ paths: [String]) -> String? {
        paths.isEmpty ? nil : paths.joined(separator: "\n")
    }

    package static func decode(_ metadata: [String: String]) -> [String] {
        guard let raw = metadata[MemoryMetadataKeys.files] else { return [] }
        return raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// True when `path` names the same file as `tagged`: equal, or one is a
    /// suffix of the other at a `/` boundary.
    package static func matches(tagged: String, path: String) -> Bool {
        if tagged == path { return true }
        if path.hasSuffix("/" + tagged) { return true }
        if tagged.hasSuffix("/" + path) { return true }
        return false
    }

    package static func metadata(_ metadata: [String: String], mentions path: String) -> Bool {
        decode(metadata).contains { matches(tagged: $0, path: path) }
    }

    private static func trimmedRoot(_ root: String) -> String {
        var value = root.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.count > 1, value.hasSuffix("/") {
            value = String(value.dropLast())
        }
        return value
    }
}

/// Short label for the host that wrote a memory (`wax.host`), such as
/// `claude-code`, `codex` or `cursor`. Derived from the MCP client name.
package enum MemoryHostLabel {
    package static let maxBytes = 48

    /// Canonical label for a raw client or caller name. Nil when nothing
    /// usable is left or the name is the synthetic recovery client.
    package static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty, lowered != MCPClientIdentity.syntheticRecoveryName else { return nil }
        if lowered.contains("claude-code") || lowered.contains("claude code") || lowered == "claude_code" {
            return "claude-code"
        }
        if lowered.contains("codex") { return "codex" }
        if lowered.contains("cursor") { return "cursor" }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        var label = ""
        for character in lowered {
            if allowed.contains(character) {
                label.append(character)
            } else if character == " " || character == "/" {
                label.append("-")
            }
        }
        while label.hasPrefix("-") { label.removeFirst() }
        while label.hasSuffix("-") { label.removeLast() }
        guard !label.isEmpty else { return nil }
        // ASCII only by construction, so characters and bytes agree.
        return String(label.prefix(maxBytes))
    }

    /// Compact age for recall lines: `today`, `3d`, `5w`, `4mo`, `2y`.
    package static func age(createdAtMs: Int64, nowMs: Int64) -> String? {
        guard createdAtMs > 0 else { return nil }
        let days = max(0, (nowMs - createdAtMs) / 86_400_000)
        switch days {
        case 0: return "today"
        case 1..<14: return "\(days)d"
        case 14..<60: return "\(days / 7)w"
        case 60..<730: return "\(days / 30)mo"
        default: return "\(days / 365)y"
        }
    }
}
