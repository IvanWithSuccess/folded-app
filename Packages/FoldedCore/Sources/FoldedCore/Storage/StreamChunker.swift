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
    public static func reassemble(
        chunkFiles: [(partIndex: Int, url: URL)],
        destinationURL: URL,
        isEncrypted: Bool,
        masterKey: SymmetricKey?,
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
            if isEncrypted {
                guard let masterKey else {
                    throw CryptoEngineError.authenticationFailed
                }
                _ = try CryptoEngine.decryptChunkFile(
                    encryptedURL: item.url,
                    into: writer,
                    masterKey: masterKey
                )
            } else {
                let reader = try FileHandle(forReadingFrom: item.url)
                defer { try? reader.close() }
                while let data = try reader.read(upToCount: ChunkConstants.ioBufferSize), !data.isEmpty {
                    try writer.write(contentsOf: data)
                }
            }
        }

        try writer.synchronize()

        if let expectedPlainSHA256, !expectedPlainSHA256.isEmpty {
            let actual = try computeSHA256(of: destinationURL)
            if actual.lowercased() != expectedPlainSHA256.lowercased() {
                throw StreamChunkerError.checksumMismatch(expected: expectedPlainSHA256, actual: actual)
            }
        }
    }
}

