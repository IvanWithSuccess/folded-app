import CryptoKit
import FoldedCore
import Foundation
import Network

public struct ManifestRebuildReport: Sendable, Equatable {
    public let filesCount: Int
    public let foldersCount: Int
    public let deletedLegacyV1Count: Int
}

public actor ManifestSyncService {
    private let database: DatabaseManager
    private let tdlib: TDLibService
    private let registrar: FileProviderRegistrar
    private let paths: AppPaths

    private var storageChatID: Int64 = 0
    private var encryptManifest: Bool = false
    private var isLockedByEncryptedManifest: Bool = false
    private var debounceTask: Task<Void, Never>?
    private var remoteRefreshTask: Task<Void, Never>?
    private var crawlerTask: Task<Void, Never>?
    private var isSyncing: Bool = false
    private var hasPendingPush: Bool = false
    private var onFilesUpdated: (@Sendable () async -> Void)?
    private var onEncryptedManifestKeyRequired: (@Sendable () async -> Void)?
    private var onManifestDecryptionState: (@Sendable (Bool, Bool) async -> Void)?

    public init(
        database: DatabaseManager,
        tdlib: TDLibService,
        registrar: FileProviderRegistrar,
        paths: AppPaths
    ) {
        self.database = database
        self.tdlib = tdlib
        self.registrar = registrar
        self.paths = paths
    }

    public func setStorageChatID(
        _ chatID: Int64,
        encryptManifest: Bool = false,
        onFilesUpdated: (@Sendable () async -> Void)? = nil,
        onEncryptedManifestKeyRequired: (@Sendable () async -> Void)? = nil,
        onManifestDecryptionState: (@Sendable (Bool, Bool) async -> Void)? = nil
    ) {
        if self.storageChatID != chatID {
            self.isLockedByEncryptedManifest = false
        }
        self.storageChatID = chatID
        self.encryptManifest = encryptManifest
        if let onFilesUpdated {
            self.onFilesUpdated = onFilesUpdated
        }
        if let onEncryptedManifestKeyRequired {
            self.onEncryptedManifestKeyRequired = onEncryptedManifestKeyRequired
        }
        if let onManifestDecryptionState {
            self.onManifestDecryptionState = onManifestDecryptionState
        }
        try? database.setSyncState(key: "storage_chat_id", value: String(chatID))
    }

    public func setEncryptManifest(_ enabled: Bool) {
        self.encryptManifest = enabled
    }

    /// Debounced real-time sync triggered whenever Telegram delivers an incoming message in the active
    /// Storage Hub (works identically for both private Channels and Saved Messages!).
    public func scheduleRemoteRefresh() {
        remoteRefreshTask?.cancel()
        remoteRefreshTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            _ = try? await self.pullManifest()
            await self.crawlExternalDocumentsOnce()
        }
    }

    public func schedulePushManifest() {
        debounceTask?.cancel()
        debounceTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            try? await self.pushManifestNow()
        }
    }

    public func pushManifestNow() async throws {
        guard storageChatID != 0 else { return }
        // Hard anti-wipe guard: NEVER overwrite or delete a remote encrypted manifest from an un-unlocked Mac!
        guard StorageMaintenancePolicy.canPushManifest(isLockedByEncryptedManifest: isLockedByEncryptedManifest) else {
            throw ManifestCodecError.encryptedManifestKeyRequired
        }
        if isSyncing {
            hasPendingPush = true
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            if hasPendingPush {
                hasPendingPush = false
                schedulePushManifest()
            }
        }

        let targetChat = storageChatID
        let db = self.database

        // Pull-merge before push: if another Mac published a newer remote manifest while our debounce
        // was waiting (or while this Mac was asleep), merge it into SQLite FIRST so neither Mac ever
        // overwrites files or tombstones uploaded by the other!
        var obsoleteManifestMsgIDs = Set<Int64>()
        if let prevKnown = (try? db.getSyncState(key: "manifest_message_id")).flatMap(Int64.init) {
            obsoleteManifestMsgIDs.insert(prevKnown)
        }
        let remoteManifests = (try? await tdlib.searchDocumentMessages(
            chatID: targetChat,
            query: FoldedManifestV2.hashtag,
            limit: 3
        )) ?? []
        if let newestRemote = remoteManifests.first {
            let knownID = (try? db.getSyncState(key: "manifest_message_id")).flatMap(Int64.init)
            for msg in remoteManifests {
                obsoleteManifestMsgIDs.insert(msg.messageID)
            }
            if newestRemote.messageID != knownID {
                let savedChatID = (try? await tdlib.getSavedMessagesChatID()) ?? targetChat
                if let localURL = try? await tdlib.downloadDocument(
                    chatID: newestRemote.chatID,
                    messageID: newestRemote.messageID,
                    remoteFileID: newestRemote.remoteFileID,
                    priority: 24
                ) {
                    let candidateKeys = KeychainVault().loadCandidateDecryptionKeys()
                    let mergedChanges: Int
                    do {
                        mergedChanges = try await Task.detached(priority: .utility) { () throws -> Int in
                            let data = try Data(contentsOf: localURL)
                            let decoded = try ManifestCodec.decodeAny(
                                data,
                                savedMessagesChatID: savedChatID,
                                targetStorageChatID: targetChat,
                                candidateKeys: candidateKeys
                            )
                            let m = decoded.manifest
                            return try db.importManifestSnapshot(
                                folders: m.folders,
                                files: m.files,
                                chunks: m.chunks,
                                notes: m.notes,
                                attachments: m.noteAttachments,
                                tombstones: m.tombstones,
                                expectedStorageChatID: targetChat
                            )
                        }.value
                    } catch ManifestCodecError.encryptedManifestKeyRequired,
                            ManifestCodecError.encryptedManifestDecryptionFailed {
                        // CRITICAL: Remote manifest is encrypted and we don't have its Recovery Key.
                        // Lock pushes immediately and abort so we NEVER wipe remote encrypted metadata!
                        self.isLockedByEncryptedManifest = true
                        if let onEncryptedManifestKeyRequired {
                            await onEncryptedManifestKeyRequired()
                        }
                        throw ManifestCodecError.encryptedManifestKeyRequired
                    } catch {
                        mergedChanges = 0
                    }
                    if mergedChanges > 0 {
                        await registrar.scheduleSignalChanges()
                        if let onFilesUpdated {
                            Task(priority: .utility) { await onFilesUpdated() }
                        }
                    }
                }
            }
        }

        let shouldEncrypt = self.encryptManifest
        let activeMasterKey: SymmetricKey?
        if shouldEncrypt {
            // Fail closed: NEVER silently downgrade an encrypted manifest to plaintext if Keychain is unavailable!
            guard let key = try? KeychainVault().loadMasterKey() else {
                throw ManifestCodecError.encryptedManifestKeyRequired
            }
            activeMasterKey = key
        } else {
            activeMasterKey = nil
        }
        let effectiveEncrypt = shouldEncrypt && (activeMasterKey != nil)
        let manifestURL = paths.rootDirectory.appendingPathComponent(
            effectiveEncrypt ? FoldedManifestV2.encryptedFileName : FoldedManifestV2.fileName
        )
        let manifestUpdatedAt = try await Task.detached(priority: .utility) {
            let snap = try db.exportFullSnapshot(storageChatID: targetChat)
            let tombstones = try db.listTombstones(storageChatID: targetChat)
            let manifest = FoldedManifestV2(
                storageChatID: targetChat,
                folders: snap.folders,
                files: snap.files,
                chunks: snap.chunks,
                notes: snap.notes,
                noteAttachments: snap.attachments,
                tombstones: tombstones
            )
            let payload: Data
            if effectiveEncrypt, let key = activeMasterKey {
                payload = try ManifestCodec.encodeEncrypted(manifest, masterKey: key)
            } else {
                payload = try ManifestCodec.encodeCompressed(manifest)
            }
            // Store manifest persistently (atomic overwrite) so TDLib can safely finish/retry uploads across restarts
            try payload.write(to: manifestURL, options: .atomic)
            return manifest.updatedAt
        }.value

        let caption = effectiveEncrypt
            ? "\(FoldedManifestV2.hashtag) encrypted=1 updated=\(manifestUpdatedAt)"
            : "\(FoldedManifestV2.hashtag) updated=\(manifestUpdatedAt)"
        let uploaded = try await tdlib.uploadDocument(
            chatID: storageChatID,
            localURL: manifestURL,
            caption: caption
        )
        try database.setSyncState(key: "manifest_message_id", value: String(uploaded.messageID))
        try database.setSyncState(key: "last_manifest_push", value: String(manifestUpdatedAt))

        obsoleteManifestMsgIDs.remove(uploaded.messageID)
        if !obsoleteManifestMsgIDs.isEmpty {
            try? await tdlib.deleteMessages(chatID: storageChatID, messageIDs: Array(obsoleteManifestMsgIDs))
        }
    }

    @discardableResult
    public func pullManifest(force: Bool = false) async throws -> Bool {
        guard storageChatID != 0 else { return false }
        let savedChatID = (try? await tdlib.getSavedMessagesChatID()) ?? storageChatID
        let lastKnownManifestMsgID = (try? database.getSyncState(key: "manifest_message_id")).flatMap(Int64.init)
        var importedAny = false
        var needsRemoteSelfHeal = false

        // Clean any leaked cross-chat rows from local SQLite first
        let purgedLocal = (try? database.purgeCrossChatFiles(keepingStorageChatID: storageChatID)) ?? 0
        if purgedLocal > 0 {
            importedAny = true
            needsRemoteSelfHeal = true
        }

        // 1. Primary path: pull latest v2 manifest (#folded_manifest_v2) from storageChatID
        var v2Matches = (try? await tdlib.searchDocumentMessages(
            chatID: storageChatID,
            query: FoldedManifestV2.hashtag,
            limit: 5
        )) ?? []

        // Fallback: Telegram server-side hashtag search can lag or return empty on freshly opened private channels!
        // Scan recent channel history directly so an existing channel with a manifest NEVER connects as empty.
        if v2Matches.isEmpty {
            var recent = (try? await tdlib.fetchRecentDocumentMessages(chatID: storageChatID, fromMessageID: 0, limit: 150)) ?? []
            if recent.isEmpty && (try? database.getSyncState(key: "last_manifest_pull")) == nil {
                // One extra hydration retry on brand-new channel connection
                try? await Task.sleep(for: .milliseconds(600))
                recent = (try? await tdlib.fetchRecentDocumentMessages(chatID: storageChatID, fromMessageID: 0, limit: 150)) ?? []
            }
            v2Matches = recent.filter { msg in
                msg.caption.contains(FoldedManifestV2.hashtag)
                    || msg.fileName == FoldedManifestV2.fileName
                    || msg.fileName.hasPrefix("folded_manifest_v2")
            }
        }

        var foundAnyV2Manifest = false
        for docMsg in v2Matches {
            // Fast-path skip: if the newest remote manifest is the EXACT message we already pushed/imported,
            // do NOT re-download, decompress, or hold SQLite write locks!
            if !force, let knownID = lastKnownManifestMsgID, docMsg.messageID == knownID {
                foundAnyV2Manifest = true
                break
            }

            do {
                let localURL = try await tdlib.downloadDocument(
                    chatID: docMsg.chatID,
                    messageID: docMsg.messageID,
                    remoteFileID: docMsg.remoteFileID,
                    priority: 24
                )
                let db = self.database
                let targetChat = self.storageChatID
                let candidateKeys = KeychainVault().loadCandidateDecryptionKeys()
                let (manifestUpdatedAt, hasForeignEntries, changedCount, wasEncryptedEnvelope) = try await Task.detached(priority: .utility) { () throws -> (Int64, Bool, Int, Bool) in
                    let data = try Data(contentsOf: localURL)
                    let isEnc = ManifestCodec.isEncryptedEnvelope(data)
                    let decoded = try ManifestCodec.decodeAny(
                        data,
                        savedMessagesChatID: savedChatID,
                        targetStorageChatID: targetChat,
                        candidateKeys: candidateKeys
                    )
                    let manifest = decoded.manifest
                    let hasForeign = manifest.files.contains { $0.storageChatID != targetChat }
                        || manifest.chunks.contains { $0.chatID != targetChat }
                    let changed = try db.importManifestSnapshot(
                        folders: manifest.folders,
                        files: manifest.files,
                        chunks: manifest.chunks,
                        notes: manifest.notes,
                        attachments: manifest.noteAttachments,
                        tombstones: manifest.tombstones,
                        expectedStorageChatID: targetChat
                    )
                    return (manifest.updatedAt, hasForeign, changed, isEnc)
                }.value

                foundAnyV2Manifest = true
                self.isLockedByEncryptedManifest = false
                if wasEncryptedEnvelope && !self.encryptManifest {
                    self.encryptManifest = true
                    try? database.setSetting(key: "encrypt_manifest", value: "1")
                }
                if let onManifestDecryptionState {
                    await onManifestDecryptionState(false, wasEncryptedEnvelope)
                }
                if hasForeignEntries {
                    needsRemoteSelfHeal = true
                }
                try database.setSyncState(key: "manifest_message_id", value: String(docMsg.messageID))
                try database.setSyncState(key: "last_manifest_pull", value: String(manifestUpdatedAt))
                if changedCount > 0 {
                    importedAny = true
                }
                break
            } catch ManifestCodecError.encryptedManifestKeyRequired,
                    ManifestCodecError.encryptedManifestDecryptionFailed {
                foundAnyV2Manifest = true
                self.isLockedByEncryptedManifest = true
                if let onEncryptedManifestKeyRequired {
                    await onEncryptedManifestKeyRequired()
                }
                // Stop here — do NOT fall back to an older plaintext manifest over a newer encrypted manifest!
                break
            } catch {
                continue
            }
        }

        // 2. Backward compatibility: import & migrate legacy v1 manifest (#folded_manifest, manifest.json)
        //    if no v2 manifest exists yet OR v1 has never been migrated into this local DB.
        let alreadyMigratedV1 = ((try? database.getSyncState(key: "v1_migrated")) == "1")
        if !foundAnyV2Manifest || !alreadyMigratedV1 {
            let migratedV1 = await pullAndMigrateLegacyV1Manifest(savedMessagesChatID: savedChatID)
            if migratedV1 {
                importedAny = true
                // Automatically publish the upgraded v2 manifest (leaving the old v1 message untouched!)
                try? await pushManifestNow()
            }
        }

        // Self-heal a remote manifest that contained cross-chat leaks from an earlier session
        if needsRemoteSelfHeal {
            try? await pushManifestNow()
        }

        if importedAny {
            await registrar.signalChanges()
            if let onFilesUpdated {
                await onFilesUpdated()
            }
        }
        return importedAny
    }

    /// Searches ONLY the active `storageChatID` for a legacy v1 `#folded_manifest` (`manifest.json`),
    /// converts all folders/files/chunks (remapping MTProto message IDs -> TDLib IDs), and imports into SQLite.
    /// Keeps Saved Messages and private channels strictly isolated from one another.
    private func pullAndMigrateLegacyV1Manifest(savedMessagesChatID: Int64) async -> Bool {
        let chatID = storageChatID
        var candidates = (try? await tdlib.searchDocumentMessages(
            chatID: chatID,
            query: FoldedManifestV1.hashtag,
            limit: 10
        )) ?? []

        if candidates.isEmpty {
            let recent = (try? await tdlib.fetchRecentDocumentMessages(chatID: chatID, fromMessageID: 0, limit: 150)) ?? []
            candidates = recent.filter { msg in
                msg.caption.contains(FoldedManifestV1.hashtag) || msg.fileName == FoldedManifestV1.fileName
            }
        }

        for docMsg in candidates {
            // Skip v2 manifests (since `#folded_manifest` is a prefix substring of `#folded_manifest_v2`)
            if docMsg.caption.contains(FoldedManifestV2.hashtag)
                || docMsg.fileName.hasPrefix("folded_manifest_v2") {
                continue
            }
            do {
                let localURL = try await tdlib.downloadDocument(
                    chatID: docMsg.chatID,
                    messageID: docMsg.messageID,
                    remoteFileID: docMsg.remoteFileID,
                    priority: 24
                )
                let data = try Data(contentsOf: localURL)
                let decoded = try ManifestCodec.decodeAny(
                    data,
                    savedMessagesChatID: savedMessagesChatID,
                    targetStorageChatID: storageChatID
                )
                guard decoded.wasMigratedFromV1 else { continue }
                let v2 = decoded.manifest
                try database.importManifestSnapshot(
                    folders: v2.folders,
                    files: v2.files,
                    chunks: v2.chunks,
                    notes: v2.notes,
                    attachments: v2.noteAttachments,
                    expectedStorageChatID: storageChatID
                )
                try database.setSyncState(key: "v1_migrated", value: "1")
                try database.setSyncState(key: "v1_manifest_message_id", value: String(docMsg.messageID))
                try database.setSyncState(key: "last_manifest_pull", value: String(v2.updatedAt))
                return true
            } catch {
                continue
            }
        }
        return false
    }

    /// Low-power periodic crawler that pulls remote manifest updates (for multi-Mac two-way mirrors)
    /// and discovers externally uploaded documents in the Storage Hub.
    public func startBackgroundCrawler() {
        stopBackgroundCrawler()
        crawlerTask = Task(priority: .background) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                if let self {
                    // Pull latest manifest (skips immediately if messageID unchanged) & discover new external files
                    _ = try? await self.pullManifest(force: false)
                    await self.crawlExternalDocumentsOnce()
                }
            }
        }
    }

    public func stopBackgroundCrawler() {
        crawlerTask?.cancel()
        crawlerTask = nil
        remoteRefreshTask?.cancel()
        remoteRefreshTask = nil
    }

    public func crawlExternalDocumentsOnce() async {
        guard storageChatID != 0 else { return }
        guard let messages = try? await tdlib.fetchRecentDocumentMessages(chatID: storageChatID, fromMessageID: 0, limit: 150) else {
            return
        }

        let (knownMessageIDs, tombstonedFileIDs) = (try? database.fetchCrawlerExclusionSets(storageChatID: storageChatID)) ?? ([], [])

        var discoveredAny = false
        for docMsg in messages where !knownMessageIDs.contains(docMsg.messageID) {
            if docMsg.caption.hasPrefix("FOLDED|")
                || docMsg.caption.contains(FoldedManifestV2.hashtag)
                || docMsg.caption.contains(FoldedManifestV1.hashtag)
                || docMsg.fileName.hasPrefix("FOLDED-")
                || docMsg.fileName.hasPrefix("FOLDED_")
                || docMsg.fileName.hasPrefix("commit-")
                || docMsg.fileName.hasPrefix("folded_manifest")
                || docMsg.fileName == FoldedManifestV1.fileName {
                continue
            }
            let name = docMsg.fileName.isEmpty ? "Telegram-\(docMsg.messageID)" : docMsg.fileName
            let fileID = "ext-\(docMsg.chatID)-\(docMsg.messageID)"
            if tombstonedFileIDs.contains(fileID) { continue }
            if (try? database.fetchFile(id: fileID)) != nil { continue }

            let fileRec = FileRecord(
                id: fileID,
                name: name,
                mimeType: docMsg.mimeType.isEmpty ? nil : docMsg.mimeType,
                size: docMsg.fileSize,
                chunkSize: max(docMsg.fileSize, ChunkConstants.standardMaxChunkBytes),
                folderID: nil,
                storageChatID: docMsg.chatID,
                isEncrypted: false,
                isExternal: true,
                createdAt: Int64(docMsg.date),
                updatedAt: Int64(docMsg.date)
            )
            let chunk = ChunkRecord(
                fileID: fileID,
                chatID: docMsg.chatID,
                messageID: docMsg.messageID,
                tdFileID: docMsg.remoteFileID,
                partIndex: 0,
                plainSize: docMsg.fileSize,
                storedSize: docMsg.fileSize
            )
            _ = try? database.saveFile(fileRec, chunks: [chunk])
            discoveredAny = true
        }

        if discoveredAny {
            await registrar.signalChanges()
            if let onFilesUpdated {
                await onFilesUpdated()
            }
        }
    }

    public func hasLegacyV1ManifestInChat() async -> Bool {
        guard storageChatID != 0 else { return false }
        let ids = await tdlib.listLegacyV1ManifestMessageIDs(chatID: storageChatID)
        return !ids.isEmpty
    }

    /// Force-merges any remote updates, purges cross-chat leaks, rebuilds a clean compressed `FoldedManifestV2`
    /// snapshot in Telegram, and (only when explicitly requested by the user) cleans up legacy v1 manifest messages.
    public func rebuildAndUpgradeManifest(deleteLegacyV1: Bool) async throws -> ManifestRebuildReport {
        guard storageChatID != 0 else {
            return ManifestRebuildReport(filesCount: 0, foldersCount: 0, deletedLegacyV1Count: 0)
        }

        _ = try? await pullManifest(force: true)
        _ = try? database.purgeCrossChatFiles(keepingStorageChatID: storageChatID)
        try await pushManifestNow()

        var deletedV1 = 0
        if deleteLegacyV1 {
            let legacyIDs = await tdlib.listLegacyV1ManifestMessageIDs(chatID: storageChatID)
            var verifiedIDs: [Int64] = []
            for mid in legacyIDs {
                if let safety = await tdlib.inspectMessageSafety(chatID: storageChatID, messageID: mid),
                   safety.isMediaOrDocument && !safety.isForwarded {
                    verifiedIDs.append(mid)
                }
            }
            if !verifiedIDs.isEmpty {
                try? await tdlib.deleteMessages(chatID: storageChatID, messageIDs: verifiedIDs)
                deletedV1 = verifiedIDs.count
            }
        }

        let snap = (try? database.exportFullSnapshot(storageChatID: storageChatID))
        await registrar.signalChanges()
        if let onFilesUpdated {
            await onFilesUpdated()
        }
        return ManifestRebuildReport(
            filesCount: snap?.files.count ?? 0,
            foldersCount: snap?.folders.count ?? 0,
            deletedLegacyV1Count: deletedV1
        )
    }
}

// MARK: - Crash-Resumable Cloud Storage Maintenance Engine

public enum MaintenanceStepPhase: String, Sendable, Equatable {
    case idle
    case inspecting
    case downloading
    case uploading
    case committing
    case waitingNetwork
    case waitingFloodLimit
}

public struct MaintenanceProgressSnapshot: Sendable, Equatable {
    public let job: MaintenanceJobRecord
    public let currentFileName: String?
    public let currentPhase: MaintenanceStepPhase
    public let currentFileFraction: Double
    public let statusDetail: String?

    public var isRunningOrWaiting: Bool {
        job.status == .running || job.status == .waitingNetwork
    }

    public var isPausedOrInterrupted: Bool {
        job.status == .paused
    }
}

/// Executes long-running cloud storage transformations (bulk encrypt, bulk decrypt, format unification)
/// with per-file SQLite checkpointing, crash/power-loss recovery, NWPathMonitor offline auto-resume,
/// Telegram FloodWait backoff, sleep prevention, mirror pausing, and strict non-interference with
/// user text messages, forwarded posts, and personal captions.
public actor CloudMaintenanceEngine {
    private let database: DatabaseManager
    private let tdlib: TDLibService
    private let transferEngine: TransferEngine
    private let manifestSync: ManifestSyncService
    private let cacheManager: CacheManager
    private let registrar: FileProviderRegistrar
    private let paths: AppPaths

    private var storageChatID: Int64 = 0
    private var workerTask: Task<Void, Never>?
    private var activeSnapshot: MaintenanceProgressSnapshot?
    private var onProgressChanged: (@Sendable (MaintenanceProgressSnapshot?) async -> Void)?
    private var onPauseMirrors: (@Sendable () async -> Void)?
    private var onResumeMirrors: (@Sendable () async -> Void)?
    private var onMaintenanceCompleted: (@Sendable (MaintenanceJobRecord, String?) async -> Void)?

    private var pathMonitor: NWPathMonitor?
    private var isNetworkReachable: Bool = true
    private var sleepAssertion: NSObjectProtocol?

    public init(
        database: DatabaseManager,
        tdlib: TDLibService,
        transferEngine: TransferEngine,
        manifestSync: ManifestSyncService,
        cacheManager: CacheManager,
        registrar: FileProviderRegistrar,
        paths: AppPaths
    ) {
        self.database = database
        self.tdlib = tdlib
        self.transferEngine = transferEngine
        self.manifestSync = manifestSync
        self.cacheManager = cacheManager
        self.registrar = registrar
        self.paths = paths
    }

    public func configure(
        storageChatID: Int64,
        onProgressChanged: @escaping @Sendable (MaintenanceProgressSnapshot?) async -> Void,
        onPauseMirrors: @escaping @Sendable () async -> Void,
        onResumeMirrors: @escaping @Sendable () async -> Void,
        onMaintenanceCompleted: @escaping @Sendable (MaintenanceJobRecord, String?) async -> Void
    ) {
        self.storageChatID = storageChatID
        self.onProgressChanged = onProgressChanged
        self.onPauseMirrors = onPauseMirrors
        self.onResumeMirrors = onResumeMirrors
        self.onMaintenanceCompleted = onMaintenanceCompleted
        startNetworkMonitorIfNeeded()
    }

    public func currentSnapshot() -> MaintenanceProgressSnapshot? {
        activeSnapshot
    }

    public func isActive() -> Bool {
        activeSnapshot?.isRunningOrWaiting == true
    }

    /// Called on startup after workspace activation: recovers any interrupted/paused job cleanly
    /// without automatically consuming bandwidth, presenting a one-click Resume banner to the user.
    public func recoverOnStartup() async {
        cleanupTempMaintenanceFiles()
        guard let recovered = try? database.recoverInterruptedMaintenanceJob() else {
            activeSnapshot = nil
            await emitSnapshot(nil)
            return
        }
        // Ignore stale job belonging to a different storage chat
        if storageChatID != 0 && recovered.storageChatID != storageChatID {
            try? database.deleteMaintenanceJob(jobID: recovered.id)
            activeSnapshot = nil
            await emitSnapshot(nil)
            return
        }
        if recovered.status == .completed || recovered.status == .cancelled {
            await flushPendingDeletesWithManifest(job: recovered)
            try? database.deleteMaintenanceJob(jobID: recovered.id)
            activeSnapshot = nil
            await emitSnapshot(nil)
            return
        }
        let snap = MaintenanceProgressSnapshot(
            job: recovered,
            currentFileName: nil,
            currentPhase: .idle,
            currentFileFraction: 0,
            statusDetail: nil
        )
        activeSnapshot = snap
        await emitSnapshot(snap)
    }

    public func startJob(
        operation: MaintenanceOperation,
        options: MaintenanceOptions,
        files: [FileRecord]
    ) async throws {
        guard storageChatID != 0 else { return }
        guard workerTask == nil else { return }
        guard !files.isEmpty else { return }

        let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
        let now = Int64(Date().timeIntervalSince1970)
        let job = MaintenanceJobRecord(
            operation: operation,
            status: .running,
            options: options,
            storageChatID: storageChatID,
            totalFiles: files.count,
            totalBytes: totalBytes,
            wasInterrupted: false,
            createdAt: now,
            updatedAt: now
        )
        let items = files.map { file in
            MaintenanceJobItemRecord(
                jobID: job.id,
                fileID: file.id,
                fileName: file.name,
                fileSize: file.size,
                status: .pending,
                updatedAt: now
            )
        }
        try database.createMaintenanceJob(job, items: items)
        await launchWorker(for: job)
    }

    public func resumeJob() async {
        guard workerTask == nil else { return }
        guard var job = try? database.fetchActiveMaintenanceJob() else { return }
        guard job.status == .paused || job.status == .waitingNetwork || job.status == .failed else { return }

        try? database.resetInProgressMaintenanceItems(jobID: job.id)
        try? database.updateMaintenanceJobStatus(jobID: job.id, status: .running, lastError: nil, wasInterrupted: false)
        job.status = .running
        job.wasInterrupted = false
        job.lastError = nil
        await launchWorker(for: job)
    }

    /// Resets any `failed` items back to `pending` and resumes execution (critical for completing key rotation cleanly).
    public func retryFailedItems() async {
        guard workerTask == nil else { return }
        guard let job = try? database.fetchActiveMaintenanceJob() else { return }
        let retried = (try? database.retryFailedMaintenanceItems(jobID: job.id)) ?? 0
        guard retried > 0 else {
            await resumeJob()
            return
        }
        await resumeJob()
    }

    public func pauseJob() async {
        let runningTask = workerTask
        workerTask = nil
        runningTask?.cancel()
        _ = await runningTask?.value

        releaseSleepAssertion()
        cleanupTempMaintenanceFiles()

        if var job = try? database.fetchActiveMaintenanceJob() {
            try? database.resetInProgressMaintenanceItems(jobID: job.id)
            // Persist manifest & drain safely verified old chunks for items already finished before pause
            await flushPendingDeletesWithManifest(job: job)
            await registrar.signalChanges()
            try? database.updateMaintenanceJobStatus(jobID: job.id, status: .paused, lastError: nil, wasInterrupted: false)
            if let refreshed = try? database.fetchActiveMaintenanceJob() {
                job = refreshed
            } else {
                job.status = .paused
            }
            let snap = MaintenanceProgressSnapshot(
                job: job,
                currentFileName: nil,
                currentPhase: .idle,
                currentFileFraction: 0,
                statusDetail: nil
            )
            activeSnapshot = snap
            await emitSnapshot(snap)
        }

        if let onResumeMirrors {
            await onResumeMirrors()
        }
    }

    public func cancelJob() async {
        let runningTask = workerTask
        workerTask = nil
        runningTask?.cancel()
        _ = await runningTask?.value

        releaseSleepAssertion()
        cleanupTempMaintenanceFiles()

        if let job = try? database.fetchActiveMaintenanceJob() {
            try? database.resetInProgressMaintenanceItems(jobID: job.id)
            // Unconditionally archive the staged rotation key into the append-only retired ring
            // before deleting pendingRotationKey so even an in-flight rotated file NEVER loses its key!
            if job.operation == .rotateKey {
                let vault = KeychainVault()
                if let staged = vault.loadPendingRotationKey() {
                    try? vault.archiveKeyToRetiredRing(staged)
                }
                vault.deletePendingRotationKey()
            }
            // Always commit manifest for work ALREADY completed so zero finished files are lost!
            await flushPendingDeletesWithManifest(job: job)
            try? database.deleteMaintenanceJob(jobID: job.id)
        }

        activeSnapshot = nil
        await emitSnapshot(nil)
        if let onResumeMirrors {
            await onResumeMirrors()
        }
    }

    /// Invoked on `applicationShouldTerminate` so the app shuts down cleanly within its timeout
    /// while preserving the exact SQLite checkpoint for seamless resume on next launch.
    public func shutdownForAppTermination() async {
        let runningTask = workerTask
        workerTask = nil
        runningTask?.cancel()
        _ = await runningTask?.value

        releaseSleepAssertion()
        pathMonitor?.cancel()
        pathMonitor = nil
        cleanupTempMaintenanceFiles()

        if let job = try? database.fetchActiveMaintenanceJob(),
           job.status == .running || job.status == .waitingNetwork {
            try? database.resetInProgressMaintenanceItems(jobID: job.id)
            try? database.updateMaintenanceJobStatus(jobID: job.id, status: .paused, lastError: nil, wasInterrupted: true)
        }
    }

    // MARK: - Core Worker Loop

    private func launchWorker(for initialJob: MaintenanceJobRecord) async {
        if let onPauseMirrors {
            await onPauseMirrors()
        }
        acquireSleepAssertion()

        let initialSnap = MaintenanceProgressSnapshot(
            job: initialJob,
            currentFileName: nil,
            currentPhase: .inspecting,
            currentFileFraction: 0,
            statusDetail: nil
        )
        activeSnapshot = initialSnap
        await emitSnapshot(initialSnap)

        workerTask = Task(priority: .utility) { [weak self] in
            await self?.runLoop(jobID: initialJob.id)
        }
    }

    private func runLoop(jobID: String) async {
        var processedSinceManifestCommit = 0
        var lastCommitAt = Date()
        var networkRetryAttempt = 0

        defer {
            releaseSleepAssertion()
            cleanupTempMaintenanceFiles()
            workerTask = nil
        }

        while !Task.isCancelled {
            guard let job = try? database.fetchActiveMaintenanceJob(jobID: jobID) else {
                activeSnapshot = nil
                await emitSnapshot(nil)
                if let onResumeMirrors { await onResumeMirrors() }
                return
            }

            // Wait cleanly whenever macOS reports no internet connectivity
            if !isNetworkReachable {
                try? database.updateMaintenanceJobStatus(jobID: jobID, status: .waitingNetwork, lastError: nil, wasInterrupted: false)
                var waitingJob = job
                waitingJob.status = .waitingNetwork
                await emitSnapshot(MaintenanceProgressSnapshot(
                    job: waitingJob,
                    currentFileName: nil,
                    currentPhase: .waitingNetwork,
                    currentFileFraction: 0,
                    statusDetail: L10n.tr("maint.waitingNetwork")
                ))
                let waitSecs = StorageMaintenancePolicy.nextBackoffSeconds(attempt: networkRetryAttempt)
                networkRetryAttempt += 1
                try? await Task.sleep(for: .seconds(waitSecs))
                continue
            }

            if job.status == .waitingNetwork {
                try? database.updateMaintenanceJobStatus(jobID: jobID, status: .running, lastError: nil, wasInterrupted: false)
                networkRetryAttempt = 0
            }

            guard let item = try? database.claimNextPendingMaintenanceItem(jobID: jobID) else {
                // Before finalizing a key rotation:
                // 1) Catch any encrypted files that were uploaded while rotation was paused!
                // 2) NEVER promote the new key if any encrypted files failed rotation — pause so user can retry!
                var rotatedRecoveryKey: String? = nil
                if job.operation == .rotateKey {
                    let newlyAdded = (try? database.enqueueUnqueuedEncryptedFilesForRotation(
                        jobID: jobID,
                        storageChatID: job.storageChatID
                    )) ?? 0
                    if newlyAdded > 0 {
                        continue
                    }

                    let counts = (try? database.listMaintenanceItemCounts(jobID: jobID))
                        ?? (done: 0, skipped: 0, failed: max(1, job.failedFiles), inProgress: 0, pending: 0)
                    if !StorageMaintenancePolicy.canPromoteRotatedKey(
                        pendingCount: counts.pending + counts.inProgress,
                        failedCount: counts.failed,
                        unrotatedNewEncryptedCount: 0
                    ) {
                        await flushPendingDeletesWithManifest(job: job)
                        let blockedMsg = L10n.tr("maint.err.rotateBlockedByFailures", Int64(counts.failed))
                        try? database.updateMaintenanceJobStatus(jobID: jobID, status: .paused, lastError: blockedMsg, wasInterrupted: false)
                        if let pausedJob = try? database.fetchActiveMaintenanceJob(jobID: jobID) {
                            let snap = MaintenanceProgressSnapshot(
                                job: pausedJob,
                                currentFileName: nil,
                                currentPhase: .idle,
                                currentFileFraction: 0,
                                statusDetail: blockedMsg
                            )
                            activeSnapshot = snap
                            await emitSnapshot(snap)
                        }
                        if let onResumeMirrors { await onResumeMirrors() }
                        return
                    }

                    let vault = KeychainVault()
                    if let newActiveKey = try? vault.promotePendingRotationKeyToActive() {
                        let encEnabled = ((try? database.getSetting(key: "e2ee_enabled")) == "1")
                        await transferEngine.updateEncryption(enabled: encEnabled, masterKey: newActiveKey)
                        rotatedRecoveryKey = KeychainVault.exportRecoveryKey(newActiveKey)
                    }
                }

                // Flush final manifest v2 & safe deferred old-chunk cleanup.
                var doneJob = job
                await emitSnapshot(MaintenanceProgressSnapshot(
                    job: doneJob,
                    currentFileName: nil,
                    currentPhase: .committing,
                    currentFileFraction: 1.0,
                    statusDetail: L10n.tr("maint.committingManifest")
                ))
                await flushPendingDeletesWithManifest(job: doneJob)
                try? database.updateMaintenanceJobStatus(jobID: jobID, status: .completed, lastError: nil, wasInterrupted: false)
                if let refreshed = try? database.fetchActiveMaintenanceJob(jobID: jobID) {
                    doneJob = refreshed
                } else {
                    doneJob.status = .completed
                }
                try? database.deleteMaintenanceJob(jobID: jobID)
                activeSnapshot = nil
                await emitSnapshot(nil)
                await registrar.signalChanges()
                if let onResumeMirrors { await onResumeMirrors() }
                if let onMaintenanceCompleted { await onMaintenanceCompleted(doneJob, rotatedRecoveryKey) }
                return
            }

            do {
                let outcome = try await processSingleItem(item: item, job: job)
                networkRetryAttempt = 0

                let updatedJob = (try? database.completeMaintenanceItem(
                    jobID: jobID,
                    fileID: item.fileID,
                    status: outcome.status,
                    errorMessage: outcome.errorMessage
                )) ?? job

                if outcome.status == .done {
                    processedSinceManifestCommit += 1
                }

                await emitSnapshot(MaintenanceProgressSnapshot(
                    job: updatedJob,
                    currentFileName: item.fileName,
                    currentPhase: .inspecting,
                    currentFileFraction: 1.0,
                    statusDetail: nil
                ))

                // Periodic manifest v2 checkpoint + safe cleanup every 10 files or 30 seconds
                if processedSinceManifestCommit >= 10 || (processedSinceManifestCommit > 0 && Date().timeIntervalSince(lastCommitAt) >= 30) {
                    await emitSnapshot(MaintenanceProgressSnapshot(
                        job: updatedJob,
                        currentFileName: nil,
                        currentPhase: .committing,
                        currentFileFraction: 1.0,
                        statusDetail: L10n.tr("maint.committingManifest")
                    ))
                    await flushPendingDeletesWithManifest(job: updatedJob)
                    processedSinceManifestCommit = 0
                    lastCommitAt = Date()
                }

                // Gentle Telegram rate-limit pacing between files (350ms)
                try? await Task.sleep(for: .milliseconds(350))
            } catch is CancellationError {
                try? database.resetInProgressMaintenanceItems(jobID: jobID)
                return
            } catch {
                // If workerTask was cancelled (Pause / Cancel / Quit) and TDLib or FileManager threw a wrapped error,
                // treat it strictly as cancellation so the item stays `.pending` and is NEVER falsely marked `.failed`!
                if Task.isCancelled {
                    try? database.resetInProgressMaintenanceItems(jobID: jobID)
                    return
                }
                let msg = error.localizedDescription

                // 1. Handle Telegram FLOOD_WAIT cleanly with live countdown & retry same file!
                if let floodSecs = StorageMaintenancePolicy.parseFloodWaitSeconds(from: msg) {
                    try? database.resetInProgressMaintenanceItems(jobID: jobID)
                    for remaining in stride(from: floodSecs, through: 1, by: -1) {
                        if Task.isCancelled { return }
                        await emitSnapshot(MaintenanceProgressSnapshot(
                            job: job,
                            currentFileName: item.fileName,
                            currentPhase: .waitingFloodLimit,
                            currentFileFraction: 0,
                            statusDetail: L10n.tr("maint.floodWait", Int64(remaining))
                        ))
                        try? await Task.sleep(for: .seconds(1))
                    }
                    continue
                }

                // 2. Handle transient network drop cleanly -> enter waitingNetwork & retry automatically!
                if !isNetworkReachable || StorageMaintenancePolicy.isTransientNetworkError(msg) {
                    try? database.resetInProgressMaintenanceItems(jobID: jobID)
                    try? database.updateMaintenanceJobStatus(jobID: jobID, status: .waitingNetwork, lastError: msg, wasInterrupted: false)
                    var waitingJob = job
                    waitingJob.status = .waitingNetwork
                    waitingJob.lastError = msg
                    await emitSnapshot(MaintenanceProgressSnapshot(
                        job: waitingJob,
                        currentFileName: item.fileName,
                        currentPhase: .waitingNetwork,
                        currentFileFraction: 0,
                        statusDetail: L10n.tr("maint.waitingNetwork")
                    ))
                    let backoff = StorageMaintenancePolicy.nextBackoffSeconds(attempt: networkRetryAttempt)
                    networkRetryAttempt += 1
                    try? await Task.sleep(for: .seconds(backoff))
                    continue
                }

                // 3. Insufficient Mac SSD space -> cleanly AUTO-PAUSE job (preserving item as pending + flushing manifest!)
                if Self.isDiskFullError(error) {
                    try? database.resetInProgressMaintenanceItems(jobID: jobID)
                    await flushPendingDeletesWithManifest(job: job)
                    let friendlyMsg: String
                    if let diskErr = error as? MaintenanceDiskError {
                        friendlyMsg = diskErr.localizedDescription
                    } else {
                        let availStr = ByteCountFormatter.string(
                            fromByteCount: DiskSpaceGuard.availableBytes(at: paths.tempDirectory) ?? 0,
                            countStyle: .file
                        )
                        let needStr = ByteCountFormatter.string(
                            fromByteCount: max(item.fileSize, DiskSpaceGuard.safetyHeadroomBytes),
                            countStyle: .file
                        )
                        friendlyMsg = L10n.tr("maint.err.lowDiskAutoPause", needStr, availStr)
                    }
                    try? database.updateMaintenanceJobStatus(jobID: jobID, status: .paused, lastError: friendlyMsg, wasInterrupted: false)
                    if let pausedJob = try? database.fetchActiveMaintenanceJob(jobID: jobID) {
                        let snap = MaintenanceProgressSnapshot(
                            job: pausedJob,
                            currentFileName: item.fileName,
                            currentPhase: .idle,
                            currentFileFraction: 0,
                            statusDetail: friendlyMsg
                        )
                        activeSnapshot = snap
                        await emitSnapshot(snap)
                    }
                    if let onResumeMirrors { await onResumeMirrors() }
                    return
                }

                // 4. Fatal missing encryption key -> pause entire job immediately so user can import key!
                if error is KeychainVaultError {
                    try? database.resetInProgressMaintenanceItems(jobID: jobID)
                    try? database.updateMaintenanceJobStatus(jobID: jobID, status: .paused, lastError: msg, wasInterrupted: false)
                    if let pausedJob = try? database.fetchActiveMaintenanceJob(jobID: jobID) {
                        let snap = MaintenanceProgressSnapshot(
                            job: pausedJob,
                            currentFileName: nil,
                            currentPhase: .idle,
                            currentFileFraction: 0,
                            statusDetail: msg
                        )
                        activeSnapshot = snap
                        await emitSnapshot(snap)
                    }
                    if let onResumeMirrors { await onResumeMirrors() }
                    return
                }

                // 4. Per-file non-transient error (e.g., deleted upstream or corrupt file) -> mark failed and keep going!
                let updatedJob = (try? database.completeMaintenanceItem(
                    jobID: jobID,
                    fileID: item.fileID,
                    status: .failed,
                    errorMessage: msg
                )) ?? job
                await emitSnapshot(MaintenanceProgressSnapshot(
                    job: updatedJob,
                    currentFileName: item.fileName,
                    currentPhase: .inspecting,
                    currentFileFraction: 0,
                    statusDetail: msg
                ))
            }
        }
    }

    private func processSingleItem(
        item: MaintenanceJobItemRecord,
        job: MaintenanceJobRecord
    ) async throws -> (status: MaintenanceItemStatus, errorMessage: String?) {
        guard let file = try database.fetchFile(id: item.fileID), file.deletedAt == nil else {
            return (.skipped, nil)
        }

        let existingChunks = try database.fetchChunks(fileID: file.id).sorted { $0.partIndex < $1.partIndex }
        guard !existingChunks.isEmpty else {
            return (.skipped, nil)
        }

        // Re-check idempotency (in case file was already converted by another Mac or before pause/resume)
        switch job.operation {
        case .encryptAll:
            if file.isEncrypted { return (.skipped, nil) }
        case .decryptAll:
            if !file.isEncrypted { return (.skipped, nil) }
        case .rotateKey:
            if !file.isEncrypted { return (.skipped, nil) }
        case .reformatStorage:
            if StorageMaintenancePolicy.isAlreadyNormalizedForReformat(
                file: file,
                chunkCount: existingChunks.count,
                options: job.options
            ) {
                return (.skipped, nil)
            }
        }

        // Step 1: Safety inspection on every Telegram chunk message — protects user texts & forwarded posts!
        await emitSnapshot(MaintenanceProgressSnapshot(
            job: job,
            currentFileName: file.name,
            currentPhase: .inspecting,
            currentFileFraction: 0.05,
            statusDetail: nil
        ))
        var safetyInfos: [TelegramMessageSafetyInfo] = []
        safetyInfos.reserveCapacity(existingChunks.count)
        for chunk in existingChunks {
            try Task.checkCancellation()
            if let info = await tdlib.inspectMessageSafety(chatID: chunk.chatID, messageID: chunk.messageID) {
                safetyInfos.append(info)
            }
        }
        if !safetyInfos.isEmpty && !StorageMaintenancePolicy.canModifyFile(chunkSafetyList: safetyInfos) {
            // Protected forwarded message or non-file text message -> strictly skip!
            return (.skipped, L10n.tr("maint.skippedProtected"))
        }

        // Step 2: Download & decrypt/reassemble plaintext into isolated temp staging file
        let stagingURL = paths.tempDirectory.appendingPathComponent("maint-\(UUID().uuidString).bin", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: stagingURL) }

        let targetEncrypt: Bool
        switch job.operation {
        case .encryptAll, .rotateKey: targetEncrypt = true
        case .decryptAll: targetEncrypt = false
        case .reformatStorage: targetEncrypt = job.options.applyEncryption
        }

        let activeKey: SymmetricKey?
        if job.operation == .rotateKey {
            activeKey = KeychainVault().loadPendingRotationKey()
        } else if targetEncrypt {
            activeKey = try? KeychainVault().loadMasterKey()
        } else {
            activeKey = nil
        }
        if targetEncrypt && activeKey == nil {
            throw KeychainVaultError.keyNotFound
        }

        // Step 1b: Peak SSD preflight covering BOTH download AND re-chunking/encryption upload
        try Task.checkCancellation()
        try await transferEngine.ensureMaintenanceDiskHeadroom(
            for: file,
            existingChunks: existingChunks,
            targetChunkSize: job.options.targetChunkSize,
            willEncrypt: targetEncrypt
        )

        try Task.checkCancellation()
        _ = try await transferEngine.downloadFileForMaintenance(file: file, destinationURL: stagingURL) { [weak self] done, total in
            let frac = total > 0 ? min(0.5, (Double(done) / Double(total)) * 0.5) : 0.25
            Task(priority: .utility) { [weak self] in
                await self?.emitFileProgress(job: job, fileName: file.name, phase: .downloading, fraction: frac)
            }
        }

        // Step 3: Upload uniform Folded v2 chunks (encrypted or plaintext) bound to same file.id
        try Task.checkCancellation()
        let uploaded = try await transferEngine.uploadTransformedFileChunks(
            sourceURL: stagingURL,
            fileID: file.id,
            storageChatID: job.storageChatID,
            targetChunkSize: job.options.targetChunkSize,
            encrypt: targetEncrypt,
            masterKey: activeKey
        ) { [weak self] done, total in
            let frac = 0.5 + (total > 0 ? min(0.48, (Double(done) / Double(total)) * 0.48) : 0.25)
            Task(priority: .utility) { [weak self] in
                await self?.emitFileProgress(job: job, fileName: file.name, phase: .uploading, fraction: frac)
            }
        }

        // Step 4: Atomically update SQLite `files` + `chunks` in-place (preserving live folders, names, versions, canonicalRootID!)
        //         with optimistic concurrency guard against concurrent Finder / multi-Mac edits or trashing!
        try Task.checkCancellation()
        let expectedOldIDs = Set(existingChunks.map(\.messageID))
        let oldChunks: [ChunkRecord]
        do {
            oldChunks = try database.replaceFileChunksInPlace(
                fileID: file.id,
                newChunks: uploaded.chunks,
                newChunkSize: job.options.targetChunkSize,
                newSHA256: uploaded.sha256,
                isEncrypted: targetEncrypt,
                encryptionVersion: targetEncrypt ? 1 : 0,
                fileSaltHex: uploaded.fileSaltHex,
                clearExternalFlag: true,
                expectedOldMessageIDs: expectedOldIDs
            )
        } catch is DatabaseManager.MaintenanceCommitConflictError {
            // File was concurrently trashed/deleted or already re-chunked by another Mac while in-flight:
            // roll back our newly uploaded chunks cleanly so zero orphan Telegram messages remain!
            let orphanMsgIDs = uploaded.chunks.map(\.messageID).filter { $0 != 0 }
            if !orphanMsgIDs.isEmpty {
                try? await tdlib.deleteMessages(chatID: job.storageChatID, messageIDs: orphanMsgIDs)
            }
            return (.skipped, nil)
        }

        // Invalidate stale local SSD cache entry for this file so next open fetches cleanly
        await cacheManager.removeCachedFile(fileID: file.id)

        // Queue old chunk messages for safe deferred deletion AFTER manifest v2 commits to Telegram!
        let pendingEntries = oldChunks.map { chunk in
            MaintenancePendingDelete(
                chatID: chunk.chatID,
                messageID: chunk.messageID,
                isExternal: file.isExternal
            )
        }
        try? database.enqueueMaintenancePendingDeletes(jobID: job.id, entries: pendingEntries)
        return (.done, nil)
    }

    /// Publishes an updated `FoldedManifestV2` to Telegram FIRST; ONLY after Telegram confirms the new manifest,
    /// deletes unreferenced old chunk messages that pass EVERY single safety gate (never texts, never forwards,
    /// never personal captions, never refcounted chunks, and external originals only with explicit opt-in!).
    private func flushPendingDeletesWithManifest(job: MaintenanceJobRecord) async {
        do {
            try await manifestSync.pushManifestNow()
        } catch {
            // Manifest failed to push (e.g. offline) -> DO NOT delete any old Telegram chunk messages!
            return
        }

        let pending = (try? database.listMaintenancePendingDeletes(jobID: job.id)) ?? []
        guard !pending.isEmpty else { return }

        var groupedToDelete: [Int64: [Int64]] = [:]
        var handled: [MaintenancePendingDelete] = []

        for entry in pending {
            let refCount = (try? database.countChunkReferences(chatID: entry.chatID, messageID: entry.messageID)) ?? 1
            if refCount > 0 {
                // Still referenced by another file or historical version -> keep intact & clear from queue
                handled.append(entry)
                continue
            }
            guard let safety = await tdlib.inspectMessageSafety(chatID: entry.chatID, messageID: entry.messageID) else {
                handled.append(entry)
                continue
            }
            let canDelete = StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
                info: safety,
                isExternalFile: entry.isExternal,
                allowDeleteExternalOriginals: job.options.deleteExternalOriginals,
                remainingChunkRefCount: refCount,
                manifestCommitted: true
            )
            if canDelete {
                groupedToDelete[entry.chatID, default: []].append(entry.messageID)
            }
            handled.append(entry)
        }

        for (chatID, msgIDs) in groupedToDelete where !msgIDs.isEmpty {
            // Batch in groups of 50 to avoid large single-RPC limits
            for start in stride(from: 0, to: msgIDs.count, by: 50) {
                let slice = Array(msgIDs[start..<min(start + 50, msgIDs.count)])
                try? await tdlib.deleteMessages(chatID: chatID, messageIDs: slice)
            }
        }

        try? database.clearMaintenancePendingDeletes(jobID: job.id, entries: handled)
    }

    // MARK: - Helpers (Progress, Sleep Assertion, Network Monitor, Temp Sweep)

    private var lastProgressEmitAt: CFAbsoluteTime = 0

    private func emitFileProgress(
        job: MaintenanceJobRecord,
        fileName: String,
        phase: MaintenanceStepPhase,
        fraction: Double
    ) async {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastProgressEmitAt >= 0.25 else { return }
        lastProgressEmitAt = now
        let snap = MaintenanceProgressSnapshot(
            job: job,
            currentFileName: fileName,
            currentPhase: phase,
            currentFileFraction: fraction,
            statusDetail: nil
        )
        activeSnapshot = snap
        if let onProgressChanged {
            await onProgressChanged(snap)
        }
    }

    private func emitSnapshot(_ snap: MaintenanceProgressSnapshot?) async {
        activeSnapshot = snap
        lastProgressEmitAt = CFAbsoluteTimeGetCurrent()
        if let onProgressChanged {
            await onProgressChanged(snap)
        }
    }

    private func startNetworkMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = (path.status == .satisfied)
            Task { [weak self] in
                await self?.setNetworkReachable(reachable)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.folded.cloud.maint.network", qos: .utility))
        self.pathMonitor = monitor
    }

    private func setNetworkReachable(_ reachable: Bool) {
        self.isNetworkReachable = reachable
    }

    private func acquireSleepAssertion() {
        guard sleepAssertion == nil else { return }
        sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "Folded Cloud storage maintenance in progress"
        )
    }

    private func releaseSleepAssertion() {
        if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
    }

    private func cleanupTempMaintenanceFiles() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: paths.tempDirectory, includingPropertiesForKeys: nil) else { return }
        for url in items where url.lastPathComponent.hasPrefix("maint-") {
            try? fm.removeItem(at: url)
        }
    }

    private static func isDiskFullError(_ error: Error) -> Bool {
        if error is MaintenanceDiskError { return true }
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return true }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return true }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) { return true }
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return true }
        return false
    }
}

