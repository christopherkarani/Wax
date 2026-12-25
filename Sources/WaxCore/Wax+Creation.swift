import Foundation

/// Writing the bytes of an empty store. Everything here runs on the store's I/O queue, before
/// the actor exists, and with the store's exclusive lock held.
extension Wax {
    struct EmptyStore {
        let header: WaxHeaderPage
        let toc: WaxTOC
        let dataEnd: UInt64
    }

    /// Writes the TOC and footer first and the header pages last, each synced, so a header
    /// never names bytes that are not on disk. A process that stops in between leaves a file
    /// without a header; ``finishInterruptedCreation(of:at:)`` completes it.
    static func writeEmptyStore(to file: FDFile, at url: URL, walSize: UInt64) throws -> EmptyStore {
        let tail = try emptyStoreTail()
        let tocOffset = Constants.walOffset + walSize
        let footerOffset = tocOffset + tail.footerDistance
        try file.writeAll(tail.bytes, at: tocOffset)
        try file.fsync()

        let headerA = WaxHeaderPage(
            headerPageGeneration: 1,
            fileGeneration: 0,
            footerOffset: footerOffset,
            walOffset: Constants.walOffset,
            walSize: walSize,
            walWritePos: 0,
            walCheckpointPos: 0,
            walCommittedSeq: 0,
            // A new file holds no footer but its own, so this session needs no fence.
            recoveryFence: .init(generation: 0, ceiling: Constants.generationsPerSession),
            tocChecksum: tail.toc.tocChecksum
        )
        try file.writeAll(try headerA.encodeWithChecksum(), at: 0)
        var headerB = headerA
        headerB.headerPageGeneration = 0
        try file.writeAll(try headerB.encodeWithChecksum(), at: Constants.headerPageSize)
        try file.fsync()
        // Throws only for real I/O errors; filesystems that cannot sync a directory
        // (EINVAL/ENOTSUP on some network/FUSE mounts) are skipped inside.
        try FDFile.fsyncParentDirectory(of: url)

        return EmptyStore(header: headerA, toc: tail.toc, dataEnd: footerOffset + Constants.footerSize)
    }

    /// Completes a store whose creation stopped before its header was written, which no open
    /// could read. Returns false, and writes nothing, unless the file holds only what an
    /// unfinished creation leaves: no bytes at all, or zeros up to the empty TOC and footer.
    /// Anything else might be a damaged store with memories in it.
    static func finishInterruptedCreation(of file: FDFile, at url: URL) throws -> Bool {
        let size = try file.size()
        if size == 0 {
            _ = try writeEmptyStore(to: file, at: url, walSize: Constants.defaultWalSize)
            return true
        }

        let tail = try emptyStoreTail().bytes
        let tailLength = UInt64(tail.count)
        guard size >= Constants.walOffset + Constants.walRecordHeaderSize + tailLength else { return false }
        let tailOffset = size - tailLength
        // Without its sync, a power loss can leave the length on disk and the bytes as zeros.
        let written = try file.readExactly(length: tail.count, at: tailOffset)
        guard written == tail || written.allSatisfy({ $0 == 0 }) else { return false }
        guard try holdsOnlyZeros(file, upTo: tailOffset) else { return false }

        _ = try writeEmptyStore(to: file, at: url, walSize: tailOffset - Constants.walOffset)
        return true
    }

    private static func emptyStoreTail() throws -> (toc: WaxTOC, bytes: Data, footerDistance: UInt64) {
        var toc = WaxTOC.emptyV1()
        let tocBytes = try toc.encode()
        let checksum = Data(tocBytes.suffix(32))
        toc.tocChecksum = checksum
        let footer = WaxFooter(
            tocLen: UInt64(tocBytes.count),
            tocHash: checksum,
            generation: 0,
            walCommittedSeq: 0
        )
        return (toc, tocBytes + (try footer.encode()), UInt64(tocBytes.count))
    }

    private static func holdsOnlyZeros(_ file: FDFile, upTo end: UInt64) throws -> Bool {
        let zeros = Data(count: 1 << 20)
        var offset: UInt64 = 0
        while offset < end {
            let length = Int(min(UInt64(zeros.count), end - offset))
            guard try file.readExactly(length: length, at: offset) == zeros.prefix(length) else { return false }
            offset += UInt64(length)
        }
        return true
    }
}
