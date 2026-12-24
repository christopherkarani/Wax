import Foundation
import WaxCore

extension MemoryOrchestrator {
    /// Marks a document and its chunks as superseded by `newer`. Search checks every frame on
    /// its own, so a chunk left out would still be found as if it were current.
    ///
    /// The document goes first: if the chunks don't follow, ``supersedeLeftoverChunks()``
    /// finishes the job at the next open.
    package func supersedeDocument(_ frameId: UInt64, by newer: UInt64) async throws {
        try await wax.supersede(supersededId: frameId, supersedingId: newer)
        for frame in await wax.frameMetasIncludingPending()
        where frame.parentId == frameId && Self.isLiveChunk(frame) {
            try await wax.supersede(supersededId: frame.id, supersedingId: newer)
        }
    }

    /// Supersedes the live chunks of superseded documents, and returns how many there were.
    /// Up to 0.1.54, replacing a long memory through the MCP server left them behind.
    @discardableResult
    package func supersedeLeftoverChunks() async throws -> Int {
        let frames = await wax.frameMetasIncludingPending()
        let newerByDocument = Dictionary(
            frames.compactMap { frame in
                frame.role == .document ? frame.supersededBy.map { (frame.id, $0) } : nil
            },
            uniquingKeysWith: { first, _ in first }
        )
        guard !newerByDocument.isEmpty else { return 0 }
        var count = 0
        for frame in frames where Self.isLiveChunk(frame) {
            guard let newer = frame.parentId.flatMap({ newerByDocument[$0] }) else { continue }
            try await wax.supersede(supersededId: frame.id, supersedingId: newer)
            count += 1
        }
        if count > 0 { try await flush() }
        return count
    }

    private static func isLiveChunk(_ frame: FrameMeta) -> Bool {
        frame.role == .chunk && frame.status == .active && frame.supersededBy == nil
    }
}
