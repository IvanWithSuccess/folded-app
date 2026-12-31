import Foundation

// MARK: - Maintenance Operations & Persistent Checkpoint Models

public enum MaintenanceDiskError: Error, LocalizedError, Sendable, Equatable {
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64, fileName: String)

    public var errorDescription: String? {
        switch self {
        case .insufficientDiskSpace(let req, let avail, _):
            let needStr = ByteCountFormatter.string(fromByteCount: req, countStyle: .file)
            let availStr = ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
            return L10n.tr("maint.err.lowDiskAutoPause", needStr, availStr)
        }
    }
}

public enum MaintenanceOperation: String, Codable, Sendable, Equatable, CaseIterable {
    case encryptAll
    case decryptAll
    case reformatStorage
    case rotateKey
}

public enum MaintenanceJobStatus: String, Codable, Sendable, Equatable {
    case running
    case paused
    case waitingNetwork
    case completed
    case cancelled
    case failed
}

public enum MaintenanceItemStatus: String, Codable, Sendable, Equatable {
    case pending
    case inProgress
    case done
    case skipped
    case failed
}

public struct MaintenanceOptions: Codable, Sendable, Equatable {
    public var includeVersions: Bool
    public var includeExternal: Bool
    public var includeLegacyOrNoSHA: Bool
    public var includeWrongChunkSize: Bool
    public var targetChunkSize: Int64
    public var applyEncryption: Bool
    public var deleteExternalOriginals: Bool
    public var scopeFolderID: String?

    public init(
        includeVersions: Bool = true,
        includeExternal: Bool = false,
        includeLegacyOrNoSHA: Bool = true,
        includeWrongChunkSize: Bool = false,
        targetChunkSize: Int64 = ChunkConstants.standardMaxChunkBytes,
        applyEncryption: Bool = false,
        deleteExternalOriginals: Bool = false,
        scopeFolderID: String? = nil
    ) {
        self.includeVersions = includeVersions
        self.includeExternal = includeExternal
        self.includeLegacyOrNoSHA = includeLegacyOrNoSHA
        self.includeWrongChunkSize = includeWrongChunkSize
        self.targetChunkSize = max(1, targetChunkSize)
        self.applyEncryption = applyEncryption
        self.deleteExternalOriginals = deleteExternalOriginals
        self.scopeFolderID = scopeFolderID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.includeVersions = try c.decodeIfPresent(Bool.self, forKey: .includeVersions) ?? true
        self.includeExternal = try c.decodeIfPresent(Bool.self, forKey: .includeExternal) ?? false
        self.includeLegacyOrNoSHA = try c.decodeIfPresent(Bool.self, forKey: .includeLegacyOrNoSHA) ?? true
        self.includeWrongChunkSize = try c.decodeIfPresent(Bool.self, forKey: .includeWrongChunkSize) ?? false
        self.targetChunkSize = max(1, try c.decodeIfPresent(Int64.self, forKey: .targetChunkSize) ?? ChunkConstants.standardMaxChunkBytes)
        self.applyEncryption = try c.decodeIfPresent(Bool.self, forKey: .applyEncryption) ?? false
        self.deleteExternalOriginals = try c.decodeIfPresent(Bool.self, forKey: .deleteExternalOriginals) ?? false
        self.scopeFolderID = try c.decodeIfPresent(String.self, forKey: .scopeFolderID)
    }
}

public struct MaintenanceJobRecord: Codable, Sendable, Equatable, Identifiable {
    public static let activeJobID = "active"

    public var id: String
    public var operation: MaintenanceOperation
    public var status: MaintenanceJobStatus
    public var options: MaintenanceOptions
    public var storageChatID: Int64
    public var totalFiles: Int
    public var totalBytes: Int64
    public var completedFiles: Int
    public var completedBytes: Int64
    public var skippedFiles: Int
    public var failedFiles: Int
    public var wasInterrupted: Bool
    public var lastError: String?
    public var createdAt: Int64
    public var updatedAt: Int64

    public var processedFiles: Int {
        completedFiles + skippedFiles + failedFiles
    }

    public var remainingFiles: Int {
        max(0, totalFiles - processedFiles)
    }

    public var fractionCompleted: Double {
        if totalBytes > 0 {
            let byteRatio = Double(completedBytes) / Double(totalBytes)
            let countRatio = totalFiles > 0 ? Double(processedFiles) / Double(totalFiles) : 0
            return min(1.0, max(0.0, max(byteRatio, countRatio)))
        }
        guard totalFiles > 0 else { return 0 }
        return min(1.0, max(0.0, Double(processedFiles) / Double(totalFiles)))
    }

    public init(
        id: String = Self.activeJobID,
        operation: MaintenanceOperation,
        status: MaintenanceJobStatus,
        options: MaintenanceOptions,
        storageChatID: Int64,
        totalFiles: Int,
        totalBytes: Int64,
        completedFiles: Int = 0,
        completedBytes: Int64 = 0,
        skippedFiles: Int = 0,
        failedFiles: Int = 0,
        wasInterrupted: Bool = false,
        lastError: String? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.id = id
        self.operation = operation
        self.status = status
        self.options = options
        self.storageChatID = storageChatID
        self.totalFiles = totalFiles
        self.totalBytes = totalBytes
        self.completedFiles = completedFiles
        self.completedBytes = completedBytes
        self.skippedFiles = skippedFiles
        self.failedFiles = failedFiles
        self.wasInterrupted = wasInterrupted
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct MaintenanceJobItemRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { fileID }

    public var jobID: String
    public var fileID: String
    public var fileName: String
    public var fileSize: Int64
    public var status: MaintenanceItemStatus
    public var errorMessage: String?
    public var updatedAt: Int64

    public init(
        jobID: String = MaintenanceJobRecord.activeJobID,
        fileID: String,
        fileName: String,
        fileSize: Int64,
        status: MaintenanceItemStatus = .pending,
        errorMessage: String? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.jobID = jobID
        self.fileID = fileID
        self.fileName = fileName
        self.fileSize = fileSize
        self.status = status
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
    }
}

public struct MaintenancePendingDelete: Sendable, Equatable, Hashable {
    public let chatID: Int64
    public let messageID: Int64
    public let isExternal: Bool

    public init(chatID: Int64, messageID: Int64, isExternal: Bool) {
        self.chatID = chatID
        self.messageID = messageID
        self.isExternal = isExternal
    }
}

// MARK: - Live Storage Audit & Message Protection Metadata

public struct StorageFormatAudit: Sendable, Equatable {
    public var manifestVersion: Int
    public var hasLegacyV1Manifest: Bool
    public var totalActiveFiles: Int
    public var totalActiveBytes: Int64
    public var encryptedFiles: Int
    public var encryptedBytes: Int64
    public var unencryptedFiles: Int
    public var unencryptedBytes: Int64
    public var externalFiles: Int
    public var externalBytes: Int64
    public var legacyOrNoSHAFiles: Int
    public var legacyOrNoSHABytes: Int64
    public var nonMatchingChunkSizeFiles: Int
    public var nonMatchingChunkSizeBytes: Int64
    public var historicalVersionFiles: Int
    public var historicalVersionBytes: Int64

    public static let empty = StorageFormatAudit(
        manifestVersion: FoldedManifestV2.currentVersion,
        hasLegacyV1Manifest: false,
        totalActiveFiles: 0,
        totalActiveBytes: 0,
        encryptedFiles: 0,
        encryptedBytes: 0,
        unencryptedFiles: 0,
        unencryptedBytes: 0,
        externalFiles: 0,
        externalBytes: 0,
        legacyOrNoSHAFiles: 0,
        legacyOrNoSHABytes: 0,
        nonMatchingChunkSizeFiles: 0,
        nonMatchingChunkSizeBytes: 0,
        historicalVersionFiles: 0,
        historicalVersionBytes: 0
    )

    public init(
        manifestVersion: Int,
        hasLegacyV1Manifest: Bool,
        totalActiveFiles: Int,
        totalActiveBytes: Int64,
        encryptedFiles: Int,
        encryptedBytes: Int64,
        unencryptedFiles: Int,
        unencryptedBytes: Int64,
        externalFiles: Int,
        externalBytes: Int64,
        legacyOrNoSHAFiles: Int,
        legacyOrNoSHABytes: Int64,
        nonMatchingChunkSizeFiles: Int,
        nonMatchingChunkSizeBytes: Int64,
        historicalVersionFiles: Int,
        historicalVersionBytes: Int64
    ) {
        self.manifestVersion = manifestVersion
        self.hasLegacyV1Manifest = hasLegacyV1Manifest
        self.totalActiveFiles = totalActiveFiles
        self.totalActiveBytes = totalActiveBytes
        self.encryptedFiles = encryptedFiles
        self.encryptedBytes = encryptedBytes
        self.unencryptedFiles = unencryptedFiles
        self.unencryptedBytes = unencryptedBytes
        self.externalFiles = externalFiles
        self.externalBytes = externalBytes
        self.legacyOrNoSHAFiles = legacyOrNoSHAFiles
        self.legacyOrNoSHABytes = legacyOrNoSHABytes
        self.nonMatchingChunkSizeFiles = nonMatchingChunkSizeFiles
        self.nonMatchingChunkSizeBytes = nonMatchingChunkSizeBytes
        self.historicalVersionFiles = historicalVersionFiles
        self.historicalVersionBytes = historicalVersionBytes
    }
}

public struct TelegramMessageSafetyInfo: Sendable, Equatable {
    public let isMediaOrDocument: Bool
    public let isForwarded: Bool
    public let hasPersonalCaption: Bool
    public let isFoldedSystemChunk: Bool

    public init(
        isMediaOrDocument: Bool,
        isForwarded: Bool,
        hasPersonalCaption: Bool,
        isFoldedSystemChunk: Bool
    ) {
        self.isMediaOrDocument = isMediaOrDocument
        self.isForwarded = isForwarded
        self.hasPersonalCaption = hasPersonalCaption
        self.isFoldedSystemChunk = isFoldedSystemChunk
    }
}

// MARK: - Pure, Formally Verified Maintenance Policy

public enum StorageMaintenancePolicy {

    /// Returns true if a file is a legacy v1 / unverified record (not external, missing SHA-256).
    public static func isLegacyOrMissingSHA(_ file: FileRecord) -> Bool {
        guard !file.isExternal else { return false }
        let sha = file.sha256?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return sha.isEmpty
    }

    /// Returns true ONLY when changing to `targetChunkSize` actually changes the file's chunk split:
    /// - A file larger than `targetChunkSize` whose `chunkSize != targetChunkSize` needs re-splitting;
    /// - A multi-chunk file (`chunkCount > 1`) whose `chunkSize != targetChunkSize` can be consolidated/re-split.
    /// Small single-chunk files (`size <= targetChunkSize && chunkCount <= 1`) are NEVER needlessly re-uploaded!
    public static func needsRechunking(file: FileRecord, chunkCount: Int, targetChunkSize: Int64) -> Bool {
        let safeTarget = max(1, targetChunkSize)
        if file.size > safeTarget && file.chunkSize != safeTarget {
            return true
        }
        if chunkCount > 1 && file.chunkSize != safeTarget {
            return true
        }
        return false
    }

    /// Computes a complete live breakdown of the storage hub for the Storage and Encryption tabs.
    public static func audit(
        files: [FileRecord],
        chunkCounts: [String: Int],
        targetChunkSize: Int64,
        hasLegacyV1Manifest: Bool
    ) -> StorageFormatAudit {
        var result = StorageFormatAudit.empty
        result.hasLegacyV1Manifest = hasLegacyV1Manifest

        for file in files {
            // Skip soft-deleted (Trashed) files
            if file.deletedAt != nil { continue }

            if !file.isCurrentVersion {
                result.historicalVersionFiles += 1
                result.historicalVersionBytes += file.size
                continue
            }

            result.totalActiveFiles += 1
            result.totalActiveBytes += file.size

            if file.isEncrypted {
                result.encryptedFiles += 1
                result.encryptedBytes += file.size
            } else {
                result.unencryptedFiles += 1
                result.unencryptedBytes += file.size
            }

            if file.isExternal {
                result.externalFiles += 1
                result.externalBytes += file.size
            }

            if isLegacyOrMissingSHA(file) {
                result.legacyOrNoSHAFiles += 1
                result.legacyOrNoSHABytes += file.size
            }

            let count = chunkCounts[file.id] ?? 1
            if needsRechunking(file: file, chunkCount: count, targetChunkSize: targetChunkSize) {
                result.nonMatchingChunkSizeFiles += 1
                result.nonMatchingChunkSizeBytes += file.size
            }
        }
        return result
    }

    /// Cycle-safe recursive subtree resolver for selective folder encryption, decryption, and reformatting.
    public static func resolveSubtreeFolderIDs(rootFolderID: String, folders: [FolderRecord]) -> Set<String> {
        var childrenByParent: [String: [String]] = [:]
        for f in folders where f.deletedAt == nil {
            if let parent = f.parentID {
                childrenByParent[parent, default: []].append(f.id)
            }
        }
        var visited = Set<String>([rootFolderID])
        var queue = [rootFolderID]
        while let current = queue.first {
            queue.removeFirst()
            for child in childrenByParent[current] ?? [] {
                if visited.insert(child).inserted {
                    queue.append(child)
                }
            }
        }
        return visited
    }

    /// Selects the exact deterministic list of files to process for a maintenance job.
    /// Current versions are processed first, smallest-to-largest, followed by historical versions
    /// if `options.includeVersions == true`. When `allowedFolderIDs` is non-nil (and operation != `.rotateKey`),
    /// restricts processing strictly to files inside the chosen folder subtree.
    public static func selectEligibleFiles(
        operation: MaintenanceOperation,
        options: MaintenanceOptions,
        files: [FileRecord],
        chunkCounts: [String: Int],
        allowedFolderIDs: Set<String>? = nil
    ) -> [FileRecord] {
        let filtered = files.filter { file in
            // Never process files sitting in Trash
            if file.deletedAt != nil { return false }
            // Must have at least 1 chunk in Telegram
            let chunks = chunkCounts[file.id] ?? 0
            if chunks <= 0 { return false }
            if !file.isCurrentVersion && !options.includeVersions {
                return false
            }
            if operation != .rotateKey, let allowed = allowedFolderIDs {
                guard let fid = file.folderID, allowed.contains(fid) else { return false }
            }
            if file.isExternal && !options.includeExternal && operation != .rotateKey {
                return false
            }

            switch operation {
            case .encryptAll:
                return !file.isEncrypted
            case .decryptAll:
                return file.isEncrypted
            case .rotateKey:
                // Key rotation re-encrypts ALL encrypted files under the new staged master key
                return file.isEncrypted
            case .reformatStorage:
                let legacyMatch = options.includeLegacyOrNoSHA && isLegacyOrMissingSHA(file)
                let externalMatch = options.includeExternal && file.isExternal
                let rechunkMatch = options.includeWrongChunkSize && needsRechunking(
                    file: file,
                    chunkCount: chunks,
                    targetChunkSize: options.targetChunkSize
                )
                let encryptMatch = options.applyEncryption && !file.isEncrypted
                return legacyMatch || externalMatch || rechunkMatch || encryptMatch
            }
        }

        // Process current versions first (smallest first for quick visible momentum), then historical versions
        return filtered.sorted { lhs, rhs in
            if lhs.isCurrentVersion != rhs.isCurrentVersion {
                return lhs.isCurrentVersion && !rhs.isCurrentVersion
            }
            if lhs.size != rhs.size {
                return lhs.size < rhs.size
            }
            return lhs.id < rhs.id
        }
    }

    /// Returns true ONLY when every chunk message of a file is a genuine non-forwarded media/document message.
    /// Guarantees plain text messages and forwarded Telegram posts are NEVER modified or encrypted.
    public static func canModifyFile(chunkSafetyList: [TelegramMessageSafetyInfo]) -> Bool {
        guard !chunkSafetyList.isEmpty else { return false }
        return chunkSafetyList.allSatisfy { info in
            info.isMediaOrDocument && !info.isForwarded
        }
    }

    /// Strict 6-way safety gate before calling `tdlib.deleteMessages` on an old chunk message.
    /// Formally verified in `FormalVerification/FoldedProofs/StorageMaintenance.lean`.
    public static func canSafelyDeleteOriginalMessage(
        info: TelegramMessageSafetyInfo,
        isExternalFile: Bool,
        allowDeleteExternalOriginals: Bool,
        remainingChunkRefCount: Int,
        manifestCommitted: Bool
    ) -> Bool {
        // 1. Remote manifest v2 MUST already point to the new chunks before deleting old ones
        guard manifestCommitted else { return false }
        // 2. Zero other files or historical versions may still reference this Telegram message
        guard remainingChunkRefCount == 0 else { return false }
        // 3. Never delete text messages, polls, contacts, locations, etc.
        guard info.isMediaOrDocument else { return false }
        // 4. Never delete forwarded posts/media
        guard !info.isForwarded else { return false }
        // 5. Never delete messages carrying a user-written personal caption/note
        guard !info.hasPersonalCaption else { return false }
        // 6. External Telegram files require explicit user opt-in to delete the original message
        if isExternalFile && !allowDeleteExternalOriginals {
            return false
        }
        return true
    }

    /// Parses Telegram FloodWait duration (`Too Many Requests: retry after N` or `FLOOD_WAIT_N`).
    public static func parseFloodWaitSeconds(from errorMessage: String) -> Int? {
        let patterns = [
            #"retry after\s+(\d+)"#,
            #"FLOOD_WAIT_(\d+)"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: errorMessage, range: NSRange(errorMessage.startIndex..., in: errorMessage)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: errorMessage),
               let secs = Int(errorMessage[range]), secs > 0 {
                return min(600, secs)
            }
        }
        return nil
    }

    /// Classifies transient connectivity errors that should pause in `.waitingNetwork` rather than failing items.
    public static func isTransientNetworkError(_ errorMessage: String) -> Bool {
        let lower = errorMessage.lowercased()
        let markers = [
            "network", "offline", "timed out", "timeout", "connection",
            "socket", "unreachable", "dns", "broken pipe", "reset by peer",
            "temporarily unavailable", "502", "503", "504", "internal server error"
        ]
        return markers.contains { lower.contains($0) }
    }

    /// Exponential retry backoff capped at 30 seconds.
    public static func nextBackoffSeconds(attempt: Int) -> Int {
        let clamped = max(0, min(attempt, 6))
        return min(30, 3 * (1 << clamped))
    }

    /// Pure conservation helper for crash/power-loss checkpoint recovery.
    public static func recoverInterruptedCounts(
        done: Int,
        skipped: Int,
        failed: Int,
        inProgress: Int,
        pending: Int
    ) -> (done: Int, skipped: Int, failed: Int, pending: Int) {
        (done: done, skipped: skipped, failed: failed, pending: pending + inProgress)
    }

    /// Strict promotion safety gate for Master Key Rotation:
    /// A staged rotation key may ONLY replace the active master key when ZERO items remain pending,
    /// ZERO items failed, and ZERO newly uploaded encrypted files were missed during pause!
    public static func canPromoteRotatedKey(
        pendingCount: Int,
        failedCount: Int,
        unrotatedNewEncryptedCount: Int
    ) -> Bool {
        pendingCount == 0 && failedCount == 0 && unrotatedNewEncryptedCount == 0
    }

    /// Strict anti-wipe manifest push guard: an un-unlocked device (that saw an encrypted `FLDM` manifest
    /// without a valid Recovery Key) MUST NEVER push its empty local database over the remote encrypted manifest!
    public static func canPushManifest(isLockedByEncryptedManifest: Bool) -> Bool {
        !isLockedByEncryptedManifest
    }

    /// Returns true if `file` ALREADY satisfies every selected normalization rule of a `.reformatStorage` job
    /// (preventing redundant re-downloads/re-uploads if another Mac already reformatted the file or on resume).
    public static func isAlreadyNormalizedForReformat(
        file: FileRecord,
        chunkCount: Int,
        options: MaintenanceOptions
    ) -> Bool {
        let needsLegacy = options.includeLegacyOrNoSHA && isLegacyOrMissingSHA(file)
        let needsExternal = options.includeExternal && file.isExternal
        let needsRechunk = options.includeWrongChunkSize && needsRechunking(
            file: file,
            chunkCount: chunkCount,
            targetChunkSize: options.targetChunkSize
        )
        let needsEncrypt = options.applyEncryption && !file.isEncrypted
        return !(needsLegacy || needsExternal || needsRechunk || needsEncrypt)
    }

    /// Realistic duration estimate (in minutes) accounting for BOTH round-trip transfer bandwidth
    /// (download + upload ~2–8 MB/s effective on Telegram MTProto) AND per-file API pacing / FloodWait overhead
    /// (~1.2–2.6s per file so 16,000 tiny files never falsely estimate "5 minutes"!).
    public static func estimateDurationRange(fileCount: Int, totalBytes: Int64) -> (minMinutes: Int, maxMinutes: Int) {
        guard fileCount > 0 else { return (0, 0) }
        let safeBytes = Double(max(0, totalBytes))
        let count = Double(fileCount)

        // Optimistic: 8 MB/s round-trip effective + 1.1s API/pacing per file
        let fastSeconds = (safeBytes / (8.0 * 1024 * 1024)) + (count * 1.1)
        // Conservative: 2.5 MB/s round-trip effective + 2.6s API/FloodWait margin per file
        let slowSeconds = (safeBytes / (2.5 * 1024 * 1024)) + (count * 2.6)

        let minMin = max(1, Int(ceil(fastSeconds / 60.0)))
        let maxMin = max(minMin, Int(ceil(slowSeconds / 60.0)))
        return (minMin, maxMin)
    }
}

