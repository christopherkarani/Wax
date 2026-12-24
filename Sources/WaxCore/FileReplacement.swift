import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package enum FileReplacement {
    /// Moves `replacement` to `url`, over the file there, which stays as `backupName` in the
    /// same directory when one is given.
    ///
    /// On Linux, `FileManager.replaceItemAt` moves the original away and then throws because
    /// it is missing, so the caller is left with no file at `url`. There this links the backup
    /// and renames, which leaves either the old or the new file at `url` at every moment.
    ///
    /// The new file takes over the permissions of the one it replaces, on every platform.
    package static func replaceItem(at url: URL, with replacement: URL, backupName: String?) throws {
        #if os(Linux)
        try StoreFilePermissions.copy(from: url, to: replacement)
        if let backupName {
            try FileManager.default.linkItem(
                at: url,
                to: url.deletingLastPathComponent().appendingPathComponent(backupName)
            )
        }
        guard rename(replacement.path, url.path) == 0 else {
            throw WaxError.io("could not replace \(url.path): \(String(cString: strerror(errno)))")
        }
        #else
        _ = try FileManager.default.replaceItemAt(
            url,
            withItemAt: replacement,
            backupItemName: backupName,
            options: backupName == nil ? [] : [.withoutDeletingBackupItem]
        )
        #endif
    }
}
