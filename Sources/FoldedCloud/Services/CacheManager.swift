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
        try evictIfNeeded()
    }

    public func removeCachedFile(fileID: String) {
        if let entry = try? database.fetchCacheEntry(fileID: fileID) {
            try? FileManager.default.removeItem(atPath: entry.pathOnDisk)
        }
        try? database.removeCacheEntry(fileID: fileID)
    }

    @discardableResult
    public func evictIfNeeded() throws -> Int64 {
        let entries = try database.listCacheEntriesLRU()
        var total = entries.reduce(Int64(0)) { $0 + $1.sizeBytes }
        var freed: Int64 = 0

        for entry in entries where total > maxCacheBytes {
            try? FileManager.default.removeItem(atPath: entry.pathOnDisk)
            try? database.removeCacheEntry(fileID: entry.fileID)
            total -= entry.sizeBytes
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
}

