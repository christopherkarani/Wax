import Foundation
import WaxCore

extension Memory {
    /// Where a store is kept in sync with the person's other devices.
    public enum SyncDestination: Sendable, Equatable {
        /// The store stays on this device.
        case off
        #if canImport(CloudKit)
        /// The person's own iCloud account. Nothing goes to the app's developer.
        ///
        /// The app needs the iCloud capability with CloudKit and Push Notifications, and on iOS
        /// the "Remote notifications" background mode. `container` is a CloudKit container of
        /// the app; `nil` is its default one. Stores that share a `name` share their memories,
        /// so give each store that should stay separate its own.
        case iCloud(container: String? = nil, name: String = "wax-memory")
        #endif
    }

    /// What sync is doing. Memories work the same whatever it says.
    public enum SyncStatus: Sendable, Equatable {
        /// Sync is not turned on.
        case off
        case starting
        case syncing
        /// Everything known here is in iCloud.
        case upToDate
        /// Sync will try again by itself.
        case waiting(reason: String)
        case signedOut
        case iCloudFull
        /// Another iCloud account is signed in than the one this store syncs with. Nothing is
        /// sent until ``Memory/syncWithCurrentAccount()``.
        case accountChanged
        /// The app's iCloud data was deleted, for example in Settings. The memories on this
        /// device stay, and nothing is sent until ``Memory/syncWithCurrentAccount()``.
        case removedFromICloud

        /// Whether the next change may connect again without anyone's say.
        var isTemporary: Bool {
            if case .waiting = self { true } else { false }
        }
    }

    /// What sync is doing now.
    public var syncStatus: SyncStatus {
        get async {
            #if canImport(CloudKit)
            if let sync { return await sync.status }
            #endif
            return .off
        }
    }

    /// The current sync status, then each new one. Ends when the store closes.
    public func syncStatusUpdates() async -> AsyncStream<SyncStatus> {
        #if canImport(CloudKit)
        if let sync { return await sync.statusUpdates() }
        #endif
        return AsyncStream { continuation in
            continuation.yield(.off)
            continuation.finish()
        }
    }

    /// Fetches and sends now. Sync runs by itself; call this for a refresh the person asked for.
    /// Does nothing when sync is off.
    public func syncNow() async throws {
        #if canImport(CloudKit)
        try await sync?.syncNow()
        #endif
    }

    /// Syncs this store with the iCloud account that is signed in now, after
    /// ``SyncStatus/accountChanged`` or ``SyncStatus/removedFromICloud``. Every memory in the
    /// store, except those kept on this device, is sent to that account, so ask the person first.
    public func syncWithCurrentAccount() async throws {
        #if canImport(CloudKit)
        try await sync?.useCurrentAccount()
        #endif
    }
}
