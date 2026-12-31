import Darwin
import Foundation

private struct PreCachedContent: Sendable {
    let contentID: Int64
    let status: String
    let detail: String?
    let fingerprint: String
}

private struct PendingExtractionJob: Sendable {
    let fileID: Int64
    let relativePath: String
    let ext: String
    let original: URL
    let oldContentID: Int64?
    let oldFingerprint: String?
    let recordedSize: Int64
    let recordedMtime: Double
    let recordedCtime: Double
    let attempts: Int64
    let extractionFamily: String
    let extractor: String
    let ocr: Bool
    let ocrQuality: OCRQuality
    let root: URL
    let canShortCircuitCache: Bool
}

private struct ContentKey: Hashable, Sendable {
    let fingerprint: String
    let extractor: String
}

private enum ReadOutcome: Sendable {
    case read(ReadForIndexingResult)
    case cachedHit(FileStamp)
    case cloudEvicted(FileStamp?)
    case failed(Error)
}

private enum StampVerifyOutcome: Sendable {
    case unchanged(FileStamp)
    case changed
    case missing
}

private enum ExtractionOutcome: Sendable {
    case extracted(ExtractionResult, FileStamp)
    case failed(Error)
}

private struct DirectoryListResult: Sendable {
    let relative: String
    let url: URL
    let outcome: Result<[DirectoryEntry]?, Error>
}

private struct ExistingFileInfo {
    let id: Int64
    let size: Int64
    let mtime: Double
    let ctime: Double
    let status: String
    let indexedAt: Double?
    let indexedMtime: Double?
    let detail: String?
    let extractor: String?
}

private struct PreparedFileEntry {
    let relative: String
    let url: URL
    let stamp: FileStamp?
}

private struct DiscoveryOutcome {
    let discovered: Int
    let complete: Bool
    let scanError: String?
    let generation: String
}

/// Off-actor helpers so bounded TaskGroups execute genuinely outside SearchEngine's actor.
private enum IndexingWorkers {
    static func listBatch(
        _ directories: [(relative: String, url: URL)],
        root: URL,
        matcher: ExclusionMatcher,
        noIndexCache: NoIndexDirectoryCache,
        rootDeviceID: dev_t?,
        deviceIDProvider: @escaping @Sendable (URL) -> dev_t?,
        coveredPrefixes: [String] = [],
        concurrency: Int
    ) async throws -> [DirectoryListResult] {
        guard !directories.isEmpty else { return [] }
        if directories.count == 1 {
            let item = directories[0]
            let worker = Task.detached(priority: .utility) { () -> DirectoryListResult in
                do {
                    let entries = try LocalFiles.listRespectingNoIndex(
                        item.url,
                        root: root,
                        excluding: matcher,
                        relativePrefix: item.relative,
                        noIndexCache: noIndexCache,
                        rootDeviceID: rootDeviceID,
                        deviceIDProvider: deviceIDProvider,
                        coveredPrefixes: coveredPrefixes
                    )
                    return DirectoryListResult(relative: item.relative, url: item.url, outcome: .success(entries))
                } catch {
                    return DirectoryListResult(relative: item.relative, url: item.url, outcome: .failure(error))
                }
            }
            return [await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })]
        }
        let limit = max(1, min(concurrency, directories.count))
        return try await withThrowingTaskGroup(of: (Int, DirectoryListResult).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < directories.count else { return }
                let index = nextIndex
                let item = directories[index]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let entries = try LocalFiles.listRespectingNoIndex(
                            item.url,
                            root: root,
                            excluding: matcher,
                            relativePrefix: item.relative,
                            noIndexCache: noIndexCache,
                            rootDeviceID: rootDeviceID,
                            deviceIDProvider: deviceIDProvider,
                            coveredPrefixes: coveredPrefixes
                        )
                        return (index, DirectoryListResult(relative: item.relative, url: item.url, outcome: .success(entries)))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (index, DirectoryListResult(relative: item.relative, url: item.url, outcome: .failure(error)))
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var results = Array<DirectoryListResult?>(repeating: nil, count: directories.count)
            while let (index, outcome) = try await group.next() {
                results[index] = outcome
                submitNext()
            }
            return results.compactMap { $0 }
        }
    }

    static func verifyStampsBatch(
        _ items: [(fileID: Int64, original: URL, recordedSize: Int64, recordedMtime: Double)],
        concurrency: Int
    ) async throws -> [Int64: StampVerifyOutcome] {
        guard !items.isEmpty else { return [:] }
        let limit = max(1, min(concurrency, items.count))
        return try await withThrowingTaskGroup(of: (Int64, StampVerifyOutcome).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < items.count else { return }
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let liveStamp = try FileStamp.read(item.original)
                        let liveMtime = liveStamp.modified.timeIntervalSince1970
                        if item.original.resolvingSymlinksInPath().path == item.original.standardizedFileURL.path,
                           liveStamp.size == item.recordedSize,
                           abs(liveMtime - item.recordedMtime) <= 0.000001 {
                            return (item.fileID, .unchanged(liveStamp))
                        }
                        return (item.fileID, .changed)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if LocalFiles.isNotFoundError(error) {
                            return (item.fileID, .missing)
                        }
                        return (item.fileID, .changed)
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var outcomes: [Int64: StampVerifyOutcome] = [:]
            outcomes.reserveCapacity(items.count)
            while let (fileID, outcome) = try await group.next() {
                outcomes[fileID] = outcome
                submitNext()
            }
            return outcomes
        }
    }

    static func readBatch(
        _ jobs: [PendingExtractionJob],
        concurrency: Int,
        datalessDetector: @escaping @Sendable (URL) -> Bool = { LocalFiles.isDataless($0) },
        fileReader: @escaping @Sendable (URL, URL) throws -> ReadForIndexingResult = LocalFiles.readForIndexing
    ) async throws -> [Int64: ReadOutcome] {
        guard !jobs.isEmpty else { return [:] }
        let limit = max(1, min(concurrency, jobs.count))
        return try await withThrowingTaskGroup(of: (Int64, ReadOutcome).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < jobs.count else { return }
                let job = jobs[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        if job.canShortCircuitCache {
                            let liveStamp = try FileStamp.read(job.original)
                            let liveMtime = liveStamp.modified.timeIntervalSince1970
                            if job.original.resolvingSymlinksInPath().path == job.original.standardizedFileURL.path,
                               liveStamp.size == job.recordedSize,
                               abs(liveMtime - job.recordedMtime) <= 0.000001 {
                                return (job.fileID, .cachedHit(liveStamp))
                            }
                        }
                        if datalessDetector(job.original) {
                            return (job.fileID, .cloudEvicted(try? FileStamp.read(job.original)))
                        }
                        let result = try fileReader(job.original, job.root)
                        return (job.fileID, .read(result))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch IndexingReadError.cloudEvicted {
                        return (job.fileID, .cloudEvicted(try? FileStamp.read(job.original)))
                    } catch {
                        return (job.fileID, .failed(error))
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var outcomes: [Int64: ReadOutcome] = [:]
            outcomes.reserveCapacity(jobs.count)
            while let (fileID, outcome) = try await group.next() {
                outcomes[fileID] = outcome
                submitNext()
            }
            return outcomes
        }
    }

    static func extractBatch(
        _ items: [(key: ContentKey, job: PendingExtractionJob, read: ReadForIndexingResult)],
        concurrency: Int,
        datalessDetector: @escaping @Sendable (URL) -> Bool = { LocalFiles.isDataless($0) }
    ) async throws -> [ContentKey: ExtractionOutcome] {
        guard !items.isEmpty else { return [:] }
        let limit = max(1, min(concurrency, items.count))
        return try await withThrowingTaskGroup(of: (ContentKey, ExtractionOutcome).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < items.count else { return }
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let extractor = DocumentExtractor(ocrQuality: item.job.ocrQuality)
                        let result: ExtractionResult
                        let stamp: FileStamp
                        switch item.read.payload {
                        case .inMemory(let data):
                            result = try extractor.extract(data: data, fileName: item.job.original.lastPathComponent, performOCR: item.job.ocr)
                            stamp = item.read.stamp
                        case .streamed:
                            let snapshot = try LocalFiles.snapshot(item.job.original, root: item.job.root, isDataless: datalessDetector)
                            defer { try? FileManager.default.removeItem(at: snapshot.url.deletingLastPathComponent()) }
                            guard snapshot.hash == item.read.hash else {
                                throw DatabaseError(message: "File changed while preparing extraction; it will be retried.")
                            }
                            result = try extractor.extract(url: snapshot.url, performOCR: item.job.ocr)
                            stamp = snapshot.stamp
                        }
                        let after = try FileStamp.read(item.job.original)
                        guard stamp.matchesContent(after) else {
                            throw DatabaseError(message: "File changed during extraction; the existing indexed version was retained.")
                        }
                        return (item.key, .extracted(result, after))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (item.key, .failed(error))
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var outcomes: [ContentKey: ExtractionOutcome] = [:]
            outcomes.reserveCapacity(items.count)
            while let (key, outcome) = try await group.next() {
                outcomes[key] = outcome
                submitNext()
            }
            return outcomes
        }
    }
}

extension SearchEngine {
    /// Full scan (Phase 1 discovery + Phase 2 text/OCR extraction + Phase 3 vector backfill).
    @discardableResult
    public func scan(sourceID: String, verifyAll: Bool = false, scopes requestedScopes: [String]? = nil, progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async throws -> Bool {
        guard !activeScans.contains(sourceID) else { return false }
        let row = try rawSource(sourceID)
        guard row.int("paused") == 0 else { return false }
        guard let root = try probe(row) else { throw DatabaseError(message: "The source is offline or inaccessible. Its existing index has been retained.") }
        activeScans.insert(sourceID)
        let initialExclusions = decodeExclusions(row.string("exclusions"))
        scanExclusions[sourceID] = initialExclusions
        scanExclusionMatchers[sourceID] = ExclusionMatcher(patterns: initialExclusions)
        exclusionMatcherCompilations += 1
        defer {
            activeScans.remove(sourceID)
            scanExclusions.removeValue(forKey: sourceID)
            scanExclusionMatchers.removeValue(forKey: sourceID)
            pendingScanScopes.removeValue(forKey: sourceID)
            priorityScanScopes.removeValue(forKey: sourceID)
        }
        do {
            let discovery = try await runDiscoveryPhase(
                sourceID: sourceID,
                row: row,
                root: root,
                verifyAll: verifyAll,
                requestedScopes: requestedScopes,
                progress: progress
            )
            let processed = try await runEnrichmentPhase(
                sourceID: sourceID,
                root: root,
                generation: discovery.generation,
                discovered: discovery.discovered,
                verifyAll: verifyAll,
                progress: progress
            )
            try finalizeSource(
                sourceID: sourceID,
                complete: discovery.complete,
                scanError: discovery.scanError
            )
            await progress(IndexProgress(sourceID: sourceID, phase: discovery.complete ? "Up to date" : "Scan incomplete", discovered: discovery.discovered, processed: processed))
        } catch {
            handleScanError(sourceID: sourceID, error: error)
            throw error
        }
        return true
    }

    /// Phase 1 only: fast metadata-only directory discovery & reconciliation so filenames and folders
    /// across multiple sources become searchable immediately before Phase 2/3 extraction & embeddings run.
    @discardableResult
    public func discover(sourceID: String, verifyAll: Bool = false, scopes requestedScopes: [String]? = nil, progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async throws -> Bool {
        guard !activeScans.contains(sourceID) else { return false }
        let row = try rawSource(sourceID)
        guard row.int("paused") == 0 else { return false }
        guard let root = try probe(row) else { throw DatabaseError(message: "The source is offline or inaccessible. Its existing index has been retained.") }
        activeScans.insert(sourceID)
        let initialExclusions = decodeExclusions(row.string("exclusions"))
        scanExclusions[sourceID] = initialExclusions
        scanExclusionMatchers[sourceID] = ExclusionMatcher(patterns: initialExclusions)
        exclusionMatcherCompilations += 1
        defer {
            activeScans.remove(sourceID)
            scanExclusions.removeValue(forKey: sourceID)
            scanExclusionMatchers.removeValue(forKey: sourceID)
            pendingScanScopes.removeValue(forKey: sourceID)
            priorityScanScopes.removeValue(forKey: sourceID)
        }
        do {
            let discovery = try await runDiscoveryPhase(
                sourceID: sourceID,
                row: row,
                root: root,
                verifyAll: verifyAll,
                requestedScopes: requestedScopes,
                progress: progress
            )
            try database.transaction {
                try database.execute("DELETE FROM scan_directories WHERE source_id=?", [.text(sourceID)])
                try database.execute(
                    "UPDATE sources SET scan_generation=NULL,scan_scopes=NULL,scan_incomplete=?,last_error=? WHERE id=?",
                    [.integer(discovery.complete ? 0 : 1), discovery.complete ? .null : .text(discovery.scanError ?? "The scan was incomplete; missing files were retained."), .text(sourceID)]
                )
            }
            try syncHotSource(sourceID)
        } catch {
            handleScanError(sourceID: sourceID, error: error)
            throw error
        }
        return true
    }

    /// Phase 2 & 3 only: runs queued text extraction, OCR, and vector backfill for an already-discovered source.
    @discardableResult
    public func enrich(sourceID: String, progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async throws -> Bool {
        guard !activeScans.contains(sourceID) else { return false }
        let row = try rawSource(sourceID)
        guard row.int("paused") == 0 else { return false }
        guard let root = try probe(row) else { throw DatabaseError(message: "The source is offline or inaccessible. Its existing index has been retained.") }
        activeScans.insert(sourceID)
        let initialExclusions = decodeExclusions(row.string("exclusions"))
        scanExclusions[sourceID] = initialExclusions
        scanExclusionMatchers[sourceID] = ExclusionMatcher(patterns: initialExclusions)
        exclusionMatcherCompilations += 1
        defer {
            activeScans.remove(sourceID)
            scanExclusions.removeValue(forKey: sourceID)
            scanExclusionMatchers.removeValue(forKey: sourceID)
        }
        let wasIncomplete = row.int("scan_incomplete") != 0
        let priorError = row.optionalString("last_error")
        let discovered = Int(try database.rows("SELECT COUNT(*) AS count FROM files WHERE source_id=?", [.text(sourceID)]).first?.int("count") ?? 0)
        do {
            try database.execute("UPDATE sources SET availability='scanning' WHERE id=?", [.text(sourceID)])
            try syncHotSource(sourceID)
            let processed = try await runEnrichmentPhase(
                sourceID: sourceID,
                root: root,
                generation: nil,
                discovered: discovered,
                progress: progress
            )
            try finalizeSource(sourceID: sourceID, complete: !wasIncomplete, scanError: priorError)
            await progress(IndexProgress(sourceID: sourceID, phase: !wasIncomplete ? "Up to date" : "Scan incomplete", discovered: discovered, processed: processed))
        } catch {
            handleScanError(sourceID: sourceID, error: error)
            throw error
        }
        return true
    }

    private func handleScanError(sourceID: String, error: Error) {
        if let row = try? rawSource(sourceID) {
            if error is CancellationError {
                try? database.execute("UPDATE sources SET availability='paused',paused=1 WHERE id=?", [.text(sourceID)])
            } else if row.string("availability") != "offline" {
                try? database.execute("UPDATE sources SET availability='error',last_error=? WHERE id=?", [.text(error.localizedDescription), .text(sourceID)])
            }
            try? syncHotSource(sourceID)
        }
    }

    private func finalizeSource(sourceID: String, complete: Bool, scanError: String?) throws {
        let fresh = try rawSource(sourceID)
        try database.transaction {
            if complete {
                try database.execute(
                    "UPDATE sources SET availability=?,last_scan=?,last_error=NULL,scan_generation=NULL,scan_scopes=NULL,scan_incomplete=0 WHERE id=?",
                    [.text(fresh.int("paused") == 1 ? "paused" : "online"), .real(Date().timeIntervalSince1970), .text(sourceID)]
                )
            } else {
                try database.execute(
                    "UPDATE sources SET availability='error',last_error=?,scan_generation=NULL,scan_scopes=NULL,scan_incomplete=0 WHERE id=?",
                    [.text(scanError ?? "The scan was incomplete; missing files were retained."), .text(sourceID)]
                )
            }
            try database.execute("DELETE FROM scan_directories WHERE source_id=?", [.text(sourceID)])
        }
        try syncHotSource(sourceID)
    }

    private func runDiscoveryPhase(
        sourceID: String,
        row: SQLRow,
        root: URL,
        verifyAll: Bool,
        requestedScopes: [String]?,
        progress: @escaping @Sendable (IndexProgress) async -> Void
    ) async throws -> DiscoveryOutcome {
        // Interrupted scoped scans restart as a full reconciliation; full scans retain their durable frontier.
        let interruptedScopedScan = row.optionalString("scan_scopes") != nil
        var scopes = ChangeJournal.minimalScopes((verifyAll || interruptedScopedScan || row.optionalString("scan_generation") != nil) ? [""] : (requestedScopes ?? [""]))
        if scopes != [""] {
            scopes = ChangeJournal.minimalScopes(scopes.map { scope in
                var candidate = scope
                while !candidate.isEmpty {
                    var directory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: root.appendingPathComponent(candidate).path, isDirectory: &directory), directory.boolValue { break }
                    candidate = (candidate as NSString).deletingLastPathComponent
                }
                return candidate
            })
        }
        let generation = (verifyAll || interruptedScopedScan || requestedScopes != nil ? nil : row.optionalString("scan_generation")) ?? UUID().uuidString
        let continuing = row.optionalString("scan_generation") == generation
        var discovered = continuing ? Int(try database.rows("SELECT COUNT(*) AS count FROM files WHERE source_id=? AND generation=?", [.text(sourceID), .text(generation)]).first?.int("count") ?? 0) : 0
        var complete = !continuing || row.int("scan_incomplete") == 0
        var scanError: String?
        let indexRoot = databaseURL.deletingLastPathComponent().standardizedFileURL.path
        let sourceHasExistingFiles = try !database.rows("SELECT 1 FROM files WHERE source_id=? LIMIT 1", [.text(sourceID)]).isEmpty
        let listConcurrency = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        let deviceIDLookup = deviceIDProvider
        let rootDeviceID = deviceIDLookup(root)
        let coveredPrefixes = try coveredChildSourcePrefixes(for: sourceID, root: root)

        try database.transaction {
            try database.execute("UPDATE sources SET availability='scanning',last_error=NULL WHERE id=?", [.text(sourceID)])
            if !continuing {
                try database.execute("DELETE FROM scan_directories WHERE source_id=?", [.text(sourceID)])
                for scope in scopes where !IgnoreRules.isSkippedSystemPath(scope)
                    && !IgnoreRules.isSkippedBundlePath(scope)
                    && !IgnoreRules.shouldIgnore(relativePath: scope)
                    && !LocalFiles.isCoveredByPrefixes(scope, prefixes: coveredPrefixes) {
                    try database.execute("INSERT INTO scan_directories(source_id,relative_path) VALUES(?,?)", [.text(sourceID), .text(scope)])
                }
                try database.execute("UPDATE sources SET scan_scopes=?,scan_generation=?,scan_incomplete=0 WHERE id=?", [scopes == [""] ? .null : .text("scoped"), .text(generation), .text(sourceID)])
            } else {
                // Prune any skipped system, bundle, cross-mount, child-source, installable/cache, or excluded directories left behind in a resumed frontier.
                let resumeMatcher = try cachedExclusionMatcher(sourceID)
                let pending = try database.rows("SELECT relative_path FROM scan_directories WHERE source_id=? AND done=0", [.text(sourceID)])
                for pendingRow in pending {
                    let relative = pendingRow.string("relative_path")
                    let crossesMount: Bool = {
                        guard let rootDeviceID, !relative.isEmpty else { return false }
                        let candidateURL = root.appendingPathComponent(relative, isDirectory: true)
                        guard let candidateDev = deviceIDLookup(candidateURL) else { return false }
                        return candidateDev != rootDeviceID
                    }()
                    if IgnoreRules.isSkippedSystemPath(relative)
                        || IgnoreRules.isSkippedBundlePath(relative)
                        || LocalFiles.isCoveredByPrefixes(relative, prefixes: coveredPrefixes)
                        || crossesMount
                        || resumeMatcher.matchesRelativePath(relative) {
                        try database.execute("DELETE FROM scan_directories WHERE source_id=? AND relative_path=?", [.text(sourceID), .text(relative)])
                    }
                }
            }
        }
        try syncHotSource(sourceID)

        let skippedBundleExtensions = IgnoreRules.skippedBundleExtensions
        let noIndexCache = NoIndexDirectoryCache()

        // Phase 1: Batched parallel directory discovery with a single SQLite commit per batch.
        while true {
            try checkScan(sourceID)
            let batchDirs = try nextScanDirectories(sourceID, limit: 16)
            guard !batchDirs.isEmpty else { break }

            let matcher = try cachedExclusionMatcher(sourceID)
            var skippedDirs: [String] = []
            var dirItems: [(relative: String, url: URL)] = []
            dirItems.reserveCapacity(batchDirs.count)
            for relative in batchDirs {
                let url = relative.isEmpty ? root : root.appendingPathComponent(relative, isDirectory: true)
                if IgnoreRules.isSkippedSystemPath(relative)
                    || IgnoreRules.isSkippedSystemPath(url.path)
                    || IgnoreRules.isSkippedBundlePath(relative)
                    || LocalFiles.isCoveredByPrefixes(relative, prefixes: coveredPrefixes)
                    || matcher.matchesRelativePath(relative) {
                    skippedDirs.append(relative)
                } else {
                    dirItems.append((relative: relative, url: url))
                }
            }

            let listed = try await IndexingWorkers.listBatch(
                dirItems,
                root: root,
                matcher: matcher,
                noIndexCache: noIndexCache,
                rootDeviceID: rootDeviceID,
                deviceIDProvider: deviceIDLookup,
                coveredPrefixes: coveredPrefixes,
                concurrency: listConcurrency
            )
            try checkScan(sourceID)

            // Re-read exclusions and source config in case settings changed while off-actor listing ran.
            let sourceConfig = try source(sourceID)
            let currentMatcher = try cachedExclusionMatcher(sourceID)

            var foldersToUpsert: [(relative: String, name: String)] = []
            var subdirsToQueue: [String] = []
            var filesToObserve: [PreparedFileEntry] = []
            var completedDirs: [String] = skippedDirs
            var failedDirs: [(relative: String, error: Error)] = []

            for item in listed {
                switch item.outcome {
                case .failure(let error):
                    if error is CancellationError { throw CancellationError() }
                    failedDirs.append((item.relative, error))
                    completedDirs.append(item.relative)
                case .success(let entries):
                    guard let entries else {
                        completedDirs.append(item.relative)
                        continue
                    }
                    if !currentMatcher.matchesRelativePath(item.relative) && !LocalFiles.isCoveredByPrefixes(item.relative, prefixes: coveredPrefixes) {
                        foldersToUpsert.append((item.relative, item.url.lastPathComponent))
                    }
                    for entry in entries {
                        let name = entry.url.lastPathComponent
                        let path = item.relative.isEmpty ? name : item.relative + "/" + name
                        guard !entry.isSymlink,
                              !IgnoreRules.isSkippedSystemPath(path),
                              !IgnoreRules.isSkippedSystemPath(entry.url.path),
                              !LocalFiles.isCoveredByPrefixes(path, prefixes: coveredPrefixes),
                              !currentMatcher.matchesChild(name: name, relativePath: path) else { continue }
                        // Never index the app's own database, WAL or caches when its parent is selected.
                        if entry.url.path == indexRoot || entry.url.path.hasPrefix(indexRoot + "/") { continue }
                        if entry.isDirectory {
                            let ext = entry.url.pathExtension.lowercased()
                            guard !skippedBundleExtensions.contains(ext) else { continue }
                            subdirsToQueue.append(path)
                        } else if entry.isRegular {
                            filesToObserve.append(PreparedFileEntry(relative: path, url: entry.url, stamp: entry.stamp))
                        }
                    }
                    completedDirs.append(item.relative)
                }
            }

            // Handle any directory enumeration errors cleanly.
            for failure in failedDirs {
                complete = false
                try database.execute("UPDATE sources SET scan_incomplete=1 WHERE id=?", [.text(sourceID)])
                scanError = "Could not enumerate \(failure.relative.isEmpty ? root.lastPathComponent : failure.relative): \(failure.error.localizedDescription)"
                if LocalFiles.permissionError(failure.error) {
                    if failure.relative.isEmpty { try revokeSource(sourceID) }
                    else { try revokeScope(sourceID, relative: failure.relative) }
                }
            }

            // Batch-prefetch existing file metadata in chunks of 400 (0 SELECTs for initial scans).
            var existingByPath: [String: ExistingFileInfo] = [:]
            if sourceHasExistingFiles && !filesToObserve.isEmpty {
                existingByPath.reserveCapacity(filesToObserve.count)
                for start in stride(from: 0, to: filesToObserve.count, by: 400) {
                    let slice = filesToObserve[start..<min(start + 400, filesToObserve.count)]
                    let placeholders = slice.map { _ in "?" }.joined(separator: ",")
                    let args: [SQLValue] = [.text(sourceID)] + slice.map { .text($0.relative) }
                    let rows = try database.rows("""
                        SELECT f.id,f.relative_path,f.size,f.mtime,f.ctime,f.status,f.indexed_at,f.indexed_mtime,f.detail,c.extractor
                        FROM files f LEFT JOIN contents c ON c.id=f.content_id
                        WHERE f.source_id=? AND f.relative_path IN (\(placeholders))
                        """, args)
                    for r in rows {
                        existingByPath[r.string("relative_path")] = ExistingFileInfo(
                            id: r.int("id"),
                            size: r.int("size"),
                            mtime: r.double("mtime"),
                            ctime: r.double("ctime"),
                            status: r.string("status"),
                            indexedAt: r.date("indexed_at")?.timeIntervalSince1970,
                            indexedMtime: r.date("indexed_mtime")?.timeIntervalSince1970,
                            detail: r.optionalString("detail"),
                            extractor: r.optionalString("extractor")
                        )
                    }
                }
            }

            // Commit folders, new subdirectories, observed files, and done=1 marks in batched transactions (<= 1,000 files per commit).
            let chunkSize = 1000
            let totalFileChunks = max(1, (filesToObserve.count + chunkSize - 1) / chunkSize)
            var discoveredFileIDs: [Int64] = []
            discoveredFileIDs.reserveCapacity(filesToObserve.count)

            for chunkIndex in 0..<totalFileChunks {
                try checkScan(sourceID)
                let start = chunkIndex * chunkSize
                let end = min(start + chunkSize, filesToObserve.count)
                let isFirstChunk = chunkIndex == 0
                let isLastChunk = chunkIndex == totalFileChunks - 1

                try database.transaction {
                    if isFirstChunk {
                        for folder in foldersToUpsert {
                            try database.execute("""
                                INSERT INTO folders(source_id,relative_path,name,generation) VALUES(?,?,?,?)
                                ON CONFLICT(source_id,relative_path) DO UPDATE SET generation=excluded.generation,name=excluded.name
                                """, [.text(sourceID), .text(folder.relative), .text(folder.name), .text(generation)])
                        }
                        for subdir in subdirsToQueue {
                            try database.execute("INSERT OR IGNORE INTO scan_directories(source_id,relative_path) VALUES(?,?)", [.text(sourceID), .text(subdir)])
                        }
                    }

                    if start < end {
                        for item in filesToObserve[start..<end] {
                            do {
                                let fileID = try observeInTransaction(
                                    item.url,
                                    stamp: item.stamp,
                                    relative: item.relative,
                                    sourceID: sourceID,
                                    sourceConfig: sourceConfig,
                                    generation: generation,
                                    verifyAll: verifyAll,
                                    existing: existingByPath[item.relative]
                                )
                                discoveredFileIDs.append(fileID)
                                discovered += 1
                            } catch {
                                complete = false
                                scanError = error.localizedDescription
                                try database.execute("UPDATE sources SET scan_incomplete=1 WHERE id=?", [.text(sourceID)])
                            }
                        }
                    }

                    if isLastChunk {
                        for doneRelative in completedDirs {
                            try database.execute("UPDATE scan_directories SET done=1 WHERE source_id=? AND relative_path=?", [.text(sourceID), .text(doneRelative)])
                        }
                    }
                }
            }

            hotIndex.refreshCounts(for: sourceID, from: database, clearedRevokedIDs: discoveredFileIDs)

            let reportedPath = batchDirs.first ?? ""
            await progress(IndexProgress(sourceID: sourceID, phase: "Discovering files", discovered: discovered, processed: 0, currentPath: reportedPath))
            await Task.yield()
        }

        try checkScan(sourceID)
        // A failed or partial enumeration cannot turn into deletion, even when a mount remains present.
        if complete {
            guard let _ = try probe(try rawSource(sourceID)) else { throw DatabaseError(message: "Source disconnected during reconciliation. Nothing was deleted.") }
            try database.transaction {
                var removedContentIDs = Set<Int64>()
                for scope in scopes {
                    let contentRows = try database.rows(
                        "SELECT DISTINCT content_id FROM files WHERE source_id=? AND generation<>? AND content_id IS NOT NULL AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)",
                        [.text(sourceID), .text(generation), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")]
                    )
                    for row in contentRows {
                        removedContentIDs.insert(row.int("content_id"))
                    }
                    try database.execute("DELETE FROM folders WHERE source_id=? AND generation<>? AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(generation), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")])
                    try database.execute("DELETE FROM files WHERE source_id=? AND generation<>? AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(generation), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")])
                }
                try cleanOrphans(candidateContentIDs: removedContentIDs)
            }
            try database.execute("UPDATE sources SET availability='scanning' WHERE id=?", [.text(sourceID)])
            try hotIndex.reloadSource(sourceID, from: database)
        }
        return DiscoveryOutcome(discovered: discovered, complete: complete, scanError: scanError, generation: generation)
    }

    private func runEnrichmentPhase(
        sourceID: String,
        root: URL,
        generation: String?,
        discovered: Int,
        verifyAll: Bool = false,
        progress: @escaping @Sendable (IndexProgress) async -> Void
    ) async throws -> Int {
        var totalProcessed = 0
        // Phase 2: Parallel extraction outside the actor with batched SQLite commits. OCR is its own lower-priority pass.
        let processorCount = ProcessInfo.processInfo.activeProcessorCount
        let imageExts = DocumentExtractor.imageExtensions.sorted()
        let imagePlaceholders = imageExts.map { _ in "?" }.joined(separator: ",")
        let imageArgs = imageExts.map(SQLValue.text)
        let coveredPrefixes = try coveredChildSourcePrefixes(for: sourceID, root: root)

        for phase in ["text", "ocr"] {
            let isOCR = phase == "ocr"
            let sourceConfig = try source(sourceID)
            if isOCR, !sourceConfig.anyOCREnabled { continue }

            let ocrExtClause: String
            let ocrExtArgs: [SQLValue]
            if isOCR {
                if sourceConfig.ocrEnabled && !sourceConfig.imageOCREnabled {
                    ocrExtClause = " AND lower(f.ext) NOT IN (\(imagePlaceholders))"
                    ocrExtArgs = imageArgs
                } else if !sourceConfig.ocrEnabled && sourceConfig.imageOCREnabled {
                    ocrExtClause = " AND lower(f.ext) IN (\(imagePlaceholders))"
                    ocrExtArgs = imageArgs
                } else {
                    ocrExtClause = ""
                    ocrExtArgs = []
                }
            } else {
                ocrExtClause = ""
                ocrExtArgs = []
            }

            let phaseStartNow = Date().timeIntervalSince1970
            let phaseTotal: Int
            if let generation {
                phaseTotal = Int(try database.rows("""
                    SELECT COUNT(*) AS count FROM jobs j JOIN files f ON f.id=j.file_id
                    WHERE f.source_id=? AND j.phase=? AND j.retry_at<=? AND f.generation=?\(ocrExtClause)
                    """, [.text(sourceID), .text(phase), .real(phaseStartNow), .text(generation)] + ocrExtArgs).first?.int("count") ?? 0)
            } else {
                phaseTotal = Int(try database.rows("""
                    SELECT COUNT(*) AS count FROM jobs j JOIN files f ON f.id=j.file_id
                    WHERE f.source_id=? AND j.phase=? AND j.retry_at<=?\(ocrExtClause)
                    """, [.text(sourceID), .text(phase), .real(phaseStartNow)] + ocrExtArgs).first?.int("count") ?? 0)
            }
            guard phaseTotal > 0 else { continue }

            let phaseLabel = isOCR ? "Recognizing scanned text" : "Indexing documents"
            let batchSize = isOCR ? 10 : 25
            let workerCount = isOCR ? min(4, max(2, processorCount / 3)) : min(6, max(4, processorCount / 2))
            var phaseProcessed = 0
            var cursor: Int64 = 0
            var lastPath = ""

            if isOCR && !verifyAll {
                let fastAttached = try await attachCachedOCRJobs(
                    sourceID: sourceID,
                    root: root,
                    generation: generation,
                    sourceConfig: sourceConfig,
                    ocrExtClause: ocrExtClause,
                    ocrExtArgs: ocrExtArgs,
                    coveredPrefixes: coveredPrefixes,
                    concurrency: min(8, max(4, processorCount / 2)),
                    phaseLabel: phaseLabel,
                    phaseTotal: phaseTotal,
                    progress: progress
                )
                phaseProcessed += fastAttached
                totalProcessed += fastAttached
            }

            while true {
                try checkScan(sourceID)
                let now = Date().timeIntervalSince1970
                let batch: [SQLRow]
                if let generation {
                    batch = try database.rows("""
                        SELECT f.*,j.phase,j.attempts FROM jobs j JOIN files f ON f.id=j.file_id
                        WHERE f.source_id=? AND j.phase=? AND j.retry_at<=? AND f.generation=?\(ocrExtClause) AND f.id>?
                        ORDER BY f.id LIMIT ?
                        """, [.text(sourceID), .text(phase), .real(now), .text(generation)] + ocrExtArgs + [.integer(cursor), .integer(Int64(batchSize))])
                } else {
                    batch = try database.rows("""
                        SELECT f.*,j.phase,j.attempts FROM jobs j JOIN files f ON f.id=j.file_id
                        WHERE f.source_id=? AND j.phase=? AND j.retry_at<=?\(ocrExtClause) AND f.id>?
                        ORDER BY f.id LIMIT ?
                        """, [.text(sourceID), .text(phase), .real(now)] + ocrExtArgs + [.integer(cursor), .integer(Int64(batchSize))])
                }
                guard !batch.isEmpty else { break }
                cursor = batch.last!.int("id")
                let currentPath = batch.first?.string("relative_path") ?? ""
                lastPath = currentPath
                let effectiveTotal = max(phaseTotal, phaseProcessed + batch.count)
                await progress(IndexProgress(sourceID: sourceID, phase: phaseLabel, discovered: effectiveTotal, processed: phaseProcessed, currentPath: currentPath, phaseTotal: effectiveTotal))
                let batchProcessed = try await processBatch(batch, root: root, sourceID: sourceID, ocr: isOCR, verifyAll: verifyAll, coveredPrefixes: coveredPrefixes, concurrency: workerCount)
                phaseProcessed += batchProcessed
                totalProcessed += batchProcessed
                await Task.yield()
            }
            if phaseProcessed > 0 {
                let finalTotal = max(phaseTotal, phaseProcessed)
                await progress(IndexProgress(sourceID: sourceID, phase: phaseLabel, discovered: finalTotal, processed: phaseProcessed, currentPath: lastPath, phaseTotal: finalTotal))
            }
        }
        // Phase 3: Decoupled cross-file vector embedding pass with no artificial throttling.
        try await backfillVectors(sourceID: sourceID, progress: progress, discovered: discovered, processed: totalProcessed)
        return totalProcessed
    }

    /// DB-level fast-path for `phase = 'ocr'`: joins queued OCR jobs against already-cached
    /// `(fingerprint, extractor)` rows in `contents`, verifies `(size, mtime)` via lightweight `lstat`
    /// without reading file bytes, and bulk-attaches hits before entering Vision OCR batches.
    private func attachCachedOCRJobs(
        sourceID: String,
        root: URL,
        generation: String?,
        sourceConfig: SourceRecord,
        ocrExtClause: String,
        ocrExtArgs: [SQLValue],
        coveredPrefixes: [String],
        concurrency: Int,
        phaseLabel: String,
        phaseTotal: Int,
        progress: @escaping @Sendable (IndexProgress) async -> Void
    ) async throws -> Int {
        var totalAttached = 0
        var cursor: Int64 = 0
        let versionPrefix = DocumentExtractor.version + ":"
        let extractorMatchClause: String
        let extractorArgs: [SQLValue]
        switch sourceConfig.ocrQuality {
        case .accurate:
            extractorMatchClause = "c.extractor = ? || lower(f.ext) || ':ocr:accurate'"
            extractorArgs = [.text(versionPrefix)]
        case .fast:
            extractorMatchClause = "(c.extractor = ? || lower(f.ext) || ':ocr:accurate' OR c.extractor = ? || lower(f.ext) || ':ocr')"
            extractorArgs = [.text(versionPrefix), .text(versionPrefix)]
        }
        let generationClause = generation == nil ? "" : " AND f.generation=?"

        while true {
            try checkScan(sourceID)
            let now = Date().timeIntervalSince1970
            var args: [SQLValue] = extractorArgs + [.text(sourceID), .real(now)]
            if let generation { args.append(.text(generation)) }
            args += ocrExtArgs
            args += [.integer(cursor), .integer(500)]

            let joined = try database.rows("""
                SELECT f.id, f.relative_path, f.size, f.mtime, f.indexed_mtime,
                       f.content_id AS old_content_id, f.fingerprint,
                       c.id AS cached_content_id, c.status AS cached_status,
                       c.detail AS cached_detail, c.extractor AS cached_extractor
                FROM jobs j
                JOIN files f ON f.id = j.file_id
                JOIN contents c ON c.fingerprint = f.fingerprint AND \(extractorMatchClause)
                WHERE f.source_id = ? AND j.phase = 'ocr' AND j.retry_at <= ?\(generationClause)\(ocrExtClause)
                  AND f.fingerprint IS NOT NULL AND f.fingerprint <> ''
                  AND f.id > ?
                ORDER BY f.id, CASE WHEN c.extractor LIKE '%:accurate' THEN 0 ELSE 1 END
                LIMIT ?
                """, args)
            guard !joined.isEmpty else { break }

            // Deduplicate if both `:ocr:accurate` and `:ocr` exist for the same file (accurate ordered first).
            var seenIDs = Set<Int64>()
            var candidates: [SQLRow] = []
            candidates.reserveCapacity(joined.count)
            for row in joined {
                let id = row.int("id")
                if seenIDs.insert(id).inserted {
                    candidates.append(row)
                }
            }
            cursor = candidates.last!.int("id")

            let matcher = try cachedExclusionMatcher(sourceID)
            var excludedIDs: [Int64] = []
            var coveredIDs: [Int64] = []
            var toVerify: [(row: SQLRow, original: URL)] = []
            toVerify.reserveCapacity(candidates.count)

            for row in candidates {
                let id = row.int("id")
                let relative = row.string("relative_path")
                if matcher.matchesRelativePath(relative) {
                    excludedIDs.append(id)
                    continue
                }
                if LocalFiles.isCoveredByPrefixes(relative, prefixes: coveredPrefixes) {
                    coveredIDs.append(id)
                    continue
                }
                let recordedMtime = row.double("mtime")
                let recordedIndexedMtime = row.date("indexed_mtime")?.timeIntervalSince1970
                let fingerprintFresh = recordedIndexedMtime.map { abs($0 - recordedMtime) <= 0.000001 } ?? true
                guard fingerprintFresh else { continue }
                toVerify.append((row: row, original: root.appendingPathComponent(relative)))
            }

            let stampOutcomes = try await IndexingWorkers.verifyStampsBatch(
                toVerify.map { (fileID: $0.row.int("id"), original: $0.original, recordedSize: $0.row.int("size"), recordedMtime: $0.row.double("mtime")) },
                concurrency: concurrency
            )
            try checkScan(sourceID)

            let currentMatcher = try cachedExclusionMatcher(sourceID)
            let commitNow = Date().timeIntervalSince1970
            var hotUpdates: [HotFileStatusUpdate] = []
            var batchAttached = 0

            try database.transaction {
                for id in excludedIDs {
                    try database.execute("DELETE FROM files WHERE id=?", [.integer(id)])
                }
                for id in coveredIDs {
                    try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(id)])
                }
                for entry in toVerify {
                    let row = entry.row
                    let fileID = row.int("id")
                    let relative = row.string("relative_path")
                    guard !currentMatcher.matchesRelativePath(relative),
                          let outcome = stampOutcomes[fileID] else { continue }
                    switch outcome {
                    case .unchanged(let liveStamp):
                        let contentID = row.int("cached_content_id")
                        guard try !database.rows("SELECT id FROM contents WHERE id=?", [.integer(contentID)]).isEmpty else { continue }
                        let status = row.string("cached_status")
                        let detail = row.optionalString("cached_detail")
                        let mtime = liveStamp.modified.timeIntervalSince1970
                        let ctime = liveStamp.changed.timeIntervalSince1970
                        try database.execute(
                            "UPDATE files SET content_id=?,status=?,detail=?,indexed_at=?,indexed_mtime=?,mtime=?,ctime=?,size=? WHERE id=?",
                            [.integer(contentID), .text(status), detail.map(SQLValue.text) ?? .null, .real(commitNow), .real(mtime), .real(mtime), .real(ctime), .integer(liveStamp.size), .integer(fileID)]
                        )
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(fileID)])
                        if let previousID = row.optionalInt("old_content_id").map(Int64.init), previousID != contentID {
                            try database.execute("DELETE FROM contents WHERE id=? AND NOT EXISTS(SELECT 1 FROM files WHERE content_id=?)", [.integer(previousID), .integer(previousID)])
                        }
                        hotUpdates.append(HotFileStatusUpdate(
                            fileID: fileID,
                            status: ContentStatus(rawValue: status) ?? .indexed,
                            detail: detail,
                            indexedAt: commitNow,
                            indexedMtime: mtime,
                            mtime: mtime
                        ))
                        batchAttached += 1
                    case .missing:
                        let missingDetail = "File no longer exists at this location."
                        try database.execute("UPDATE files SET status='failed',detail=? WHERE id=?", [.text(missingDetail), .integer(fileID)])
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(fileID)])
                        hotUpdates.append(HotFileStatusUpdate(fileID: fileID, status: .failed, detail: missingDetail))
                        batchAttached += 1
                    case .changed:
                        // Leave in `jobs` so the main Stage A->C pipeline re-reads and re-OCRs the modified file.
                        break
                    }
                }
            }

            for id in excludedIDs { hotIndex.markFileDenied(id) }
            if !hotUpdates.isEmpty {
                hotIndex.updateFileStatuses(sourceID: sourceID, updates: hotUpdates, dataVersion: try? database.dataVersion())
            }
            if !excludedIDs.isEmpty || !coveredIDs.isEmpty || !hotUpdates.isEmpty {
                hotIndex.refreshCounts(for: sourceID, from: database)
            }
            totalAttached += batchAttached + excludedIDs.count + coveredIDs.count
            if batchAttached > 0, let lastPath = candidates.last?.string("relative_path") {
                await progress(IndexProgress(sourceID: sourceID, phase: phaseLabel, discovered: max(phaseTotal, totalAttached), processed: totalAttached, currentPath: lastPath, phaseTotal: max(phaseTotal, totalAttached)))
            }
        }
        return totalAttached
    }

    /// Move changed subtrees ahead of an active full scan, including folders it
    /// already visited. The durable change journal remains authoritative until
    /// a completed reconciliation acknowledges its batch.
    public func prioritizeScanScopes(sourceID: String, scopes: [String]) throws {
        guard activeScans.contains(sourceID), try rawSource(sourceID).optionalString("scan_scopes") == nil else { return }
        pendingScanScopes[sourceID] = ChangeJournal.minimalScopes((pendingScanScopes[sourceID] ?? []) + scopes)
    }

    private func cachedExclusions(_ sourceID: String) throws -> [String] {
        if let cached = scanExclusions[sourceID] { return cached }
        let exclusions = try source(sourceID).exclusions
        scanExclusions[sourceID] = exclusions
        return exclusions
    }

    private func cachedExclusionMatcher(_ sourceID: String) throws -> ExclusionMatcher {
        if let cached = scanExclusionMatchers[sourceID] { return cached }
        let exclusions = try cachedExclusions(sourceID)
        let compiled = ExclusionMatcher(patterns: exclusions)
        scanExclusionMatchers[sourceID] = compiled
        exclusionMatcherCompilations += 1
        return compiled
    }

    /// Computes minimized root-relative prefixes for any other configured sources whose path
    /// lies strictly inside `root`, so parent sources (such as `/`) skip subtrees already
    /// owned by more-specific child sources (such as `Desktop`, `Documents`, `Downloads`).
    func coveredChildSourcePrefixes(for sourceID: String, root: URL) throws -> [String] {
        let rootPath = Self.canonicalCoveragePath(root.path)
        let others = try database.rows("SELECT id, path FROM sources WHERE id <> ?", [.text(sourceID)])
        var rawPrefixes: [String] = []
        for other in others {
            let childPath = Self.canonicalCoveragePath(other.string("path"))
            guard childPath != rootPath else { continue }
            let relative: String
            if rootPath == "/" {
                guard childPath.hasPrefix("/") else { continue }
                relative = String(childPath.dropFirst())
            } else {
                guard childPath.hasPrefix(rootPath + "/") else { continue }
                relative = String(childPath.dropFirst(rootPath.count + 1))
            }
            let trimmed = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !trimmed.isEmpty {
                rawPrefixes.append(trimmed)
            }
        }
        return ChangeJournal.minimalScopes(rawPrefixes)
    }

    private static func canonicalCoveragePath(_ raw: String) -> String {
        var path = URL(fileURLWithPath: raw).standardizedFileURL.path
        if path.hasPrefix("/System/Volumes/Data/") {
            path = String(path.dropFirst("/System/Volumes/Data".count))
        }
        if path == "/private/tmp" || path.hasPrefix("/private/tmp/")
            || path == "/private/var" || path.hasPrefix("/private/var/") {
            path = String(path.dropFirst("/private".count))
        }
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private func nextScanDirectories(_ sourceID: String, limit: Int) throws -> [String] {
        if let changed = pendingScanScopes.removeValue(forKey: sourceID) {
            try database.transaction {
                for scope in changed {
                    try database.execute("UPDATE scan_directories SET done=0 WHERE source_id=? AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")])
                    try database.execute("INSERT OR IGNORE INTO scan_directories(source_id,relative_path) VALUES(?,?)", [.text(sourceID), .text(scope)])
                }
            }
            priorityScanScopes[sourceID] = ChangeJournal.minimalScopes((priorityScanScopes[sourceID] ?? []) + changed)
        }
        while let scope = priorityScanScopes[sourceID]?.first {
            if let next = try database.rows("SELECT relative_path FROM scan_directories WHERE source_id=? AND done=0 AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?) ORDER BY length(relative_path),relative_path LIMIT 1", [.text(sourceID), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")]).first {
                return [next.string("relative_path")]
            }
            priorityScanScopes[sourceID]?.removeFirst()
        }
        let rows = try database.rows(
            "SELECT relative_path FROM scan_directories WHERE source_id=? AND done=0 ORDER BY CASE WHEN relative_path='Documents' OR relative_path LIKE 'Documents/%' THEN 0 WHEN relative_path='Desktop' OR relative_path LIKE 'Desktop/%' THEN 1 ELSE 2 END,length(relative_path),relative_path LIMIT ?",
            [.text(sourceID), .integer(Int64(max(1, limit)))]
        )
        return rows.map { $0.string("relative_path") }
    }

    func checkScan(_ id: String) throws {
        try Task.checkCancellation()
        if try rawSource(id).int("paused") == 1 { throw CancellationError() }
    }

    private func observeInTransaction(
        _ url: URL,
        stamp cachedStamp: FileStamp?,
        relative: String,
        sourceID: String,
        sourceConfig: SourceRecord,
        generation: String,
        verifyAll: Bool,
        existing: ExistingFileInfo?
    ) throws -> Int64 {
        let stamp = try cachedStamp ?? FileStamp.read(url)
        let mtime = stamp.modified.timeIntervalSince1970
        let ctime = stamp.changed.timeIntervalSince1970
        let ext = url.pathExtension.lowercased()
        let isDocument = SearchPresentation.isDocument(extension: ext)
        let name = url.lastPathComponent
        let isImage = DocumentExtractor.isImageExtension(ext)
        let supported = !SearchPresentation.isDependencyPath(relative) && (DocumentExtractor.supportedExtensions.contains(ext) || ["readme", "license", "makefile", "dockerfile", "gemfile", ".gitignore"].contains(name.lowercased()))
        let sizeOrMtimeChanged = existing == nil || existing!.size != stamp.size || abs(existing!.mtime - mtime) > 0.000001
        let changed = sizeOrMtimeChanged || abs(existing!.ctime - ctime) > 0.000001
        let isCloudPlaceholder = existing?.detail == LocalFiles.cloudEvictedDetail
        let needsRetry = ["denied", "queued"].contains(existing?.status ?? "")
            || (supported && existing?.status == "unsupported" && !isCloudPlaceholder)
        let versionChanged = existing?.extractor.map { !$0.hasPrefix(DocumentExtractor.version + ":" + ext + ":") } ?? false
        let failedNeedsRequeue = existing?.status == "failed" && (sizeOrMtimeChanged || versionChanged || verifyAll)
        let shouldProcess = existing?.status == "failed"
            ? failedNeedsRequeue
            : (changed || verifyAll || needsRetry || versionChanged)

        // Pre-Stage-A per-format size cap: keep oversized files metadata/filename-searchable without queueing or streaming.
        if supported && stamp.size > DocumentExtractor.maximumBytes(forExtension: ext) {
            let limitDetail = DocumentExtractor.sizeLimitDetail(forExtension: ext)
            if let existing, !sizeOrMtimeChanged && !verifyAll && !versionChanged && existing.status == "failed" && existing.detail == limitDetail {
                try database.execute("UPDATE files SET generation=?,is_document=?,ctime=? WHERE id=?", [.text(generation), .integer(isDocument ? 1 : 0), .real(ctime), .integer(existing.id)])
                try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(existing.id)])
                return existing.id
            }
            try database.execute("""
                INSERT INTO files(source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status,detail,indexed_mtime) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(source_id,relative_path) DO UPDATE SET
                    is_document=excluded.is_document,
                    size=excluded.size,
                    mtime=excluded.mtime,
                    ctime=excluded.ctime,
                    generation=excluded.generation,
                    status='failed',
                    detail=excluded.detail,
                    indexed_mtime=excluded.indexed_mtime,
                    content_id=NULL,
                    fingerprint=NULL
                """, [
                    .text(sourceID), .text(relative), .text(name), .text(ext), .integer(isDocument ? 1 : 0),
                    .integer(stamp.size), .real(mtime), .real(ctime), .text(generation), .text("failed"),
                    .text(limitDetail), .real(mtime)
                ])
            let fileID = existing?.id ?? database.lastID
            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(fileID)])
            return fileID
        }

        if isImage && !sourceConfig.imageOCREnabled {
            if let existing, !changed && !verifyAll && !versionChanged && existing.status != "queued" {
                try database.execute("UPDATE files SET generation=?,is_document=? WHERE id=?", [.text(generation), .integer(isDocument ? 1 : 0), .integer(existing.id)])
                try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(existing.id)])
                return existing.id
            }
            let imageDetail = "Enable Image OCR in source settings to recognize text in this image."
            try database.execute("""
                INSERT INTO files(source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status,detail) VALUES(?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(source_id,relative_path) DO UPDATE SET
                    is_document=excluded.is_document,
                    size=excluded.size,
                    mtime=excluded.mtime,
                    ctime=excluded.ctime,
                    generation=excluded.generation,
                    status='needsOCR',
                    detail=excluded.detail,
                    content_id=CASE WHEN ?=1 THEN NULL ELSE files.content_id END,
                    fingerprint=CASE WHEN ?=1 THEN NULL ELSE files.fingerprint END
                """, [
                    .text(sourceID), .text(relative), .text(name), .text(ext), .integer(isDocument ? 1 : 0),
                    .integer(stamp.size), .real(mtime), .real(ctime), .text(generation), .text("needsOCR"),
                    .text(imageDetail), .integer(changed ? 1 : 0), .integer(changed ? 1 : 0)
                ])
            let fileID = existing?.id ?? database.lastID
            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(fileID)])
            return fileID
        }

        if let existing, !shouldProcess {
            // Fast path: unchanged (or permanently failed with unchanged size/mtime) file only updates its generation stamp without firing FTS triggers.
            try database.execute("UPDATE files SET generation=?,is_document=?,ctime=? WHERE id=?", [.text(generation), .integer(isDocument ? 1 : 0), .real(ctime), .integer(existing.id)])
            if existing.status == "needsOCR" && sourceConfig.allowsOCR(forExtension: ext) {
                try database.execute("INSERT OR IGNORE INTO jobs(file_id,phase) VALUES(?,'ocr')", [.integer(existing.id)])
            }
            return existing.id
        }

        let initialStatus = supported ? "queued" : "unsupported"
        let initialDetail: String? = supported ? nil : "Content unsupported; filename and metadata are searchable."
        try database.execute("""
            INSERT INTO files(source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status,detail) VALUES(?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(source_id,relative_path) DO UPDATE SET is_document=excluded.is_document,size=excluded.size,mtime=excluded.mtime,ctime=excluded.ctime,generation=excluded.generation
            """, [
                .text(sourceID), .text(relative), .text(name), .text(ext), .integer(isDocument ? 1 : 0),
                .integer(stamp.size), .real(mtime), .real(ctime), .text(generation), .text(initialStatus),
                initialDetail.map(SQLValue.text) ?? .null
            ])
        let fileID = existing?.id ?? database.lastID
        if supported && shouldProcess {
            let contentChanged = existing?.status == "failed" ? sizeOrMtimeChanged : changed
            if contentChanged {
                try database.execute("UPDATE files SET status='queued',detail=NULL,fingerprint=NULL WHERE id=?", [.integer(fileID)])
            } else if verifyAll || existing?.status == "unsupported" || existing?.status == "failed" {
                try database.execute("UPDATE files SET status='queued',detail=NULL WHERE id=?", [.integer(fileID)])
            }
            try database.execute(
                "INSERT INTO jobs(file_id,phase) VALUES(?,'text') ON CONFLICT(file_id) DO UPDATE SET phase=CASE WHEN ?=1 THEN 'text' ELSE jobs.phase END,retry_at=CASE WHEN ?=1 THEN 0 ELSE jobs.retry_at END",
                [.integer(fileID), .integer(contentChanged || verifyAll || failedNeedsRequeue ? 1 : 0), .integer(contentChanged || verifyAll || failedNeedsRequeue ? 1 : 0)]
            )
        } else if existing?.status == "needsOCR" && sourceConfig.allowsOCR(forExtension: ext) {
            try database.execute("INSERT OR IGNORE INTO jobs(file_id,phase) VALUES(?,'ocr')", [.integer(fileID)])
        }

        return fileID
    }

    private func lookupCachedContent(fingerprint: String, ext: String, ocr: Bool, quality: OCRQuality) throws -> SQLRow? {
        if ocr {
            for candidate in DocumentExtractor.acceptableOCRExtractorIDs(extension: ext, quality: quality) {
                if let row = try database.rows(
                    "SELECT id,status,detail FROM contents WHERE fingerprint=? AND extractor=?",
                    [.text(fingerprint), .text(candidate)]
                ).first {
                    return row
                }
            }
            return nil
        }
        let extractor = DocumentExtractor.extractorID(extension: ext, ocr: false)
        return try database.rows(
            "SELECT id,status,detail FROM contents WHERE fingerprint=? AND extractor=?",
            [.text(fingerprint), .text(extractor)]
        ).first
    }

    private func processBatch(_ rows: [SQLRow], root: URL, sourceID: String, ocr: Bool, verifyAll: Bool = false, coveredPrefixes: [String] = [], concurrency: Int) async throws -> Int {
        let initialMatcher = try cachedExclusionMatcher(sourceID)
        let sourceConfig = try source(sourceID)
        var jobs: [PendingExtractionJob] = []
        jobs.reserveCapacity(rows.count)
        var excludedIDs: [Int64] = []
        var coveredIDs: [Int64] = []
        var disabledImageIDs: [Int64] = []
        var tinyImageIDs: [Int64] = []
        var oversizedItems: [(id: Int64, detail: String, mtime: Double)] = []
        var preCachedByFileID: [Int64: PreCachedContent] = [:]

        for row in rows {
            let fileID = row.int("id")
            let relative = row.string("relative_path")
            if initialMatcher.matchesRelativePath(relative) {
                excludedIDs.append(fileID)
                continue
            }
            if LocalFiles.isCoveredByPrefixes(relative, prefixes: coveredPrefixes) {
                coveredIDs.append(fileID)
                continue
            }
            let original = root.appendingPathComponent(relative)
            let ext = original.pathExtension.lowercased()
            let recordedSize = row.int("size")
            let recordedMtime = row.double("mtime")
            let recordedCtime = row.double("ctime")
            let recordedIndexedMtime = row.date("indexed_mtime")?.timeIntervalSince1970

            if DocumentExtractor.isImageExtension(ext) && !sourceConfig.imageOCREnabled {
                disabledImageIDs.append(fileID)
                continue
            }
            if ocr && DocumentExtractor.isImageExtension(ext) && recordedSize < Int64(DocumentExtractor.minimumOCRImageBytes) {
                tinyImageIDs.append(fileID)
                continue
            }
            // Enforce per-format size caps before Stage A so oversized files are never opened or streamed.
            if !verifyAll && recordedSize > DocumentExtractor.maximumBytes(forExtension: ext) {
                oversizedItems.append((id: fileID, detail: DocumentExtractor.sizeLimitDetail(forExtension: ext), mtime: recordedMtime))
                continue
            }

            let family = DocumentExtractor.version + ":" + ext + ":"
            let extractor = DocumentExtractor.extractorID(extension: ext, ocr: ocr, quality: sourceConfig.ocrQuality)
            let oldFingerprint = row.optionalString("fingerprint")
            var canShortCircuit = false
            if !verifyAll, let fp = oldFingerprint, !fp.isEmpty {
                let fingerprintFresh = recordedIndexedMtime.map { abs($0 - recordedMtime) <= 0.000001 } ?? true
                if fingerprintFresh,
                   let cached = try lookupCachedContent(fingerprint: fp, ext: ext, ocr: ocr, quality: sourceConfig.ocrQuality) {
                    preCachedByFileID[fileID] = PreCachedContent(
                        contentID: cached.int("id"),
                        status: cached.string("status"),
                        detail: cached.optionalString("detail"),
                        fingerprint: fp
                    )
                    canShortCircuit = true
                }
            }

            jobs.append(PendingExtractionJob(
                fileID: fileID,
                relativePath: relative,
                ext: ext,
                original: original,
                oldContentID: row.optionalInt("content_id").map(Int64.init),
                oldFingerprint: oldFingerprint,
                recordedSize: recordedSize,
                recordedMtime: recordedMtime,
                recordedCtime: recordedCtime,
                attempts: row.int("attempts"),
                extractionFamily: family,
                extractor: extractor,
                ocr: ocr,
                ocrQuality: sourceConfig.ocrQuality,
                root: root,
                canShortCircuitCache: canShortCircuit
            ))
        }
        if !excludedIDs.isEmpty || !coveredIDs.isEmpty || !disabledImageIDs.isEmpty || !tinyImageIDs.isEmpty || !oversizedItems.isEmpty {
            var immediateHotUpdates: [HotFileStatusUpdate] = []
            try database.transaction {
                for id in excludedIDs {
                    try database.execute("DELETE FROM files WHERE id=?", [.integer(id)])
                }
                for id in coveredIDs {
                    try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(id)])
                }
                for id in disabledImageIDs {
                    let detail = "Enable Image OCR in source settings to recognize text in this image."
                    try database.execute("UPDATE files SET status='needsOCR',detail=? WHERE id=?", [.text(detail), .integer(id)])
                    try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(id)])
                    immediateHotUpdates.append(HotFileStatusUpdate(fileID: id, status: .needsOCR, detail: detail))
                }
                for id in tinyImageIDs {
                    let detail = "Skipped OCR for small image (< 15 KB)."
                    try database.execute("UPDATE files SET status='indexed',detail=? WHERE id=?", [.text(detail), .integer(id)])
                    try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(id)])
                    immediateHotUpdates.append(HotFileStatusUpdate(fileID: id, status: .indexed, detail: detail))
                }
                for item in oversizedItems {
                    try database.execute("UPDATE files SET status='failed',detail=?,indexed_mtime=? WHERE id=?", [.text(item.detail), .real(item.mtime), .integer(item.id)])
                    try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(item.id)])
                    immediateHotUpdates.append(HotFileStatusUpdate(fileID: item.id, status: .failed, detail: item.detail, indexedMtime: item.mtime))
                }
            }
            for id in excludedIDs { hotIndex.markFileDenied(id) }
            if !immediateHotUpdates.isEmpty {
                hotIndex.updateFileStatuses(sourceID: sourceID, updates: immediateHotUpdates, dataVersion: try? database.dataVersion())
            }
            hotIndex.refreshCounts(for: sourceID, from: database)
        }
        guard !jobs.isEmpty else { return rows.count }

        // Stage A: Stream and SHA-256 hash files in parallel outside the actor (short-circuiting cached contents and SF_DATALESS via lstat).
        let readOutcomes = try await IndexingWorkers.readBatch(
            jobs,
            concurrency: concurrency,
            datalessDetector: datalessDetector,
            fileReader: fileReader
        )
        try checkScan(sourceID)

        // Stage B: Resolve fingerprint cache hits on the actor before extracting or creating any temp files.
        enum PlannedAction {
            case unchanged(status: String, detail: String?, stamp: FileStamp)
            case cached(contentID: Int64, status: String, detail: String?, hash: String, stamp: FileStamp)
            case cloudEvicted(FileStamp?)
            case extract(key: ContentKey, read: ReadForIndexingResult)
            case failed(Error)
        }

        var actions: [Int64: PlannedAction] = [:]
        actions.reserveCapacity(jobs.count)
        var uniqueToExtract: [(key: ContentKey, job: PendingExtractionJob, read: ReadForIndexingResult)] = []
        var queuedKeys = Set<ContentKey>()

        for job in jobs {
            guard let outcome = readOutcomes[job.fileID] else { continue }
            switch outcome {
            case .failed(let error):
                actions[job.fileID] = .failed(error)
            case .cloudEvicted(let stamp):
                // Preserve existing indexed content if the file was previously indexed before iCloud evicted it.
                if let stamp, let oldContentID = job.oldContentID,
                   stamp.size == job.recordedSize,
                   abs(stamp.modified.timeIntervalSince1970 - job.recordedMtime) <= 0.000001,
                   let old = try database.rows("SELECT status,detail FROM contents WHERE id=?", [.integer(oldContentID)]).first {
                    actions[job.fileID] = .unchanged(status: old.string("status"), detail: old.optionalString("detail"), stamp: stamp)
                } else {
                    actions[job.fileID] = .cloudEvicted(stamp)
                }
            case .cachedHit(let stamp):
                if let cached = preCachedByFileID[job.fileID] {
                    actions[job.fileID] = .cached(
                        contentID: cached.contentID,
                        status: cached.status,
                        detail: cached.detail,
                        hash: cached.fingerprint,
                        stamp: stamp
                    )
                }
            case .read(let readResult):
                // Preserve an already OCR-enriched version when a full byte verification finds no changes.
                if !ocr, readResult.hash == job.oldFingerprint, let oldContentID = job.oldContentID,
                   let old = try database.rows("SELECT status,detail,extractor FROM contents WHERE id=?", [.integer(oldContentID)]).first,
                   old.string("extractor").hasPrefix(job.extractionFamily) {
                    actions[job.fileID] = .unchanged(status: old.string("status"), detail: old.optionalString("detail"), stamp: readResult.stamp)
                    continue
                }
                if let cached = try lookupCachedContent(fingerprint: readResult.hash, ext: job.ext, ocr: ocr, quality: job.ocrQuality) {
                    actions[job.fileID] = .cached(
                        contentID: cached.int("id"),
                        status: cached.string("status"),
                        detail: cached.optionalString("detail"),
                        hash: readResult.hash,
                        stamp: readResult.stamp
                    )
                    continue
                }
                let key = ContentKey(fingerprint: readResult.hash, extractor: job.extractor)
                actions[job.fileID] = .extract(key: key, read: readResult)
                if queuedKeys.insert(key).inserted {
                    uniqueToExtract.append((key: key, job: job, read: readResult))
                }
            }
        }

        // Stage C: Extract uncached unique documents in parallel off the actor.
        let extractionOutcomes = try await IndexingWorkers.extractBatch(
            uniqueToExtract,
            concurrency: concurrency,
            datalessDetector: datalessDetector
        )
        try checkScan(sourceID)

        // Stage D: Commit the entire batch in a single SQLite transaction.
        let currentMatcher = try cachedExclusionMatcher(sourceID)
        let currentSourceConfig = try source(sourceID)
        var permissionDeniedIDs: [Int64] = []
        var hotUpdates: [HotFileStatusUpdate] = []
        hotUpdates.reserveCapacity(jobs.count)
        let now = Date().timeIntervalSince1970

        try database.transaction {
            for job in jobs {
                guard let action = actions[job.fileID] else { continue }
                // Source settings may change while extraction runs; never resurrect excluded or removed content.
                guard !currentMatcher.matchesRelativePath(job.relativePath),
                      !LocalFiles.isCoveredByPrefixes(job.relativePath, prefixes: coveredPrefixes),
                      try !database.rows("SELECT id FROM files WHERE id=?", [.integer(job.fileID)]).isEmpty else {
                    continue
                }

                func recordFailure(_ error: Error) throws {
                    if LocalFiles.permissionError(error) {
                        permissionDeniedIDs.append(job.fileID)
                    } else if LocalFiles.isNotFoundError(error) {
                        let missingDetail = "File no longer exists at this location."
                        try database.execute("UPDATE files SET status='failed',detail=? WHERE id=?", [.text(missingDetail), .integer(job.fileID)])
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                        hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: .failed, detail: missingDetail))
                    } else if case IndexingReadError.exceedsSizeLimit(let detail) = error {
                        try database.execute("UPDATE files SET status='failed',detail=?,indexed_mtime=? WHERE id=?", [.text(detail), .real(job.recordedMtime), .integer(job.fileID)])
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                        hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: .failed, detail: detail, indexedMtime: job.recordedMtime))
                    } else if case IndexingReadError.cloudEvicted = error {
                        let detail = LocalFiles.cloudEvictedDetail
                        try database.execute("UPDATE files SET status='unsupported',detail=?,indexed_mtime=? WHERE id=?", [.text(detail), .real(job.recordedMtime), .integer(job.fileID)])
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                        hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: .unsupported, detail: detail, indexedMtime: job.recordedMtime))
                    } else {
                        let delay = min(86400.0, 30 * pow(2, Double(min(12, job.attempts))))
                        try database.execute("UPDATE files SET status='failed',detail=? WHERE id=?", [.text(error.localizedDescription), .integer(job.fileID)])
                        try database.execute("UPDATE jobs SET attempts=attempts+1,retry_at=? WHERE file_id=?", [.real(now + delay), .integer(job.fileID)])
                        hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: .failed, detail: error.localizedDescription))
                    }
                }

                switch action {
                case .failed(let error):
                    try recordFailure(error)

                case .cloudEvicted(let stamp):
                    let detail = LocalFiles.cloudEvictedDetail
                    let mtime = stamp?.modified.timeIntervalSince1970 ?? job.recordedMtime
                    let ctime = stamp?.changed.timeIntervalSince1970 ?? job.recordedCtime
                    let size = stamp?.size ?? job.recordedSize
                    try database.execute(
                        "UPDATE files SET status='unsupported',detail=?,indexed_mtime=?,mtime=?,ctime=?,size=? WHERE id=?",
                        [.text(detail), .real(mtime), .real(mtime), .real(ctime), .integer(size), .integer(job.fileID)]
                    )
                    try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                    hotUpdates.append(HotFileStatusUpdate(
                        fileID: job.fileID,
                        status: .unsupported,
                        detail: detail,
                        indexedMtime: mtime,
                        mtime: mtime
                    ))

                case .unchanged(let status, let detail, let stamp):
                    let mtime = stamp.modified.timeIntervalSince1970
                    let ctime = stamp.changed.timeIntervalSince1970
                    try database.execute(
                        "UPDATE files SET status=?,detail=?,mtime=?,ctime=?,indexed_mtime=? WHERE id=?",
                        [.text(status), detail.map(SQLValue.text) ?? .null, .real(mtime), .real(ctime), .real(mtime), .integer(job.fileID)]
                    )
                    if status == "needsOCR" && currentSourceConfig.allowsOCR(forExtension: job.ext) {
                        try database.execute("UPDATE jobs SET phase='ocr',attempts=0,retry_at=0 WHERE file_id=?", [.integer(job.fileID)])
                    } else {
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                    }
                    hotUpdates.append(HotFileStatusUpdate(
                        fileID: job.fileID,
                        status: ContentStatus(rawValue: status) ?? .indexed,
                        detail: detail,
                        indexedMtime: mtime,
                        mtime: mtime
                    ))

                case .cached(let contentID, let status, let detail, let hash, let stamp):
                    // Confirm cached content row still exists inside this transaction.
                    guard try !database.rows("SELECT id FROM contents WHERE id=?", [.integer(contentID)]).isEmpty else {
                        try recordFailure(DatabaseError(message: "Cached content changed during indexing; retrying."))
                        continue
                    }
                    let mtime = stamp.modified.timeIntervalSince1970
                    let ctime = stamp.changed.timeIntervalSince1970
                    try database.execute(
                        "UPDATE files SET content_id=?,fingerprint=?,status=?,detail=?,indexed_at=?,indexed_mtime=?,mtime=?,ctime=?,size=? WHERE id=?",
                        [.integer(contentID), .text(hash), .text(status), detail.map(SQLValue.text) ?? .null, .real(now), .real(mtime), .real(mtime), .real(ctime), .integer(stamp.size), .integer(job.fileID)]
                    )
                    if status == "needsOCR" && !ocr && currentSourceConfig.allowsOCR(forExtension: job.ext) {
                        try database.execute("UPDATE jobs SET phase='ocr',attempts=0,retry_at=0 WHERE file_id=?", [.integer(job.fileID)])
                    } else {
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                    }
                    if let previousID = job.oldContentID, previousID != contentID {
                        try database.execute("DELETE FROM contents WHERE id=? AND NOT EXISTS(SELECT 1 FROM files WHERE content_id=?)", [.integer(previousID), .integer(previousID)])
                    }
                    hotUpdates.append(HotFileStatusUpdate(
                        fileID: job.fileID,
                        status: ContentStatus(rawValue: status) ?? .indexed,
                        detail: detail,
                        indexedAt: now,
                        indexedMtime: mtime,
                        mtime: mtime
                    ))

                case .extract(let key, let readResult):
                    guard let extracted = extractionOutcomes[key] else { continue }
                    switch extracted {
                    case .failed(let error):
                        try recordFailure(error)
                    case .extracted(let result, _):
                        if result.status == .failed || result.status == .locked {
                            try database.execute("UPDATE files SET status=?,detail=? WHERE id=?", [.text(result.status.rawValue), result.detail.map(SQLValue.text) ?? .null, .integer(job.fileID)])
                            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                            hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: result.status, detail: result.detail))
                            continue
                        }
                        let contentID: Int64
                        if let current = try database.rows("SELECT id FROM contents WHERE fingerprint=? AND extractor=?", [.text(readResult.hash), .text(job.extractor)]).first {
                            contentID = current.int("id")
                        } else {
                            try database.execute("INSERT INTO contents(fingerprint,extractor,status,detail) VALUES(?,?,?,?)", [.text(readResult.hash), .text(job.extractor), .text(result.status.rawValue), result.detail.map(SQLValue.text) ?? .null])
                            contentID = database.lastID
                            for (ordinal, passage) in result.passages.enumerated() {
                                try database.execute(
                                    "INSERT INTO passages(content_id,ordinal,text,location,page,line,sheet,cell) VALUES(?,?,?,?,?,?,?,?)",
                                    [.integer(contentID), .integer(Int64(ordinal)), .text(passage.text), .text(passage.location), passage.page.map { .integer(Int64($0)) } ?? .null, passage.line.map { .integer(Int64($0)) } ?? .null, passage.sheet.map(SQLValue.text) ?? .null, passage.cell.map(SQLValue.text) ?? .null]
                                )
                            }
                        }
                        let fileStamp = readResult.stamp
                        let mtime = fileStamp.modified.timeIntervalSince1970
                        let ctime = fileStamp.changed.timeIntervalSince1970
                        try database.execute(
                            "UPDATE files SET content_id=?,fingerprint=?,status=?,detail=?,indexed_at=?,indexed_mtime=?,mtime=?,ctime=?,size=? WHERE id=?",
                            [.integer(contentID), .text(readResult.hash), .text(result.status.rawValue), result.detail.map(SQLValue.text) ?? .null, .real(now), .real(mtime), .real(mtime), .real(ctime), .integer(fileStamp.size), .integer(job.fileID)]
                        )
                        if result.status == .needsOCR && !ocr && currentSourceConfig.allowsOCR(forExtension: job.ext) {
                            try database.execute("UPDATE jobs SET phase='ocr',attempts=0,retry_at=0 WHERE file_id=?", [.integer(job.fileID)])
                        } else {
                            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                        }
                        if let previousID = job.oldContentID, previousID != contentID {
                            try database.execute("DELETE FROM contents WHERE id=? AND NOT EXISTS(SELECT 1 FROM files WHERE content_id=?)", [.integer(previousID), .integer(previousID)])
                        }
                        hotUpdates.append(HotFileStatusUpdate(
                            fileID: job.fileID,
                            status: result.status,
                            detail: result.detail,
                            indexedAt: now,
                            indexedMtime: mtime,
                            mtime: mtime
                        ))
                    }
                }
            }
        }

        hotIndex.updateFileStatuses(sourceID: sourceID, updates: hotUpdates, dataVersion: try? database.dataVersion())
        hotIndex.refreshCounts(for: sourceID, from: database)

        for deniedID in permissionDeniedIDs {
            try revokeFile(deniedID)
        }
        return rows.count
    }

    private func backfillVectors(sourceID: String, progress: @escaping @Sendable (IndexProgress) async -> Void, discovered: Int, processed: Int) async throws {
        guard encoder.isAvailable else { return }
        defer { vectorIndex.flushIfDirty() }
        var cursor: Int64 = 0
        var count = 0
        while true {
            try checkScan(sourceID)
            let batch = try database.rows("""
                SELECT p.id, p.text,
                    (SELECT f.name FROM files f WHERE f.content_id=p.content_id AND f.source_id=? AND f.status<>'denied' ORDER BY f.id LIMIT 1) AS file_name
                FROM passages p WHERE p.id>? AND EXISTS(SELECT 1 FROM files f WHERE f.content_id=p.content_id AND f.source_id=? AND f.status<>'denied')
                AND NOT EXISTS(SELECT 1 FROM vectors v WHERE v.passage_id=p.id AND v.model=?) ORDER BY p.id LIMIT 256
                """, [.text(sourceID), .integer(cursor), .text(sourceID), .text(encoder.modelID)])
            guard !batch.isEmpty else { break }
            let inputs = batch.map { EmbeddingInput(id: $0.int("id"), text: $0.string("text"), title: $0.optionalString("file_name")) }
            let encoded = try await embeddingWorkers.encode(inputs, preferBoundedCoreMLConcurrency: encoder.backend == .coreMLBGE)
            try checkScan(sourceID)
            // Content can be removed or access revoked while workers run. Validate
            // ownership for the entire batch in one query before attaching vectors.
            let matching = encoded.filter { $0.modelID == encoder.modelID }
            var committedForANN: [(id: Int64, vector: [Float])] = []
            if !matching.isEmpty {
                committedForANN.reserveCapacity(matching.count)
                try database.transaction {
                    let placeholders = matching.map { _ in "?" }.joined(separator: ",")
                    let idArgs = matching.map { SQLValue.integer($0.id) }
                    let validRows = try database.rows("""
                        SELECT DISTINCT p.id FROM passages p
                        JOIN files f ON f.content_id=p.content_id
                        WHERE f.source_id=? AND f.status<>'denied' AND p.id IN (\(placeholders))
                        """, [.text(sourceID)] + idArgs)
                    let validIDs = Set(validRows.map { $0.int("id") })
                    for passage in matching where validIDs.contains(passage.id) {
                        try database.execute("""
                            INSERT INTO vectors(passage_id,model,vector) VALUES(?,?,?)
                            ON CONFLICT(passage_id) DO UPDATE SET model=excluded.model,vector=excluded.vector
                            """, [.integer(passage.id), .text(passage.modelID), .blob(passage.data)])
                        committedForANN.append((id: passage.id, vector: passage.vector))
                        count += 1
                    }
                }
                if !committedForANN.isEmpty {
                    vectorIndex.appendEncoded(committedForANN, database: database)
                }
            }
            cursor = batch.last!.int("id")
            await progress(IndexProgress(sourceID: sourceID, phase: "Indexing meaning · \(count) passages", discovered: discovered, processed: processed))
            await Task.yield()
        }
    }

    func revokeFile(_ fileID: Int64) throws {
        try database.transaction {
            try database.execute("UPDATE files SET content_id=NULL,fingerprint=NULL,status='denied',detail='Access revoked; cached content removed.' WHERE id=?", [.integer(fileID)])
            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(fileID)])
            try cleanOrphans()
        }
        vectorIndex.purge()
        hotIndex.releaseIdleConnections()
        try database.purgeDeletedText()
        hotIndex.markFileDenied(fileID, dataVersion: try? database.dataVersion())
        hotIndex.reloadCounts(from: database)
    }

    private func revokeScope(_ sourceID: String, relative: String) throws {
        try database.transaction {
            try database.execute("DELETE FROM folders WHERE source_id=? AND (relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(relative), .text(relative + "/"), .text(relative + "/")])
            try database.execute("UPDATE files SET content_id=NULL,fingerprint=NULL,status='denied',detail='Access revoked; cached content removed.' WHERE source_id=? AND substr(relative_path,1,length(?))=?", [.text(sourceID), .text(relative + "/"), .text(relative + "/")])
            try database.execute("DELETE FROM jobs WHERE file_id IN (SELECT id FROM files WHERE source_id=? AND status='denied')", [.text(sourceID)])
            try cleanOrphans()
        }
        vectorIndex.purge()
        hotIndex.releaseIdleConnections()
        try database.purgeDeletedText()
        try hotIndex.reloadSource(sourceID, from: database)
    }
}
