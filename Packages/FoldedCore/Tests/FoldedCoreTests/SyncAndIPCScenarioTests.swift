import Foundation
import Testing
@testable import FoldedCore

@Suite("Manifest Sync, IPC & Host Liveness Scenario Tests")
struct SyncAndIPCScenarioTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-sync-scenarios-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Manifest Codec & Snapshot Sync Scenarios

    @Test("ManifestCodec: zlib round-trip, uncompressed JSON fallback, unsupported version rejection")
    func testManifestCodecEdgeCases() throws {
        let manifest = FoldedManifestV2(
            storageChatID: 42,
            folders: [FolderRecord(id: "f1", name: "Docs")],
            files: [FileRecord(id: "file1", name: "spec.md", size: 512, chunkSize: 1_900_000_000, folderID: "f1", storageChatID: 42)],
            chunks: [ChunkRecord(fileID: "file1", chatID: 42, messageID: 100, partIndex: 0, plainSize: 512, storedSize: 512)],
            notes: [],
            noteAttachments: []
        )

        // Compressed zlib round-trip
        let compressed = try ManifestCodec.encodeCompressed(manifest)
        let decoded = try ManifestCodec.decodeCompressed(compressed)
        #expect(decoded == manifest)

        // Uncompressed JSON fallback
        let rawJSON = try JSONEncoder().encode(manifest)
        let decodedFromJSON = try ManifestCodec.decodeCompressed(rawJSON)
        #expect(decodedFromJSON == manifest)

        // Unsupported version (v99) rejected
        let badManifest = FoldedManifestV2(
            version: 99,
            storageChatID: 42,
            folders: [],
            files: [],
            chunks: [],
            notes: [],
            noteAttachments: []
        )
        let badEncoded = try ManifestCodec.encodeCompressed(badManifest)
        #expect(throws: ManifestCodecError.self) {
            _ = try ManifestCodec.decodeCompressed(badEncoded)
        }
    }

    @Test("Manifest import: deep reversed folders, orphan promotion, LWW conflict resolution, and logout purge")
    func testManifestSyncExportPurgeReimport() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("sync.sqlite"))

        // Build a 4-level folder chain in REVERSE order + an orphan folder + an orphan file
        let f1 = FolderRecord(id: "L1", name: "Root", parentID: nil, updatedAt: 100)
        let f2 = FolderRecord(id: "L2", name: "Sub1", parentID: "L1", updatedAt: 100)
        let f3 = FolderRecord(id: "L3", name: "Sub2", parentID: "L2", updatedAt: 100)
        let orphanFolder = FolderRecord(id: "ORPHAN_F", name: "OrphanDir", parentID: "MISSING_PARENT", updatedAt: 100)
        let trashedFolder = FolderRecord(id: "TRASH_F", name: "DeletedDir", parentID: nil, deletedAt: 90, updatedAt: 100)

        let normalFile = FileRecord(id: "F_OK", name: "report.pdf", size: 1000, chunkSize: 1000, folderID: "L3", storageChatID: 7, updatedAt: 100)
        let orphanFile = FileRecord(id: "F_ORPHAN", name: "stray.txt", size: 10, chunkSize: 1000, folderID: "NO_SUCH_FOLDER", storageChatID: 7, updatedAt: 100)
        let junkFile = FileRecord(id: "F_JUNK", name: "FOLDED-v2-abc-p0.flde", size: 999, chunkSize: 1000, folderID: nil, storageChatID: 7, isExternal: true, updatedAt: 100)
        let chunkOK = ChunkRecord(fileID: "F_OK", chatID: 7, messageID: 700, partIndex: 0, plainSize: 1000, storedSize: 1000)

        try db.importManifestSnapshot(
            folders: [f3, f2, orphanFolder, trashedFolder, f1],
            files: [normalFile, orphanFile, junkFile],
            chunks: [chunkOK],
            notes: [],
            attachments: []
        )

        // All valid folders placed cleanly; orphan promoted to root; trashed folder not in FTS5
        #expect(try db.folderPath(for: "L3").map(\.id) == ["L1", "L2", "L3"])
        #expect(try db.fetchFolder(id: "ORPHAN_F")?.parentID == nil)
        #expect(try db.fetchFile(id: "F_ORPHAN")?.folderID == nil)
        #expect(try db.fetchFile(id: "F_JUNK") == nil)
        #expect(try db.search(query: "DeletedDir").isEmpty)

        // LWW conflict check: update local file with newer timestamp, then re-import older remote snapshot
        _ = try db.renameFile(id: "F_OK", newName: "report-local-newer.pdf")
        try db.importManifestSnapshot(
            folders: [f1],
            files: [normalFile], // older updatedAt = 100
            chunks: [chunkOK],
            notes: [],
            attachments: []
        )
        #expect(try db.fetchFile(id: "F_OK")?.name == "report-local-newer.pdf")

        // Export -> purgeAllUserData (logout) -> verify completely empty -> re-import -> restored!
        let snapshot = try db.exportFullSnapshot()
        try db.purgeAllUserData()
        #expect(try db.fetchStorageStats().totalFiles == 0)
        #expect(try db.fetchStorageStats().totalFolders == 0)
        #expect(try db.search(query: "report").isEmpty)

        try db.importManifestSnapshot(
            folders: snapshot.folders,
            files: snapshot.files,
            chunks: snapshot.chunks,
            notes: snapshot.notes,
            attachments: snapshot.attachments
        )
        #expect(try db.fetchFile(id: "F_OK")?.name == "report-local-newer.pdf")
        #expect(try db.fetchChunks(fileID: "F_OK").count == 1)
    }

    // MARK: - AppGroupIPC & POSIX flock Liveness Scenarios

    @Test("AppGroupIPC: concurrent multi-client flock probes and all RPC request types")
    func testAppGroupIPCAllRequestTypesAndConcurrentProbes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("ipc.sqlite"))
        let lockURL = dir.appendingPathComponent("host_running.lock")

        let server = AppGroupIPCServer(database: db, hostLockURL: lockURL) { request, progress in
            switch request {
            case .ping:
                return .pong(isAuthenticated: true)
            case .fetchThumbnail(let fileID):
                return .thumbnailReady(filePath: "/tmp/\(fileID).jpg")
            case .createFolder(let name, let parentID):
                return .folderCreated(FolderRecord(id: "new-folder", name: name, parentID: parentID))
            case .fetchFile(_, let dest):
                progress(25, 100)
                try? await Task.sleep(for: .milliseconds(90))
                progress(100, 100)
                return .fileReady(filePath: dest)
            case .renameItem, .moveItem, .deleteItem, .restoreItem:
                return .ok
            case .uploadFile(_, _, let name, _):
                return .fileCreated(FileRecord(id: "uploaded-1", name: name, size: 123, chunkSize: 1000, storageChatID: 1))
            }
        }
        server.start()
        defer { server.stop() }

        let client = AppGroupIPCClient(database: db, hostLockURL: lockURL)

        // 20 concurrent LOCK_SH probes must ALL see host alive without interfering with each other
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<20 {
                group.addTask { client.isHostRunning }
            }
            for await alive in group {
                #expect(alive == true)
            }
        }

        // Exercise all RPC types
        if case .thumbnailReady(let p) = try await client.send(.fetchThumbnail(fileID: "f9")) {
            #expect(p == "/tmp/f9.jpg")
        } else {
            Issue.record("Expected thumbnailReady")
        }

        if case .folderCreated(let folder) = try await client.send(.createFolder(name: "Projects", parentFolderID: nil)) {
            #expect(folder.name == "Projects")
        } else {
            Issue.record("Expected folderCreated")
        }

        if case .fileCreated(let file) = try await client.send(.uploadFile(sourcePath: "/tmp/a", parentFolderID: nil, fileName: "a.bin", replacingFileID: nil)) {
            #expect(file.name == "a.bin")
        } else {
            Issue.record("Expected fileCreated")
        }

        if case .ok = try await client.send(.renameItem(itemID: "x", isFolder: false, newName: "y")) {} else {
            Issue.record("Expected ok")
        }
    }

    @Test("AppGroupIPC: host dies mid-request -> client aborts immediately with hostNotRunning instead of hanging")
    func testAppGroupIPCHostDiesMidRequest() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("midcrash.sqlite"))
        let lockURL = dir.appendingPathComponent("host_running.lock")

        let server = AppGroupIPCServer(database: db, hostLockURL: lockURL) { _, _ in
            // Simulate slow Telegram download
            try? await Task.sleep(for: .seconds(10))
            return .ok
        }
        server.start()

        let client = AppGroupIPCClient(database: db, hostLockURL: lockURL)

        // Stop host 120ms after request starts
        let stopper = Task {
            try? await Task.sleep(for: .milliseconds(120))
            server.stop()
        }

        let start = ContinuousClock.now
        do {
            _ = try await client.send(.fetchFile(fileID: "big", destinationPath: "/tmp/big.bin"), timeoutSeconds: 60)
            Issue.record("Expected IPCError.hostNotRunning when host stops mid-request")
        } catch IPCError.hostNotRunning {
            let elapsed = ContinuousClock.now - start
            // Must detect quickly (well under 5s even under heavy parallel CI load), NOT hang for 60s!
            #expect(elapsed < .seconds(5))
        }
        await stopper.value
    }

    @Test("AppGroupIPC: remote error propagation and stale job cleanup")
    func testAppGroupIPCRemoteErrorAndCleanup() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("err.sqlite"))
        let lockURL = dir.appendingPathComponent("host_running.lock")

        struct FakeBoom: LocalizedError {
            var errorDescription: String? { "Telegram недоступен" }
        }

        let server = AppGroupIPCServer(database: db, hostLockURL: lockURL) { _, _ in
            throw FakeBoom()
        }
        server.start()
        defer { server.stop() }

        let client = AppGroupIPCClient(database: db, hostLockURL: lockURL)
        do {
            _ = try await client.send(.ping)
            Issue.record("Expected remoteError")
        } catch IPCError.remoteError(let msg) {
            #expect(msg.contains("Telegram недоступен"))
        }

        // Verify stale job cleanup removes old jobs cleanly
        try db.enqueueIPCJob(id: "stale-1", requestJSON: "{}")
        try db.cleanupStaleIPCJobs(olderThanSeconds: -1)
        #expect(try db.fetchIPCJob(id: "stale-1") == nil)
    }

    // MARK: - Legacy V1 (Rust / grammers) -> V2 (Swift / TDLib) Backward Compatibility

    @Test("Manifest v1 -> v2 migration: decodes exact Rust JSON, remaps MTProto IDs, channels, chunks & reassembles")
    func testLegacyV1ManifestMigrationAndBackwardCompat() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Exact JSON payload produced by Folded v1 (Rust `src-tauri/src/cluster/types.rs`)
        let rawV1JSON = """
        {
          "version": 1,
          "updated_at": 1750000000,
          "folders": [
            {
              "id": "fld-child",
              "name": "Invoices",
              "parent_id": "fld-root",
              "account_id": "acc-1",
              "is_starred": true,
              "is_managed": false,
              "created_at": 1749000100
            },
            {
              "id": "fld-root",
              "name": "Work",
              "parent_id": "",
              "account_id": "acc-1",
              "is_starred": false,
              "is_managed": false,
              "created_at": 1749000000
            },
            {
              "id": "fld-selfcycle",
              "name": "BadCycle",
              "parent_id": "fld-selfcycle",
              "account_id": "acc-1",
              "is_starred": false,
              "is_managed": false,
              "created_at": 1749000200
            }
          ],
          "files": [
            {
              "id": "file-multi",
              "name": "archive.bin",
              "total_size": 1000,
              "chunk_size": 600,
              "chunks": [
                { "chunk_id": "c-1", "account_id": "acc-1", "part_index": 1, "message_id": 502, "size_bytes": 400 },
                { "chunk_id": "c-0", "account_id": "acc-1", "part_index": 0, "message_id": 501, "size_bytes": 600 },
                { "chunk_id": "c-dup", "account_id": "acc-1", "part_index": 0, "message_id": 501, "size_bytes": 600 }
              ],
              "folder_id": "fld-child",
              "account_id": "acc-1",
              "storage_hub_id": null,
              "storage_hub_access_hash": null,
              "is_external": false,
              "is_starred": true,
              "created_at": 1749500000,
              "is_current_version": true,
              "version_of": null,
              "version_number": 2,
              "deleted_at": null
            },
            {
              "id": "file-channel",
              "name": "movie.mp4",
              "total_size": 2048,
              "chunk_size": 0,
              "chunks": [
                { "chunk_id": "ch-0", "account_id": "acc-1", "part_index": 0, "message_id": 42, "size_bytes": 2048 }
              ],
              "folder_id": "",
              "account_id": "acc-1",
              "storage_hub_id": 2012345678,
              "storage_hub_access_hash": 999999,
              "is_external": true,
              "is_starred": false,
              "created_at": 1749600000,
              "is_current_version": true,
              "version_of": null,
              "version_number": 0,
              "deleted_at": null
            },
            {
              "id": "file-junk",
              "name": "FOLDED-abc-def-0.dat",
              "total_size": 999,
              "chunk_size": 999,
              "chunks": [
                { "chunk_id": "j-0", "account_id": "acc-1", "part_index": 0, "message_id": 777, "size_bytes": 999 }
              ],
              "folder_id": null,
              "account_id": "acc-1",
              "storage_hub_id": null,
              "storage_hub_access_hash": null,
              "is_external": true,
              "is_starred": false,
              "created_at": 1749600000,
              "is_current_version": true,
              "version_of": null,
              "version_number": 1,
              "deleted_at": null
            }
          ],
          "note_attachments": {
            "note-1": ["file-multi", "file-junk"]
          }
        }
        """

        let savedChatID: Int64 = 6512633013
        let result = try ManifestCodec.decodeAny(
            Data(rawV1JSON.utf8),
            savedMessagesChatID: savedChatID
        )
        #expect(result.wasMigratedFromV1 == true)

        let v2 = result.manifest
        #expect(v2.version == FoldedManifestV2.currentVersion)
        #expect(v2.storageChatID == savedChatID)
        #expect(v2.folders.count == 3)
        // Junk external FOLDED-*.dat file filtered out
        #expect(v2.files.count == 2)
        #expect(v2.files.contains { $0.id == "file-junk" } == false)

        // Verify empty parent_id -> nil and self-cycle broken safely
        let rootF = try #require(v2.folders.first { $0.id == "fld-root" })
        #expect(rootF.parentID == nil)
        let cycleF = try #require(v2.folders.first { $0.id == "fld-selfcycle" })
        #expect(cycleF.parentID == nil)

        // Verify Saved Messages file chunks: MTProto 501/502 shifted << 20, sorted 0..1, deduplicated
        let multiFile = try #require(v2.files.first { $0.id == "file-multi" })
        #expect(multiFile.isEncrypted == false)
        #expect(multiFile.isStarred == true)
        #expect(multiFile.storageChatID == savedChatID)
        let multiChunks = v2.chunks.filter { $0.fileID == "file-multi" }.sorted { $0.partIndex < $1.partIndex }
        #expect(multiChunks.count == 2)
        #expect(multiChunks[0].partIndex == 0)
        #expect(multiChunks[0].messageID == (501 << 20))
        #expect(multiChunks[0].chatID == savedChatID)
        #expect(multiChunks[1].partIndex == 1)
        #expect(multiChunks[1].messageID == (502 << 20))

        // Verify Channel hub file: positive MTProto channel ID -> -100... TDLib chat ID, chunkSize > 0, versionNumber >= 1
        let channelFile = try #require(v2.files.first { $0.id == "file-channel" })
        #expect(channelFile.folderID == nil)
        #expect(channelFile.storageChatID == -1_002_012_345_678)
        #expect(channelFile.chunkSize > 0)
        #expect(channelFile.versionNumber == 1)
        #expect(channelFile.mimeType == "video/mp4")
        let channelChunk = try #require(v2.chunks.first { $0.fileID == "file-channel" })
        #expect(channelChunk.chatID == -1_002_012_345_678)
        #expect(channelChunk.messageID == (42 << 20))

        // Import into real SQLite DB with PRAGMA foreign_keys = ON and verify full tree + v2 re-encode
        let db = try DatabaseManager(url: dir.appendingPathComponent("migrated.sqlite"))
        try db.importManifestSnapshot(
            folders: v2.folders,
            files: v2.files,
            chunks: v2.chunks,
            notes: v2.notes,
            attachments: v2.noteAttachments
        )
        #expect(try db.folderPath(for: "fld-child").map(\.name) == ["Work", "Invoices"])
        #expect(try db.fetchChunks(fileID: "file-multi").count == 2)

        // Simulate downloading & reassembling the 2 unencrypted v1 chunks into final file
        let p0 = dir.appendingPathComponent("p0.dat")
        let p1 = dir.appendingPathComponent("p1.dat")
        let out = dir.appendingPathComponent("archive.bin")
        let d0 = Data(repeating: 0xAA, count: 600)
        let d1 = Data(repeating: 0xBB, count: 400)
        try d0.write(to: p0)
        try d1.write(to: p1)
        try StreamChunker.reassemble(
            chunkFiles: [(multiChunks[1].partIndex, p1), (multiChunks[0].partIndex, p0)],
            destinationURL: out,
            isEncrypted: multiFile.isEncrypted,
            masterKey: nil,
            expectedPlainSHA256: multiFile.sha256
        )
        #expect(try Data(contentsOf: out) == d0 + d1)

        // Re-encode as compressed v2 manifest and decode back cleanly via decodeAny
        let compressedV2 = try ManifestCodec.encodeCompressed(v2)
        let redecoded = try ManifestCodec.decodeAny(compressedV2, savedMessagesChatID: savedChatID)
        #expect(redecoded.wasMigratedFromV1 == false)
        #expect(redecoded.manifest == v2)
    }

    // MARK: - Two-Way Mirror Reconciler & Subtree Version Queries

    @Test("MirrorReconciler: 3-way decision matrix (additive non-destructive, fast-forward, conflict, uploadOnly)")
    func testMirrorReconcilerDecisionMatrixAndSubtreeQueries() throws {
        // 1. Both absent -> inSync
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: nil, cloudExists: false, cloudSHA: nil, lastSyncedSHA: nil) == .inSync)
        // 2. Cloud only:
        //    - Brand new cloud file (never synced to this Mac, lastSyncedSHA == nil) -> download in twoWay, ignore in uploadOnly
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: nil, cloudExists: true, cloudSHA: "aaa", lastSyncedSHA: nil) == .downloadCloud)
        #expect(MirrorReconciler.decide(syncMode: .uploadOnly, localSHA: nil, cloudExists: true, cloudSHA: "aaa", lastSyncedSHA: nil) == .inSync)
        //    - Previously synced file deleted locally (cloud unchanged: cloudSHA == lastSyncedSHA) -> inSync (preserves cloud, does NOT resurrect locally!)
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: nil, cloudExists: true, cloudSHA: "aaa", lastSyncedSHA: "aaa") == .inSync)
        #expect(MirrorReconciler.decide(syncMode: .uploadOnly, localSHA: nil, cloudExists: true, cloudSHA: "aaa", lastSyncedSHA: "aaa") == .inSync)
        //    - Previously synced file deleted locally, THEN updated in cloud by another Mac (cloudSHA != lastSyncedSHA) -> download new version!
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: nil, cloudExists: true, cloudSHA: "bbb", lastSyncedSHA: "aaa") == .downloadCloud)
        // 3. Local only -> upload in both modes
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: "aaa", cloudExists: false, cloudSHA: nil, lastSyncedSHA: nil) == .uploadLocal)
        #expect(MirrorReconciler.decide(syncMode: .uploadOnly, localSHA: "aaa", cloudExists: false, cloudSHA: nil, lastSyncedSHA: nil) == .uploadLocal)
        // 4. Matching SHA on reconnect -> zero transfers!
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: "ABC123", cloudExists: true, cloudSHA: "abc123", lastSyncedSHA: nil) == .inSync)
        // 5. Only cloud changed -> fast-forward download in twoWay, uploadLocal in uploadOnly
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: "v1", cloudExists: true, cloudSHA: "v2", lastSyncedSHA: "v1") == .downloadCloud)
        #expect(MirrorReconciler.decide(syncMode: .uploadOnly, localSHA: "v1", cloudExists: true, cloudSHA: "v2", lastSyncedSHA: "v1") == .uploadLocal)
        // 6. Only local changed -> fast-forward upload
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: "v2", cloudExists: true, cloudSHA: "v1", lastSyncedSHA: "v1") == .uploadLocal)
        // 7. Both diverged concurrently -> conflictKeepBothDownloadCloud (zero data loss!)
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: "mac1", cloudExists: true, cloudSHA: "mac2", lastSyncedSHA: "base") == .conflictKeepBothDownloadCloud)
        #expect(MirrorReconciler.decide(syncMode: .twoWay, localSHA: "mac1", cloudExists: true, cloudSHA: "mac2", lastSyncedSHA: nil) == .conflictKeepBothDownloadCloud)

        // Conflict filename preserves extension cleanly
        let conflictWord = L10n.tr("filename.conflictWord")
        let c1 = MirrorReconciler.makeConflictFileName(originalName: "budget.xlsx")
        #expect(c1.hasPrefix("budget (\(conflictWord) "))
        #expect(c1.hasSuffix(").xlsx"))
        let c2 = MirrorReconciler.makeConflictFileName(originalName: "README")
        #expect(c2.hasPrefix("README (\(conflictWord) "))

        // Subtree file & version count queries
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(url: dir.appendingPathComponent("subtree.sqlite"))
        let root = try db.saveFolder(FolderRecord(name: "Root"))
        let nested = try db.saveFolder(FolderRecord(name: "Nested", parentID: root.id))
        let f1 = try db.saveFile(FileRecord(name: "a.txt", size: 10, chunkSize: 100, folderID: nested.id, storageChatID: 1), chunks: [])
        _ = try db.saveNewFileVersion(existingFileID: f1.id, newFile: FileRecord(name: "a.txt", size: 20, chunkSize: 100, folderID: nested.id, storageChatID: 1), chunks: [])
        let entries = try db.listSubtreeFiles(inFolderID: root.id)
        #expect(entries.count == 1)
        #expect(entries[0].relPath == "Nested/a.txt")
        #expect(entries[0].versionCount == 2)
        #expect(try db.relativePath(of: entries[0].file, insideFolderID: root.id) == "Nested/a.txt")
    }

    // MARK: - Storage Channel Privacy & Leak-Detection Policy

    @Test("StorageHubPolicy: accepts ONLY creator-owned private solo channels and detects deleted/public/outsiders")
    func testStorageHubSecurityPolicy() {
        let validSolo = StorageChannelCandidate(
            id: -1001, title: "Folded Private", isChannel: true,
            isCreatorAndMember: true, hasPublicUsername: false, hasLinkedChat: false, memberCount: 1
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(validSolo) == true)

        // Reject foreign news channel (not creator)
        let foreignNews = StorageChannelCandidate(
            id: -1002, title: "Times of Ukraine", isChannel: true,
            isCreatorAndMember: false, hasPublicUsername: true, hasLinkedChat: false, memberCount: 500_000
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(foreignNews) == false)

        // Reject own public channel
        let ownPublic = StorageChannelCandidate(
            id: -1003, title: "My Blog", isChannel: true,
            isCreatorAndMember: true, hasPublicUsername: true, hasLinkedChat: false, memberCount: 1
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(ownPublic) == false)

        // Reject own private channel with another subscriber (outsider!)
        let withOutsider = StorageChannelCandidate(
            id: -1004, title: "Shared Private", isChannel: true,
            isCreatorAndMember: true, hasPublicUsername: false, hasLinkedChat: false, memberCount: 2
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(withOutsider) == false)

        // Reject channel with linked discussion group
        let withLinked = StorageChannelCandidate(
            id: -1005, title: "Linked Private", isChannel: true,
            isCreatorAndMember: true, hasPublicUsername: false, hasLinkedChat: true, memberCount: 1
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(withLinked) == false)

        // Health evaluation checks
        #expect(StorageHubPolicy.evaluateChannelHealth(title: "Vault", isCreatorAndMember: true, activeUsername: nil, hasLinkedChat: false, memberCount: 1) == .healthy(title: "Vault", isSavedMessages: false))
        #expect(StorageHubPolicy.evaluateChannelHealth(title: "Vault", isCreatorAndMember: false, activeUsername: nil, hasLinkedChat: false, memberCount: 0) == .channelDeletedOrInaccessible(title: "Vault"))
        #expect(StorageHubPolicy.evaluateChannelHealth(title: "Vault", isCreatorAndMember: true, activeUsername: "leaked_chan", hasLinkedChat: false, memberCount: 1) == .channelBecamePublic(title: "Vault", username: "leaked_chan"))
        #expect(StorageHubPolicy.evaluateChannelHealth(title: "Vault", isCreatorAndMember: true, activeUsername: nil, hasLinkedChat: false, memberCount: 3) == .outsidersDetected(title: "Vault", memberCount: 3))
    }

    @Test("Cross-chat isolation: import, export & purge reject foreign Saved Messages leaks inside a channel")
    func testCrossChatManifestIsolationAndPurge() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let channelChatID: Int64 = -1_005_931_659_610
        let savedChatID: Int64 = 6_512_633_013

        let db = try DatabaseManager(url: dir.appendingPathComponent("isolation.sqlite"))

        let foreignFolder = FolderRecord(id: "fld-foreign", name: "Mirror: FB", parentID: nil)
        let ownFolder = FolderRecord(id: "fld-own", name: "Channel Docs", parentID: nil)

        let ownFile = FileRecord(id: "f-own", name: "Report.docx", size: 500, chunkSize: 1024, folderID: ownFolder.id, storageChatID: channelChatID)
        let foreignFile = FileRecord(id: "f-foreign", name: "SavedVideo.mp4", size: 9000, chunkSize: 1024, folderID: foreignFolder.id, storageChatID: savedChatID)
        let ownChunk = ChunkRecord(fileID: ownFile.id, chatID: channelChatID, messageID: 100, tdFileID: "td-1", partIndex: 0, plainSize: 500, storedSize: 500)
        let foreignChunk = ChunkRecord(fileID: foreignFile.id, chatID: savedChatID, messageID: 200, tdFileID: "td-2", partIndex: 0, plainSize: 9000, storedSize: 9000)

        // 1. Polluted manifest imported with expectedStorageChatID drops foreign files AND foreign-only folders
        try db.importManifestSnapshot(
            folders: [foreignFolder, ownFolder],
            files: [ownFile, foreignFile],
            chunks: [ownChunk, foreignChunk],
            notes: [],
            attachments: [],
            expectedStorageChatID: channelChatID
        )
        #expect(try db.fetchFile(id: ownFile.id) != nil)
        #expect(try db.fetchFile(id: foreignFile.id) == nil)
        #expect(try db.fetchFolder(id: ownFolder.id) != nil)
        #expect(try db.fetchFolder(id: foreignFolder.id) == nil)

        // 2. If foreign rows already existed in local DB, purgeCrossChatFiles removes them and prunes foreign-only folders
        try db.saveFolder(foreignFolder)
        try db.saveFile(foreignFile, chunks: [foreignChunk])
        #expect(try db.fetchFile(id: foreignFile.id) != nil)

        // Scoped export excludes foreign file even before purge
        let scopedExport = try db.exportFullSnapshot(storageChatID: channelChatID)
        #expect(scopedExport.files.map(\.id) == [ownFile.id])
        #expect(scopedExport.chunks.map(\.fileID) == [ownFile.id])

        let purgedCount = try db.purgeCrossChatFiles(keepingStorageChatID: channelChatID)
        #expect(purgedCount == 1)
        #expect(try db.fetchFile(id: foreignFile.id) == nil)
        #expect(try db.fetchFolder(id: foreignFolder.id) == nil)
        #expect(try db.fetchFile(id: ownFile.id) != nil)
        #expect(try db.fetchFolder(id: ownFolder.id) != nil)
    }

    @Test("Manifest differential import: unchanged re-import writes 0 rows and never bumps change_seq on existing files")
    func testManifestDifferentialImportIdempotency() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("diff_manifest.sqlite"))
        let chatID: Int64 = 6512633013
        let folder = FolderRecord(id: "fld-1", name: "Documents", parentID: nil, createdAt: 1000, updatedAt: 1000)

        var files: [FileRecord] = []
        var chunks: [ChunkRecord] = []
        for i in 0..<100 {
            let f = FileRecord(
                id: "file-\(i)",
                name: "doc_\(i).pdf",
                size: Int64(1024 + i),
                chunkSize: 1_900_000_000,
                sha256: "sha-\(i)",
                folderID: folder.id,
                storageChatID: chatID,
                createdAt: 1000,
                updatedAt: 1000
            )
            files.append(f)
            chunks.append(ChunkRecord(
                fileID: f.id,
                chunkID: "chk-\(i)",
                chatID: chatID,
                messageID: Int64(10_000 + i),
                tdFileID: "td-\(i)",
                partIndex: 0,
                plainSize: f.size,
                storedSize: f.size,
                sha256: "csha-\(i)"
            ))
        }

        // 1. Initial import inserts 1 folder + 100 files + 100 chunks = 201 changes
        let firstChanged = try db.importManifestSnapshot(
            folders: [folder],
            files: files,
            chunks: chunks,
            notes: [],
            attachments: [],
            expectedStorageChatID: chatID
        )
        #expect(firstChanged == 201)
        let seqAfterFirst = try db.currentChangeSequence()
        #expect(seqAfterFirst > 0)

        // 2. Re-importing the EXACT same snapshot MUST return 0 and MUST NOT bump change_seq!
        let secondChanged = try db.importManifestSnapshot(
            folders: [folder],
            files: files,
            chunks: chunks,
            notes: [],
            attachments: [],
            expectedStorageChatID: chatID
        )
        #expect(secondChanged == 0)
        #expect(try db.currentChangeSequence() == seqAfterFirst)
        let emptyDelta = try db.fetchChanges(since: seqAfterFirst)
        #expect(emptyDelta.files.isEmpty)
        #expect(emptyDelta.folders.isEmpty)

        // 3. Mutating ONLY 1 file updates ONLY that 1 file in fetchChanges(since:)
        var updatedFiles = files
        updatedFiles[42].name = "doc_42_renamed.pdf"
        updatedFiles[42].updatedAt = 2000
        let thirdChanged = try db.importManifestSnapshot(
            folders: [folder],
            files: updatedFiles,
            chunks: chunks,
            notes: [],
            attachments: [],
            expectedStorageChatID: chatID
        )
        #expect(thirdChanged == 1)
        let delta = try db.fetchChanges(since: seqAfterFirst)
        #expect(delta.files.map(\.id) == ["file-42"])
        #expect(delta.folders.isEmpty)

        // 4. Verify working-set pagination via offset returns every single file without overlap
        let page1 = try db.listFiles(category: .all, limit: 40, offset: 0)
        let page2 = try db.listFiles(category: .all, limit: 40, offset: 40)
        let page3 = try db.listFiles(category: .all, limit: 40, offset: 80)
        let allIDs = Set((page1 + page2 + page3).map(\.id))
        #expect(allIDs.count == 100)
    }

    @Test("Multi-Mac tombstones, canonical version identity, case-insensitive APFS lookup, and unencrypted chunk reuse")
    func testTombstonesCanonicalVersionIdentityCaseLookupAndChunkReuse() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let chatID: Int64 = 6512633013
        let mac1 = try DatabaseManager(url: dir.appendingPathComponent("mac1.sqlite"))
        let mac2 = try DatabaseManager(url: dir.appendingPathComponent("mac2.sqlite"))

        // 1. Canonical root ID & operations via root ID across v1 -> v2 -> v3
        let folder = try mac1.saveFolder(FolderRecord(id: "fld-docs", name: "Документы", parentID: nil))
        let v1 = try mac1.saveFile(
            FileRecord(id: "root-doc", name: "Отчёт.pdf", size: 5000, chunkSize: 100_000, sha256: "sha-v1", folderID: folder.id, storageChatID: chatID),
            chunks: [ChunkRecord(fileID: "root-doc", chunkID: "c1", chatID: chatID, messageID: 7001, tdFileID: "td1", partIndex: 0, plainSize: 5000, storedSize: 5000, sha256: "sha-v1")]
        )
        let v2 = try mac1.saveNewFileVersion(
            existingFileID: v1.id,
            newFile: FileRecord(id: "ver-2", name: "Отчёт.pdf", size: 8000, chunkSize: 100_000, sha256: "sha-v2", folderID: folder.id, storageChatID: chatID),
            chunks: [ChunkRecord(fileID: "ver-2", chunkID: "c2", chatID: chatID, messageID: 7002, tdFileID: "td2", partIndex: 0, plainSize: 8000, storedSize: 8000, sha256: "sha-v2")]
        )
        #expect(v1.canonicalRootID == "root-doc")
        #expect(v2.canonicalRootID == "root-doc")
        // Resolving by canonical root ID returns active v2!
        #expect(try mac1.fetchCurrentVersionFile(idOrRootID: "root-doc")?.id == "ver-2")

        // Renaming via canonical root ID updates active v2 cleanly!
        let renamed = try #require(try mac1.renameFile(id: "root-doc", newName: "Отчёт_финал.pdf"))
        #expect(renamed.id == "ver-2")
        #expect(renamed.name == "Отчёт_финал.pdf")

        // 2. Case-insensitive APFS lookup (including Cyrillic Unicode!) finds active file regardless of casing
        #expect(try mac1.findCurrentFile(name: "отчёт_ФИНАЛ.PDF", folderID: folder.id)?.id == "ver-2")

        // 3. Unencrypted chunk-reuse lookup returns verified chunks for unencrypted files, and nil for encrypted
        let reused = try mac1.findReusableUnencryptedChunks(sha256: "sha-v2", size: 8000, storageChatID: chatID)
        #expect(reused?.count == 1)
        #expect(reused?.first?.messageID == 7002)

        let encFile = try mac1.saveFile(
            FileRecord(id: "enc-1", name: "Secret.bin", size: 1234, chunkSize: 100_000, sha256: "sha-enc", folderID: folder.id, storageChatID: chatID, isEncrypted: true),
            chunks: [ChunkRecord(fileID: "enc-1", chunkID: "ce", chatID: chatID, messageID: 7009, tdFileID: "tde", partIndex: 0, plainSize: 1234, storedSize: 1300, sha256: "csha-enc")]
        )
        #expect(try mac1.findReusableUnencryptedChunks(sha256: "sha-enc", size: 1234, storageChatID: chatID) == nil)

        // 4. Sync Mac #1 -> Mac #2 via ManifestV2
        let snap1 = try mac1.exportFullSnapshot(storageChatID: chatID)
        let manifest1 = FoldedManifestV2(
            storageChatID: chatID,
            folders: snap1.folders,
            files: snap1.files,
            chunks: snap1.chunks,
            notes: snap1.notes,
            noteAttachments: snap1.attachments,
            tombstones: try mac1.listTombstones(storageChatID: chatID)
        )
        let encoded1 = try ManifestCodec.encodeCompressed(manifest1)
        let decoded1 = try ManifestCodec.decodeCompressed(encoded1)
        try mac2.importManifestSnapshot(
            folders: decoded1.folders,
            files: decoded1.files,
            chunks: decoded1.chunks,
            notes: decoded1.notes,
            attachments: decoded1.noteAttachments,
            tombstones: decoded1.tombstones,
            expectedStorageChatID: chatID
        )
        #expect(try mac2.fetchCurrentVersionFile(idOrRootID: "root-doc")?.id == "ver-2")
        #expect(try mac2.fetchFile(id: encFile.id) != nil)

        // 5. Mac #1 permanently deletes "root-doc" (all versions!) -> publishes manifest with tombstones
        let anchorMac2 = try mac2.currentChangeSequence()
        _ = try mac1.permanentlyDeleteFileWithVersions(id: "root-doc")
        #expect(try mac1.fetchCurrentVersionFile(idOrRootID: "root-doc") == nil)

        let snap2 = try mac1.exportFullSnapshot(storageChatID: chatID)
        let manifest2 = FoldedManifestV2(
            storageChatID: chatID,
            folders: snap2.folders,
            files: snap2.files,
            chunks: snap2.chunks,
            notes: snap2.notes,
            noteAttachments: snap2.attachments,
            tombstones: try mac1.listTombstones(storageChatID: chatID)
        )
        #expect(manifest2.tombstones.contains { $0.entityID == "root-doc" && $0.entityType == "file" })

        // Mac #2 imports manifest2 -> permanently purges "root-doc" & "ver-2" AND emits FileProvider deletion!
        let changedOnMac2 = try mac2.importManifestSnapshot(
            folders: manifest2.folders,
            files: manifest2.files,
            chunks: manifest2.chunks,
            notes: manifest2.notes,
            attachments: manifest2.noteAttachments,
            tombstones: manifest2.tombstones,
            expectedStorageChatID: chatID
        )
        #expect(changedOnMac2 > 0)
        #expect(try mac2.fetchCurrentVersionFile(idOrRootID: "root-doc") == nil)
        let deltaMac2 = try mac2.fetchChanges(since: anchorMac2)
        #expect(deltaMac2.permanentlyDeletedFileIDs.contains("root-doc") || deltaMac2.permanentlyDeletedFileIDs.contains("ver-2"))

        // 6. Stale old manifest1 arriving later MUST NOT resurrect the tombstoned file on Mac #1 or Mac #2!
        let zombieImport = try mac2.importManifestSnapshot(
            folders: manifest1.folders,
            files: manifest1.files,
            chunks: manifest1.chunks,
            notes: manifest1.notes,
            attachments: manifest1.noteAttachments,
            tombstones: [],
            expectedStorageChatID: chatID
        )
        #expect(zombieImport == 0)
        #expect(try mac2.fetchCurrentVersionFile(idOrRootID: "root-doc") == nil)
    }
}

