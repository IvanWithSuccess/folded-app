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

    func update(partIndex: Int, bytes: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        bytesByPart[partIndex] = bytes
        return bytesByPart.values.reduce(0, +)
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

    private func broadcast() {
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
        priority: TransferPriority = .userInteractive,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> FileRecord {
        let fileName = overrideFileName ?? sourceURL.lastPathComponent
        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let totalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let plainSHA = try StreamChunker.computeSHA256(of: sourceURL)

        // Content deduplication: when mirroring (or skipIfUnchanged), never re-upload or create a new version if content is byte-identical!
        if skipIfUnchanged,
           let existing = try database.findCurrentFile(name: fileName, folderID: folderID),
           existing.size == totalSize,
           existing.sha256 == plainSHA {
            return existing
        }

        let taskID = UUID().uuidString
        let fileID = UUID().uuidString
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

        let activeChatID = storageChatID
        let useEncryption = encryptionEnabled && masterKey != nil
        let activeKey = useEncryption ? masterKey : nil
        let fileSalt = useEncryption ? CryptoEngine.generateFileSalt() : nil
        let maxChunkBytes = ChunkConstants.maxChunkSize(isPremium: isPremiumAccount, customLimitGB: customChunkLimitGB)
        let plan = StreamChunker.planChunks(totalSize: totalSize, maxChunkSize: maxChunkBytes)

        let maxConcurrency = maxConcurrentChunks
        let taskPriority: TaskPriority = priority >= .userInteractive ? .userInitiated : .utility

        let workTask = Task<FileRecord, Error> { [self] in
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
                savedFile = try database.saveNewFileVersion(existingFileID: replacingFileID, newFile: newRecord, chunks: uploadedChunks)
            } else if let existing = try database.findCurrentFile(name: fileName, folderID: folderID) {
                if keepVersionHistory {
                    savedFile = try database.saveNewFileVersion(existingFileID: existing.id, newFile: newRecord, chunks: uploadedChunks)
                } else {
                    try? database.softDeleteFile(id: existing.id)
                    savedFile = try database.saveFile(newRecord, chunks: uploadedChunks)
                }
            } else {
                savedFile = try database.saveFile(newRecord, chunks: uploadedChunks)
            }

            // Copy into local cache if small enough (< 256 MiB) for instant local re-opening & thumbnailing
            var cachedForThumb: URL? = nil
            if totalSize < 256 * 1024 * 1024 {
                let cacheDest = await cacheManager.cacheDestinationURL(for: savedFile)
                try? FileManager.default.removeItem(at: cacheDest)
                if (try? FileManager.default.copyItem(at: sourceURL, to: cacheDest)) != nil {
                    try? await cacheManager.registerCachedFile(fileID: savedFile.id, at: cacheDest)
                    cachedForThumb = cacheDest
                }
            }

            // Generate lightweight local thumbnail + Spotlight metadata without redundant temp copies
            if savedFile.isImage || savedFile.isPDF || savedFile.isVideo, let thumbSource = cachedForThumb {
                Task(priority: .background) { [ocrEngine] in
                    await ocrEngine.processFile(savedFile, localURL: thumbSource)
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
            await registrar.signalChanges()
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
            throw TDLibServiceError.downloadFailed("Файл не найден в локальной базе.")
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

        let chunks = try database.fetchChunks(fileID: file.id)
        guard !chunks.isEmpty else {
            throw TDLibServiceError.downloadFailed("У файла отсутствуют ссылки на чанки.")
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

        let activeMasterKey = masterKey
        let maxConcurrency = maxConcurrentChunks
        let taskPriority: TaskPriority = priority >= .userInteractive ? .userInitiated : .utility
        let tdPriority = priority.rawValue

        let workTask = Task<URL, Error> { [self] in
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
            guard self.isTaskActive(taskID: taskID) else {
                throw CancellationError()
            }

            let cacheDest = await cacheManager.cacheDestinationURL(for: file)
            try StreamChunker.reassemble(
                chunkFiles: localChunks,
                destinationURL: cacheDest,
                isEncrypted: file.isEncrypted,
                masterKey: activeMasterKey,
                expectedPlainSHA256: file.sha256
            )
            try? await cacheManager.registerCachedFile(fileID: file.id, at: cacheDest)

            // Opportunistically generate thumbnail / OCR after download
            Task(priority: .background) { [ocrEngine] in
                await ocrEngine.processFile(file, localURL: cacheDest)
            }

            let finalURL: URL
            if let destinationURL, destinationURL.path != cacheDest.path {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.copyItem(at: cacheDest, to: destinationURL)
                finalURL = destinationURL
            } else {
                finalURL = cacheDest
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
                        let aggregate = progressBox.update(
                            partIndex: planItem.partIndex,
                            bytes: min(sent, prepared.storedSize)
                        )
                        let clamped = min(aggregate, totalSize)
                        onProgress?(clamped, totalSize)
                        Task {
                            await self.updateProgress(taskID: taskID, completed: clamped, total: totalSize, startedAt: startedAt)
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
                        let agg = progressBox.update(partIndex: chunk.partIndex, bytes: done)
                        let clamped = min(agg, fileSize)
                        onProgress?(clamped, fileSize)
                        Task {
                            await self.updateProgress(taskID: taskID, completed: clamped, total: fileSize, startedAt: startedAt)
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
        broadcast()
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

