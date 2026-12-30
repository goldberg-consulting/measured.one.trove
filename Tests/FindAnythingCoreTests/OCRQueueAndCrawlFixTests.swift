import AppKit
import CoreText
import Foundation
import ImageIO
import os
import XCTest
@testable import FindAnythingCore

final class OCRQueueAndCrawlFixTests: XCTestCase {
    private var workspace: URL!
    private var sourceURL: URL!
    private var indexURL: URL!

    override func setUpWithError() throws {
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("OCRQueueAndCrawlFix-\(UUID().uuidString)", isDirectory: true)
        sourceURL = workspace.appendingPathComponent("root", isDirectory: true)
        indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace {
            try? FileManager.default.removeItem(at: workspace)
        }
    }

    private func writeText(_ relative: String, _ text: String, in root: URL? = nil) throws -> URL {
        let base = root ?? sourceURL!
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func writeTextImage(
        _ relative: String,
        text: String,
        width: Int = 1_600,
        height: Int = 400,
        in root: URL? = nil
    ) throws -> URL {
        let base = root ?? sourceURL!
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let image = try makeTextCGImage(text: text, width: width, height: height)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func writeScannedPDF(_ relative: String, text: String, in root: URL? = nil) throws -> URL {
        let base = root ?? sourceURL!
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.draw(try makeTextCGImage(text: text, width: 1_600, height: 400), in: CGRect(x: 50, y: 300, width: 512, height: 128))
        context.endPDFPage()
        context.closePDF()
        return url
    }

    private func writeSolidBMP(_ relative: String, width: Int, height: Int, in root: URL? = nil) throws -> URL {
        let base = root ?? sourceURL!
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.microsoft.bmp" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func makeTextCGImage(text: String, width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.textPosition = CGPoint(x: 70, y: CGFloat(height) * 0.42)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 70, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        return try XCTUnwrap(context.makeImage())
    }

    // MARK: - 1. Mount-boundary guard & default exclusions

    func test_mountBoundaryGuard_refusesToDescendAcrossDifferentDeviceIDAndPrunesResumedFrontier() async throws {
        _ = try writeText("local/keep.md", "Local mount boundary keepneedle")
        _ = try writeText("mounted_share/deep/secret.md", "Cross mount boundary leakneedle")
        let mountedPrefix = sourceURL.appendingPathComponent("mounted_share").standardizedFileURL.path

        let fakeDeviceID: @Sendable (URL) -> dev_t? = { url in
            let path = url.standardizedFileURL.path
            if path == mountedPrefix || path.hasPrefix(mountedPrefix + "/") {
                return dev_t(202)
            }
            return dev_t(101)
        }

        // Direct FileSystem check: child directory on another device is omitted from listing.
        let rootEntries = try XCTUnwrap(LocalFiles.listRespectingNoIndex(
            sourceURL,
            root: sourceURL,
            excluding: ExclusionMatcher(patterns: []),
            relativePrefix: "",
            rootDeviceID: dev_t(101),
            deviceIDProvider: fakeDeviceID
        ))
        XCTAssertEqual(rootEntries.map { $0.url.lastPathComponent }, ["local"])

        // Direct FileSystem check: listing a directory already on another device returns nil.
        let crossMountListing = try LocalFiles.listRespectingNoIndex(
            sourceURL.appendingPathComponent("mounted_share", isDirectory: true),
            root: sourceURL,
            excluding: ExclusionMatcher(patterns: []),
            relativePrefix: "mounted_share",
            rootDeviceID: dev_t(101),
            deviceIDProvider: fakeDeviceID
        )
        XCTAssertNil(crossMountListing)

        // End-to-end SearchEngine scan with empty exclusions + stale cross-mount resumed frontier.
        let engine = try SearchEngine(databaseURL: indexURL)
        await engine.setDeviceIDProvider(fakeDeviceID)
        var source = try await engine.addSource(url: sourceURL)
        source.exclusions = []
        try await engine.updateSource(source)

        let db = try Database(url: indexURL)
        try db.transaction {
            try db.execute("UPDATE sources SET scan_generation='resumed-mount',scan_scopes=NULL,scan_incomplete=0 WHERE id=?", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'',0)", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'mounted_share/deep',0)", [.text(source.id)])
        }

        try await engine.scan(sourceID: source.id)

        let stats = try await engine.statistics()
        XCTAssertEqual(stats.files, 1)
        let kept = try await engine.search(SearchRequest(query: "keepneedle", mode: .exact))
        XCTAssertEqual(kept.map(\.filename), ["keep.md"])
        let leaked = try await engine.search(SearchRequest(query: "leakneedle", mode: .exact))
        XCTAssertTrue(leaked.isEmpty)
    }

    func test_defaultExclusionsAndSkippedBundles_skipVolumesTmpNASThumbsAndPhotoLibraries() async throws {
        let excludedPaths = [
            "Volumes/Personal-Drive/Archives/report.pdf",
            "Volumes/16WestfieldStorage/data.csv",
            "private/tmp/build-output.log",
            "tmp/scratch.txt",
            "outputs/.@__thumb/chart.png",
            "photos/@eaDir/IMG_001.jpg/SYNOFILE_THUMB_M.jpg"
        ]
        for path in excludedPaths {
            XCTAssertTrue(
                SearchPresentation.isExcluded(path, patterns: SourceRecord.defaultExclusions),
                "Expected '\(path)' to be excluded by SourceRecord.defaultExclusions"
            )
        }
        XCTAssertTrue(IgnoreRules.shouldIgnoreDirectory(name: ".@__thumb"))
        XCTAssertTrue(IgnoreRules.shouldIgnoreDirectory(name: "@eaDir"))
        XCTAssertTrue(IgnoreRules.skippedBundleExtensions.contains("photoslibrary"))
        XCTAssertTrue(IgnoreRules.skippedBundleExtensions.contains("photolibrary"))
        XCTAssertTrue(IgnoreRules.isSkippedBundlePath("Pictures/Photos Library.photoslibrary/resources/derivatives/a.jpeg"))
        XCTAssertTrue(IgnoreRules.isSkippedBundlePath("Pictures/Old.photolibrary/originals/b.jpg"))

        // Personal lowercase folder named "volumes" and ordinary documents stay indexed.
        XCTAssertFalse(SearchPresentation.isExcluded("Documents/volumes/volume1.md", patterns: SourceRecord.defaultExclusions))
        XCTAssertFalse(SearchPresentation.isExcluded("Documents/summary.md", patterns: SourceRecord.defaultExclusions))

        // End-to-end scan verifies Volumes, private/tmp, tmp, .@__thumb, @eaDir, .photoslibrary, and .photolibrary are skipped.
        _ = try writeText("Documents/real-note.md", "Real searchable keepdoc")
        _ = try writeText("Volumes/NAS/mirrored.md", "VolumesLeakToken")
        _ = try writeText("private/tmp/temp.md", "PrivateTmpLeakToken")
        _ = try writeText("tmp/scratch.md", "TmpLeakToken")
        _ = try writeText("outputs/.@__thumb/thumb.md", "QnapThumbLeakToken")
        _ = try writeText("photos/@eaDir/meta.md", "SynologyMetaLeakToken")
        _ = try writeText("Pictures/Photos Library.photoslibrary/resources/photo.md", "PhotosLibLeakToken")
        _ = try writeText("Pictures/Legacy.photolibrary/originals/photo.md", "PhotoLibLeakToken")

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceURL)
        try await engine.scan(sourceID: source.id)

        let stats = try await engine.statistics()
        XCTAssertEqual(stats.files, 1)
        let found = try await engine.search(SearchRequest(query: "keepdoc", mode: .exact))
        XCTAssertEqual(found.map(\.filename), ["real-note.md"])
        for leakedToken in ["VolumesLeakToken", "PrivateTmpLeakToken", "TmpLeakToken", "QnapThumbLeakToken", "SynologyMetaLeakToken", "PhotosLibLeakToken", "PhotoLibLeakToken"] {
            let hits = try await engine.search(SearchRequest(query: leakedToken, mode: .exact))
            XCTAssertTrue(hits.isEmpty, "Expected '\(leakedToken)' to be skipped")
        }

        // Even with empty per-source exclusions, .photoslibrary and .photolibrary bundles stay skipped.
        var emptyExclusions = source
        emptyExclusions.exclusions = []
        try await engine.updateSource(emptyExclusions)
        try await engine.scan(sourceID: source.id)
        for bundleToken in ["PhotosLibLeakToken", "PhotoLibLeakToken"] {
            let hits = try await engine.search(SearchRequest(query: bundleToken, mode: .exact))
            XCTAssertTrue(hits.isEmpty, "Expected bundle token '\(bundleToken)' to stay skipped even without exclusions")
        }
    }

    func test_databaseMigrationV4_upgradesV3DefaultsWhilePreservingCustomExclusions() throws {
        let v3MacOSSystem = IgnoreRules.defaultMacOSSystemExclusions.filter {
            !["Volumes", "private/tmp", "tmp"].contains($0)
        }
        let v3Defaults = [".git", ".hg", ".svn", "target", ".build"]
            + IgnoreRules.defaultInstallableDirectoryExclusions
            + IgnoreRules.defaultEmailAndCalendarExclusions
            + v3MacOSSystem
            + IgnoreRules.defaultUserLibraryAndTeXExclusions
            + [".DS_Store"]
        let customExclusions = [".git", "my-custom-folder"]

        do {
            let db = try Database(url: indexURL)
            let v3JSON = String(decoding: try JSONEncoder().encode(v3Defaults), as: UTF8.self)
            let customJSON = String(decoding: try JSONEncoder().encode(customExclusions), as: UTF8.self)
            try db.transaction {
                try db.execute("DELETE FROM settings WHERE key='default-pruned-dirs-v4'")
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('src-v3','V3','/tmp/a','local','online',?,'src-v3')", [.text(v3JSON)])
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('src-custom','Custom','/tmp/b','local','online',?,'src-custom')", [.text(customJSON)])
            }
        }

        let reopened = try Database(url: indexURL)
        let v3Row = try XCTUnwrap(reopened.rows("SELECT exclusions FROM sources WHERE id='src-v3'").first)
        let customRow = try XCTUnwrap(reopened.rows("SELECT exclusions FROM sources WHERE id='src-custom'").first)
        let migrated = try JSONDecoder().decode([String].self, from: Data(v3Row.string("exclusions").utf8))
        let preserved = try JSONDecoder().decode([String].self, from: Data(customRow.string("exclusions").utf8))

        XCTAssertEqual(migrated, SourceRecord.defaultExclusions)
        XCTAssertTrue(migrated.contains("Volumes"))
        XCTAssertTrue(migrated.contains("private/tmp"))
        XCTAssertTrue(migrated.contains("tmp"))
        XCTAssertTrue(migrated.contains(".@__thumb"))
        XCTAssertTrue(migrated.contains("@eaDir"))
        XCTAssertEqual(preserved, customExclusions)
    }

    // MARK: - 2. Split PDF OCR vs Image OCR, defaults, and tiny-image filter

    func test_sourceRecordOCRDefaults_codableBackwardsCompatibility_andNetworkAddSourcePersistence() async throws {
        let localPrimary = SourceRecord(name: "Docs", path: "/Users/eli/Documents", kind: .local, role: .primary)
        XCTAssertTrue(localPrimary.ocrEnabled)
        XCTAssertFalse(localPrimary.imageOCREnabled)

        let externalPrimary = SourceRecord(name: "SSD", path: "/Volumes/SSD", kind: .external, role: .primary)
        XCTAssertTrue(externalPrimary.ocrEnabled)
        XCTAssertFalse(externalPrimary.imageOCREnabled)

        let networkPrimary = SourceRecord(name: "NAS", path: "/Volumes/NAS", kind: .network, role: .primary)
        XCTAssertFalse(networkPrimary.ocrEnabled)
        XCTAssertFalse(networkPrimary.imageOCREnabled)

        let localBackup = SourceRecord(name: "Backup", path: "/Volumes/Backup", kind: .local, role: .backup)
        XCTAssertFalse(localBackup.ocrEnabled)
        XCTAssertFalse(localBackup.imageOCREnabled)

        let networkBackup = SourceRecord(name: "NASBackup", path: "/Volumes/NASBackup", kind: .network, role: .backup)
        XCTAssertFalse(networkBackup.ocrEnabled)
        XCTAssertFalse(networkBackup.imageOCREnabled)

        // Legacy persisted JSON lacking `imageOCREnabled` decodes cleanly with `imageOCREnabled = false`.
        let legacyJSON = """
        {
          "id": "legacy-1",
          "name": "Legacy",
          "path": "/Users/eli/Docs",
          "kind": "local",
          "role": "primary",
          "availability": "online",
          "exclusions": [".git"],
          "allowsOfflineContent": true,
          "ocrEnabled": true,
          "fileCount": 10,
          "indexedCount": 8,
          "pendingCount": 2,
          "failedCount": 0,
          "unsupportedCount": 0
        }
        """
        let decoded = try JSONDecoder().decode(SourceRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.ocrEnabled)
        XCTAssertFalse(decoded.imageOCREnabled)

        // Adding a network source via SearchEngine persists ocr=0, image_ocr=0 in SQLite.
        let engine = try SearchEngine(databaseURL: indexURL)
        let networkRegistration = SourceRegistration(timeout: .seconds(2)) { url in
            RegisteredSource(root: url, identity: FolderIdentity(identity: "smbfs|nas.local/share|", kind: .network))
        }
        let added = try await engine.addSource(url: sourceURL, registration: networkRegistration)
        XCTAssertFalse(added.ocrEnabled)
        XCTAssertFalse(added.imageOCREnabled)
        let persisted = try await engine.sources().first { $0.id == added.id }
        XCTAssertEqual(persisted?.ocrEnabled, false)
        XCTAssertEqual(persisted?.imageOCREnabled, false)
    }

    func test_splitPDFAndImageOCRGating_runsPDFOCRByDefaultAndImageOCROnlyWhenEnabled() async throws {
        _ = try writeText("note.md", "Ordinary markdown baseline.")
        _ = try writeScannedPDF("scanned.pdf", text: "PDF SCANNED ALPHA")
        let imgURL = try writeTextImage("photo.png", text: "IMAGE OCR BETA")
        let imgSize = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: imgURL.path)[.size] as? NSNumber).intValue
        XCTAssertGreaterThanOrEqual(imgSize, DocumentExtractor.minimumOCRImageBytes)

        let engine = try SearchEngine(databaseURL: indexURL)
        var source = try await engine.addSource(url: sourceURL)
        XCTAssertTrue(source.ocrEnabled)
        XCTAssertFalse(source.imageOCREnabled)

        try await engine.scan(sourceID: source.id)

        // PDF OCR ran automatically on local primary source.
        let pdfHits = try await engine.search(SearchRequest(query: "SCANNED ALPHA", mode: .exact))
        XCTAssertEqual(pdfHits.map(\.filename), ["scanned.pdf"])

        // Image OCR did NOT run, image is cataloged for filename search with zero queued OCR jobs.
        let imageTextHits = try await engine.search(SearchRequest(query: "OCR BETA", mode: .exact))
        XCTAssertTrue(imageTextHits.isEmpty)
        let imageNameHits = try await engine.search(SearchRequest(query: "photo.png", mode: .names))
        XCTAssertEqual(imageNameHits.map(\.filename), ["photo.png"])
        XCTAssertEqual(imageNameHits.first?.status, .needsOCR)

        let db = try Database(url: indexURL)
        let queuedJobs = try db.rows("SELECT COUNT(*) AS c FROM jobs").first?.int("c") ?? -1
        XCTAssertEqual(queuedJobs, 0)

        // Enabling Image OCR queues the pending image and extracts its text on enrich().
        source.imageOCREnabled = true
        try await engine.updateSource(source)
        let queuedAfterToggle = try db.rows("SELECT COUNT(*) AS c FROM jobs WHERE phase='ocr'").first?.int("c") ?? -1
        XCTAssertEqual(queuedAfterToggle, 1)

        try await engine.enrich(sourceID: source.id)
        let imageOCRFound = try await engine.search(SearchRequest(query: "OCR BETA", mode: .exact))
        XCTAssertEqual(imageOCRFound.map(\.filename), ["photo.png"])
    }

    func test_tinyImageFilter_skipsImagesUnder15KBOrUnder128pxWhenImageOCREnabled() async throws {
        // 1. Small byte size (< 15 KB) even though pixel dimensions are >= 128x128.
        let smallBytesURL = try writeSolidBMP("small-bytes.png", width: 200, height: 200)
        // Re-encode as compressed PNG so byte size is well under 15 KB.
        let smallPNGURL = sourceURL.appendingPathComponent("tiny-compressed.png")
        let smallSource = try XCTUnwrap(CGImageSourceCreateWithURL(smallBytesURL as CFURL, nil))
        let smallCG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(smallSource, 0, nil))
        let smallDest = try XCTUnwrap(CGImageDestinationCreateWithURL(smallPNGURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(smallDest, smallCG, nil)
        XCTAssertTrue(CGImageDestinationFinalize(smallDest))
        try FileManager.default.removeItem(at: smallBytesURL)

        let smallSize = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: smallPNGURL.path)[.size] as? NSNumber).intValue
        XCTAssertLessThan(smallSize, DocumentExtractor.minimumOCRImageBytes)

        let smallExtracted = try DocumentExtractor().extract(url: smallPNGURL, performOCR: true)
        XCTAssertEqual(smallExtracted.status, .indexed)
        XCTAssertTrue(smallExtracted.passages.isEmpty)
        XCTAssertTrue(smallExtracted.detail?.contains("15 KB") == true)

        // 2. Large byte size (>= 15 KB) uncompressed BMP, but height is 64 (< 128 px).
        let narrowURL = try writeSolidBMP("banner-600x64.bmp", width: 600, height: 64)
        let narrowSize = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: narrowURL.path)[.size] as? NSNumber).intValue
        XCTAssertGreaterThanOrEqual(narrowSize, DocumentExtractor.minimumOCRImageBytes)

        let narrowExtracted = try DocumentExtractor().extract(url: narrowURL, performOCR: true)
        XCTAssertEqual(narrowExtracted.status, .indexed)
        XCTAssertTrue(narrowExtracted.passages.isEmpty)
        XCTAssertTrue(narrowExtracted.detail?.contains("128") == true)

        // 3. End-to-end scan with Image OCR enabled skips tiny images without leaving them queued or retrying.
        let engine = try SearchEngine(databaseURL: indexURL)
        var source = try await engine.addSource(url: sourceURL)
        source.imageOCREnabled = true
        try await engine.updateSource(source)

        try await engine.scan(sourceID: source.id)
        let db = try Database(url: indexURL)
        let remainingJobs = try db.rows("SELECT COUNT(*) AS c FROM jobs").first?.int("c") ?? -1
        XCTAssertEqual(remainingJobs, 0)
        let statuses = try db.rows("SELECT name, status, detail FROM files ORDER BY name")
        XCTAssertEqual(statuses.count, 2)
        for row in statuses {
            XCTAssertEqual(row.string("status"), "indexed")
            XCTAssertTrue(row.string("detail").contains("Skipped OCR"))
        }
    }

    // MARK: - 3. Phase-scoped OCR progress denominator & processed reset

    func test_enrichmentProgressDenominator_usesQueuedPhaseJobsCountAndResetsProcessedPerPhase() async throws {
        // 4 text docs + 2 unsupported binaries + 2 scanned PDFs = 8 discovered files total.
        // Expected text phase denominator = 6 (4 md + 2 pdf), OCR phase denominator = 2 (only the 2 scanned PDFs).
        for idx in 1...4 {
            _ = try writeText("doc\(idx).md", "Searchable markdown document \(idx).")
        }
        _ = try writeText("blob1.bin", "unsupported binary 1")
        _ = try writeText("blob2.bin", "unsupported binary 2")
        _ = try writeScannedPDF("scan1.pdf", text: "PROGRESS PHASE ONE")
        _ = try writeScannedPDF("scan2.pdf", text: "PROGRESS PHASE TWO")

        let recorder = ProgressRecorder()
        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceURL)
        try await engine.scan(sourceID: source.id) { update in
            await recorder.append(update)
        }

        let updates = await recorder.updates
        let textUpdates = updates.filter { $0.phase == "Indexing documents" }
        let ocrUpdates = updates.filter { $0.phase == "Recognizing scanned text" }

        XCTAssertFalse(textUpdates.isEmpty)
        XCTAssertEqual(textUpdates.first?.discovered, 6)
        XCTAssertEqual(textUpdates.first?.phaseTotal, 6)
        XCTAssertEqual(textUpdates.first?.processed, 0)
        XCTAssertEqual(textUpdates.last?.processed, 6)

        XCTAssertFalse(ocrUpdates.isEmpty)
        // Denominator MUST be 2 (actual OCR jobs), NOT 8 (total discovered files).
        XCTAssertEqual(ocrUpdates.first?.discovered, 2)
        XCTAssertEqual(ocrUpdates.first?.phaseTotal, 2)
        // Processed MUST reset to 0 when entering the OCR phase.
        XCTAssertEqual(ocrUpdates.first?.processed, 0)
        XCTAssertEqual(ocrUpdates.last?.processed, 2)
    }

    // MARK: - 4. Stage A cached `contents` short-circuit

    func test_stageACachedContentsShortCircuit_skipsReadingUnchangedCachedFilesAndFallsBackWhenModified() async throws {
        let firstPDF = try writeScannedPDF("first.pdf", text: "SHARED OCR CACHE NEEDLE")
        let secondPDF = sourceURL.appendingPathComponent("second.pdf")
        try FileManager.default.copyItem(at: firstPDF, to: secondPDF)

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceURL)

        // Initial scan extracts and caches both text and OCR contents for `first.pdf` and `second.pdf`.
        try await engine.scan(sourceID: source.id)

        // Simulate `second.pdf` having completed `phase='text'` (fingerprint + matching lstat recorded)
        // with a pending `phase='ocr'` job while `(fingerprint, 1.0:pdf:ocr)` already exists in `contents`.
        let db = try Database(url: indexURL)
        let secondRow = try XCTUnwrap(db.rows("SELECT id, fingerprint, mtime, ctime, size FROM files WHERE relative_path='second.pdf'").first)
        let secondID = secondRow.int("id")
        let sharedFP = secondRow.string("fingerprint")
        XCTAssertFalse(sharedFP.isEmpty)
        let ocrContentRow = try XCTUnwrap(db.rows("SELECT id FROM contents WHERE fingerprint=? AND extractor='1.0:pdf:ocr'", [.text(sharedFP)]).first)
        let ocrContentID = ocrContentRow.int("id")

        try db.transaction {
            try db.execute("UPDATE files SET status='needsOCR', content_id=NULL WHERE id=?", [.integer(secondID)])
            try db.execute("INSERT OR REPLACE INTO jobs(file_id, phase, attempts, retry_at) VALUES(?, 'ocr', 0, 0)", [.integer(secondID)])
        }

        let readCounter = AtomicReadCounter()
        await engine.setFileReader { url, root in
            readCounter.increment()
            return try LocalFiles.readForIndexing(url, root: root)
        }

        try await engine.enrich(sourceID: source.id)

        // Zero Stage A reads: satisfied directly from `contents` after `lstat` matched!
        XCTAssertEqual(readCounter.count, 0)
        let updatedSecond = try XCTUnwrap(db.rows("SELECT content_id, status FROM files WHERE id=?", [.integer(secondID)]).first)
        XCTAssertEqual(updatedSecond.int("content_id"), ocrContentID)
        XCTAssertEqual(updatedSecond.string("status"), "indexed")
        let pendingAfterHit = try db.rows("SELECT COUNT(*) AS c FROM jobs WHERE file_id=?", [.integer(secondID)]).first?.int("c") ?? -1
        XCTAssertEqual(pendingAfterHit, 0)

        // Now modify `second.pdf` on disk so live `lstat` (size/mtime/ctime) no longer matches recorded metadata,
        // and re-queue an OCR job. Stage A MUST fall back to streaming and re-hashing the modified file!
        _ = try writeScannedPDF("second.pdf", text: "MODIFIED FRESH OCR CONTENT")
        try db.transaction {
            try db.execute("UPDATE files SET status='needsOCR' WHERE id=?", [.integer(secondID)])
            try db.execute("INSERT OR REPLACE INTO jobs(file_id, phase, attempts, retry_at) VALUES(?, 'ocr', 0, 0)", [.integer(secondID)])
        }

        try await engine.enrich(sourceID: source.id)
        XCTAssertEqual(readCounter.count, 1)
        let freshHits = try await engine.search(SearchRequest(query: "MODIFIED FRESH OCR", mode: .exact))
        XCTAssertEqual(freshHits.map(\.filename), ["second.pdf"])
    }

    // MARK: - 5. Idempotent `ocr-queue-cleanup-v1` migration

    func test_ocrQueueCleanupMigrationV1_purgesStaleCrawlRowsAndDisabledOCRJobsIdempotently() throws {
        do {
            let db = try Database(url: indexURL)
            try db.transaction {
                try db.execute("DELETE FROM settings WHERE key='ocr-queue-cleanup-v1'")

                // Local root `/` source (ocr=1, image_ocr=0)
                try db.execute("""
                    INSERT INTO sources(id,name,path,kind,role,availability,exclusions,ocr,image_ocr,identity)
                    VALUES('root','/','/','local','primary','online','[]',1,0,'apfs|root|/')
                    """)
                // Network NAS source (had legacy ocr=1, image_ocr=0)
                try db.execute("""
                    INSERT INTO sources(id,name,path,kind,role,availability,exclusions,ocr,image_ocr,identity)
                    VALUES('nas','Personal-Drive','/Volumes/Personal-Drive','network','primary','online','[]',1,0,'smbfs|nas|share')
                    """)
                // Backup source (had legacy ocr=1, image_ocr=0)
                try db.execute("""
                    INSERT INTO sources(id,name,path,kind,role,availability,exclusions,ocr,image_ocr,identity)
                    VALUES('backup','Backup','/Volumes/Backup','local','backup','online','[]',1,0,'apfs|backup|/')
                    """)

                func seedFile(id: Int64, source: String, rel: String, ext: String, status: String, jobPhase: String?) throws {
                    let name = (rel as NSString).lastPathComponent
                    try db.execute("""
                        INSERT INTO files(id,source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status)
                        VALUES(?,?,?,?,?,0,50000,100,100,'g1',?)
                        """, [.integer(id), .text(source), .text(rel), .text(name), .text(ext), .text(status)])
                    if let jobPhase {
                        try db.execute("INSERT INTO jobs(file_id,phase) VALUES(?,?)", [.integer(id), .text(jobPhase)])
                    }
                }

                // Stale crawled rows under local `/` that MUST be purged:
                try seedFile(id: 1, source: "root", rel: "Volumes/Personal-Drive/doc.pdf", ext: "pdf", status: "needsOCR", jobPhase: "ocr")
                try seedFile(id: 2, source: "root", rel: "Volumes/Personal-Drive-1/pic.png", ext: "png", status: "needsOCR", jobPhase: "ocr")
                try seedFile(id: 3, source: "root", rel: "private/tmp/scratch.png", ext: "png", status: "needsOCR", jobPhase: "ocr")
                try seedFile(id: 4, source: "root", rel: "Users/eli/Pictures/Photos Library.photoslibrary/resources/thumb.jpeg", ext: "jpeg", status: "needsOCR", jobPhase: "ocr")

                // Legitimate local `/` files:
                // - Image: file kept, ocr job cleared because image_ocr=0
                try seedFile(id: 5, source: "root", rel: "Users/eli/Desktop/shot.png", ext: "png", status: "needsOCR", jobPhase: "ocr")
                // - Scanned PDF: file kept AND ocr job kept because local primary has ocr=1
                try seedFile(id: 6, source: "root", rel: "Users/eli/Documents/scanned.pdf", ext: "pdf", status: "needsOCR", jobPhase: "ocr")

                // NAS source rows:
                // - QNAP .@__thumb and Synology @eaDir MUST be purged
                try seedFile(id: 7, source: "nas", rel: "outputs/.@__thumb/plot.png", ext: "png", status: "needsOCR", jobPhase: "ocr")
                try seedFile(id: 8, source: "nas", rel: "photos/@eaDir/IMG.jpg/thumb.jpg", ext: "jpg", status: "needsOCR", jobPhase: "ocr")
                // - Real NAS PDF in OCR queue: file kept, ocr job cleared (network source defaults ocr=0)
                try seedFile(id: 9, source: "nas", rel: "Archives/scan.pdf", ext: "pdf", status: "needsOCR", jobPhase: "ocr")
                // - Real NAS image in text queue: file kept (becomes needsOCR), text job cleared
                try seedFile(id: 10, source: "nas", rel: "Archives/photo.png", ext: "png", status: "queued", jobPhase: "text")
                // - Real NAS PDF in text queue: file kept AND text job kept (selectable PDF text still extracts without OCR)
                try seedFile(id: 11, source: "nas", rel: "Archives/report.pdf", ext: "pdf", status: "queued", jobPhase: "text")

                // Backup source scanned PDF: file kept, ocr job cleared (backup source defaults ocr=0)
                try seedFile(id: 12, source: "backup", rel: "Archive/backup-scan.pdf", ext: "pdf", status: "needsOCR", jobPhase: "ocr")

                // Seed matching stale folders and scan_directories frontier entries.
                try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('root','Volumes/Personal-Drive','Personal-Drive','g1')")
                try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('root','private/tmp','tmp','g1')")
                try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('root','Users/eli/Pictures/Photos Library.photoslibrary/resources','resources','g1')")
                try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('nas','outputs/.@__thumb','.@__thumb','g1')")
                try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('nas','photos/@eaDir','@eaDir','g1')")
                try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('nas','Archives','Archives','g1')")
                try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES('root','Volumes/Personal-Drive',0)")
                try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES('nas','outputs/.@__thumb',0)")
            }
        }

        // Re-opening Database triggers `ocr-queue-cleanup-v1`.
        do {
            let reopened = try Database(url: indexURL)
            XCTAssertFalse(try reopened.rows("SELECT key FROM settings WHERE key='ocr-queue-cleanup-v1'").isEmpty)

            // Source OCR flags updated for network & backup while local primary stays ocr=1.
            let rootSrc = try XCTUnwrap(reopened.rows("SELECT ocr, image_ocr FROM sources WHERE id='root'").first)
            XCTAssertEqual(rootSrc.int("ocr"), 1)
            XCTAssertEqual(rootSrc.int("image_ocr"), 0)

            let nasSrc = try XCTUnwrap(reopened.rows("SELECT ocr, image_ocr FROM sources WHERE id='nas'").first)
            XCTAssertEqual(nasSrc.int("ocr"), 0)
            XCTAssertEqual(nasSrc.int("image_ocr"), 0)

            let backupSrc = try XCTUnwrap(reopened.rows("SELECT ocr, image_ocr FROM sources WHERE id='backup'").first)
            XCTAssertEqual(backupSrc.int("ocr"), 0)
            XCTAssertEqual(backupSrc.int("image_ocr"), 0)

            // Exact remaining file IDs: 5, 6, 9, 10, 11, 12 (stale 1, 2, 3, 4, 7, 8 were purged).
            let remainingFileIDs = try reopened.rows("SELECT id FROM files ORDER BY id").map { $0.int("id") }
            XCTAssertEqual(remainingFileIDs, [5, 6, 9, 10, 11, 12])

            // Remaining folders: only 'Archives' on 'nas'.
            let remainingFolders = try reopened.rows("SELECT source_id, relative_path FROM folders").map { $0.string("relative_path") }
            XCTAssertEqual(remainingFolders, ["Archives"])

            // Stale scan_directories frontier entries purged.
            let remainingFrontier = try reopened.rows("SELECT COUNT(*) AS c FROM scan_directories").first?.int("c") ?? -1
            XCTAssertEqual(remainingFrontier, 0)

            // Exact remaining jobs: id 6 (local primary PDF OCR) and id 11 (NAS PDF text extraction).
            let remainingJobs = try reopened.rows("SELECT file_id, phase FROM jobs ORDER BY file_id")
            XCTAssertEqual(remainingJobs.map { $0.int("file_id") }, [6, 11])
            XCTAssertEqual(remainingJobs.map { $0.string("phase") }, ["ocr", "text"])

            // Queued NAS image (id 10) transitioned cleanly from 'queued' to 'needsOCR'.
            let nasPhotoStatus = try reopened.rows("SELECT status FROM files WHERE id=10").first?.string("status")
            XCTAssertEqual(nasPhotoStatus, "needsOCR")

            // Verify idempotency: if user explicitly re-enables OCR on NAS later, reopening DB does NOT wipe it.
            try reopened.transaction {
                try reopened.execute("UPDATE sources SET ocr=1 WHERE id='nas'")
                try reopened.execute("INSERT INTO jobs(file_id, phase) VALUES(9, 'ocr')")
            }
        }

        let reopenedAgain = try Database(url: indexURL)
        XCTAssertEqual(try reopenedAgain.rows("SELECT ocr FROM sources WHERE id='nas'").first?.int("ocr"), 1)
        let nasJobStillPresent = try reopenedAgain.rows("SELECT COUNT(*) AS c FROM jobs WHERE file_id=9 AND phase='ocr'").first?.int("c") ?? 0
        XCTAssertEqual(nasJobStillPresent, 1)
    }
}

private actor ProgressRecorder {
    var updates: [IndexProgress] = []
    func append(_ update: IndexProgress) {
        updates.append(update)
    }
}

private final class AtomicReadCounter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    var count: Int { lock.withLock { $0 } }
    func increment() { lock.withLock { $0 += 1 } }
}
