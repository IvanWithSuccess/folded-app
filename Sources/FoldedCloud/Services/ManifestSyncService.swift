import FoldedCore
import Foundation

public actor ManifestSyncService {
    private let database: DatabaseManager
    private let tdlib: TDLibService
    private let registrar: FileProviderRegistrar
    private let paths: AppPaths

    private var storageChatID: Int64 = 0
    private var debounceTask: Task<Void, Never>?
    private var remoteRefreshTask: Task<Void, Never>?
    private var crawlerTask: Task<Void, Never>?
    private var isSyncing: Bool = false
    private var hasPendingPush: Bool = false
    private var onFilesUpdated: (@Sendable () async -> Void)?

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

    public func setStorageChatID(_ chatID: Int64, onFilesUpdated: (@Sendable () async -> Void)? = nil) {
        self.storageChatID = chatID
        if let onFilesUpdated {
            self.onFilesUpdated = onFilesUpdated
        }
        try? database.setSyncState(key: "storage_chat_id", value: String(chatID))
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
                    let mergedChanges = (try? await Task.detached(priority: .utility) { () -> Int in
                        let data = try Data(contentsOf: localURL)
                        let decoded = try ManifestCodec.decodeAny(
                            data,
                            savedMessagesChatID: savedChatID,
                            targetStorageChatID: targetChat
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
                    }.value) ?? 0
                    if mergedChanges > 0 {
                        await registrar.scheduleSignalChanges()
                        if let onFilesUpdated {
                            Task(priority: .utility) { await onFilesUpdated() }
                        }
                    }
                }
            }
        }

        let manifestURL = paths.rootDirectory.appendingPathComponent(FoldedManifestV2.fileName)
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
            let compressed = try ManifestCodec.encodeCompressed(manifest)
            // Store manifest persistently (atomic overwrite) so TDLib can safely finish/retry uploads across restarts
            try compressed.write(to: manifestURL, options: .atomic)
            return manifest.updatedAt
        }.value

        let uploaded = try await tdlib.uploadDocument(
            chatID: storageChatID,
            localURL: manifestURL,
            caption: "\(FoldedManifestV2.hashtag) updated=\(manifestUpdatedAt)"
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
                let (manifestUpdatedAt, hasForeignEntries, changedCount) = try await Task.detached(priority: .utility) { () throws -> (Int64, Bool, Int) in
                    let data = try Data(contentsOf: localURL)
                    let decoded = try ManifestCodec.decodeAny(
                        data,
                        savedMessagesChatID: savedChatID,
                        targetStorageChatID: targetChat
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
                    return (manifest.updatedAt, hasForeign, changed)
                }.value

                foundAnyV2Manifest = true
                if hasForeignEntries {
                    needsRemoteSelfHeal = true
                }
                try database.setSyncState(key: "manifest_message_id", value: String(docMsg.messageID))
                try database.setSyncState(key: "last_manifest_pull", value: String(manifestUpdatedAt))
                if changedCount > 0 {
                    importedAny = true
                }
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

        let existingChunks = (try? database.exportFullSnapshot().chunks) ?? []
        let knownMessageIDs = Set(existingChunks.map(\.messageID))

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
            try? database.saveFile(fileRec, chunks: [chunk])
            discoveredAny = true
        }

        if discoveredAny {
            await registrar.signalChanges()
            if let onFilesUpdated {
                await onFilesUpdated()
            }
        }
    }
}

