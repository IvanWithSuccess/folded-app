import FoldedCore
import Foundation

public actor CacheManager {
    private let database: DatabaseManager
    private let paths: AppPaths
    private var maxCacheBytes: Int64

    public init(database: DatabaseManager, paths: AppPaths, maxCacheBytes: Int64 = 10 * 1024 * 1024 * 1024) {
        self.database = database
        self.paths = paths
        self.maxCacheBytes = maxCacheBytes
    }

    public func updateMaxCacheBytes(_ bytes: Int64) {
        self.maxCacheBytes = max(256 * 1024 * 1024, bytes)
    }

    public func currentMaxCacheBytes() -> Int64 {
        maxCacheBytes
    }

    public func canFitInCache(fileSize: Int64) -> Bool {
        fileSize > 0 && fileSize <= maxCacheBytes
    }

    public func cachedFileURL(for fileID: String) -> URL? {
        guard let entry = try? database.fetchCacheEntry(fileID: fileID) else { return nil }
        let url = URL(fileURLWithPath: entry.pathOnDisk)
        guard FileManager.default.fileExists(atPath: url.path) else {
            try? database.removeCacheEntry(fileID: fileID)
            return nil
        }
        try? database.touchCacheEntry(fileID: fileID)
        return url
    }

    public func cacheDestinationURL(for file: FileRecord) -> URL {
        let safeID = SafePathValidator.safeIdentifierComponent(file.id)
        let rawExt = (file.name as NSString).pathExtension
        let safeExt = SafePathValidator.sanitizeFileName(rawExt, fallback: "")
        let safeName = (safeExt.isEmpty || safeExt.count > 16) ? safeID : "\(safeID).\(safeExt)"
        return paths.cacheDirectory.appendingPathComponent(safeName, isDirectory: false)
    }

    public func thumbnailURL(for fileID: String) -> URL {
        let safeID = SafePathValidator.safeIdentifierComponent(fileID)
        return paths.thumbnailsDirectory.appendingPathComponent("\(safeID).jpg", isDirectory: false)
    }

    public func registerCachedFile(fileID: String, at url: URL) throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let entry = FileCacheRecord(fileID: fileID, pathOnDisk: url.path, sizeBytes: size)
        try database.upsertCacheEntry(entry)
        try evictIfNeeded(protectingFileID: fileID)
    }

    public func removeCachedFile(fileID: String) {
        if let entry = try? database.fetchCacheEntry(fileID: fileID) {
            try? FileManager.default.removeItem(atPath: entry.pathOnDisk)
        }
        try? database.removeCacheEntry(fileID: fileID)
    }

    /// Evicts oldest LRU cache entries until total cache usage is `<= maxCacheBytes`,
    /// never deleting `protectingFileID` (prevents self-eviction right after assembling a file!).
    @discardableResult
    public func evictIfNeeded(protectingFileID: String? = nil) throws -> Int64 {
        let entries = try database.listCacheEntriesLRU()
        var total = entries.reduce(Int64(0)) { $0 + $1.sizeBytes }
        var freed: Int64 = 0

        for entry in entries where total > maxCacheBytes {
            if entry.fileID == protectingFileID { continue }
            try? FileManager.default.removeItem(atPath: entry.pathOnDisk)
            try? database.removeCacheEntry(fileID: entry.fileID)
            total -= entry.sizeBytes
            freed += entry.sizeBytes
        }
        return freed
    }

    /// Proactively frees at least `bytesNeeded` from Folded Cloud's local LRU cache (for low-disk downloads).
    @discardableResult
    public func evictAtLeast(bytesNeeded: Int64) throws -> Int64 {
        guard bytesNeeded > 0 else { return 0 }
        let entries = try database.listCacheEntriesLRU()
        var freed: Int64 = 0
        for entry in entries where freed < bytesNeeded {
            try? FileManager.default.removeItem(atPath: entry.pathOnDisk)
            try? database.removeCacheEntry(fileID: entry.fileID)
            freed += entry.sizeBytes
        }
        return freed
    }

    public func clearAllCache() throws {
        let entries = try database.listCacheEntriesLRU()
        for entry in entries {
            try? FileManager.default.removeItem(atPath: entry.pathOnDisk)
            try? database.removeCacheEntry(fileID: entry.fileID)
        }
        // Clean stray files in cache & tmp directories
        let fm = FileManager.default
        for dir in [paths.cacheDirectory, paths.tempDirectory] {
            if let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in children {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    /// Sweeps stale `fp-*`, `upload-*`, `modify-*`, `stream-*`, and chunk temporary files in `tmp/`
    /// older than `olderThanSeconds` (default 1 hour) so Finder previews/streams never leak gigabytes of SSD space,
    /// while leaving active in-flight transfer files completely untouched.
    @discardableResult
    public func cleanupStaleTempFiles(olderThanSeconds: TimeInterval = 3600) -> Int {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-max(60, olderThanSeconds))
        guard let children = try? fm.contentsOfDirectory(
            at: paths.tempDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var removedCount = 0
        for item in children {
            let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let lastTouched = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
            if lastTouched < cutoff {
                if (try? fm.removeItem(at: item)) != nil {
                    removedCount += 1
                }
            }
        }
        return removedCount
    }
}

