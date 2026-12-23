import Foundation

/// iOS Data Protection class of a store's file: when the system can decrypt it.
///
/// Applies on iOS, iPadOS, tvOS, watchOS and visionOS. macOS and Linux ignore it.
public enum StoreFileProtection: Sendable, Equatable {
    /// Readable and writable from the first unlock after a restart until the device shuts
    /// down, also while it is locked, so background work keeps running. This is the class iOS
    /// gives app files by default. Until the first unlock, opening the store throws.
    case completeUntilFirstUserAuthentication
    /// Readable and writable only while the device is unlocked. About 10 seconds after it
    /// locks, every read and write throws, also on a store that is already open.
    case complete

    #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
    package var fileProtectionType: FileProtectionType {
        switch self {
        case .completeUntilFirstUserAuthentication: .completeUntilFirstUserAuthentication
        case .complete: .complete
        }
    }
    #endif

    /// Sets the class of the file or directory at `url`. A new file in a directory gets the
    /// directory's class. Does nothing where Data Protection is unavailable.
    package func apply(to url: URL) throws {
        #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
        let current = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]
        guard current as? FileProtectionType != fileProtectionType else { return }
        try FileManager.default.setAttributes([.protectionKey: fileProtectionType], ofItemAtPath: url.path)
        #endif
    }
}
