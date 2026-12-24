import Foundation

package enum StoreFilePermissions {
    /// What Wax creates stores with: they hold private memories.
    static let ownerOnly = 0o600
    private static let formerDefault = 0o644

    /// Makes a store from before Wax 0.1.56 readable by its owner only.
    ///
    /// Wax used to create stores every account on the machine could read. Any other
    /// permissions are the owner's choice, so they stay. A missing store is skipped.
    package static func tightenFormerDefault(at url: URL) throws {
        let path = url.resolvingSymlinksInPath().path
        guard FileManager.default.fileExists(atPath: path) else { return }
        guard try permissions(atPath: path) == formerDefault else { return }
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: ownerOnly)],
            ofItemAtPath: path
        )
    }

    private static func permissions(atPath path: String) throws -> Int? {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber).map { $0.intValue & 0o777 }
    }

    /// Gives `target` the permissions of `source`.
    static func copy(from source: URL, to target: URL) throws {
        guard let mode = try permissions(atPath: source.path) else { return }
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode)],
            ofItemAtPath: target.path
        )
    }
}
