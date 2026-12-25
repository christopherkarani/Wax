import Foundation

/// Reading a store from disk. Everything here runs on the store's I/O queue, before the actor
/// exists.
extension Wax {
    /// A store whose newest whole commit was found, whose log was replayed, and whose header
    /// pages and tail were settled.
    struct OpenedStore {
        let file: FDFile
        let lock: FileLock
        let header: WaxHeaderPage
        let selectedHeaderPageIndex: Int
        let toc: WaxTOC
        let wal: WALRingWriter
        let pendingMutations: [PendingMutation]
        let dataEnd: UInt64
        let committedTocRange: Range<UInt64>
        let headerCommitRanges: [Range<UInt64>]
        let releasesHeaderCommitsAfterNextCommit: Bool
        let generation: UInt64
        let replaySnapshotUsed: Bool
        let replayTruncated: Bool
        let footerScanned: Bool
        let legacyHeaderPageOnDisk: Bool
    }

    static func readStore(at url: URL, repair: Bool, options: WaxOptions) throws -> OpenedStore {
        let lock = try FileLock.acquire(
            at: url,
            mode: .exclusive,
            timeout: options.lockWaitTimeout
        )
        let file = try FDFile.open(at: url)

        var pages: HeaderPages
        do {
            pages = try HeaderPages(file: file, url: url)
        } catch {
            guard repair, try finishInterruptedCreation(of: file, at: url) else { throw error }
            pages = try HeaderPages(file: file, url: url)
        }
        let commit = try recoverCommit(pages: &pages, file: file, url: url, options: options)
        let log = try replayLog(after: commit, file: file, repair: repair, options: options)

        var header = commit.header
        header.walWritePos = log.writePos
        header.walCheckpointPos = log.checkpointPos
        let wal = WALRingWriter(
            file: file,
            walOffset: header.walOffset,
            walSize: header.walSize,
            writePos: log.writePos,
            checkpointPos: log.checkpointPos,
            pendingBytes: log.pendingBytes,
            lastSequence: log.lastSequence,
            fsyncPolicy: options.walFsyncPolicy,
            needsDurableAnchor: true
        )

        let settled = try settleHeaderPages(&pages, header: header, commit: commit, file: file, repair: repair)
        let commitEnd = commit.footer.footerOffset + Constants.footerSize
        let dataEnd = try settleTail(
            requiredEnd: requiredEnd(
                commitEnd: commitEnd,
                pendingMutations: log.pendingMutations,
                headerCommitRanges: settled.commitRanges
            ),
            fileSize: commit.fileSize,
            file: file,
            repair: repair
        )

        return OpenedStore(
            file: file,
            lock: lock,
            header: settled.header,
            selectedHeaderPageIndex: settled.selectedPageIndex,
            toc: commit.toc,
            wal: wal,
            pendingMutations: log.pendingMutations,
            dataEnd: dataEnd,
            committedTocRange: commit.footer.tocOffset..<commitEnd,
            headerCommitRanges: settled.commitRanges,
            releasesHeaderCommitsAfterNextCommit: settled.releasesCommitsAfterNextCommit,
            generation: commit.footer.footer.generation,
            replaySnapshotUsed: log.usedSnapshot,
            replayTruncated: log.truncated,
            footerScanned: commit.footerScanned,
            legacyHeaderPageOnDisk: pages.anyIsLegacy
        )
    }
}

// MARK: - Finding the newest whole commit

private extension Wax {
    /// The two header pages as they were on disk.
    struct HeaderPages {
        let selected: WaxHeaderPage
        let selectedIndex: Int
        /// Names an older commit, or the same one when the selected page only added a recovery
        /// fence.
        let other: WaxHeaderPage?
        /// Every header page this session writes is the current version. A 1.0 file stays
        /// 1.0 on disk until the session's first commit, which writes both pages (the recovery
        /// fence and the commit), or until it first writes a WAL record 1.0 cannot read.
        let anyIsLegacy: Bool
        private let url: URL
        private var otherFooterLookup: FooterSlice??

        var otherIndex: Int { selectedIndex == 0 ? 1 : 0 }

        init(file: FDFile, url: URL) throws {
            let pageA = try file.readExactly(length: Int(Constants.headerPageSize), at: 0)
            let pageB = try file.readExactly(length: Int(Constants.headerPageSize), at: Constants.headerPageSize)
            guard let selected = try WaxHeaderPage.selectValidPage(pageA: pageA, pageB: pageB) else {
                throw WaxError.invalidHeader(reason: "no valid header pages")
            }
            self.selected = selected.page
            selectedIndex = selected.pageIndex
            other = try? WaxHeaderPage.decodeWithChecksumValidation(from: selected.pageIndex == 0 ? pageB : pageA)
            anyIsLegacy = [pageA, pageB].contains {
                guard let page = try? WaxHeaderPage.decodeWithChecksumValidation(from: $0) else { return false }
                return page.formatVersion != Constants.specVersion
            }
            self.url = url
        }

        /// The footer the other page names. An older commit's footer can end the file when a
        /// crash came before the newest commit truncated the tail; it is read only when needed.
        mutating func otherFooter() -> FooterSlice? {
            if let found = otherFooterLookup { return found }
            let found = other.flatMap {
                try? FooterScanner.findFooter(at: $0.footerOffset, in: url)
            }
            otherFooterLookup = .some(found)
            return found
        }
    }

    struct RecoveredCommit {
        /// The selected page, now pointing at this commit.
        let header: WaxHeaderPage
        let footer: FooterSlice
        let toc: WaxTOC
        /// The footer the selected page named on disk, if it is whole.
        let namedFooter: FooterSlice?
        /// The selected page named an older commit than this one.
        let headerWasStale: Bool
        let footerScanned: Bool
        let fileSize: UInt64
    }

    static func recoverCommit(
        pages: inout HeaderPages,
        file: FDFile,
        url: URL,
        options: WaxOptions
    ) throws -> RecoveredCommit {
        var header = pages.selected
        header.formatVersion = Constants.specVersion
        header.specMajor = Constants.specMajor
        header.specMinor = Constants.specMinor

        // The TOC decodes while its hash is checked; the commit chosen below reuses it.
        let namedRead = try FooterScanner.findFooterDecodingToc(at: header.footerOffset, in: url)
        let namedFooter = namedRead?.slice
        let snapshotFooter = try replaySnapshotFooter(header, namedFooter: namedFooter, url: url, options: options)
        let fileSize = try file.size()

        let scansForNewerFooter = mayHoldNewerFooter(
            header: header,
            namedFooter: namedFooter,
            snapshotFooter: snapshotFooter,
            pages: &pages,
            fileSize: fileSize
        )
        let scannedFooter = scansForNewerFooter
            ? try FooterScanner.findLastValidFooter(in: url, accepts: header.admitsRecovery)
            : nil
        let (footer, toc) = try newestWholeCommit(
            [namedFooter, snapshotFooter, scannedFooter].compactMap(\.self),
            headerFooterOffset: header.footerOffset,
            headerGeneration: header.fileGeneration,
            file: file,
            decoded: namedRead.flatMap { read in read.toc.map { (read.slice, $0) } }
        )
        try validateTocRanges(toc, dataStart: header.walOffset + header.walSize, dataEnd: footer.footerOffset)

        let headerWasStale = header.fileGeneration != footer.footer.generation
        header.footerOffset = footer.footerOffset
        header.fileGeneration = footer.footer.generation
        header.walCommittedSeq = footer.footer.walCommittedSeq
        header.tocChecksum = footer.footer.tocHash
        return RecoveredCommit(
            header: header,
            footer: footer,
            toc: toc,
            namedFooter: namedFooter,
            headerWasStale: headerWasStale,
            footerScanned: scansForNewerFooter,
            fileSize: fileSize
        )
    }

    static func replaySnapshotFooter(
        _ header: WaxHeaderPage,
        namedFooter: FooterSlice?,
        url: URL,
        options: WaxOptions
    ) throws -> FooterSlice? {
        guard options.walReplayStateSnapshotEnabled, let snapshot = header.walReplaySnapshot else { return nil }
        if snapshot.footerOffset == header.footerOffset { return namedFooter }
        return try FooterScanner.findFooter(at: snapshot.footerOffset, in: url).flatMap {
            header.admitsRecovery(footerOffset: $0.footerOffset, generation: $0.footer.generation) ? $0 : nil
        }
    }

    /// Whether the file can end in a commit that neither footer names.
    static func mayHoldNewerFooter(
        header: WaxHeaderPage,
        namedFooter: FooterSlice?,
        snapshotFooter: FooterSlice?,
        pages: inout HeaderPages,
        fileSize: UInt64
    ) -> Bool {
        // Each commit appends its footer past the previous one, so a valid footer that
        // ends the file is the newest. The replay snapshot names that footer even when
        // the header page that pointed at it was lost.
        if let snapshotFooter,
           let snapshot = header.walReplaySnapshot,
           snapshot.fileGeneration == snapshotFooter.footer.generation,
           snapshot.walCommittedSeq == snapshotFooter.footer.walCommittedSeq,
           snapshotFooter.footer.generation >= (namedFooter?.footer.generation ?? 0),
           fileSize == snapshotFooter.footerOffset + Constants.footerSize
        {
            return false
        }
        guard let namedFooter else { return true }
        guard header.fileGeneration == namedFooter.footer.generation else { return true }
        guard header.tocChecksum == namedFooter.footer.tocHash else { return true }
        if fileSize != namedFooter.footerOffset + Constants.footerSize {
            guard let otherFooter = pages.otherFooter(),
                  otherFooter.footer.generation < namedFooter.footer.generation,
                  fileSize == otherFooter.footerOffset + Constants.footerSize
            else { return true }
        }
        guard let snapshotFooter else { return false }
        if snapshotFooter.footer.generation > namedFooter.footer.generation {
            return true
        }
        return snapshotFooter.footer.generation == namedFooter.footer.generation
            && snapshotFooter.footerOffset > namedFooter.footerOffset
    }
}

// MARK: - Replaying the log

private extension Wax {
    struct ReplayedLog {
        let pendingMutations: [PendingMutation]
        let writePos: UInt64
        let checkpointPos: UInt64
        let pendingBytes: UInt64
        let lastSequence: UInt64
        let usedSnapshot: Bool
        let truncated: Bool
    }

    /// The mutations written after the last commit.
    struct PendingLog {
        var mutations: [PendingMutation] = []
        var state: WALScanState
        /// Highest sequence in the scanned chain, dropped torn-tail records included.
        var highestScannedSequence: UInt64 = 0
        var usedSnapshot = false
        var truncated = false
    }

    static func replayLog(
        after commit: RecoveredCommit,
        file: FDFile,
        repair: Bool,
        options: WaxOptions
    ) throws -> ReplayedLog {
        let header = commit.header
        let committedSeq = header.walCommittedSeq
        let reader = WALRingReader(file: file, walOffset: header.walOffset, walSize: header.walSize)
        let log = try emptyLogState(after: commit, reader: reader, options: options).map {
            PendingLog(state: $0, usedSnapshot: true)
        } ?? scanPendingLog(after: commit, reader: reader, file: file, repair: repair, options: options)

        // Resume above every sequence that can still be in the ring, so stale bytes past the
        // chain end (a dropped tail, or records behind a torn envelope) never chain after a new record.
        let lastSequence = try PendingReplayPolicy.resumeSequence(
            above: max(
                committedSeq,
                log.state.lastSequence,
                log.highestScannedSequence,
                header.walReplaySnapshot?.walLastSequence ?? 0
            ),
            walSize: header.walSize
        )
        let holdsPending = log.state.lastSequence > committedSeq
        return ReplayedLog(
            pendingMutations: log.mutations,
            writePos: log.state.writePos,
            checkpointPos: holdsPending ? header.walCheckpointPos : log.state.writePos,
            pendingBytes: holdsPending ? log.state.pendingBytes : 0,
            lastSequence: lastSequence,
            usedSnapshot: log.usedSnapshot,
            truncated: log.truncated
        )
    }

    /// Where the log stands when the header already says that nothing is pending, which spares
    /// the scan.
    static func emptyLogState(
        after commit: RecoveredCommit,
        reader: WALRingReader,
        options: WaxOptions
    ) throws -> WALScanState? {
        guard options.walReplayStateSnapshotEnabled else { return nil }
        let header = commit.header
        // Fast path: replay snapshot persisted with the committed generation (survives stale header pointers).
        if let snapshot = header.walReplaySnapshot,
           snapshot.fileGeneration == header.fileGeneration,
           snapshot.walCommittedSeq == header.walCommittedSeq,
           snapshot.footerOffset == header.footerOffset,
           snapshot.walCheckpointPos == snapshot.walWritePos,
           try reader.isTerminalMarker(at: snapshot.walWritePos)
        {
            return WALScanState(
                lastSequence: max(header.walCommittedSeq, snapshot.walLastSequence),
                writePos: snapshot.walWritePos % header.walSize,
                pendingBytes: 0
            )
        }
        // Fast path for files that predate replay snapshots but have consistent header cursors.
        if !commit.headerWasStale,
           header.walCheckpointPos == header.walWritePos,
           try reader.isTerminalMarker(at: header.walWritePos)
        {
            return WALScanState(
                lastSequence: header.walCommittedSeq,
                writePos: header.walWritePos % header.walSize,
                pendingBytes: 0
            )
        }
        return nil
    }

    static func scanPendingLog(
        after commit: RecoveredCommit,
        reader: WALRingReader,
        file: FDFile,
        repair: Bool,
        options: WaxOptions
    ) throws -> PendingLog {
        let header = commit.header
        let scan = try reader.scanPendingMutationsWithState(
            from: header.walCheckpointPos,
            committedSeq: header.walCommittedSeq
        )
        var log = PendingLog(
            mutations: scan.pendingMutations,
            state: scan.state,
            highestScannedSequence: scan.state.lastSequence
        )
        let statuses = try scan.pendingMutations.map {
            try pendingPayloadStatus($0, file: file, fileSize: commit.fileSize)
        }
        // Truncation is destructive, so it needs `repair`. With `.always` fsync every payload
        // was synced before its WAL record, so any damage is corruption rather than a torn write.
        // The policy that wrote the WAL is not persisted; this is the opener's policy.
        let decision = PendingReplayPolicy.decide(
            statuses,
            allowsTruncation: repair && options.walFsyncPolicy != .always
        )
        switch decision {
        case .replayAll:
            break
        case .failClosed(let index):
            throw pendingPayloadError(scan.pendingMutations[index], status: statuses[index])
        case .truncateTornTail(let index):
            log.state = try PendingReplayPolicy.truncateTornTail(
                scan,
                at: index,
                checkpointPos: header.walCheckpointPos,
                ring: (offset: header.walOffset, size: header.walSize),
                file: file
            )
            log.mutations = Array(scan.pendingMutations.prefix(index))
            log.truncated = true
        }
        return log
    }

    /// Checks the data payload a pending (uncommitted) mutation refers to.
    ///
    /// A checksum-valid WAL record whose payload range overflows is structural corruption, not a
    /// torn write, and always fails closed.
    static func pendingPayloadStatus(
        _ mutation: PendingMutation,
        file: FDFile,
        fileSize: UInt64
    ) throws -> PendingPayloadStatus {
        guard case .putFrame(let put) = mutation.entry else { return .notApplicable }
        guard put.payloadOffset <= UInt64.max - put.payloadLength else {
            throw WaxError.invalidToc(reason: "pending frame \(put.frameId) payload range overflows")
        }
        guard put.payloadOffset + put.payloadLength <= fileSize else { return .outOfBounds }
        guard put.payloadLength <= UInt64(Int.max) else {
            throw WaxError.io("pending frame \(put.frameId) payload too large: \(put.payloadLength)")
        }

        let payload = put.payloadLength == 0
            ? Data()
            : try file.readExactly(length: Int(put.payloadLength), at: put.payloadOffset)
        return SHA256Checksum.digest(payload) == put.storedChecksum ? .intact : .checksumMismatch
    }

    static func pendingPayloadError(_ mutation: PendingMutation, status: PendingPayloadStatus) -> WaxError {
        guard case .putFrame(let put) = mutation.entry else {
            return .invalidToc(reason: "pending WAL mutation \(mutation.sequence) is damaged")
        }
        if status == .outOfBounds {
            return .invalidToc(reason: "pending WAL references bytes beyond file size")
        }
        return .checksumMismatch("pending frame \(put.frameId) stored_checksum mismatch")
    }
}

// MARK: - Settling the header pages and the tail

private extension Wax {
    struct SettledHeader {
        let header: WaxHeaderPage
        let selectedPageIndex: Int
        /// Ranges of commits a header page names besides the recovered one: they stay
        /// reserved, and repair must not truncate them.
        let commitRanges: [Range<UInt64>]
        let releasesCommitsAfterNextCommit: Bool
    }

    static func settleHeaderPages(
        _ pages: inout HeaderPages,
        header: WaxHeaderPage,
        commit: RecoveredCommit,
        file: FDFile,
        repair: Bool
    ) throws -> SettledHeader {
        func olderCommitRanges(_ slice: FooterSlice?) -> [Range<UInt64>] {
            guard let slice, slice.footerOffset != commit.footer.footerOffset else { return [] }
            return commitRanges(of: slice) ?? []
        }

        guard commit.headerWasStale else {
            // The selected page names the durable commit and no write rewrites it in place:
            // the next commit writes the other page, so a torn write falls back to this one.
            return SettledHeader(
                header: header,
                selectedPageIndex: pages.selectedIndex,
                commitRanges: [],
                releasesCommitsAfterNextCommit: true
            )
        }
        guard repair else {
            // Without repair the pages stay as they are; keep both their commits until close.
            return SettledHeader(
                header: header,
                selectedPageIndex: pages.selectedIndex,
                commitRanges: olderCommitRanges(commit.namedFooter) + olderCommitRanges(pages.otherFooter()),
                releasesCommitsAfterNextCommit: false
            )
        }
        // Neither page names the recovered commit. Name it on the other page now, so
        // the pages again name the durable commit and the one before it.
        var recoveredHeader = header
        recoveredHeader.headerPageGeneration = max(
            pages.selected.headerPageGeneration,
            pages.other?.headerPageGeneration ?? 0
        ) &+ 1
        recoveredHeader.walReplaySnapshot = nil
        try file.writeAll(
            try recoveredHeader.encodeWithChecksum(),
            at: UInt64(pages.otherIndex) * Constants.headerPageSize
        )
        try file.fsync()
        return SettledHeader(
            header: recoveredHeader,
            selectedPageIndex: pages.otherIndex,
            commitRanges: olderCommitRanges(commit.namedFooter),
            releasesCommitsAfterNextCommit: true
        )
    }

    static func requiredEnd(
        commitEnd: UInt64,
        pendingMutations: [PendingMutation],
        headerCommitRanges: [Range<UInt64>]
    ) -> UInt64 {
        var end = commitEnd
        // Replayed puts passed `pendingPayloadStatus`, so their ranges are in bounds.
        for mutation in pendingMutations {
            guard case .putFrame(let put) = mutation.entry else { continue }
            end = max(end, put.payloadOffset + put.payloadLength)
        }
        for range in headerCommitRanges {
            end = max(end, range.upperBound)
        }
        return end
    }

    /// Cuts bytes past `requiredEnd` when repairing. Returns where the data ends.
    static func settleTail(requiredEnd: UInt64, fileSize: UInt64, file: FDFile, repair: Bool) throws -> UInt64 {
        guard repair, fileSize > requiredEnd else { return max(fileSize, requiredEnd) }
        try file.truncate(to: requiredEnd)
        try file.fsync()
        return requiredEnd
    }
}
