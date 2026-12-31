import Foundation
import CryptoKit
import Darwin

struct FileStamp: Equatable, Sendable {
    static let datalessFlag: UInt32 = 0x4000_0000 // SF_DATALESS in <sys/stat.h>

    var size: Int64
    var modified: Date
    var changed: Date
    var isDataless: Bool = false

    /// Content stability check: compares `(size, modified)` while ignoring `ctime`-only bumps
    /// (such as iCloud materialization or extended-attribute updates) that do not alter file bytes.
    func matchesContent(_ other: FileStamp) -> Bool {
        size == other.size && abs(modified.timeIntervalSince1970 - other.modified.timeIntervalSince1970) <= 0.000001
    }

    static func read(_ url: URL) throws -> FileStamp {
        var info = stat()
        guard lstat(url.path,&info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw DatabaseError(message:"The source is no longer a regular file.") }
        return FileStamp(
            size: Int64(info.st_size),
            modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9),
            changed: Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9),
            isDataless: (info.st_flags & Self.datalessFlag) != 0
        )
    }
}

enum IndexingReadError: LocalizedError, Sendable {
    case cloudEvicted
    case exceedsSizeLimit(String)

    var errorDescription: String? {
        switch self {
        case .cloudEvicted:
            return LocalFiles.cloudEvictedDetail
        case .exceedsSizeLimit(let detail):
            return detail
        }
    }
}

struct FolderIdentity: Sendable {
    var identity: String
    var kind: SourceKind
    static func read(_ url: URL) throws -> FolderIdentity {
        let values = try url.resourceValues(forKeys:[.isDirectoryKey,.volumeUUIDStringKey,.volumeIsLocalKey,.volumeIsInternalKey,.volumeURLKey])
        guard values.isDirectory == true else { throw DatabaseError(message:"Choose an available folder or mounted share.") }
        var info = statfs()
        guard statfs(url.path,&info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        let from = withUnsafePointer(to:&info.f_mntfromname) { $0.withMemoryRebound(to:CChar.self,capacity:1024) { String(cString:$0) } }
        let mount = withUnsafePointer(to:&info.f_mntonname) { $0.withMemoryRebound(to:CChar.self,capacity:1024) { String(cString:$0) } }
        let type = withUnsafePointer(to:&info.f_fstypename) { $0.withMemoryRebound(to:CChar.self,capacity:16) { String(cString:$0) } }
        let network = values.volumeIsLocal == false || ["smbfs","nfs","afpfs","webdav"].contains(type)
        let kind: SourceKind = network ? .network : (values.volumeIsInternal == false ? .external : .local)
        let relative = url.path.hasPrefix(mount) ? String(url.path.dropFirst(mount.count)) : url.path
        let volume = network ? from : (values.volumeUUIDString ?? from)
        return FolderIdentity(identity:"\(type)|\(volume)|\(relative)",kind:kind)
    }
}

struct DirectoryEntry: Sendable {
    var url: URL
    var isDirectory: Bool
    var isRegular: Bool
    var isSymlink: Bool
    var stamp: FileStamp?
}

enum IndexedFilePayload: Sendable {
    case inMemory(Data)
    case streamed
}

struct ReadForIndexingResult: Sendable {
    var payload: IndexedFilePayload
    var hash: String
    var stamp: FileStamp
}

/// Precompiled exclusion matcher for fast O(1) directory and filename pruning during Phase 1 walks.
public struct ExclusionMatcher: Sendable {
    let exactNames: Set<String>
    let globNames: [String]
    let directoryOnlyGlobNames: [String]
    let pathPatterns: [String]
    let pathSequences: [[String]]

    public init(patterns: [String]) {
        var exact = Set<String>()
        var globs: [String] = []
        var dirOnlyGlobs: [String] = []
        var paths: [String] = []
        var sequences: [[String]] = []
        for raw in patterns {
            let trimmedWhitespace = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let isDirectoryOnly = trimmedWhitespace.hasSuffix("/")
            let pattern = trimmedWhitespace.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !pattern.isEmpty else { continue }
            if pattern.contains("/") {
                if pattern.contains("*") || pattern.contains("?") || pattern.contains("[") {
                    paths.append(pattern)
                } else {
                    sequences.append(pattern.split(separator: "/").map { $0.lowercased() })
                }
            } else if pattern.contains("*") || pattern.contains("?") || pattern.contains("[") {
                if isDirectoryOnly {
                    dirOnlyGlobs.append(pattern)
                } else {
                    globs.append(pattern)
                }
            } else {
                exact.insert(pattern)
            }
        }
        self.exactNames = exact
        self.globNames = globs
        self.directoryOnlyGlobNames = dirOnlyGlobs
        self.pathPatterns = paths
        self.pathSequences = sequences
    }

    var isEmpty: Bool {
        exactNames.isEmpty && globNames.isEmpty && directoryOnlyGlobNames.isEmpty && pathPatterns.isEmpty && pathSequences.isEmpty
    }

    private static func looksLikeDirectoryName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty || ext.allSatisfy(\.isNumber)
    }

    func matchesSingleName(_ name: String, isKnownDirectory: Bool = false) -> Bool {
        if exactNames.contains(name) { return true }
        for glob in globNames where fnmatch(glob, name, FNM_CASEFOLD) == 0 { return true }
        if !directoryOnlyGlobNames.isEmpty && (isKnownDirectory || Self.looksLikeDirectoryName(name)) {
            for glob in directoryOnlyGlobNames where fnmatch(glob, name, FNM_CASEFOLD) == 0 { return true }
        }
        return false
    }

    private func matchesPathSequence(_ relative: String, suffixOnly: Bool) -> Bool {
        guard !pathSequences.isEmpty, relative.contains("/") else { return false }
        let trimmed = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let lowerComponents = trimmed.split(separator: "/").map { $0.lowercased() }
        for sequence in pathSequences where lowerComponents.count >= sequence.count {
            if suffixOnly {
                let offset = lowerComponents.count - sequence.count
                var matched = true
                for index in 0..<sequence.count where lowerComponents[offset + index] != sequence[index] {
                    matched = false
                    break
                }
                if matched { return true }
            } else {
                let lastStart = lowerComponents.count - sequence.count
                for start in 0...lastStart {
                    var matched = true
                    for index in 0..<sequence.count where lowerComponents[start + index] != sequence[index] {
                        matched = false
                        break
                    }
                    if matched { return true }
                }
            }
        }
        return false
    }

    public func matchesRelativePath(_ relative: String) -> Bool {
        guard !relative.isEmpty else { return false }
        if IgnoreRules.shouldIgnore(relativePath: relative) { return true }
        guard !isEmpty else { return false }
        if matchesPathSequence(relative, suffixOnly: false) { return true }
        for pattern in pathPatterns {
            if relative == pattern || relative.hasPrefix(pattern + "/") || fnmatch(pattern, relative, 0) == 0 { return true }
        }
        guard !exactNames.isEmpty || !globNames.isEmpty || !directoryOnlyGlobNames.isEmpty else { return false }
        let components = relative.split(separator: "/")
        for (index, component) in components.enumerated() {
            let name = String(component)
            let isNonLeafDirectory = index < components.count - 1
            if matchesSingleName(name, isKnownDirectory: isNonLeafDirectory) { return true }
        }
        return false
    }

    /// Fast check for a child whose parent `relativePrefix` was already verified not to be excluded.
    func matchesChild(name: String, relativePath: String) -> Bool {
        if IgnoreRules.shouldIgnoreFile(name: name) { return true }
        if matchesSingleName(name) { return true }
        if matchesPathSequence(relativePath, suffixOnly: true) { return true }
        for pattern in pathPatterns {
            if relativePath == pattern || relativePath.hasPrefix(pattern + "/") || fnmatch(pattern, relativePath, 0) == 0 { return true }
        }
        return false
    }
}

enum LocalFiles {
    static let maximumFileBytes: Int64 = 64 * 1024 * 1024
    static let inlineMemoryLimit: Int64 = 8 * 1024 * 1024
    static let cloudEvictedDetail = "Stored in iCloud and not downloaded locally. Filename and metadata remain searchable."

    static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_flags & FileStamp.datalessFlag) != 0
    }

    static func isCoveredByPrefixes(_ relative: String, prefixes: [String]) -> Bool {
        guard !prefixes.isEmpty, !relative.isEmpty else { return false }
        for prefix in prefixes {
            if relative == prefix || relative.hasPrefix(prefix + "/") { return true }
        }
        return false
    }
    static func networkRemounts(identity: String) -> [URL] {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts,MNT_NOWAIT)
        guard count > 0, let mounts else { return [] }
        defer { free(mounts) }
        var results: [URL] = []
        for index in 0..<Int(count) {
            var info = mounts[index]
            let from = withUnsafePointer(to:&info.f_mntfromname) { $0.withMemoryRebound(to:CChar.self,capacity:1024) { String(cString:$0) } }
            let type = withUnsafePointer(to:&info.f_fstypename) { $0.withMemoryRebound(to:CChar.self,capacity:16) { String(cString:$0) } }
            let prefix = type+"|"+from+"|"
            guard identity.hasPrefix(prefix) else { continue }
            let mount = withUnsafePointer(to:&info.f_mntonname) { $0.withMemoryRebound(to:CChar.self,capacity:1024) { String(cString:$0) } }
            let relative = String(identity.dropFirst(prefix.count)).trimmingCharacters(in:CharacterSet(charactersIn:"/"))
            results.append(URL(fileURLWithPath:mount,isDirectory:true).appendingPathComponent(relative,isDirectory:true))
        }
        return results
    }
    static func deviceID(of url: URL) -> dev_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_dev
    }

    static func list(_ directory: URL, excluding matcher: ExclusionMatcher? = nil, relativePrefix: String = "") throws -> [DirectoryEntry] {
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else { throw DatabaseError(message:"A folder was redirected through a symbolic link. It was not scanned.") }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        return try buildDirectoryEntries(urls, keys: keys, excluding: matcher, relativePrefix: relativePrefix)
    }

    static func listRespectingNoIndex(
        _ directory: URL,
        root: URL,
        excluding matcher: ExclusionMatcher,
        relativePrefix: String,
        noIndexCache: NoIndexDirectoryCache? = nil,
        rootDeviceID: dev_t? = nil,
        deviceIDProvider: @Sendable (URL) -> dev_t? = LocalFiles.deviceID,
        coveredPrefixes: [String] = []
    ) throws -> [DirectoryEntry]? {
        if IgnoreRules.isSkippedSystemPath(relativePrefix)
            || IgnoreRules.isSkippedSystemPath(directory.path)
            || IgnoreRules.isSkippedBundlePath(relativePrefix)
            || Self.isCoveredByPrefixes(relativePrefix, prefixes: coveredPrefixes)
            || (!relativePrefix.isEmpty && matcher.matchesRelativePath(relativePrefix)) {
            return nil
        }
        if let rootDeviceID, !relativePrefix.isEmpty,
           let directoryDeviceID = deviceIDProvider(directory),
           directoryDeviceID != rootDeviceID {
            return nil
        }
        if IgnoreRules.hasDirectorySkipAncestor(relativePath: relativePrefix, root: root, cache: noIndexCache) { return nil }
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else { throw DatabaseError(message:"A folder was redirected through a symbolic link. It was not scanned.") }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let hasMarker = IgnoreRules.containsDirectorySkipMarker(entryNames: urls.map { $0.lastPathComponent })
        noIndexCache?.record(relativePath: relativePrefix, hasMarker: hasMarker)
        if hasMarker { return nil }
        return try buildDirectoryEntries(
            urls,
            keys: keys,
            excluding: matcher,
            relativePrefix: relativePrefix,
            rootDeviceID: rootDeviceID,
            deviceIDProvider: deviceIDProvider,
            coveredPrefixes: coveredPrefixes
        )
    }

    private static func buildDirectoryEntries(
        _ urls: [URL],
        keys: Set<URLResourceKey>,
        excluding matcher: ExclusionMatcher?,
        relativePrefix: String,
        rootDeviceID: dev_t? = nil,
        deviceIDProvider: @Sendable (URL) -> dev_t? = LocalFiles.deviceID,
        coveredPrefixes: [String] = []
    ) throws -> [DirectoryEntry] {
        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            if IgnoreRules.skippedSystemDirectoryNames.contains(name) { continue }
            let relative = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            if Self.isCoveredByPrefixes(relative, prefixes: coveredPrefixes) { continue }
            if let matcher {
                if matcher.matchesChild(name: name, relativePath: relative) { continue }
            } else if IgnoreRules.shouldIgnoreFile(name: name) {
                continue
            }
            let values = try url.resourceValues(forKeys: keys)
            let isDirectory = values.isDirectory == true
            let isRegular = values.isRegularFile == true
            let isSymlink = values.isSymbolicLink == true
            if isDirectory && !isSymlink, let rootDeviceID,
               let childDeviceID = deviceIDProvider(url),
               childDeviceID != rootDeviceID {
                continue
            }
            let stamp: FileStamp?
            if isRegular && !isSymlink,
               let size = values.fileSize,
               let modified = values.contentModificationDate,
               let changed = values.attributeModificationDate {
                stamp = FileStamp(size: Int64(size), modified: modified, changed: changed)
            } else {
                stamp = nil
            }
            entries.append(DirectoryEntry(url: url, isDirectory: isDirectory, isRegular: isRegular, isSymlink: isSymlink, stamp: stamp))
        }
        return entries
    }

    static func excluded(_ relative: String, patterns: [String]) -> Bool {
        ExclusionMatcher(patterns: patterns).matchesRelativePath(relative)
    }

    static func permissionError(_ error: Error) -> Bool {
        let value = error as NSError
        if value.domain == NSPOSIXErrorDomain { return value.code == Int(EACCES) || value.code == Int(EPERM) }
        if value.domain == NSCocoaErrorDomain { return [NSFileReadNoPermissionError,NSFileWriteNoPermissionError].contains(value.code) }
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error { return permissionError(underlying) }
        return false
    }

    static func isNotFoundError(_ error: Error) -> Bool {
        let value = error as NSError
        if value.domain == NSPOSIXErrorDomain { return value.code == Int(ENOENT) }
        if value.domain == NSCocoaErrorDomain { return [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(value.code) }
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error { return isNotFoundError(underlying) }
        return false
    }

    /// Reads and hashes files <= 8 MiB entirely in memory without touching /tmp.
    /// Larger files (up to 64 MiB for containers) are stream-hashed first so cache hits never touch /tmp.
    static func readForIndexing(_ url: URL, root: URL) throws -> ReadForIndexingResult {
        try readForIndexing(url, root: root, isDataless: nil, afterReadHook: nil)
    }

    static func readForIndexing(
        _ url: URL,
        root: URL,
        isDataless: (@Sendable (URL) -> Bool)?,
        afterReadHook: (@Sendable (URL) -> Void)?
    ) throws -> ReadForIndexingResult {
        guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else { throw POSIXError(.EACCES) }
        let before = try FileStamp.read(url)
        if before.isDataless || (isDataless?(url) ?? false) {
            throw IndexingReadError.cloudEvicted
        }
        let ext = url.pathExtension.lowercased()
        let limit = DocumentExtractor.maximumBytes(forExtension: ext)
        guard before.size <= limit else {
            throw IndexingReadError.exceedsSizeLimit(DocumentExtractor.sizeLimitDetail(forExtension: ext))
        }
        let reader = try openWithinRoot(url, root: root)
        defer { try? reader.close() }
        var hash = SHA256()
        var count: Int64 = 0
        let keepInMemory = before.size <= inlineMemoryLimit
        var buffer = Data()
        if keepInMemory && before.size > 0 {
            buffer.reserveCapacity(Int(before.size))
        }
        while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            count += Int64(data.count)
            guard count <= limit else {
                throw IndexingReadError.exceedsSizeLimit(DocumentExtractor.sizeLimitDetail(forExtension: ext))
            }
            hash.update(data: data)
            if keepInMemory && count <= inlineMemoryLimit {
                buffer.append(data)
            } else if !buffer.isEmpty {
                buffer.removeAll(keepingCapacity: false)
            }
        }
        afterReadHook?(url)
        let after = try FileStamp.read(url)
        guard before.matchesContent(after), count == before.size else {
            throw DatabaseError(message: "File changed while it was being read. It will be retried.")
        }
        let digest = hash.finalize().map { String(format:"%02x",$0) }.joined()
        let payload: IndexedFilePayload = (keepInMemory && count <= inlineMemoryLimit) ? .inMemory(buffer) : .streamed
        return ReadForIndexingResult(payload: payload, hash: digest, stamp: after)
    }

    /// Snapshot only selected, bounded files (> 8 MiB cache misses). Hash and extractor observe the same bytes.
    static func snapshot(
        _ url: URL,
        root: URL,
        isDataless: (@Sendable (URL) -> Bool)? = nil
    ) throws -> (url: URL, hash: String, stamp: FileStamp) {
        guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else { throw POSIXError(.EACCES) }
        let before = try FileStamp.read(url)
        if before.isDataless || (isDataless?(url) ?? false) {
            throw IndexingReadError.cloudEvicted
        }
        let ext = url.pathExtension.lowercased()
        let limit = DocumentExtractor.maximumBytes(forExtension: ext)
        guard before.size <= limit else {
            throw IndexingReadError.exceedsSizeLimit(DocumentExtractor.sizeLimitDetail(forExtension: ext))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FindAnything-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let snapshot = folder.appendingPathComponent(url.lastPathComponent)
        FileManager.default.createFile(atPath:snapshot.path,contents:nil,attributes:[.posixPermissions:0o600])
        do {
            let reader = try openWithinRoot(url,root:root)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo:snapshot)
            defer { try? writer.close() }
            var hash = SHA256()
            var count: Int64 = 0
            while let data = try reader.read(upToCount:1024*1024), !data.isEmpty {
                try Task.checkCancellation()
                count += Int64(data.count)
                guard count <= limit else {
                    throw IndexingReadError.exceedsSizeLimit(DocumentExtractor.sizeLimitDetail(forExtension: ext))
                }
                hash.update(data:data)
                try writer.write(contentsOf:data)
            }
            let after = try FileStamp.read(url)
            guard before.matchesContent(after), count == before.size else {
                throw DatabaseError(message: "File changed while it was being read. It will be retried.")
            }
            return (snapshot,hash.finalize().map { String(format:"%02x",$0) }.joined(),after)
        } catch {
            try? FileManager.default.removeItem(at:folder)
            throw error
        }
    }

    /// Traverse via directory descriptors so a replaced child symlink cannot escape the selected root.
    private static func openWithinRoot(_ url: URL, root: URL) throws -> FileHandle {
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath == "/" ? "/":rootPath+"/"
        guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw POSIXError(.EACCES) }
        let components = String(url.standardizedFileURL.path.dropFirst(prefix.count)).split(separator:"/").map(String.init)
        guard !components.isEmpty, !components.contains("..") else { throw POSIXError(.EACCES) }
        var directoryFD = open(root.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        defer { close(directoryFD) }
        for component in components.dropLast() {
            let next = openat(directoryFD,component,O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            close(directoryFD); directoryFD = next
        }
        let descriptor = openat(directoryFD,components.last!,O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        var info = stat()
        guard fstat(descriptor,&info) == 0, info.st_mode & S_IFMT == S_IFREG else { close(descriptor); throw POSIXError(.EACCES) }
        return FileHandle(fileDescriptor:descriptor,closeOnDealloc:true)
    }
}
