import AppKit
import Darwin
@testable import FindAnythingCore
import Foundation
import os
import PDFKit
import Vision
import XCTest

final class IndexingAndOCRSpeedupTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FindAnythingSpeedupTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeWorkspace(name: String = "source") throws -> (sourceDir: URL, dbURL: URL) {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, root.appendingPathComponent("Library-\(UUID().uuidString).sqlite"))
    }

    private func writeText(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func makeScannedImagePDF(pages: [String]) throws -> Data {
        let document = PDFDocument()
        for (index, label) in pages.enumerated() {
            let width = 900
            let height = 360
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                XCTFail("Could not allocate bitmap context")
                continue
            }
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 48),
                .foregroundColor: NSColor.black
            ]
            NSString(string: label).draw(at: NSPoint(x: 56, y: 150), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
            let cgImage = try XCTUnwrap(context.makeImage())
            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
            let page = try XCTUnwrap(PDFPage(image: nsImage))
            document.insert(page, at: index)
        }
        return try XCTUnwrap(document.dataRepresentation())
    }

    // MARK: - Area 1: SF_DATALESS guard & ctime-only drift fix

    func test_datalessCloudPlaceholder_skipsOpenAndReadAndRemainsFilenameSearchable() async throws {
        let (dir, dbURL) = try makeWorkspace()
        let localFile = dir.appendingPathComponent("local_notes.txt")
        let cloudFile = dir.appendingPathComponent("evicted_cloud_ledger.txt")
        try writeText("local indexed content token", to: localFile)
        try writeText("should never be opened while dataless", to: cloudFile)

        let cloudPath = cloudFile.standardizedFileURL.path
        let readPaths = OSAllocatedUnfairLock(initialState: [String]())

        let engine = try SearchEngine(databaseURL: dbURL)
        await engine.setDatalessDetector { url in
            url.standardizedFileURL.path == cloudPath
        }
        await engine.setFileReader { url, root in
            readPaths.withLock { $0.append(url.standardizedFileURL.path) }
            return try LocalFiles.readForIndexing(url, root: root)
        }

        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        // Cloud placeholder must never be opened/read.
        let pathsFirstScan = readPaths.withLock { $0 }
        XCTAssertTrue(pathsFirstScan.contains(localFile.standardizedFileURL.path))
        XCTAssertFalse(pathsFirstScan.contains(cloudPath), "SF_DATALESS file must not be opened or read")

        // Filename search must still find the cloud placeholder.
        let filenameHits = try await engine.search(SearchRequest(query: "evicted_cloud_ledger", mode: .exact))
        XCTAssertEqual(filenameHits.count, 1)
        XCTAssertEqual(filenameHits.first?.filename, "evicted_cloud_ledger.txt")

        // Status recorded as unsupported with cloud detail and zero remaining jobs.
        let db = try Database(url: dbURL, readOnly: true)
        let row = try XCTUnwrap(try db.rows("SELECT status, detail FROM files WHERE name='evicted_cloud_ledger.txt'").first)
        XCTAssertEqual(row.string("status"), "unsupported")
        XCTAssertEqual(row.optionalString("detail"), LocalFiles.cloudEvictedDetail)
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 0)

        // Subsequent scan must not re-queue or open the unchanged dataless file.
        readPaths.withLock { $0.removeAll() }
        try await engine.scan(sourceID: source.id)
        XCTAssertFalse(readPaths.withLock { $0 }.contains(cloudPath))

        // Direct readForIndexing guard also refuses dataless placeholders before opening.
        XCTAssertThrowsError(try LocalFiles.readForIndexing(cloudFile, root: dir, isDataless: { _ in true }, afterReadHook: nil)) { error in
            guard case IndexingReadError.cloudEvicted = error else {
                return XCTFail("Expected IndexingReadError.cloudEvicted, got \(error)")
            }
        }
    }

    func test_readForIndexing_acceptsCtimeOnlyDriftAndRejectsMtimeOrSizeDrift() throws {
        let dir = root.appendingPathComponent("ctime-test", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("sample.txt")
        try writeText("stable payload bytes for ctime test", to: file)

        let beforeStamp = try FileStamp.read(file)
        let result = try LocalFiles.readForIndexing(file, root: dir, isDataless: nil) { url in
            // Bump ctime via an extended attribute while keeping size and mtime identical.
            let attrValue: [UInt8] = [1, 2, 3, 4]
            _ = attrValue.withUnsafeBytes { ptr in
                setxattr(url.path, "com.trove.test.ctimebump", ptr.baseAddress, ptr.count, 0, 0)
            }
        }
        XCTAssertEqual(result.stamp.size, beforeStamp.size)
        XCTAssertEqual(result.stamp.modified.timeIntervalSince1970, beforeStamp.modified.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertTrue(beforeStamp.matchesContent(result.stamp))

        // Changing mtime during read must still fail stability verification.
        XCTAssertThrowsError(try LocalFiles.readForIndexing(file, root: dir, isDataless: nil) { url in
            let bumped = Date().addingTimeInterval(60)
            try? FileManager.default.setAttributes([.modificationDate: bumped], ofItemAtPath: url.path)
        })

        // Direct FileStamp.matchesContent check.
        let now = Date()
        let a = FileStamp(size: 100, modified: now, changed: now)
        let ctimeOnly = FileStamp(size: 100, modified: now, changed: now.addingTimeInterval(10))
        let mtimeDiff = FileStamp(size: 100, modified: now.addingTimeInterval(2), changed: now)
        let sizeDiff = FileStamp(size: 101, modified: now, changed: now)
        XCTAssertTrue(a.matchesContent(ctimeOnly))
        XCTAssertFalse(a.matchesContent(mtimeDiff))
        XCTAssertFalse(a.matchesContent(sizeDiff))
    }

    // MARK: - Area 2: Pre-Stage-A size caps + ENOENT & permanent-failure non-retry

    func test_preStageASizeCaps_enforce8MiBForTextAnd64MiBForContainersWithoutReading() async throws {
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "json"), 8 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "csv"), 8 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "html"), 8 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "eml"), 8 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "txt"), 8 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "pdf"), 64 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "docx"), 64 * 1_024 * 1_024)
        XCTAssertEqual(DocumentExtractor.maximumBytes(forExtension: "png"), 64 * 1_024 * 1_024)

        let (dir, dbURL) = try makeWorkspace()
        let bigJSON = dir.appendingPathComponent("huge_dump.json")
        FileManager.default.createFile(atPath: bigJSON.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigJSON)
        try handle.truncate(atOffset: UInt64(8 * 1_024 * 1_024 + 4_096))
        try handle.close()

        let readCount = OSAllocatedUnfairLock(initialState: 0)
        let engine = try SearchEngine(databaseURL: dbURL)
        await engine.setFileReader { url, root in
            readCount.withLock { $0 += 1 }
            return try LocalFiles.readForIndexing(url, root: root)
        }

        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        XCTAssertEqual(readCount.withLock { $0 }, 0, "Oversized >8 MiB JSON must never be opened or streamed in Stage A")
        let db = try Database(url: dbURL, readOnly: false)
        let fileRow = try XCTUnwrap(try db.rows("SELECT id, status, detail FROM files WHERE name='huge_dump.json'").first)
        XCTAssertEqual(fileRow.string("status"), "failed")
        XCTAssertTrue(fileRow.optionalString("detail")?.contains("8 MiB") == true)
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 0)

        // Filename search still finds the oversized file.
        let hits = try await engine.search(SearchRequest(query: "huge_dump", mode: .exact))
        XCTAssertEqual(hits.count, 1)

        // Even if an oversized file already has a queued job from an older DB, enrich() drops it pre-Stage-A without reading.
        try db.execute("INSERT INTO jobs(file_id, phase) VALUES(?, 'text')", [.integer(fileRow.int("id"))])
        try await engine.enrich(sourceID: source.id)
        XCTAssertEqual(readCount.withLock { $0 }, 0)
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 0)
    }

    func test_permanentFailedFile_isNotRequeuedUntilSizeOrMtimeChanges() async throws {
        let (dir, dbURL) = try makeWorkspace()
        let corruptPDF = dir.appendingPathComponent("broken.pdf")
        try Data("not a real pdf header".utf8).write(to: corruptPDF)

        let readCount = OSAllocatedUnfairLock(initialState: 0)
        let engine = try SearchEngine(databaseURL: dbURL)
        await engine.setFileReader { url, root in
            readCount.withLock { $0 += 1 }
            return try LocalFiles.readForIndexing(url, root: root)
        }

        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)
        XCTAssertEqual(readCount.withLock { $0 }, 1)

        let db = try Database(url: dbURL, readOnly: true)
        XCTAssertEqual(try db.rows("SELECT status FROM files WHERE name='broken.pdf'").first?.string("status"), "failed")
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 0)

        // Second scan (even after a ctime-only xattr bump) must NOT re-queue the permanently failed file.
        let attr: [UInt8] = [42]
        _ = attr.withUnsafeBytes { setxattr(corruptPDF.path, "com.trove.test.attr", $0.baseAddress, $0.count, 0, 0) }
        try await engine.scan(sourceID: source.id)
        XCTAssertEqual(readCount.withLock { $0 }, 1, "Unchanged failed file must not re-queue on subsequent scans")

        // Modifying size/mtime must re-queue and index the repaired file.
        let validPDF = try makeScannedImagePDF(pages: ["REPAIRED PDF TOKEN"])
        try validPDF.write(to: corruptPDF)
        let bumped = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: bumped], ofItemAtPath: corruptPDF.path)
        try await engine.scan(sourceID: source.id)
        XCTAssertGreaterThanOrEqual(readCount.withLock { $0 }, 2)
        let hits = try await engine.search(SearchRequest(query: "REPAIRED", mode: .exact))
        XCTAssertEqual(hits.count, 1)
    }

    func test_enoentDuringEnrichment_deletesJobImmediatelyWithoutBackoff() async throws {
        let (dir, dbURL) = try makeWorkspace()
        let vanishing = dir.appendingPathComponent("vanishing.txt")
        try writeText("ephemeral content", to: vanishing)

        let engine = try SearchEngine(databaseURL: dbURL)
        let source = try await engine.addSource(url: dir)
        try await engine.discover(sourceID: source.id)

        let db = try Database(url: dbURL, readOnly: true)
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 1)

        // Remove file from disk before enrichment runs.
        try FileManager.default.removeItem(at: vanishing)
        try await engine.enrich(sourceID: source.id)

        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 0, "ENOENT job must be deleted immediately instead of retrying with backoff")
        XCTAssertEqual(try db.rows("SELECT status FROM files WHERE name='vanishing.txt'").first?.string("status"), "failed")
    }

    // MARK: - Area 3: Overlapping subtrees + cached-OCR DB fast-path + cached ExclusionMatcher

    func test_overlappingChildSource_skipsChildSubtreeInParentDiscoveryAndEnrichment() async throws {
        let parentDir = root.appendingPathComponent("RootParent", isDirectory: true)
        let childDir = parentDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: childDir, withIntermediateDirectories: true)
        try writeText("parent unique token", to: parentDir.appendingPathComponent("parent_only.txt"))
        try writeText("child unique token", to: childDir.appendingPathComponent("child_only.txt"))

        let dbURL = root.appendingPathComponent("Library-overlap.sqlite")
        let engine = try SearchEngine(databaseURL: dbURL)
        let parentSource = try await engine.addSource(url: parentDir)
        let childSource = try await engine.addSource(url: childDir)

        try await engine.scan(sourceID: parentSource.id)

        let db = try Database(url: dbURL, readOnly: false)
        let parentFiles = try db.rows("SELECT relative_path FROM files WHERE source_id=?", [.text(parentSource.id)]).map { $0.string("relative_path") }
        XCTAssertEqual(parentFiles, ["parent_only.txt"], "Parent source must skip subtree owned by more-specific child source")

        // Now verify child source indexes its own subtree normally.
        try await engine.scan(sourceID: childSource.id)
        let childFiles = try db.rows("SELECT relative_path FROM files WHERE source_id=?", [.text(childSource.id)]).map { $0.string("relative_path") }
        XCTAssertEqual(childFiles, ["child_only.txt"])

        // Also verify pre-existing queued jobs on parent under child subtree are dropped in enrich() without reading.
        let readPaths = OSAllocatedUnfairLock(initialState: [String]())
        await engine.setFileReader { url, root in
            readPaths.withLock { $0.append(url.standardizedFileURL.path) }
            return try LocalFiles.readForIndexing(url, root: root)
        }
        try db.execute("""
            INSERT INTO files(source_id, relative_path, name, ext, is_document, size, mtime, ctime, generation, status)
            VALUES(?, 'Documents/child_only.txt', 'child_only.txt', 'txt', 1, 18, 1000, 1000, 'legacy-gen', 'queued')
            """, [.text(parentSource.id)])
        let legacyID = db.lastID
        try db.execute("INSERT INTO jobs(file_id, phase) VALUES(?, 'text')", [.integer(legacyID)])

        try await engine.enrich(sourceID: parentSource.id)
        XCTAssertTrue(readPaths.withLock { $0 }.isEmpty, "Covered child-source job on parent must be dropped without reading")
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs WHERE file_id=?", [.integer(legacyID)]).first?.int("count"), 0)
    }

    func test_cachedOCRDBFastPath_attachesUnchangedMatchesWithoutReadingAndReOCRsModifiedFile() async throws {
        let (dir, dbURL) = try makeWorkspace()
        let sharedPDF = try makeScannedImagePDF(pages: ["SHARED FASTPATH OCR TOKEN"])
        let pdfA = dir.appendingPathComponent("scan_a.pdf")
        let pdfB = dir.appendingPathComponent("scan_b.pdf")
        let pdfC = dir.appendingPathComponent("scan_c.pdf")
        try sharedPDF.write(to: pdfA)
        try sharedPDF.write(to: pdfB)
        try sharedPDF.write(to: pdfC)

        let engine = try SearchEngine(databaseURL: dbURL)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        let db = try Database(url: dbURL, readOnly: false)
        let cachedContentRow = try XCTUnwrap(try db.rows("SELECT id FROM contents WHERE extractor='1.0:pdf:ocr'").first)
        let cachedContentID = cachedContentRow.int("id")

        // Simulate queued OCR jobs whose (fingerprint, extractor) is already cached in `contents`.
        let idB = try XCTUnwrap(try db.rows("SELECT id FROM files WHERE name='scan_b.pdf'").first?.int("id"))
        let idC = try XCTUnwrap(try db.rows("SELECT id FROM files WHERE name='scan_c.pdf'").first?.int("id"))
        try db.transaction {
            try db.execute("UPDATE files SET content_id=NULL, status='needsOCR' WHERE id IN (?, ?)", [.integer(idB), .integer(idC)])
            try db.execute("INSERT OR REPLACE INTO jobs(file_id, phase, attempts, retry_at) VALUES(?, 'ocr', 0, 0)", [.integer(idB)])
            try db.execute("INSERT OR REPLACE INTO jobs(file_id, phase, attempts, retry_at) VALUES(?, 'ocr', 0, 0)", [.integer(idC)])
        }

        // Modify scan_c.pdf on disk so fast-path leaves it for fresh Stage A->C OCR.
        let modifiedPDF = try makeScannedImagePDF(pages: ["UPDATED FRESH OCR PAYLOAD"])
        try modifiedPDF.write(to: pdfC)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(15)], ofItemAtPath: pdfC.path)

        let readNames = OSAllocatedUnfairLock(initialState: [String]())
        await engine.setFileReader { url, root in
            readNames.withLock { $0.append(url.lastPathComponent) }
            return try LocalFiles.readForIndexing(url, root: root)
        }

        try await engine.enrich(sourceID: source.id)

        let reads = readNames.withLock { $0 }
        XCTAssertFalse(reads.contains("scan_b.pdf"), "DB fast-path must attach cached OCR without reading unchanged file")
        XCTAssertEqual(reads, ["scan_c.pdf"], "Only modified scan_c.pdf should fall through to disk read + Vision OCR")

        XCTAssertEqual(try db.rows("SELECT content_id FROM files WHERE id=?", [.integer(idB)]).first?.int("content_id"), cachedContentID)
        XCTAssertEqual(try db.rows("SELECT COUNT(*) AS count FROM jobs").first?.int("count"), 0)

        let freshHits = try await engine.search(SearchRequest(query: "UPDATED", mode: .exact))
        XCTAssertEqual(freshHits.map(\.filename), ["scan_c.pdf"])
    }

    func test_exclusionMatcher_isCachedAcrossScanAndMatchesFileChangeRouting() async throws {
        let (dir, dbURL) = try makeWorkspace()
        for folder in 0..<4 {
            for idx in 0..<8 {
                let file = dir.appendingPathComponent("dir\(folder)/note_\(idx).txt")
                try writeText("cached matcher test document \(folder)-\(idx)", to: file)
            }
        }

        let engine = try SearchEngine(databaseURL: dbURL)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        let compilations = await engine.exclusionMatcherCompilations
        XCTAssertEqual(compilations, 1, "ExclusionMatcher must be compiled once per scan rather than per directory or per file")

        // Verify FileChangeRouting precompiled matcher overload matches pattern overload.
        let exclusions = ["secret_dir", "*.tmp", "nested/private"]
        let matcher = ExclusionMatcher(patterns: exclusions)
        let rootPath = "/tmp/example"
        for candidate in ["/tmp/example/secret_dir/a.txt", "/tmp/example/foo.tmp", "/tmp/example/nested/private/b.txt", "/tmp/example/ok/doc.md"] {
            let viaPatterns = FileChangeRouting.scope(path: candidate, flags: 0, root: rootPath, exclusions: exclusions)
            let viaMatcher = FileChangeRouting.scope(path: candidate, flags: 0, root: rootPath, matcher: matcher)
            XCTAssertEqual(viaPatterns, viaMatcher)
        }
    }

    // MARK: - Area 4: Vision OCR throughput tuning & Fast vs. Accurate setting

    func test_visionOCRRequestConfiguration_fastDefaultAndAccurateMode() throws {
        XCTAssertEqual(DocumentExtractor.ocrRenderDimension, 1_600)

        let fastRequest = DocumentExtractor.makeTextRecognitionRequest(quality: .fast, languages: ["en-US"])
        XCTAssertEqual(fastRequest.recognitionLevel, .fast)
        XCTAssertFalse(fastRequest.usesLanguageCorrection)
        XCTAssertFalse(fastRequest.preferBackgroundProcessing)
        XCTAssertFalse(fastRequest.automaticallyDetectsLanguage)
        XCTAssertEqual(fastRequest.recognitionLanguages, ["en-US"])

        let accurateRequest = DocumentExtractor.makeTextRecognitionRequest(quality: .accurate, languages: ["en-US", "fr-FR"])
        XCTAssertEqual(accurateRequest.recognitionLevel, .accurate)
        XCTAssertTrue(accurateRequest.usesLanguageCorrection)
        XCTAssertFalse(accurateRequest.preferBackgroundProcessing)
        XCTAssertFalse(accurateRequest.automaticallyDetectsLanguage)
        XCTAssertEqual(accurateRequest.recognitionLanguages, ["en-US", "fr-FR"])

        // Legacy SourceRecord JSON without ocrQuality decodes to .fast default.
        let legacyJSON = #"{"id":"s1","name":"Docs","path":"/tmp/docs","kind":"local","availability":"online","exclusions":[],"allowsOfflineContent":true,"ocrEnabled":true}"#
        let decoded = try JSONDecoder().decode(SourceRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.ocrQuality, .fast)
    }

    func test_sourceOCRQuality_persistsAndUpgradesFastOCRToAccurateWhenToggled() async throws {
        let (dir, dbURL) = try makeWorkspace()
        let pdfURL = dir.appendingPathComponent("typed_memo.pdf")
        try makeScannedImagePDF(pages: ["QUARTERLY BUDGET REVIEW"]).write(to: pdfURL)

        let engine = try SearchEngine(databaseURL: dbURL)
        var source = try await engine.addSource(url: dir)
        XCTAssertEqual(source.ocrQuality, .fast)

        try await engine.scan(sourceID: source.id)
        let db = try Database(url: dbURL, readOnly: true)
        let fastExtractor = try db.rows("""
            SELECT c.extractor FROM files f JOIN contents c ON c.id=f.content_id WHERE f.name='typed_memo.pdf'
            """).first?.string("extractor")
        XCTAssertEqual(fastExtractor, "1.0:pdf:ocr")

        // Switch source to .accurate and verify persistence + re-OCR upgrade.
        source.ocrQuality = .accurate
        try await engine.updateSource(source)
        let reloaded = try await engine.sources().first { $0.id == source.id }
        XCTAssertEqual(reloaded?.ocrQuality, .accurate)

        let queuedUpgradeJobs = try db.rows("SELECT COUNT(*) AS count FROM jobs WHERE phase='ocr'").first?.int("count")
        XCTAssertEqual(queuedUpgradeJobs, 1, "Switching from .fast to .accurate should queue an OCR upgrade job")

        try await engine.enrich(sourceID: source.id)
        let accurateExtractor = try db.rows("""
            SELECT c.extractor FROM files f JOIN contents c ON c.id=f.content_id WHERE f.name='typed_memo.pdf'
            """).first?.string("extractor")
        XCTAssertEqual(accurateExtractor, "1.0:pdf:ocr:accurate")

        let hits = try await engine.search(SearchRequest(query: "QUARTERLY", mode: .exact))
        XCTAssertEqual(hits.count, 1)
    }

    func test_multiPageScannedPDF_extractsAllPagesInDeterministicOrder() throws {
        let pdfData = try makeScannedImagePDF(pages: [
            "PAGEONE ALPHA",
            "PAGETWO BRAVO",
            "PAGETHREE CHARLIE",
            "PAGEFOUR DELTA"
        ])
        let extractor = DocumentExtractor(ocrQuality: .fast, ocrLanguages: ["en-US"])
        let result = try extractor.extract(data: pdfData, fileName: "multipage.pdf", performOCR: true)

        XCTAssertEqual(result.status, .indexed)
        XCTAssertEqual(result.passages.map(\.page), [1, 2, 3, 4])
        let joined = result.passages.map(\.text).joined(separator: " ").uppercased()
        XCTAssertTrue(joined.contains("ALPHA"))
        XCTAssertTrue(joined.contains("BRAVO"))
        XCTAssertTrue(joined.contains("CHARLIE"))
        XCTAssertTrue(joined.contains("DELTA"))
    }
}
