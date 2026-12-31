import CryptoKit
import FoldedCore
import Foundation

public enum TransferDirection: String, Sendable {
    case upload
    case download
}

public enum TransferPriority: Int, Comparable, Sendable {
    case background = 1
    case mirror = 4
    case userInteractive = 16
    case finderImmediate = 24
    case streaming = 32

    public static func < (lhs: TransferPriority, rhs: TransferPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum TransferStatus: String, Sendable, Equatable {
    case queued
    case running
    case completed
    case failed
    case cancelled
}

public struct TransferItemSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let fileName: String
    public let direction: TransferDirection
    public let status: TransferStatus
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double
    public let errorMessage: String?
    public let createdAt: Date

    public init(
        id: String,
        fileName: String,
        direction: TransferDirection,
        status: TransferStatus,
        completedBytes: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double,
        errorMessage: String?,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.fileName = fileName
        self.direction = direction
        self.status = status
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }

    public var isFinished: Bool {
        status == .completed || status == .failed || status == .cancelled
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }
}

private final class ChunkProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesByPart: [Int: Int64] = [:]
    private var lastUIEmitTime: CFAbsoluteTime = 0

    func update(partIndex: Int, bytes: Int64, totalBytes: Int64, minInterval: CFAbsoluteTime = 0.16) -> (aggregate: Int64, shouldEmitUI: Bool) {
        lock.lock()
        defer { lock.unlock() }
        bytesByPart[partIndex] = bytes
        let aggregate = bytesByPart.values.reduce(0, +)
        let now = CFAbsoluteTimeGetCurrent()
        let isComplete = totalBytes > 0 && aggregate >= totalBytes
        if isComplete || (now - lastUIEmitTime) >= minInterval {
            lastUIEmitTime = now
            return (aggregate, true)
        }
        return (aggregate, false)
    }
}

public actor TransferEngine {
    private let database: DatabaseManager
    private let tdlib: TDLibService
    private let cacheManager: CacheManager
    private let ocrEngine: OCREngine
    private let registrar: FileProviderRegistrar
    private let paths: AppPaths

    private var maxConcurrentChunks: Int = 3
    private var storageChatID: Int64 = 0
    private var isPremiumAccount: Bool = false
    private var customChunkLimitGB: Double? = nil
    private var encryptionEnabled: Bool = false
    private var masterKey: SymmetricKey?

    private var tasks: [String: TransferItemSnapshot] = [:]
    private var cancelHandlers: [String: @Sendable () -> Void] = [:]
    private var observers: [UUID: @Sendable ([TransferItemSnapshot]) -> Void] = [:]
    private var onManifestDirty: (@Sendable () async -> Void)?
    private var lastProgressBroadcastAt: CFAbsoluteTime = 0

    public init(
        database: DatabaseManager,
        tdlib: TDLibService,
        cacheManager: CacheManager,
        ocrEngine: OCREngine,
        registrar: FileProviderRegistrar,
        paths: AppPaths
    ) {
        self.database = database
        self.tdlib = tdlib
        self.cacheManager = cacheManager
        self.ocrEngine = ocrEngine
        self.registrar = registrar
        self.paths = paths
    }

    public func configure(
        storageChatID: Int64,
        isPremium: Bool,
        maxConcurrentChunks: Int = 3,
        customChunkLimitGB: Double? = nil,
        encryptionEnabled: Bool = false,
        masterKey: SymmetricKey? = nil,
        onManifestDirty: (@Sendable () async -> Void)? = nil
    ) {
        self.storageChatID = storageChatID
        self.isPremiumAccount = isPremium
        self.maxConcurrentChunks = max(1, min(8, maxConcurrentChunks))
        self.customChunkLimitGB = customChunkLimitGB
        self.encryptionEnabled = encryptionEnabled
        self.masterKey = masterKey
        if let onManifestDirty {
            self.onManifestDirty = onManifestDirty
        }
    }

    public func updateEncryption(enabled: Bool, masterKey: SymmetricKey?) {
        self.encryptionEnabled = enabled
        self.masterKey = masterKey
    }

    public func updatePerformanceSettings(
        maxConcurrentChunks: Int,
        customChunkLimitGB: Double?
    ) {
        self.maxConcurrentChunks = max(1, min(8, maxConcurrentChunks))
        self.customChunkLimitGB = customChunkLimitGB
    }

    public func currentMasterKey() -> SymmetricKey? {
        masterKey
    }

    public func currentStorageChatID() -> Int64 {
        storageChatID
    }

    public func observeTransfers(_ handler: @escaping @Sendable ([TransferItemSnapshot]) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        handler(sortedSnapshots())
        return id
    }

    public func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    public func cancelTransfer(id: String) {
        let cancel = cancelHandlers.removeValue(forKey: id)
        tasks.removeValue(forKey: id)
        broadcast()
        cancel?()
    }

    public func cancelAllActive() {
        let handlers = Array(cancelHandlers.values)
        cancelHandlers.removeAll()
        tasks = tasks.filter { $0.value.status == .failed }
        broadcast()
        for cancel in handlers {
            cancel()
        }
    }

    public func removeTransfer(id: String) {
        if let existing = tasks[id], !existing.isFinished {
            cancelTransfer(id: id)
        }
        tasks.removeValue(forKey: id)
        broadcast()
    }

    public func clearFinished() {
        tasks = tasks.filter { !$0.value.isFinished }
        broadcast()
    }

    private func pruneHistoryIfNeeded() {
        let finished = tasks.values
            .filter(\.isFinished)
            .sorted { $0.createdAt > $1.createdAt }
        if finished.count > 100 {
            for old in finished.dropFirst(100) {
                tasks.removeValue(forKey: old.id)
            }
        }
    }

    private func sortedSnapshots() -> [TransferItemSnapshot] {
        tasks.values.sorted { a, b in
            if a.isFinished != b.isFinished { return !a.isFinished }
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.fileName < b.fileName
        }
    }

    private func broadcast(force: Bool = true) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastProgressBroadcastAt) < 0.15 {
            return
        }
        lastProgressBroadcastAt = now
        let snap = sortedSnapshots()
        for (_, obs) in observers {
            obs(snap)
        }
    }

    // MARK: - Upload (Streaming Chunking + Optional E2EE + Bounded Concurrency)

    public func uploadFile(
        sourceURL: URL,
        folderID: String?,
        overrideFileName: String? = nil,
        replacingFileID: String? = nil,
        keepVersionHistory: Bool = true,
        skipIfUnchanged: Bool = false,
        precomputedSHA256: String? = nil,
        priority: TransferPriority = .userInteractive,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> FileRecord {
        let fileName = overrideFileName ?? sourceURL.lastPathComponent
        let hashPriority: TaskPriority = priority >= .userInteractive ? .userInitiated : .utility
        let (totalSize, initialMtime, plainSHA) = try await Task.detached(priority: hashPriority) { () throws -> (Int64, TimeInterval, String) in
            let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let sha: String
            // Only trust precomputedSHA256 when size/mtime weren't mutated right before upload
            if let precomputedSHA256, !precomputedSHA256.isEmpty {
                sha = precomputedSHA256
            } else {
                sha = try StreamChunker.computeSHA256(of: sourceURL)
            }
            return (size, mtime, sha)
        }.value

        // Content deduplication: when mirroring (or skipIfUnchanged), never re-upload or create a new version if content is byte-identical!
        if skipIfUnchanged,
           let existing = try database.findCurrentFile(name: fileName, folderID: folderID),
           existing.size == totalSize,
           existing.sha256 == plainSHA {
            return existing
        }

        let activeChatID = storageChatID
        let useEncryption = encryptionEnabled && masterKey != nil
        let fileID = UUID().uuidString
        let maxChunkBytes = ChunkConstants.maxChunkSize(isPremium: isPremiumAccount, customLimitGB: customChunkLimitGB)

        // Fast zero-network chunk reuse: when renaming, moving, or copying an unencrypted file whose
        // verified Telegram chunks already exist in `activeChatID`, clone the chunk references in <1ms!
        // (Never applied to E2EE files because E2EE AAD cryptographically binds chunks to `fileID`.)
        if !useEncryption,
           totalSize > 0,
           let donorChunks = try? database.findReusableUnencryptedChunks(
               sha256: plainSHA,
               size: totalSize,
               storageChatID: activeChatID
           ) {
            let clonedChunks = donorChunks.map { donor in
                ChunkRecord(
                    fileID: fileID,
                    chunkID: UUID().uuidString,
                    chatID: donor.chatID,
                    messageID: donor.messageID,
                    tdFileID: donor.tdFileID,
                    partIndex: donor.partIndex,
                    plainSize: donor.plainSize,
                    storedSize: donor.storedSize,
                    sha256: donor.sha256
                )
            }
            let donorChunkSize = donorChunks.map(\.plainSize).max() ?? maxChunkBytes
            let newRecord = FileRecord(
                id: fileID,
                name: fileName,
                size: totalSize,
                chunkSize: max(1, donorChunkSize),
                sha256: plainSHA,
                folderID: folderID,
                storageChatID: activeChatID,
                isEncrypted: false,
                encryptionVersion: 0,
                fileSaltHex: nil
            )
            let savedFile: FileRecord
            if let replacingFileID, keepVersionHistory {
                savedFile = try database.saveNewFileVersion(existingFileID: replacingFileID, newFile: newRecord, chunks: clonedChunks)
            } else if let existing = try database.findCurrentFile(name: fileName, folderID: folderID) {
                if keepVersionHistory {
                    savedFile = try database.saveNewFileVersion(existingFileID: existing.id, newFile: newRecord, chunks: clonedChunks)
                } else {
                    try? database.softDeleteFile(id: existing.id)
                    savedFile = try database.saveFile(newRecord, chunks: clonedChunks)
                }
            } else {
                savedFile = try database.saveFile(newRecord, chunks: clonedChunks)
            }
            onProgress?(totalSize, totalSize)
            if priority >= .userInteractive {
                await registrar.signalChanges()
            } else {
                await registrar.scheduleSignalChanges()
            }
            if let onManifestDirty { await onManifestDirty() }
            return savedFile
        }

        let taskID = UUID().uuidString
        let startedAt = Date()

        tasks[taskID] = TransferItemSnapshot(
            id: taskID,
            fileName: fileName,
            direction: .upload,
            status: .running,
            completedBytes: 0,
            totalBytes: totalSize,
            bytesPerSecond: 0,
            errorMessage: nil,
            createdAt: startedAt
        )
        broadcast()

        let activeKey = useEncryption ? masterKey : nil
        let fileSalt = useEncryption ? CryptoEngine.generateFileSalt() : nil
        let plan = StreamChunker.planChunks(totalSize: totalSize, maxChunkSize: maxChunkBytes)

        let maxConcurrency = maxConcurrentChunks
        let taskPriority: TaskPriority = priority >= .userInteractive ? .userInitiated : .utility
        let db = self.database
        let cache = self.cacheManager
        let ocr = self.ocrEngine
        let td = self.tdlib

        let workTask = Task.detached(priority: taskPriority) { [self] () throws -> FileRecord in
            let uploadedChunks = try await self.runBoundedUpload(
                plan: plan,
                maxConcurrency: maxConcurrency,
                priority: taskPriority,
                sourceURL: sourceURL,
                fileID: fileID,
                activeChatID: activeChatID,
                activeKey: activeKey,
                fileSalt: fileSalt,
                totalSize: totalSize,
                taskID: taskID,
                startedAt: startedAt,
                onProgress: onProgress
            )

            try Task.checkCancellation()

            // Write-stability guard: verify the local source file did NOT grow or mutate while chunks were
            // being read (e.g. a video editor rendering a multi-GB export with pauses > 1.5s).
            // If it changed mid-read, clean up the partial Telegram chunk messages and abort committing
            // torn metadata so the next FSEvents debounce uploads the completed file cleanly!
            if let postAttrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path) {
                let postSize = (postAttrs[.size] as? NSNumber)?.int64Value ?? totalSize
                let postMtime = (postAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? initialMtime
                if postSize != totalSize || abs(postMtime - initialMtime) > 0.001 {
                    let msgIDs = uploadedChunks.map(\.messageID).filter { $0 != 0 }
                    if !msgIDs.isEmpty {
                        try? await td.deleteMessages(chatID: activeChatID, messageIDs: msgIDs)
                    }
                    throw TDLibServiceError.uploadFailed("Source file was modified while uploading; will retry once write finishes.")
                }
            }

            let newRecord = FileRecord(
                id: fileID,
                name: fileName,
                size: totalSize,
                chunkSize: maxChunkBytes,
                sha256: plainSHA,
                folderID: folderID,
                storageChatID: activeChatID,
                isEncrypted: useEncryption,
                encryptionVersion: useEncryption ? 1 : 0,
                fileSaltHex: fileSalt?.hexString
            )

            let stillTracked = await self.isTaskActive(taskID: taskID)
            guard stillTracked else {
                throw CancellationError()
            }

            let savedFile: FileRecord
            if let replacingFileID, keepVersionHistory {
                savedFile = try db.saveNewFileVersion(existingFileID: replacingFileID, newFile: newRecord, chunks: uploadedChunks)
            } else if let existing = try db.findCurrentFile(name: fileName, folderID: folderID) {
                if keepVersionHistory {
                    savedFile = try db.saveNewFileVersion(existingFileID: existing.id, newFile: newRecord, chunks: uploadedChunks)
                } else {
                    try? db.softDeleteFile(id: existing.id)
                    savedFile = try db.saveFile(newRecord, chunks: uploadedChunks)
                }
            } else {
                savedFile = try db.saveFile(newRecord, chunks: uploadedChunks)
            }

            // Copy into local cache ONLY for interactive/Finder uploads (< 256 MiB).
            // Mirror uploads ALREADY live on the user's Mac SSD — copying them into `cache/`
            // during a large folder sync would double SSD I/O and spawn hundreds of thumbnail jobs.
            var cachedForThumb: URL? = nil
            if priority >= .userInteractive && totalSize < 256 * 1024 * 1024 {
                let cacheDest = await cache.cacheDestinationURL(for: savedFile)
                try? FileManager.default.removeItem(at: cacheDest)
                if (try? FileManager.default.copyItem(at: sourceURL, to: cacheDest)) != nil {
                    try? await cache.registerCachedFile(fileID: savedFile.id, at: cacheDest)
                    cachedForThumb = cacheDest
                }
            }

            // Generate lightweight local thumbnail + Spotlight metadata for interactive uploads
            if savedFile.isImage || savedFile.isPDF || savedFile.isVideo, let thumbSource = cachedForThumb {
                Task(priority: .background) {
                    await ocr.processFile(savedFile, localURL: thumbSource)
                }
            }

            return savedFile
        }

        cancelHandlers[taskID] = { workTask.cancel() }
        defer { cancelHandlers.removeValue(forKey: taskID) }

        do {
            let savedFile = try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            markCompleted(taskID: taskID, totalBytes: totalSize)
            if priority >= .userInteractive {
                await registrar.signalChanges()
            } else {
                await registrar.scheduleSignalChanges()
            }
            if let onManifestDirty { await onManifestDirty() }
            return savedFile
        } catch is CancellationError {
            cancelTransfer(id: taskID)
            throw CancellationError()
        } catch {
            if tasks[taskID] != nil {
                markFailed(taskID: taskID, message: error.localizedDescription)
            }
            throw error
        }
    }

    // MARK: - Download & Reassemble

    public func downloadFile(
        fileID: String,
        destinationURL: URL? = nil,
        priority: TransferPriority = .userInteractive,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> URL {
        guard let file = try database.fetchFile(id: fileID) else {
            throw TDLibServiceError.downloadFailed(L10n.tr("transfer.err.fileNotFound"))
        }

        // Cache hit fast path
        if let cached = await cacheManager.cachedFileURL(for: file.id) {
            onProgress?(file.size, file.size)
            if let destinationURL, destinationURL.path != cached.path {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.copyItem(at: cached, to: destinationURL)
                return destinationURL
            }
            return cached
        }

        let chunks = try database.fetchChunks(fileID: file.id).sorted { $0.partIndex < $1.partIndex }
        guard !chunks.isEmpty else {
            throw TDLibServiceError.downloadFailed(L10n.tr("transfer.err.noChunks"))
        }

        // 1. Determine whether this file fits within the user's SSD cache limit (e.g. 10 GB file with 2 GB cache -> bypass cache!)
        let cacheLimit = await cacheManager.currentMaxCacheBytes()
        let shouldCache = file.size > 0 && file.size <= cacheLimit
        let cacheDest = await cacheManager.cacheDestinationURL(for: file)
        let assembleTarget: URL
        if shouldCache {
            assembleTarget = cacheDest
        } else if let destinationURL {
            assembleTarget = destinationURL
        } else {
            let safeName = SafePathValidator.sanitizeFileName(file.name, fallback: "file.bin")
            assembleTarget = paths.tempDirectory.appendingPathComponent("stream-\(UUID().uuidString)-\(safeName)", isDirectory: false)
        }

        // 2. Preflight disk-space check (auto-evicts Folded Cloud's own LRU cache first if space is tight)
        let chunkSizes = chunks.map { max($0.storedSize, $0.plainSize) }
        var availableBytes = DiskSpaceGuard.availableBytes(at: assembleTarget)
        var sequentialStreaming = DiskSpaceGuard.shouldStreamSequentially(
            fileSize: file.size,
            chunkStoredSizes: chunkSizes,
            cacheLimitBytes: cacheLimit,
            availableDiskBytes: availableBytes
        )
        let requiredBytes = DiskSpaceGuard.requiredDownloadBytes(
            fileSize: file.size,
            chunkStoredSizes: chunkSizes,
            sequentialStreaming: sequentialStreaming
        )

        if let avail = availableBytes, avail < requiredBytes {
            // Try freeing Folded Cloud's own local LRU cache before giving up
            _ = try? await cacheManager.evictAtLeast(bytesNeeded: requiredBytes - avail)
            availableBytes = DiskSpaceGuard.availableBytes(at: assembleTarget)
            sequentialStreaming = DiskSpaceGuard.shouldStreamSequentially(
                fileSize: file.size,
                chunkStoredSizes: chunkSizes,
                cacheLimitBytes: cacheLimit,
                availableDiskBytes: availableBytes
            )
            let updatedRequired = DiskSpaceGuard.requiredDownloadBytes(
                fileSize: file.size,
                chunkStoredSizes: chunkSizes,
                sequentialStreaming: sequentialStreaming
            )
            if let freshAvail = availableBytes, freshAvail < updatedRequired {
                let needStr = ByteCountFormatter.string(fromByteCount: updatedRequired, countStyle: .file)
                let availStr = ByteCountFormatter.string(fromByteCount: freshAvail, countStyle: .file)
                throw TDLibServiceError.downloadFailed(
                    L10n.tr("transfer.err.insufficientDiskSpace", needStr, availStr)
                )
            }
        }

        let taskID = UUID().uuidString
        let startedAt = Date()
        tasks[taskID] = TransferItemSnapshot(
            id: taskID,
            fileName: file.name,
            direction: .download,
            status: .running,
            completedBytes: 0,
            totalBytes: file.size,
            bytesPerSecond: 0,
            errorMessage: nil
        )
        broadcast()

        // Always resolve decryption key ring (active + pending rotation + previous) from Keychain
        // so encrypted files decrypt seamlessly even when E2EE is toggled OFF or during/after key rotation!
        let vaultKeys = KeychainVault().loadCandidateDecryptionKeys()
        var activeMasterKey = masterKey
        if file.isEncrypted && activeMasterKey == nil {
            if let first = vaultKeys.first {
                self.masterKey = first
                activeMasterKey = first
            }
        }
        let fallbackKeys: [SymmetricKey] = {
            guard let primary = activeMasterKey else { return vaultKeys }
            let primaryFP = KeychainVault.keyFingerprint(primary)
            return vaultKeys.filter { KeychainVault.keyFingerprint($0) != primaryFP }
        }()
        if file.isEncrypted && activeMasterKey == nil {
            markFailed(taskID: taskID, message: KeychainVaultError.keyNotFound.localizedDescription)
            throw KeychainVaultError.keyNotFound
        }
        let maxConcurrency = maxConcurrentChunks
        let taskPriority: TaskPriority = priority >= .userInteractive ? .userInitiated : .utility
        let tdPriority = priority.rawValue
        let useSequential = sequentialStreaming
        let cache = self.cacheManager
        let ocr = self.ocrEngine
        let td = self.tdlib

        let workTask = Task.detached(priority: taskPriority) { [self] () throws -> URL in
            do {
                if useSequential {
                    // Low-disk-footprint sequential streaming: download 1 chunk -> decrypt/append -> delete raw chunk immediately!
                    try await self.runSequentialStreamingDownload(
                        chunks: chunks,
                        destinationURL: assembleTarget,
                        isEncrypted: file.isEncrypted,
                        masterKey: activeMasterKey,
                        fallbackKeys: fallbackKeys,
                        expectedPlainSHA256: file.sha256,
                        tdPriority: tdPriority,
                        fileSize: file.size,
                        taskID: taskID,
                        startedAt: startedAt,
                        onProgress: onProgress
                    )
                } else {
                    let localChunks = try await self.runBoundedDownload(
                        chunks: chunks,
                        maxConcurrency: maxConcurrency,
                        priority: taskPriority,
                        tdPriority: tdPriority,
                        fileSize: file.size,
                        taskID: taskID,
                        startedAt: startedAt,
                        onProgress: onProgress
                    )

                    try Task.checkCancellation()
                    let active = await self.isTaskActive(taskID: taskID)
                    guard active else {
                        throw CancellationError()
                    }

                    try StreamChunker.reassemble(
                        chunkFiles: localChunks,
                        destinationURL: assembleTarget,
                        isEncrypted: file.isEncrypted,
                        masterKey: activeMasterKey,
                        fallbackKeys: fallbackKeys,
                        expectedPlainSHA256: file.sha256
                    )

                    // Free TDLib's raw downloaded chunk copies once assembled (avoids keeping 2x copies on SSD)
                    if chunks.count > 1 || file.isEncrypted || !shouldCache {
                        for chunk in chunks {
                            await td.deleteDownloadedFile(
                                chatID: chunk.chatID,
                                messageID: chunk.messageID,
                                remoteFileID: chunk.tdFileID
                            )
                        }
                    }
                }
            } catch {
                // Never leave partial multi-gigabyte garbage behind on ENOSPC or cancellation
                try? FileManager.default.removeItem(at: assembleTarget)
                throw error
            }

            if shouldCache {
                try? await cache.registerCachedFile(fileID: file.id, at: assembleTarget)
                // Opportunistically generate thumbnail / Spotlight metadata after interactive download
                if priority >= .userInteractive {
                    Task(priority: .background) {
                        await ocr.processFile(file, localURL: assembleTarget)
                    }
                }
            }

            let finalURL: URL
            if let destinationURL, destinationURL.path != assembleTarget.path {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.copyItem(at: assembleTarget, to: destinationURL)
                finalURL = destinationURL
            } else {
                finalURL = assembleTarget
            }
            return finalURL
        }

        cancelHandlers[taskID] = { workTask.cancel() }
        defer { cancelHandlers.removeValue(forKey: taskID) }

        do {
            let finalURL = try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            markCompleted(taskID: taskID, totalBytes: file.size)
            return finalURL
        } catch is CancellationError {
            cancelTransfer(id: taskID)
            throw CancellationError()
        } catch {
            if tasks[taskID] != nil {
                markFailed(taskID: taskID, message: error.localizedDescription)
            }
            throw error
        }
    }

    private func isTaskActive(taskID: String) -> Bool {
        tasks[taskID] != nil
    }

    private nonisolated func runBoundedUpload(
        plan: [ChunkPlanItem],
        maxConcurrency: Int,
        priority: TaskPriority,
        sourceURL: URL,
        fileID: String,
        activeChatID: Int64,
        activeKey: SymmetricKey?,
        fileSalt: Data?,
        totalSize: Int64,
        taskID: String,
        startedAt: Date,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> [ChunkRecord] {
        let progressBox = ChunkProgressBox()
        let tempDir = paths.tempDirectory
        let tdlib = self.tdlib

        return try await withThrowingTaskGroup(of: ChunkRecord.self) { group in
            var results: [ChunkRecord] = []
            results.reserveCapacity(plan.count)
            var nextIdx = 0

            func enqueueNext() {
                guard nextIdx < plan.count else { return }
                let planItem = plan[nextIdx]
                nextIdx += 1
                group.addTask(priority: priority) { @Sendable in
                    try Task.checkCancellation()
                    let prepared = try StreamChunker.prepareChunk(
                        sourceURL: sourceURL,
                        fileID: fileID,
                        plan: planItem,
                        tempDirectory: tempDir,
                        masterKey: activeKey,
                        fileSalt: fileSalt
                    )
                    defer { try? FileManager.default.removeItem(at: prepared.tempFileURL) }

                    let uploaded = try await tdlib.uploadDocument(
                        chatID: activeChatID,
                        localURL: prepared.tempFileURL,
                        caption: "FOLDED|v2|\(fileID)|p\(planItem.partIndex)"
                    ) { sent, _ in
                        let update = progressBox.update(
                            partIndex: planItem.partIndex,
                            bytes: min(sent, prepared.storedSize),
                            totalBytes: totalSize
                        )
                        let clamped = min(update.aggregate, totalSize)
                        onProgress?(clamped, totalSize)
                        if update.shouldEmitUI {
                            Task(priority: .utility) {
                                await self.updateProgress(taskID: taskID, completed: clamped, total: totalSize, startedAt: startedAt)
                            }
                        }
                    }

                    return ChunkRecord(
                        fileID: fileID,
                        chunkID: prepared.chunkID,
                        chatID: uploaded.chatID,
                        messageID: uploaded.messageID,
                        tdFileID: uploaded.remoteFileID,
                        partIndex: planItem.partIndex,
                        plainSize: prepared.plainSize,
                        storedSize: prepared.storedSize,
                        sha256: prepared.sha256
                    )
                }
            }

            for _ in 0..<min(maxConcurrency, plan.count) {
                enqueueNext()
            }
            while let chunk = try await group.next() {
                results.append(chunk)
                enqueueNext()
            }
            return results.sorted { $0.partIndex < $1.partIndex }
        }
    }

    private nonisolated func runSequentialStreamingDownload(
        chunks: [ChunkRecord],
        destinationURL: URL,
        isEncrypted: Bool,
        masterKey: SymmetricKey?,
        fallbackKeys: [SymmetricKey] = [],
        expectedPlainSHA256: String?,
        tdPriority: Int,
        fileSize: Int64,
        taskID: String,
        startedAt: Date,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        let sorted = chunks.sorted { $0.partIndex < $1.partIndex }
        for (idx, item) in sorted.enumerated() where item.partIndex != idx {
            throw StreamChunkerError.missingChunk(idx)
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600])

        let writer = try FileHandle(forWritingTo: destinationURL)
        var writerClosed = false
        defer {
            if !writerClosed {
                try? writer.close()
            }
        }

        let progressBox = ChunkProgressBox()
        let tdlib = self.tdlib

        for chunk in sorted {
            try Task.checkCancellation()
            if !taskID.isEmpty {
                let active = await self.isTaskActive(taskID: taskID)
                guard active else {
                    throw CancellationError()
                }
            }

            let localChunkURL = try await tdlib.downloadDocument(
                chatID: chunk.chatID,
                messageID: chunk.messageID,
                remoteFileID: chunk.tdFileID,
                priority: tdPriority
            ) { done, _ in
                let update = progressBox.update(partIndex: chunk.partIndex, bytes: done, totalBytes: fileSize)
                let clamped = min(update.aggregate, fileSize)
                onProgress?(clamped, fileSize)
                if !taskID.isEmpty && update.shouldEmitUI {
                    Task(priority: .utility) {
                        await self.updateProgress(taskID: taskID, completed: clamped, total: fileSize, startedAt: startedAt)
                    }
                }
            }

            try Task.checkCancellation()
            do {
                try StreamChunker.appendChunk(
                    chunkURL: localChunkURL,
                    into: writer,
                    isEncrypted: isEncrypted,
                    masterKey: masterKey,
                    fallbackKeys: fallbackKeys
                )
                await tdlib.deleteDownloadedFile(
                    chatID: chunk.chatID,
                    messageID: chunk.messageID,
                    remoteFileID: chunk.tdFileID
                )
            } catch {
                await tdlib.deleteDownloadedFile(
                    chatID: chunk.chatID,
                    messageID: chunk.messageID,
                    remoteFileID: chunk.tdFileID
                )
                throw error
            }
        }

        try writer.synchronize()
        try writer.close()
        writerClosed = true

        if let expectedPlainSHA256, !expectedPlainSHA256.isEmpty {
            let actual = try StreamChunker.computeSHA256(of: destinationURL)
            if actual.lowercased() != expectedPlainSHA256.lowercased() {
                throw StreamChunkerError.checksumMismatch(expected: expectedPlainSHA256, actual: actual)
            }
        }
    }

    private nonisolated func runBoundedDownload(
        chunks: [ChunkRecord],
        maxConcurrency: Int,
        priority: TaskPriority,
        tdPriority: Int,
        fileSize: Int64,
        taskID: String,
        startedAt: Date,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> [(Int, URL)] {
        let progressBox = ChunkProgressBox()
        let tdlib = self.tdlib

        return try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            var downloaded: [(Int, URL)] = []
            downloaded.reserveCapacity(chunks.count)
            var nextIdx = 0

            func enqueueNext() {
                guard nextIdx < chunks.count else { return }
                let chunk = chunks[nextIdx]
                nextIdx += 1
                group.addTask(priority: priority) { @Sendable in
                    try Task.checkCancellation()
                    let localURL = try await tdlib.downloadDocument(
                        chatID: chunk.chatID,
                        messageID: chunk.messageID,
                        remoteFileID: chunk.tdFileID,
                        priority: tdPriority
                    ) { done, _ in
                        let update = progressBox.update(partIndex: chunk.partIndex, bytes: done, totalBytes: fileSize)
                        let clamped = min(update.aggregate, fileSize)
                        onProgress?(clamped, fileSize)
                        if update.shouldEmitUI {
                            Task(priority: .utility) {
                                await self.updateProgress(taskID: taskID, completed: clamped, total: fileSize, startedAt: startedAt)
                            }
                        }
                    }
                    return (chunk.partIndex, localURL)
                }
            }

            for _ in 0..<min(maxConcurrency, chunks.count) {
                enqueueNext()
            }
            while let pair = try await group.next() {
                downloaded.append(pair)
                enqueueNext()
            }
            return downloaded
        }
    }

    // MARK: - Low-Footprint Maintenance Helpers (Download / Transform / Upload)

    /// Verifies peak temporary SSD space BEFORE downloading or staging a maintenance file,
    /// accounting for BOTH download staging AND upload re-chunking/E2EE (`fileSize + max(oldChunk, newChunk) + 256 MiB`).
    /// Automatically evicts Folded Cloud's own LRU cache first; throws `MaintenanceDiskError.insufficientDiskSpace`
    /// if the Mac SSD still lacks space so the engine can cleanly auto-pause without losing progress.
    public func ensureMaintenanceDiskHeadroom(
        for file: FileRecord,
        existingChunks: [ChunkRecord],
        targetChunkSize: Int64,
        willEncrypt: Bool
    ) async throws {
        let oldChunkSizes = existingChunks.map { max($0.storedSize, $0.plainSize) }
        let peakRequired = DiskSpaceGuard.requiredMaintenancePeakBytes(
            fileSize: file.size,
            oldChunkStoredSizes: oldChunkSizes,
            targetChunkSize: targetChunkSize,
            willEncrypt: willEncrypt
        )
        guard let avail = DiskSpaceGuard.availableBytes(at: paths.tempDirectory) else { return }
        if avail < peakRequired {
            _ = try? await cacheManager.evictAtLeast(bytesNeeded: peakRequired - avail)
            if let freshAvail = DiskSpaceGuard.availableBytes(at: paths.tempDirectory), freshAvail < peakRequired {
                throw MaintenanceDiskError.insufficientDiskSpace(
                    requiredBytes: peakRequired,
                    availableBytes: freshAvail,
                    fileName: file.name
                )
            }
        }
    }

    /// Downloads & decrypts a file directly to `destinationURL` using sequential low-SSD streaming
    /// without polluting `cache/` or user-facing Menu Bar transfer items.
    public func downloadFileForMaintenance(
        file: FileRecord,
        destinationURL: URL,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> URL {
        // Fast path: if already cached locally, verify headroom and copy straight to staging without network traffic!
        if let cached = await cacheManager.cachedFileURL(for: file.id) {
            let needForCopy = max(0, file.size) + DiskSpaceGuard.safetyHeadroomBytes
            if let avail = DiskSpaceGuard.availableBytes(at: destinationURL), avail < needForCopy {
                _ = try? await cacheManager.evictAtLeast(bytesNeeded: needForCopy - avail)
                if let freshAvail = DiskSpaceGuard.availableBytes(at: destinationURL), freshAvail < needForCopy {
                    throw MaintenanceDiskError.insufficientDiskSpace(
                        requiredBytes: needForCopy,
                        availableBytes: freshAvail,
                        fileName: file.name
                    )
                }
            }
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.copyItem(at: cached, to: destinationURL)
            onProgress?(file.size, file.size)
            return destinationURL
        }

        let chunks = try database.fetchChunks(fileID: file.id).sorted { $0.partIndex < $1.partIndex }
        guard !chunks.isEmpty else {
            throw TDLibServiceError.downloadFailed(L10n.tr("transfer.err.noChunks"))
        }

        // Preflight disk-space check (always sequential 1-chunk-at-a-time footprint)
        let chunkSizes = chunks.map { max($0.storedSize, $0.plainSize) }
        let requiredBytes = DiskSpaceGuard.requiredDownloadBytes(
            fileSize: file.size,
            chunkStoredSizes: chunkSizes,
            sequentialStreaming: true
        )
        if let avail = DiskSpaceGuard.availableBytes(at: destinationURL), avail < requiredBytes {
            _ = try? await cacheManager.evictAtLeast(bytesNeeded: requiredBytes - avail)
            if let freshAvail = DiskSpaceGuard.availableBytes(at: destinationURL), freshAvail < requiredBytes {
                throw MaintenanceDiskError.insufficientDiskSpace(
                    requiredBytes: requiredBytes,
                    availableBytes: freshAvail,
                    fileName: file.name
                )
            }
        }

        let vaultKeys = KeychainVault().loadCandidateDecryptionKeys()
        var activeMasterKey = masterKey
        if file.isEncrypted && activeMasterKey == nil {
            if let first = vaultKeys.first {
                self.masterKey = first
                activeMasterKey = first
            }
        }
        let fallbackKeys: [SymmetricKey] = {
            guard let primary = activeMasterKey else { return vaultKeys }
            let primaryFP = KeychainVault.keyFingerprint(primary)
            return vaultKeys.filter { KeychainVault.keyFingerprint($0) != primaryFP }
        }()
        if file.isEncrypted && activeMasterKey == nil {
            throw KeychainVaultError.keyNotFound
        }

        try await runSequentialStreamingDownload(
            chunks: chunks,
            destinationURL: destinationURL,
            isEncrypted: file.isEncrypted,
            masterKey: activeMasterKey,
            fallbackKeys: fallbackKeys,
            expectedPlainSHA256: file.sha256,
            tdPriority: TransferPriority.background.rawValue,
            fileSize: file.size,
            taskID: "",
            startedAt: Date(),
            onProgress: onProgress
        )
        return destinationURL
    }

    /// Uploads a staged plaintext file as uniform Folded v2 chunks (optionally encrypted with AES-256-GCM)
    /// bound to the existing `fileID` so Finder identity & version chains remain 100% stable.
    /// Automatically deletes any partial Telegram chunk messages if cancelled or interrupted mid-upload!
    public func uploadTransformedFileChunks(
        sourceURL: URL,
        fileID: String,
        storageChatID: Int64,
        targetChunkSize: Int64,
        encrypt: Bool,
        masterKey overrideKey: SymmetricKey?,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> (chunks: [ChunkRecord], fileSaltHex: String?, sha256: String) {
        let activeKey: SymmetricKey?
        if encrypt {
            if let overrideKey {
                activeKey = overrideKey
            } else if let current = masterKey {
                activeKey = current
            } else if let loaded = try? KeychainVault().loadMasterKey() {
                self.masterKey = loaded
                activeKey = loaded
            } else {
                throw KeychainVaultError.keyNotFound
            }
        } else {
            activeKey = nil
        }

        let (totalSize, plainSHA) = try await Task.detached(priority: .utility) { () throws -> (Int64, String) in
            let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let sha = try StreamChunker.computeSHA256(of: sourceURL)
            return (size, sha)
        }.value

        let fileSalt = encrypt ? CryptoEngine.generateFileSalt() : nil
        let plan = StreamChunker.planChunks(totalSize: totalSize, maxChunkSize: max(1, targetChunkSize))
        let tempDir = paths.tempDirectory
        let td = self.tdlib

        var uploadedChunks: [ChunkRecord] = []
        uploadedChunks.reserveCapacity(plan.count)
        var cumulativeBytes: Int64 = 0

        do {
            for planItem in plan {
                try Task.checkCancellation()

                // Verify live SSD headroom right before writing each prepared chunk (guards against concurrent apps filling disk!)
                let chunkOverhead = encrypt ? DiskSpaceGuard.encryptedChunkOverheadBytes(plainChunkSize: planItem.plainSize) : 0
                let chunkNeed = planItem.plainSize + chunkOverhead + DiskSpaceGuard.safetyHeadroomBytes
                if let avail = DiskSpaceGuard.availableBytes(at: tempDir), avail < chunkNeed {
                    _ = try? await cacheManager.evictAtLeast(bytesNeeded: chunkNeed - avail)
                    if let freshAvail = DiskSpaceGuard.availableBytes(at: tempDir), freshAvail < chunkNeed {
                        throw MaintenanceDiskError.insufficientDiskSpace(
                            requiredBytes: chunkNeed,
                            availableBytes: freshAvail,
                            fileName: sourceURL.lastPathComponent
                        )
                    }
                }

                let prepared = try await Task.detached(priority: .utility) {
                    try StreamChunker.prepareChunk(
                        sourceURL: sourceURL,
                        fileID: fileID,
                        plan: planItem,
                        tempDirectory: tempDir,
                        masterKey: activeKey,
                        fileSalt: fileSalt
                    )
                }.value
                defer { try? FileManager.default.removeItem(at: prepared.tempFileURL) }

                let baseDone = cumulativeBytes
                let uploaded = try await td.uploadDocument(
                    chatID: storageChatID,
                    localURL: prepared.tempFileURL,
                    caption: "FOLDED|v2|\(fileID)|p\(planItem.partIndex)"
                ) { sent, _ in
                    let clamped = min(baseDone + min(sent, prepared.storedSize), max(1, totalSize))
                    onProgress?(clamped, max(1, totalSize))
                }

                cumulativeBytes += prepared.plainSize
                uploadedChunks.append(
                    ChunkRecord(
                        fileID: fileID,
                        chunkID: prepared.chunkID,
                        chatID: uploaded.chatID,
                        messageID: uploaded.messageID,
                        tdFileID: uploaded.remoteFileID,
                        partIndex: planItem.partIndex,
                        plainSize: prepared.plainSize,
                        storedSize: prepared.storedSize,
                        sha256: prepared.sha256
                    )
                )
            }
            onProgress?(totalSize, totalSize)
            return (uploadedChunks, fileSalt?.hexString, plainSHA)
        } catch {
            // Roll back any partially uploaded new chunks from this aborted attempt so zero orphan messages remain
            let partialMsgIDs = uploadedChunks.map(\.messageID).filter { $0 != 0 }
            if !partialMsgIDs.isEmpty {
                try? await td.deleteMessages(chatID: storageChatID, messageIDs: partialMsgIDs)
            }
            throw error
        }
    }

    private func updateProgress(taskID: String, completed: Int64, total: Int64, startedAt: Date) {
        guard let existing = tasks[taskID], existing.status == .running else { return }
        let elapsed = max(0.1, Date().timeIntervalSince(startedAt))
        let bps = Double(completed) / elapsed
        tasks[taskID] = TransferItemSnapshot(
            id: existing.id,
            fileName: existing.fileName,
            direction: existing.direction,
            status: .running,
            completedBytes: completed,
            totalBytes: total,
            bytesPerSecond: bps,
            errorMessage: nil,
            createdAt: existing.createdAt
        )
        broadcast(force: false)
    }

    private func markCompleted(taskID: String, totalBytes: Int64) {
        // Automatically remove completed transfers so the Transfers tab stays focused on active tasks
        cancelHandlers.removeValue(forKey: taskID)
        tasks.removeValue(forKey: taskID)
        broadcast()
    }

    private func markFailed(taskID: String, message: String) {
        guard let existing = tasks[taskID] else { return }
        tasks[taskID] = TransferItemSnapshot(
            id: existing.id,
            fileName: existing.fileName,
            direction: existing.direction,
            status: .failed,
            completedBytes: existing.completedBytes,
            totalBytes: existing.totalBytes,
            bytesPerSecond: 0,
            errorMessage: message,
            createdAt: existing.createdAt
        )
        pruneHistoryIfNeeded()
        broadcast()
    }
}

