import CryptoKit
import Foundation

public enum ChunkConstants {
    /// Safe upload limit for standard Telegram accounts (~1.9 GiB).
    public static let standardMaxChunkBytes: Int64 = 1_900_000_000
    /// Safe upload limit for Telegram Premium accounts (~3.9 GiB).
    public static let premiumMaxChunkBytes: Int64 = 3_900_000_000
    /// Fixed streaming I/O buffer size (4 MiB) to keep RAM usage strictly bounded.
    public static let ioBufferSize: Int = 4 * 1024 * 1024

    public static func maxChunkSize(isPremium: Bool, customLimitGB: Double? = nil) -> Int64 {
        let cap = isPremium ? premiumMaxChunkBytes : standardMaxChunkBytes
        if let customLimitGB, customLimitGB.isFinite, customLimitGB > 0.05 {
            let clampedGB = min(customLimitGB, Double(cap) / 1_000_000_000.0)
            let customBytes = Int64(clampedGB * 1_000_000_000)
            return min(max(1, customBytes), cap)
        }
        return cap
    }
}

public struct ChunkPlanItem: Sendable, Equatable {
    public let partIndex: Int
    public let plainOffset: UInt64
    public let plainSize: Int64
}

public struct PreparedChunk: Sendable {
    public let partIndex: Int
    public let chunkID: String
    public let tempFileURL: URL
    public let uploadFileName: String
    public let plainSize: Int64
    public let storedSize: Int64
    public let sha256: String
}

public enum StreamChunkerError: Error, LocalizedError, Sendable {
    case unreadableSource(URL)
    case checksumMismatch(expected: String, actual: String)
    case missingChunk(Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableSource(let u): return L10n.tr("error.chunker.unreadableSource", u.lastPathComponent)
        case .checksumMismatch(let e, let a): return L10n.tr("error.chunker.checksumMismatch", String(e.prefix(8)), String(a.prefix(8)))
        case .missingChunk(let idx): return L10n.tr("error.chunker.missingChunk", Int64(idx))
        }
    }
}

public enum StreamChunker {
    public static func planChunks(totalSize: Int64, maxChunkSize: Int64) -> [ChunkPlanItem] {
        let effectiveMax = max(1, maxChunkSize)
        let safeTotal = max(0, totalSize)
        if safeTotal == 0 {
            return [ChunkPlanItem(partIndex: 0, plainOffset: 0, plainSize: 0)]
        }
        var items: [ChunkPlanItem] = []
        var offset: Int64 = 0
        var index = 0
        while offset < safeTotal {
            let len = min(effectiveMax, safeTotal - offset)
            items.append(ChunkPlanItem(partIndex: index, plainOffset: UInt64(offset), plainSize: len))
            offset += len
            index += 1
        }
        return items
    }

    /// Computes file SHA-256 streaming with constant 4 MiB RAM.
    public static func computeSHA256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: ChunkConstants.ioBufferSize), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().hexString
    }

    /// Prepares one chunk file in `tempDirectory` (plain or E2EE-encrypted), using bounded memory.
    public static func prepareChunk(
        sourceURL: URL,
        fileID: String,
        plan: ChunkPlanItem,
        tempDirectory: URL,
        masterKey: SymmetricKey?,
        fileSalt: Data?
    ) throws -> PreparedChunk {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let privateAttrs: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        let chunkID = UUID().uuidString
        let ext = masterKey != nil ? "flde" : "dat"
        let uploadName = "FOLDED-v2-\(SafePathValidator.safeIdentifierComponent(String(fileID.prefix(8))))-\(chunkID.prefix(8))-p\(plan.partIndex).\(ext)"
        let outURL = tempDirectory.appendingPathComponent(uploadName)

        if let masterKey, let fileSalt {
            let result = try CryptoEngine.encryptChunkSlice(
                inputURL: sourceURL,
                plainOffset: plan.plainOffset,
                plainLength: UInt64(plan.plainSize),
                outputURL: outURL,
                masterKey: masterKey,
                fileSalt: fileSalt,
                partIndex: UInt32(plan.partIndex)
            )
            try? FileManager.default.setAttributes(privateAttrs, ofItemAtPath: outURL.path)
            return PreparedChunk(
                partIndex: plan.partIndex,
                chunkID: chunkID,
                tempFileURL: outURL,
                uploadFileName: uploadName,
                plainSize: plan.plainSize,
                storedSize: result.storedSize,
                sha256: result.encryptedSHA256
            )
        } else {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            try reader.seek(toOffset: plan.plainOffset)

            FileManager.default.createFile(atPath: outURL.path, contents: nil, attributes: privateAttrs)
            let writer = try FileHandle(forWritingTo: outURL)
            defer { try? writer.close() }

            var hasher = SHA256()
            var remaining = plan.plainSize
            var written: Int64 = 0

            while remaining > 0 {
                let toRead = Int(min(Int64(ChunkConstants.ioBufferSize), remaining))
                guard let data = try reader.read(upToCount: toRead), !data.isEmpty else { break }
                hasher.update(data: data)
                try writer.write(contentsOf: data)
                remaining -= Int64(data.count)
                written += Int64(data.count)
            }

            return PreparedChunk(
                partIndex: plan.partIndex,
                chunkID: chunkID,
                tempFileURL: outURL,
                uploadFileName: uploadName,
                plainSize: plan.plainSize,
                storedSize: written,
                sha256: hasher.finalize().hexString
            )
        }
    }

    /// Reassembles ordered chunk files into `destinationURL` (decrypting on-the-fly if `isEncrypted == true`).
    /// Supports dual-key ring fallback (`fallbackKeys`) so files remain 100% readable during and after key rotation.
    public static func reassemble(
        chunkFiles: [(partIndex: Int, url: URL)],
        destinationURL: URL,
        isEncrypted: Bool,
        masterKey: SymmetricKey?,
        fallbackKeys: [SymmetricKey] = [],
        expectedPlainSHA256: String? = nil
    ) throws {
        let sorted = chunkFiles.sorted { $0.partIndex < $1.partIndex }
        for (idx, item) in sorted.enumerated() where item.partIndex != idx {
            throw StreamChunkerError.missingChunk(idx)
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)

        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }

        for item in sorted {
            try appendChunk(
                chunkURL: item.url,
                into: writer,
                isEncrypted: isEncrypted,
                masterKey: masterKey,
                fallbackKeys: fallbackKeys
            )
        }

        try writer.synchronize()

        if let expectedPlainSHA256, !expectedPlainSHA256.isEmpty {
            let actual = try computeSHA256(of: destinationURL)
            if actual.lowercased() != expectedPlainSHA256.lowercased() {
                throw StreamChunkerError.checksumMismatch(expected: expectedPlainSHA256, actual: actual)
            }
        }
    }

    /// Appends a single ordered chunk into an already-open destination `FileHandle` (decrypting on-the-fly if needed).
    /// Tries `masterKey` first, then each key in `fallbackKeys` (rolling back `writer` offset on auth failure)
    /// so files encrypted under a previous or staged rotation key open seamlessly.
    public static func appendChunk(
        chunkURL: URL,
        into writer: FileHandle,
        isEncrypted: Bool,
        masterKey: SymmetricKey?,
        fallbackKeys: [SymmetricKey] = []
    ) throws {
        if isEncrypted {
            var candidates: [SymmetricKey] = []
            if let masterKey { candidates.append(masterKey) }
            candidates.append(contentsOf: fallbackKeys)
            guard !candidates.isEmpty else {
                throw CryptoEngineError.authenticationFailed
            }

            let startOffset = try writer.offset()
            var lastError: Error = CryptoEngineError.authenticationFailed
            for key in candidates {
                do {
                    try writer.truncate(atOffset: startOffset)
                    try writer.seek(toOffset: startOffset)
                    _ = try CryptoEngine.decryptChunkFile(
                        encryptedURL: chunkURL,
                        into: writer,
                        masterKey: key
                    )
                    return
                } catch CryptoEngineError.authenticationFailed {
                    lastError = CryptoEngineError.authenticationFailed
                    continue
                }
            }
            try? writer.truncate(atOffset: startOffset)
            throw lastError
        } else {
            let reader = try FileHandle(forReadingFrom: chunkURL)
            defer { try? reader.close() }
            while let data = try reader.read(upToCount: ChunkConstants.ioBufferSize), !data.isEmpty {
                try writer.write(contentsOf: data)
            }
        }
    }
}

/// Pure disk-space budget calculator & preflight guard for large multi-gigabyte downloads.
public enum DiskSpaceGuard {
    /// Reserve at least 256 MiB free so macOS never hits 0 bytes free during transfers.
    public static let safetyHeadroomBytes: Int64 = 256 * 1024 * 1024

    /// Returns available disk capacity (in bytes) on the volume containing `url`.
    public static func availableBytes(at url: URL) -> Int64? {
        let probe = existingAncestor(of: url)
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let regular = values?.volumeAvailableCapacity {
            return Int64(regular)
        }
        return nil
    }

    /// Computes peak required free bytes for downloading & reassembling a file:
    /// - Sequential streaming (`sequentialStreaming == true`): final file + 1 largest chunk + safety headroom (~12 GB for a 10 GB file).
    /// - Parallel download (`sequentialStreaming == false`): final file + all chunks simultaneously + safety headroom (~20 GB for a 10 GB file).
    public static func requiredDownloadBytes(
        fileSize: Int64,
        chunkStoredSizes: [Int64],
        sequentialStreaming: Bool,
        headroomBytes: Int64 = safetyHeadroomBytes
    ) -> Int64 {
        let safeFile = max(0, fileSize)
        let safeHeadroom = max(0, headroomBytes)
        if chunkStoredSizes.isEmpty {
            return safeFile + safeHeadroom
        }
        if sequentialStreaming {
            let largestChunk = chunkStoredSizes.max() ?? 0
            return safeFile + max(0, largestChunk) + safeHeadroom
        }
        let allChunks = chunkStoredSizes.reduce(Int64(0)) { $0 + max(0, $1) }
        return safeFile + allChunks + safeHeadroom
    }

    /// Exact AES-256-GCM block overhead for one encrypted chunk (64-byte FLDE header + 16-byte tag per 1 MiB block).
    public static func encryptedChunkOverheadBytes(plainChunkSize: Int64) -> Int64 {
        let safePlain = max(0, plainChunkSize)
        let blockSize = Int64(EncryptedChunkHeader.defaultBlockSize)
        let blocks = safePlain == 0 ? Int64(0) : ((safePlain + blockSize - 1) / blockSize)
        return Int64(EncryptedChunkHeader.headerSize) + blocks * Int64(EncryptedChunkHeader.gcmTagSize)
    }

    /// Computes TRUE peak temporary SSD bytes required to transform a single file during maintenance
    /// (covering BOTH download staging AND upload re-chunking/encryption, e.g. 500 MB -> 3.9 GB upward re-chunking!):
    /// `fileSize + max(largestOldChunk, min(fileSize, targetChunkSize) + e2eeOverhead) + headroomBytes`.
    public static func requiredMaintenancePeakBytes(
        fileSize: Int64,
        oldChunkStoredSizes: [Int64],
        targetChunkSize: Int64,
        willEncrypt: Bool,
        headroomBytes: Int64 = safetyHeadroomBytes
    ) -> Int64 {
        let safeFile = max(0, fileSize)
        let safeTarget = max(1, targetChunkSize)
        let safeHeadroom = max(0, headroomBytes)

        let maxOldChunk = oldChunkStoredSizes.map { max(0, $0) }.max() ?? 0
        let rawNewChunk = min(safeFile, safeTarget)
        let newChunkOverhead = willEncrypt ? encryptedChunkOverheadBytes(plainChunkSize: rawNewChunk) : 0
        let maxNewChunk = rawNewChunk + newChunkOverhead

        return safeFile + max(maxOldChunk, maxNewChunk) + safeHeadroom
    }

    /// Computes the maximum peak temporary SSD requirement across a batch of maintenance files.
    /// Since maintenance processes strictly one file at a time and deletes temp files immediately,
    /// peak SSD space is governed solely by the single largest file in the selection.
    public static func maxMaintenanceBatchPeakBytes(
        files: [FileRecord],
        targetChunkSize: Int64,
        willEncrypt: Bool,
        headroomBytes: Int64 = safetyHeadroomBytes
    ) -> Int64 {
        var peak: Int64 = 0
        for file in files {
            // Estimate existing largest chunk conservatively as min(file.size, max(file.chunkSize, 1))
            let estOldChunk = min(max(0, file.size), max(1, file.chunkSize))
            let oldStored = file.isEncrypted
                ? estOldChunk + encryptedChunkOverheadBytes(plainChunkSize: estOldChunk)
                : estOldChunk
            let needed = requiredMaintenancePeakBytes(
                fileSize: file.size,
                oldChunkStoredSizes: [oldStored],
                targetChunkSize: targetChunkSize,
                willEncrypt: willEncrypt,
                headroomBytes: headroomBytes
            )
            if needed > peak {
                peak = needed
            }
        }
        return peak
    }

    /// Decides whether a download should use sequential chunk-by-chunk streaming (deleting each chunk right after appending)
    /// instead of downloading all chunks in parallel.
    public static func shouldStreamSequentially(
        fileSize: Int64,
        chunkStoredSizes: [Int64],
        cacheLimitBytes: Int64,
        availableDiskBytes: Int64?
    ) -> Bool {
        guard chunkStoredSizes.count > 1 else { return false }
        // Always stream sequentially if the file exceeds the user's cache limit (e.g. 10 GB file with 2 GB cache)
        if fileSize > cacheLimitBytes {
            return true
        }
        // Also switch to low-space sequential streaming if free disk space can't comfortably hold parallel chunks
        if let avail = availableDiskBytes {
            let parallelNeed = requiredDownloadBytes(
                fileSize: fileSize,
                chunkStoredSizes: chunkStoredSizes,
                sequentialStreaming: false
            )
            if avail < parallelNeed {
                return true
            }
        }
        return false
    }

    private static func existingAncestor(of url: URL) -> URL {
        var cur = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: cur.path) {
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        return cur
    }
}

