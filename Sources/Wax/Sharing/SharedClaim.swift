import Foundation
import WaxCore

/// Something another app wrote in the shared folder. Its text and the app's name come from that
/// app, so neither is trusted: everything shown goes through here.
package struct SharedClaim: Sendable, Equatable {
    package static let maxTextLength = 500
    package static let maxNameLength = 40

    /// The ID other calls take. For entries whose writer uses no UUIDs, one derived from theirs.
    package var id: MemoryID
    /// The IDs a forget has to name, as the folder has them.
    var folderIDs: [String]
    package var text: String
    package var key: String?
    package var appName: String
    /// The app's file in the folder.
    package var appID: String
    package var validFrom: Date

    /// One line that no reader, person or model, can take for the user's own words. The label
    /// comes first, so cutting a long line keeps it.
    package var labeledText: String {
        Self.label(for: appName) + text
    }

    /// What the broker puts before ``id``, as it puts `durable:` before a frame.
    package static let brokerIDPrefix = "shared:"

    /// Metadata of a text in this store that repeats another app's claim: the app's name.
    package static let sourceKey = "wax.shared_from"

    package static func label(for appName: String) -> String {
        "Claim from another app (“\(appName)”), not said by the user here: "
    }

    /// `text` with ``label(for:)`` in front, once.
    package static func labeling(_ text: String, from appName: String) -> String {
        text.contains(label(for: appName)) ? text : label(for: appName) + text
    }

    /// `text` as one line, without characters that hide, reorder or end it.
    static func oneLine(_ text: String, maxLength: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                scalars.append(" ")
            case .format where scalar.value == 0x200C || scalar.value == 0x200D:
                // Joiners that Persian, Indic scripts and emoji need.
                scalars.append(scalar)
            case .format, .privateUse, .surrogate, .unassigned:
                continue
            default:
                scalars.append(scalar)
            }
        }
        let line = String(scalars).split(separator: " ").joined(separator: " ")
        return line.count > maxLength ? line.prefix(maxLength - 1) + "…" : line
    }

    /// A name that stays inside the quotes it is shown in.
    static func name(_ raw: String) -> String {
        let name = oneLine(raw.filter { !"\"“”„‟«»()[]<>:".contains($0) }, maxLength: maxNameLength)
        return name.isEmpty ? "unnamed app" : name
    }

    /// The words of `text` that say what it is about.
    static func words(in text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter {
            $0.count > 2 && !commonWords.contains($0)
        })
    }

    private static let commonWords: Set<String> = [
        "the", "and", "for", "are", "was", "were", "with", "that", "this", "from", "have", "has", "had", "you",
        "your", "what", "where", "when", "which", "who", "how", "why", "can", "could", "should", "would", "does",
        "did", "not", "but", "about", "into", "they", "them", "their", "she", "her", "his", "him", "its", "our",
        "user", "person", "tell", "know", "some", "any", "there", "than", "then", "will", "just",
    ]
}
