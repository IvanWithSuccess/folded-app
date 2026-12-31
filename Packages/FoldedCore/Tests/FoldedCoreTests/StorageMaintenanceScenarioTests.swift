import CryptoKit
import Foundation
import Testing
@testable import FoldedCore

@Suite("Storage Maintenance, Bulk E2EE & Crash Recovery Scenario Tests")
struct StorageMaintenanceScenarioTests {

    private func makeTempDB() throws -> (DatabaseManager, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-maint-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try DatabaseManager(url: dir.appendingPathComponent("test.sqlite"))
        return (db, dir)
    }

    @Test("Storage audit accurately classifies encrypted, open, legacy/v1, external, multi-chunk, and trashed files")
    func storageAuditClassification() {
        let chatID: Int64 = -1001234567890
        let target500MB: Int64 = 500 * 1024 * 1024
        let gb19: Int64 = 1900 * 1024 * 1024

        let fCleanEnc = FileRecord(
            id: "f-enc", name: "secret.pdf", size: 10_000, chunkSize: gb19,
            sha256: "aaa", storageChatID: chatID, isEncrypted: true, encryptionVersion: 1
        )
        let fLegacyNoSHA = FileRecord(
            id: "f-v1", name: "legacy.zip", size: 2_000_000, chunkSize: gb19,
            sha256: nil, storageChatID: chatID, isEncrypted: false, isExternal: false
        )
        let fExternal = FileRecord(
            id: "f-ext", name: "Photo_1.jpg", size: 500_000, chunkSize: gb19,
            sha256: nil, storageChatID: chatID, isEncrypted: false, isExternal: true
        )
        let fBigNeedsSplit = FileRecord(
            id: "f-big", name: "movie.mkv", size: 900 * 1024 * 1024, chunkSize: gb19,
            sha256: "bbb", storageChatID: chatID, isEncrypted: false
        )
        let fSmallSingle = FileRecord(
            id: "f-small", name: "note.txt", size: 4096, chunkSize: gb19,
            sha256: "ccc", storageChatID: chatID, isEncrypted: false
        )
        let fTrashed = FileRecord(
            id: "f-trash", name: "old.bin", size: 9999, chunkSize: gb19,
            sha256: nil, storageChatID: chatID, deletedAt: 1_700_000_000
        )
        let fOldVersion = FileRecord(
            id: "f-hist", name: "secret.pdf", size: 8000, chunkSize: gb19,
            sha256: "ddd", storageChatID: chatID, isEncrypted: false, isCurrentVersion: false, versionOf: "f-enc", versionNumber: 1
        )

        let files = [fCleanEnc, fLegacyNoSHA, fExternal, fBigNeedsSplit, fSmallSingle, fTrashed, fOldVersion]
        let counts: [String: Int] = [
            "f-enc": 1, "f-v1": 1, "f-ext": 1, "f-big": 1, "f-small": 1, "f-trash": 1, "f-hist": 1
        ]

        let audit = StorageMaintenancePolicy.audit(
            files: files,
            chunkCounts: counts,
            targetChunkSize: target500MB,
            hasLegacyV1Manifest: true
        )

        #expect(audit.hasLegacyV1Manifest == true)
        #expect(audit.totalActiveFiles == 5) // excludes trashed & old historical version
        #expect(audit.encryptedFiles == 1)
        #expect(audit.unencryptedFiles == 4)
        #expect(audit.externalFiles == 1)
        #expect(audit.legacyOrNoSHAFiles == 1) // external files are counted separately, not double-counted as legacy
        #expect(audit.nonMatchingChunkSizeFiles == 1) // ONLY fBigNeedsSplit (> 500 MB), NOT the 4 KB fSmallSingle!
        #expect(audit.historicalVersionFiles == 1)
    }

    @Test("Smart re-chunking skips small single-chunk files and selects oversized or multi-chunk mismatches")
    func smartRechunkingPolicy() {
        let mb500: Int64 = 500 * 1024 * 1024
        let gb19: Int64 = 1900 * 1024 * 1024
        let gb39: Int64 = 3900 * 1024 * 1024

        let smallFile = FileRecord(id: "s", name: "a.jpg", size: 200_000, chunkSize: gb19, sha256: "x", storageChatID: 1)
        let bigFile = FileRecord(id: "b", name: "b.mov", size: 800 * 1024 * 1024, chunkSize: gb19, sha256: "y", storageChatID: 1)
        let multiChunkFile = FileRecord(id: "m", name: "c.iso", size: 1200 * 1024 * 1024, chunkSize: mb500, sha256: "z", storageChatID: 1)

        // Shrinking preset to 500 MB: 200 KB single-chunk file does NOT need re-chunking; 800 MB file DOES!
        #expect(StorageMaintenancePolicy.needsRechunking(file: smallFile, chunkCount: 1, targetChunkSize: mb500) == false)
        #expect(StorageMaintenancePolicy.needsRechunking(file: bigFile, chunkCount: 1, targetChunkSize: mb500) == true)

        // Enlarging preset to 3.9 GB: 3-chunk 500 MB file CAN be consolidated; 1-chunk small file does NOT!
        #expect(StorageMaintenancePolicy.needsRechunking(file: multiChunkFile, chunkCount: 3, targetChunkSize: gb39) == true)
        #expect(StorageMaintenancePolicy.needsRechunking(file: smallFile, chunkCount: 1, targetChunkSize: gb39) == false)
    }

    @Test("Safety gate strictly protects text messages, forwarded posts, personal captions, refcounted chunks, and uncommitted manifests")
    func messageDeletionSafetyGate() {
        let foldedChunk = TelegramMessageSafetyInfo(
            isMediaOrDocument: true, isForwarded: false, hasPersonalCaption: false, isFoldedSystemChunk: true
        )
        let plainText = TelegramMessageSafetyInfo(
            isMediaOrDocument: false, isForwarded: false, hasPersonalCaption: false, isFoldedSystemChunk: false
        )
        let forwardedMedia = TelegramMessageSafetyInfo(
            isMediaOrDocument: true, isForwarded: true, hasPersonalCaption: false, isFoldedSystemChunk: false
        )
        let captionedDoc = TelegramMessageSafetyInfo(
            isMediaOrDocument: true, isForwarded: false, hasPersonalCaption: true, isFoldedSystemChunk: false
        )
        let cleanExternalDoc = TelegramMessageSafetyInfo(
            isMediaOrDocument: true, isForwarded: false, hasPersonalCaption: false, isFoldedSystemChunk: false
        )

        // Modification guard: text & forwarded posts are NEVER modified
        #expect(StorageMaintenancePolicy.canModifyFile(chunkSafetyList: [foldedChunk]) == true)
        #expect(StorageMaintenancePolicy.canModifyFile(chunkSafetyList: [cleanExternalDoc]) == true)
        #expect(StorageMaintenancePolicy.canModifyFile(chunkSafetyList: [plainText]) == false)
        #expect(StorageMaintenancePolicy.canModifyFile(chunkSafetyList: [forwardedMedia]) == false)
        #expect(StorageMaintenancePolicy.canModifyFile(chunkSafetyList: [foldedChunk, forwardedMedia]) == false)
        #expect(StorageMaintenancePolicy.canModifyFile(chunkSafetyList: []) == false)

        // Deletion guard: all 6 invariants enforced
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: foldedChunk, isExternalFile: false, allowDeleteExternalOriginals: false, remainingChunkRefCount: 0, manifestCommitted: true
        ) == true)

        // Uncommitted manifest -> BLOCKED
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: foldedChunk, isExternalFile: false, allowDeleteExternalOriginals: true, remainingChunkRefCount: 0, manifestCommitted: false
        ) == false)

        // Refcount > 0 -> BLOCKED
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: foldedChunk, isExternalFile: false, allowDeleteExternalOriginals: true, remainingChunkRefCount: 1, manifestCommitted: true
        ) == false)

        // Plain text -> BLOCKED
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: plainText, isExternalFile: false, allowDeleteExternalOriginals: true, remainingChunkRefCount: 0, manifestCommitted: true
        ) == false)

        // Forwarded media -> BLOCKED
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: forwardedMedia, isExternalFile: true, allowDeleteExternalOriginals: true, remainingChunkRefCount: 0, manifestCommitted: true
        ) == false)

        // Personal caption -> BLOCKED even if allowDeleteExternalOriginals == true
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: captionedDoc, isExternalFile: true, allowDeleteExternalOriginals: true, remainingChunkRefCount: 0, manifestCommitted: true
        ) == false)

        // Clean external doc without opt-in -> BLOCKED; with explicit opt-in -> ALLOWED
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: cleanExternalDoc, isExternalFile: true, allowDeleteExternalOriginals: false, remainingChunkRefCount: 0, manifestCommitted: true
        ) == false)
        #expect(StorageMaintenancePolicy.canSafelyDeleteOriginalMessage(
            info: cleanExternalDoc, isExternalFile: true, allowDeleteExternalOriginals: true, remainingChunkRefCount: 0, manifestCommitted: true
        ) == true)
    }

    @Test("SQLite v8_maintenance_jobs: checkpoint lifecycle, crash mid-inProgress recovery, and pending delete durability")
    func sqliteCheckpointCrashRecovery() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let options = MaintenanceOptions(includeVersions: true, includeExternal: false, targetChunkSize: 500 * 1024 * 1024, applyEncryption: true)
        let job = MaintenanceJobRecord(
            operation: .encryptAll,
            status: .running,
            options: options,
            storageChatID: 777,
            totalFiles: 3,
            totalBytes: 3000
        )
        let items = [
            MaintenanceJobItemRecord(fileID: "f1", fileName: "one.pdf", fileSize: 1000),
            MaintenanceJobItemRecord(fileID: "f2", fileName: "two.pdf", fileSize: 1000),
            MaintenanceJobItemRecord(fileID: "f3", fileName: "three.pdf", fileSize: 1000)
        ]
        try db.createMaintenanceJob(job, items: items)

        // Claim & finish f1
        let c1 = try db.claimNextPendingMaintenanceItem()
        #expect(c1?.fileID == "f1")
        try db.enqueueMaintenancePendingDeletes(entries: [MaintenancePendingDelete(chatID: 777, messageID: 1001, isExternal: false)])
        let after1 = try db.completeMaintenanceItem(fileID: "f1", status: .done)
        #expect(after1?.completedFiles == 1)
        #expect(after1?.completedBytes == 1000)

        // Claim f2, then SIMULATE SUDDEN POWER LOSS / CRASH while f2 is `inProgress`!
        let c2 = try db.claimNextPendingMaintenanceItem()
        #expect(c2?.fileID == "f2")
        let preCrashCounts = try db.listMaintenanceItemCounts()
        #expect(preCrashCounts.inProgress == 1)
        #expect(preCrashCounts.pending == 1)

        // App restarts -> recoverInterruptedMaintenanceJob()
        let recovered = try db.recoverInterruptedMaintenanceJob()
        #expect(recovered?.status == .paused)
        #expect(recovered?.wasInterrupted == true)
        #expect(recovered?.completedFiles == 1)
        #expect(recovered?.remainingFiles == 2)

        let postCrashCounts = try db.listMaintenanceItemCounts()
        #expect(postCrashCounts.inProgress == 0)
        #expect(postCrashCounts.done == 1)
        #expect(postCrashCounts.pending == 2)

        // Pending deletes survived the crash untouched so deferred cleanup still runs after manifest push!
        let pendingDeletes = try db.listMaintenancePendingDeletes()
        #expect(pendingDeletes == [MaintenancePendingDelete(chatID: 777, messageID: 1001, isExternal: false)])

        // Resuming claims f2 again (never skipping it and never redoing f1!)
        let resumedNext = try db.claimNextPendingMaintenanceItem()
        #expect(resumedNext?.fileID == "f2")
    }

    @Test("replaceFileChunksInPlace preserves identity, folder, version chain, and refcounting across duplicates")
    func atomicInPlaceChunkReplacement() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let folder = try db.saveFolder(FolderRecord(name: "Work"))
        let origFile = FileRecord(
            id: "file-v2",
            name: "contract.pdf",
            size: 4096,
            chunkSize: 1900 * 1024 * 1024,
            sha256: nil,
            folderID: folder.id,
            storageChatID: 555,
            isEncrypted: false,
            isExternal: true,
            isStarred: true,
            isCurrentVersion: true,
            versionOf: "file-root",
            versionNumber: 2,
            createdAt: 1_700_000_123
        )
        let origChunk = ChunkRecord(
            fileID: origFile.id, chatID: 555, messageID: 9001, tdFileID: "old-td",
            partIndex: 0, plainSize: 4096, storedSize: 4096
        )
        try db.saveFile(origFile, chunks: [origChunk])

        // Also save a second file referencing the SAME Telegram message (simulating zero-copy duplicate)
        let sibling = FileRecord(
            id: "file-copy", name: "copy.pdf", size: 4096, chunkSize: 1900 * 1024 * 1024,
            sha256: "abc", folderID: folder.id, storageChatID: 555, isEncrypted: false
        )
        let sharedChunk = ChunkRecord(
            fileID: sibling.id, chatID: 555, messageID: 9001, tdFileID: "old-td",
            partIndex: 0, plainSize: 4096, storedSize: 4096
        )
        try db.saveFile(sibling, chunks: [sharedChunk])

        let seqBefore = try db.currentChangeSequence()

        // Replace origFile chunks in-place with encrypted chunk 9002
        let newChunk = ChunkRecord(
            fileID: origFile.id, chatID: 555, messageID: 9002, tdFileID: "new-enc-td",
            partIndex: 0, plainSize: 4096, storedSize: 4200, sha256: "chunk-sha"
        )
        let returnedOld = try db.replaceFileChunksInPlace(
            fileID: origFile.id,
            newChunks: [newChunk],
            newChunkSize: 500 * 1024 * 1024,
            newSHA256: "verified-plain-sha",
            isEncrypted: true,
            encryptionVersion: 1,
            fileSaltHex: "deadbeef",
            clearExternalFlag: true
        )

        #expect(returnedOld.map(\.messageID) == [9001])

        // Identity, folder, version family, createdAt, isStarred all preserved!
        let updated = try #require(try db.fetchFile(id: origFile.id))
        #expect(updated.canonicalRootID == "file-root")
        #expect(updated.folderID == folder.id)
        #expect(updated.name == "contract.pdf")
        #expect(updated.createdAt == 1_700_000_123)
        #expect(updated.isStarred == true)
        #expect(updated.versionNumber == 2)
        #expect(updated.isEncrypted == true)
        #expect(updated.encryptionVersion == 1)
        #expect(updated.fileSaltHex == "deadbeef")
        #expect(updated.isExternal == false)
        #expect(updated.sha256 == "verified-plain-sha")
        #expect(updated.changeSeq > seqBefore)

        // Old chunk message 9001 is STILL referenced by sibling -> refcount == 1 -> MUST NOT BE DELETED!
        let refs = try db.countChunkReferences(chatID: 555, messageID: 9001)
        #expect(refs == 1)
    }

    @Test("FloodWait parser, transient network classifier, and exponential backoff behave safely")
    func networkAndFloodWaitParsing() {
        #expect(StorageMaintenancePolicy.parseFloodWaitSeconds(from: "Too Many Requests: retry after 42") == 42)
        #expect(StorageMaintenancePolicy.parseFloodWaitSeconds(from: "FLOOD_WAIT_17") == 17)
        #expect(StorageMaintenancePolicy.parseFloodWaitSeconds(from: "FLOOD_WAIT_9999") == 600) // clamped
        #expect(StorageMaintenancePolicy.parseFloodWaitSeconds(from: "Permission denied") == nil)

        #expect(StorageMaintenancePolicy.isTransientNetworkError("The network connection was lost.") == true)
        #expect(StorageMaintenancePolicy.isTransientNetworkError("Socket reset by peer") == true)
        #expect(StorageMaintenancePolicy.isTransientNetworkError("HTTP 503 Temporarily Unavailable") == true)
        #expect(StorageMaintenancePolicy.isTransientNetworkError("Invalid decryption key") == false)

        #expect(StorageMaintenancePolicy.nextBackoffSeconds(attempt: 0) == 3)
        #expect(StorageMaintenancePolicy.nextBackoffSeconds(attempt: 1) == 6)
        #expect(StorageMaintenancePolicy.nextBackoffSeconds(attempt: 2) == 12)
        #expect(StorageMaintenancePolicy.nextBackoffSeconds(attempt: 3) == 24)
        #expect(StorageMaintenancePolicy.nextBackoffSeconds(attempt: 4) == 30)
        #expect(StorageMaintenancePolicy.nextBackoffSeconds(attempt: 100) == 30)
    }

    @Test("DiskSpaceGuard maintenance peak accounts for BOTH download and upward/downward re-chunking + E2EE overhead")
    func maintenancePeakDiskSpaceGuard() {
        let mb: Int64 = 1024 * 1024
        let mb500: Int64 = 500 * mb
        let gb19: Int64 = 1900 * mb
        let gb39: Int64 = 3900 * mb
        let gb4: Int64 = 4096 * mb
        let headroom = DiskSpaceGuard.safetyHeadroomBytes

        // Upward re-chunking (500 MB -> 3.9 GB) with E2EE on a 4 GB file:
        // peak MUST cover 4 GB staging + 3.9 GB new encrypted chunk + 256 MiB headroom (NOT just +500 MB!)
        let upwardPeak = DiskSpaceGuard.requiredMaintenancePeakBytes(
            fileSize: gb4,
            oldChunkStoredSizes: [mb500, mb500],
            targetChunkSize: gb39,
            willEncrypt: true
        )
        let expectedNewChunkWithE2EE = gb39 + DiskSpaceGuard.encryptedChunkOverheadBytes(plainChunkSize: gb39)
        #expect(upwardPeak == gb4 + expectedNewChunkWithE2EE + headroom)
        #expect(upwardPeak > gb4 + mb500 + headroom)

        // Downward re-chunking (1.9 GB -> 500 MB) on a 4 GB file:
        // peak MUST still cover 4 GB staging + 1.9 GB largest old download chunk + 256 MiB headroom!
        let downwardPeak = DiskSpaceGuard.requiredMaintenancePeakBytes(
            fileSize: gb4,
            oldChunkStoredSizes: [gb19, gb19, 296 * mb],
            targetChunkSize: mb500,
            willEncrypt: false
        )
        #expect(downwardPeak == gb4 + gb19 + headroom)

        // Batch of 50 small 10 MB files + 1 large 1 GB file:
        // peak is governed ONLY by the single largest file (~2 GB + headroom), NEVER the 1.5 GB sum * 2!
        var batch: [FileRecord] = (0..<50).map { i in
            FileRecord(id: "s-\(i)", name: "s\(i).jpg", size: 10 * mb, chunkSize: gb19, storageChatID: 1)
        }
        let oneGB: Int64 = 1024 * mb
        batch.append(FileRecord(id: "big", name: "big.mov", size: oneGB, chunkSize: gb19, storageChatID: 1))
        let batchPeak = DiskSpaceGuard.maxMaintenanceBatchPeakBytes(
            files: batch,
            targetChunkSize: gb19,
            willEncrypt: false
        )
        #expect(batchPeak == oneGB + oneGB + headroom)
    }

    @Test("FLDM encrypted manifest: AES-256-GCM round-trip, empty-key rejection, cross-chat AAD tamper rejection, dual-key ring")
    func encryptedManifestFLDM() throws {
        let chatA: Int64 = -1001111222333
        let chatB: Int64 = -1009999888777
        let oldKey = CryptoEngine.generateMasterKey()
        let newKey = CryptoEngine.generateMasterKey()
        let wrongKey = CryptoEngine.generateMasterKey()

        let folder = FolderRecord(id: "fld-1", name: "Private Taxes")
        let file = FileRecord(id: "f-1", name: "tax_return_2026.pdf", size: 2048, chunkSize: 1024 * 1024, storageChatID: chatA, isEncrypted: true)
        let manifest = FoldedManifestV2(
            storageChatID: chatA,
            folders: [folder],
            files: [file],
            chunks: [],
            notes: [],
            noteAttachments: []
        )

        let encrypted = try ManifestCodec.encodeEncrypted(manifest, masterKey: oldKey)
        #expect(ManifestCodec.isEncryptedEnvelope(encrypted) == true)
        // Sensitive filename MUST NOT appear in plaintext anywhere inside encrypted bytes!
        #expect(encrypted.range(of: Data("tax_return_2026".utf8)) == nil)
        #expect(encrypted.range(of: Data("Private Taxes".utf8)) == nil)

        // 1. Empty key ring -> encryptedManifestKeyRequired
        #expect(throws: ManifestCodecError.encryptedManifestKeyRequired) {
            _ = try ManifestCodec.decodeAny(encrypted, savedMessagesChatID: chatA, targetStorageChatID: chatA, candidateKeys: [])
        }

        // 2. Wrong key -> encryptedManifestDecryptionFailed
        #expect(throws: ManifestCodecError.encryptedManifestDecryptionFailed) {
            _ = try ManifestCodec.decodeAny(encrypted, savedMessagesChatID: chatA, targetStorageChatID: chatA, candidateKeys: [wrongKey])
        }

        // 3. Cross-chat AAD replay attack (valid key, wrong chatID) -> BLOCKED!
        #expect(throws: ManifestCodecError.encryptedManifestDecryptionFailed) {
            _ = try ManifestCodec.decodeAny(encrypted, savedMessagesChatID: chatB, targetStorageChatID: chatB, candidateKeys: [oldKey])
        }

        // 4. Tampered ciphertext byte -> BLOCKED!
        var tampered = encrypted
        tampered[tampered.count - 1] ^= 0xFF
        #expect(throws: ManifestCodecError.encryptedManifestDecryptionFailed) {
            _ = try ManifestCodec.decodeAny(tampered, savedMessagesChatID: chatA, targetStorageChatID: chatA, candidateKeys: [oldKey])
        }

        // 5. Dual-key ring (`[newKey, oldKey]`) seamlessly decrypts manifest sealed under `oldKey`!
        let decoded = try ManifestCodec.decodeAny(
            encrypted,
            savedMessagesChatID: chatA,
            targetStorageChatID: chatA,
            candidateKeys: [newKey, oldKey]
        )
        #expect(decoded.manifest.folders.first?.name == "Private Taxes")
        #expect(decoded.manifest.files.first?.name == "tax_return_2026.pdf")
    }

    @Test("Dual-key fallback decryption in StreamChunker keeps both old-key and new-key files readable during key rotation")
    func dualKeyRotationChunkDecryption() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-rot-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldKey = CryptoEngine.generateMasterKey()
        let newKey = CryptoEngine.generateMasterKey()
        let payload = Data("Top-secret financial ledger 2026".utf8)
        let plainURL = dir.appendingPathComponent("plain.txt")
        try payload.write(to: plainURL)

        let plan = StreamChunker.planChunks(totalSize: Int64(payload.count), maxChunkSize: 1024 * 1024)
        let saltOld = CryptoEngine.generateFileSalt()
        let saltNew = CryptoEngine.generateFileSalt()

        let chunkOld = try StreamChunker.prepareChunk(
            sourceURL: plainURL, fileID: "f-old", plan: plan[0], tempDirectory: dir, masterKey: oldKey, fileSalt: saltOld
        )
        let chunkNew = try StreamChunker.prepareChunk(
            sourceURL: plainURL, fileID: "f-new", plan: plan[0], tempDirectory: dir, masterKey: newKey, fileSalt: saltNew
        )

        // Using active=newKey and fallback=[oldKey], BOTH files decrypt byte-identically!
        let outOld = dir.appendingPathComponent("out-old.txt")
        let outNew = dir.appendingPathComponent("out-new.txt")
        try StreamChunker.reassemble(
            chunkFiles: [(0, chunkOld.tempFileURL)], destinationURL: outOld,
            isEncrypted: true, masterKey: newKey, fallbackKeys: [oldKey]
        )
        try StreamChunker.reassemble(
            chunkFiles: [(0, chunkNew.tempFileURL)], destinationURL: outNew,
            isEncrypted: true, masterKey: newKey, fallbackKeys: [oldKey]
        )

        #expect(try Data(contentsOf: outOld) == payload)
        #expect(try Data(contentsOf: outNew) == payload)
    }

    @Test("Selective folder subtree scope and rotateKey eligibility filter strictly isolate target folders and encrypted files")
    func selectiveFolderSubtreeAndRotateKeyFilter() {
        let fDocs = FolderRecord(id: "docs", name: "Docs", parentID: nil)
        let fTaxes = FolderRecord(id: "taxes", name: "Taxes", parentID: "docs")
        let fPhotos = FolderRecord(id: "photos", name: "Photos", parentID: nil)
        let allFolders = [fDocs, fTaxes, fPhotos]

        let subtree = StorageMaintenancePolicy.resolveSubtreeFolderIDs(rootFolderID: "docs", folders: allFolders)
        #expect(subtree == Set(["docs", "taxes"]))
        #expect(!subtree.contains("photos"))

        let docFile = FileRecord(id: "f1", name: "a.pdf", size: 100, chunkSize: 1000, folderID: "docs", storageChatID: 1, isEncrypted: false)
        let taxFile = FileRecord(id: "f2", name: "b.pdf", size: 200, chunkSize: 1000, folderID: "taxes", storageChatID: 1, isEncrypted: false)
        let photoFile = FileRecord(id: "f3", name: "c.jpg", size: 300, chunkSize: 1000, folderID: "photos", storageChatID: 1, isEncrypted: false)
        let rootFile = FileRecord(id: "f4", name: "d.txt", size: 400, chunkSize: 1000, folderID: nil, storageChatID: 1, isEncrypted: true)

        let files = [docFile, taxFile, photoFile, rootFile]
        let counts = ["f1": 1, "f2": 1, "f3": 1, "f4": 1]

        // Selective encrypt of `docs` subtree selects ONLY `f1` (docs) and `f2` (taxes) — NEVER `photos` or `root`!
        let selectedEnc = StorageMaintenancePolicy.selectEligibleFiles(
            operation: .encryptAll,
            options: MaintenanceOptions(scopeFolderID: "docs"),
            files: files,
            chunkCounts: counts,
            allowedFolderIDs: subtree
        )
        #expect(Set(selectedEnc.map(\.id)) == Set(["f1", "f2"]))

        // Key rotation selects ONLY encrypted files (`f4`) across the entire vault, ignoring folder scope!
        let selectedRot = StorageMaintenancePolicy.selectEligibleFiles(
            operation: .rotateKey,
            options: MaintenanceOptions(scopeFolderID: "docs"),
            files: files,
            chunkCounts: counts,
            allowedFolderIDs: subtree
        )
        #expect(selectedRot.map(\.id) == ["f4"])
    }

    @Test("Red-team audit gates: rotation promotion blocks on failures/missed uploads, anti-wipe lock blocks push, realistic ETA")
    func auditHardeningPolicyGates() {
        // 1. Key rotation promotion MUST block on ANY pending, failed, or missed new encrypted file
        #expect(StorageMaintenancePolicy.canPromoteRotatedKey(pendingCount: 0, failedCount: 0, unrotatedNewEncryptedCount: 0) == true)
        #expect(StorageMaintenancePolicy.canPromoteRotatedKey(pendingCount: 1, failedCount: 0, unrotatedNewEncryptedCount: 0) == false)
        #expect(StorageMaintenancePolicy.canPromoteRotatedKey(pendingCount: 0, failedCount: 1, unrotatedNewEncryptedCount: 0) == false)
        #expect(StorageMaintenancePolicy.canPromoteRotatedKey(pendingCount: 0, failedCount: 0, unrotatedNewEncryptedCount: 1) == false)

        // 2. Anti-wipe lock strictly blocks manifest push when an encrypted manifest awaits Recovery Key
        #expect(StorageMaintenancePolicy.canPushManifest(isLockedByEncryptedManifest: true) == false)
        #expect(StorageMaintenancePolicy.canPushManifest(isLockedByEncryptedManifest: false) == true)

        // 3. Realistic duration estimate incorporates BOTH bandwidth AND per-file Telegram API pacing
        let emptyETA = StorageMaintenancePolicy.estimateDurationRange(fileCount: 0, totalBytes: 0)
        #expect(emptyETA.minMinutes == 0 && emptyETA.maxMinutes == 0)

        let tinySingleETA = StorageMaintenancePolicy.estimateDurationRange(fileCount: 1, totalBytes: 1024)
        #expect(tinySingleETA.minMinutes >= 1 && tinySingleETA.maxMinutes >= tinySingleETA.minMinutes)

        // 16,000 tiny files (~5 GB) MUST estimate hours (not naive ~10 minutes) because of Telegram pacing!
        let largeLibraryETA = StorageMaintenancePolicy.estimateDurationRange(fileCount: 16_000, totalBytes: 5_000_000_000)
        #expect(largeLibraryETA.minMinutes >= 290) // >= ~4.8 hours
        #expect(largeLibraryETA.maxMinutes >= 600) // >= 10 hours conservative

        // Single huge 10 GB file MUST estimate meaningful transfer bandwidth minutes
        let hugeFileETA = StorageMaintenancePolicy.estimateDurationRange(fileCount: 1, totalBytes: 10 * 1024 * 1024 * 1024)
        #expect(hugeFileETA.minMinutes >= 20)
        #expect(hugeFileETA.maxMinutes >= 60)
    }

    @Test("SQLite retryFailedMaintenanceItems and enqueueUnqueuedEncryptedFilesForRotation close rotation crash/pause gaps")
    func sqliteRotationRetryAndCatchUp() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let chatID: Int64 = -100777888999

        // Initial vault: 2 encrypted files (f1, f2) + 1 plaintext file (fPlain) + 1 trashed encrypted file (fTrash)
        let f1 = FileRecord(id: "f1", name: "a.pdf", size: 1000, chunkSize: 10_000, storageChatID: chatID, isEncrypted: true, encryptionVersion: 1)
        let f2 = FileRecord(id: "f2", name: "b.pdf", size: 2000, chunkSize: 10_000, storageChatID: chatID, isEncrypted: true, encryptionVersion: 1)
        let fPlain = FileRecord(id: "fPlain", name: "open.txt", size: 500, chunkSize: 10_000, storageChatID: chatID, isEncrypted: false)
        let fTrash = FileRecord(id: "fTrash", name: "del.pdf", size: 800, chunkSize: 10_000, storageChatID: chatID, isEncrypted: true, deletedAt: 1_700_000_000)

        for (idx, file) in [f1, f2, fPlain, fTrash].enumerated() {
            let chunk = ChunkRecord(
                fileID: file.id, chatID: chatID, messageID: Int64(100 + idx), tdFileID: "td-\(idx)",
                partIndex: 0, plainSize: file.size, storedSize: file.size
            )
            try db.saveFile(file, chunks: [chunk])
        }

        // Start a `.rotateKey` job covering f1 and f2
        let job = MaintenanceJobRecord(
            operation: .rotateKey,
            status: .running,
            options: MaintenanceOptions(includeVersions: true, applyEncryption: true),
            storageChatID: chatID,
            totalFiles: 2,
            totalBytes: 3000
        )
        try db.createMaintenanceJob(job, items: [
            MaintenanceJobItemRecord(fileID: "f1", fileName: "a.pdf", fileSize: 1000),
            MaintenanceJobItemRecord(fileID: "f2", fileName: "b.pdf", fileSize: 2000)
        ])

        // f1 succeeds, f2 fails with an error
        _ = try db.claimNextPendingMaintenanceItem()
        _ = try db.completeMaintenanceItem(fileID: "f1", status: .done)
        _ = try db.claimNextPendingMaintenanceItem()
        let afterFail = try db.completeMaintenanceItem(fileID: "f2", status: .failed, errorMessage: "Temporary TDLib error")
        #expect(afterFail?.failedFiles == 1)
        #expect(afterFail?.remainingFiles == 0)

        // Meanwhile, while the rotation was paused, user uploaded a BRAND NEW encrypted file `f3` (under the old active key!)
        let f3 = FileRecord(id: "f3", name: "new_during_pause.pdf", size: 4000, chunkSize: 10_000, storageChatID: chatID, isEncrypted: true, encryptionVersion: 1)
        try db.saveFile(f3, chunks: [
            ChunkRecord(fileID: "f3", chatID: chatID, messageID: 200, tdFileID: "td-new", partIndex: 0, plainSize: 4000, storedSize: 4000)
        ])

        // Catch-up pass MUST discover ONLY `f3` (ignoring already-queued f1/f2, plaintext fPlain, and trashed fTrash)!
        let caughtUp = try db.enqueueUnqueuedEncryptedFilesForRotation(storageChatID: chatID)
        #expect(caughtUp == 1)
        let jobAfterCatchUp = try #require(try db.fetchActiveMaintenanceJob())
        #expect(jobAfterCatchUp.totalFiles == 3)
        #expect(jobAfterCatchUp.totalBytes == 7000)
        #expect(jobAfterCatchUp.remainingFiles == 1)

        // Re-running catch-up is idempotent (0 new files)
        #expect(try db.enqueueUnqueuedEncryptedFilesForRotation(storageChatID: chatID) == 0)

        // Clicking "Retry Failed" resets f2 (`failed` -> `pending`) and clears `failedFiles = 0`
        let resetCount = try db.retryFailedMaintenanceItems()
        #expect(resetCount == 1)
        let jobAfterRetry = try #require(try db.fetchActiveMaintenanceJob())
        #expect(jobAfterRetry.failedFiles == 0)
        #expect(jobAfterRetry.remainingFiles == 2) // both f2 and f3 are now pending!

        let counts = try db.listMaintenanceItemCounts()
        #expect(counts.done == 1)
        #expect(counts.failed == 0)
        #expect(counts.pending == 2)
    }

    @Test("Multi-Mac re-chunking consolidation prunes orphan tail chunks on Mac #2, syncs same-second salt rotation, and prevents torn clock-skew metadata")
    func multiMacRechunkConsolidationAndTornMetadataProtection() throws {
        let (dbMac1, dir1) = try makeTempDB()
        let (dbMac2, dir2) = try makeTempDB()
        defer {
            try? FileManager.default.removeItem(at: dir1)
            try? FileManager.default.removeItem(at: dir2)
        }

        let chatID: Int64 = -100555666777
        let mb500: Int64 = 500 * 1024 * 1024
        let gb19: Int64 = 1900 * 1024 * 1024

        // Initial state synced across Mac #1 and Mac #2:
        // `video.mkv` (1.2 GB) split into 3 x 500 MB chunks (`partIndex: 0, 1, 2`)
        let initialVideo = FileRecord(
            id: "vid-1", name: "video.mkv", size: 1200 * 1024 * 1024, chunkSize: mb500,
            sha256: "video-plain-sha", storageChatID: chatID, isEncrypted: false,
            createdAt: 1_700_000_000, updatedAt: 1_700_000_100
        )
        let initialChunks = [
            ChunkRecord(fileID: "vid-1", chunkID: "c0", chatID: chatID, messageID: 1000, tdFileID: "td0", partIndex: 0, plainSize: mb500, storedSize: mb500),
            ChunkRecord(fileID: "vid-1", chunkID: "c1", chatID: chatID, messageID: 1001, tdFileID: "td1", partIndex: 1, plainSize: mb500, storedSize: mb500),
            ChunkRecord(fileID: "vid-1", chunkID: "c2", chatID: chatID, messageID: 1002, tdFileID: "td2", partIndex: 2, plainSize: 200 * 1024 * 1024, storedSize: 200 * 1024 * 1024)
        ]
        try dbMac1.saveFile(initialVideo, chunks: initialChunks)

        let snap0 = try dbMac1.exportFullSnapshot(storageChatID: chatID)
        _ = try dbMac2.importManifestSnapshot(
            folders: snap0.folders, files: snap0.files, chunks: snap0.chunks, notes: snap0.notes, attachments: snap0.attachments,
            expectedStorageChatID: chatID
        )
        #expect(try dbMac2.fetchChunks(fileID: "vid-1").count == 3)

        // Mac #1 consolidates `video.mkv` into 1 x 1.9 GB encrypted chunk (`partIndex: 0` ONLY, messageID: 2000)
        let consolidatedChunk = ChunkRecord(
            fileID: "vid-1", chunkID: "c-new-0", chatID: chatID, messageID: 2000, tdFileID: "td-new-0",
            partIndex: 0, plainSize: 1200 * 1024 * 1024, storedSize: 1200 * 1024 * 1024 + 4096
        )
        let oldReplaced = try dbMac1.replaceFileChunksInPlace(
            fileID: "vid-1",
            newChunks: [consolidatedChunk],
            newChunkSize: gb19,
            newSHA256: "video-plain-sha",
            isEncrypted: true,
            encryptionVersion: 1,
            fileSaltHex: "salt-v1",
            clearExternalFlag: true,
            expectedOldMessageIDs: Set([1000, 1001, 1002])
        )
        #expect(oldReplaced.count == 3)

        // Mac #2 imports Mac #1's new manifest:
        // MUST replace `partIndex 0` AND prune orphan tail chunks `partIndex 1` and `partIndex 2`!
        let snap1 = try dbMac1.exportFullSnapshot(storageChatID: chatID)
        let applied1 = try dbMac2.importManifestSnapshot(
            folders: snap1.folders, files: snap1.files, chunks: snap1.chunks, notes: snap1.notes, attachments: snap1.attachments,
            expectedStorageChatID: chatID
        )
        #expect(applied1 > 0)

        let mac2Chunks = try dbMac2.fetchChunks(fileID: "vid-1")
        #expect(mac2Chunks.count == 1)
        #expect(mac2Chunks.first?.partIndex == 0)
        #expect(mac2Chunks.first?.messageID == 2000)

        let mac2File = try #require(try dbMac2.fetchFile(id: "vid-1"))
        #expect(mac2File.chunkSize == gb19)
        #expect(mac2File.isEncrypted == true)
        #expect(mac2File.fileSaltHex == "salt-v1")

        // Same-second key rotation (`updatedAt` equal, only `fileSaltHex` and `chunk` changed): Mac #2 MUST NOT skip!
        var sameSecondRotated = mac2File
        sameSecondRotated.fileSaltHex = "salt-v2-rotated"
        let rotatedChunk = ChunkRecord(
            fileID: "vid-1", chunkID: "c-rot-0", chatID: chatID, messageID: 3000, tdFileID: "td-rot-0",
            partIndex: 0, plainSize: mac2File.size, storedSize: mac2File.size + 4096
        )
        let appliedRot = try dbMac2.importManifestSnapshot(
            folders: [], files: [sameSecondRotated], chunks: [rotatedChunk], notes: [], attachments: [],
            expectedStorageChatID: chatID
        )
        #expect(appliedRot > 0)
        #expect(try dbMac2.fetchFile(id: "vid-1")?.fileSaltHex == "salt-v2-rotated")
        #expect(try dbMac2.fetchChunks(fileID: "vid-1").first?.messageID == 3000)

        // Clock-skew protection: an OLDER manifest (`updatedAt = 10`) MUST NOT overwrite `chunks` while leaving `FileRecord` newer!
        var stalePlainFile = sameSecondRotated
        stalePlainFile.updatedAt = 10
        stalePlainFile.isEncrypted = false
        stalePlainFile.fileSaltHex = nil
        let stalePlainChunk = ChunkRecord(
            fileID: "vid-1", chunkID: "c-stale", chatID: chatID, messageID: 500, tdFileID: "td-stale",
            partIndex: 0, plainSize: mac2File.size, storedSize: mac2File.size
        )
        let appliedStale = try dbMac2.importManifestSnapshot(
            folders: [], files: [stalePlainFile], chunks: [stalePlainChunk], notes: [], attachments: [],
            expectedStorageChatID: chatID
        )
        #expect(appliedStale == 0)
        #expect(try dbMac2.fetchFile(id: "vid-1")?.isEncrypted == true)
        #expect(try dbMac2.fetchChunks(fileID: "vid-1").first?.messageID == 3000) // NOT torn to 500!
    }

    @Test("Optimistic concurrency in replaceFileChunksInPlace preserves concurrent v2 demotion/renames, aborts on trash or concurrent rechunk, and blocks deleted external resurrection")
    func concurrentUploadAndTrashDuringMaintenanceSafety() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let chatID: Int64 = -100444333222

        // 1. User/Mac #2 uploads v2 AND renames v1 while Mac #1 is re-chunking v1:
        //    v1's chunks are still [7001], so v1's chunk replacement succeeds WITHOUT resurrecting v1 as current!
        let v1 = try db.saveFile(
            FileRecord(id: "doc-v1", name: "draft.pdf", size: 2048, chunkSize: 10_000, sha256: "s1", storageChatID: chatID),
            chunks: [ChunkRecord(fileID: "doc-v1", chatID: chatID, messageID: 7001, tdFileID: "td-7001", partIndex: 0, plainSize: 2048, storedSize: 2048)]
        )
        let v2 = try db.saveNewFileVersion(
            existingFileID: v1.id,
            newFile: FileRecord(id: "doc-v2", name: "final.pdf", size: 4096, chunkSize: 10_000, sha256: "s2", storageChatID: chatID),
            chunks: [ChunkRecord(fileID: "doc-v2", chatID: chatID, messageID: 7002, tdFileID: "td-7002", partIndex: 0, plainSize: 4096, storedSize: 4096)]
        )
        #expect(v2.isCurrentVersion == true)
        #expect(try db.fetchFile(id: "doc-v1")?.isCurrentVersion == false)

        // Now Mac #1's in-flight maintenance finishes re-encrypting `doc-v1` (which originally had messageID 7001):
        _ = try db.replaceFileChunksInPlace(
            fileID: "doc-v1",
            newChunks: [ChunkRecord(fileID: "doc-v1", chatID: chatID, messageID: 7099, tdFileID: "td-7099", partIndex: 0, plainSize: 2048, storedSize: 2100)],
            newChunkSize: 10_000,
            newSHA256: "s1",
            isEncrypted: true,
            encryptionVersion: 1,
            fileSaltHex: "aa11",
            clearExternalFlag: true,
            expectedOldMessageIDs: Set([7001])
        )
        // CRITICAL: `doc-v1` MUST remain `isCurrentVersion == false` so `doc-v2` remains the sole current version!
        #expect(try db.fetchFile(id: "doc-v1")?.isCurrentVersion == false)
        #expect(try db.fetchFile(id: "doc-v1")?.isEncrypted == true)
        #expect(try db.fetchFile(id: "doc-v2")?.isCurrentVersion == true)

        // 2. If another Mac already replaced `doc-v2`'s chunks (7002 -> 8888), stale maintenance expecting [7002] MUST abort!
        #expect(throws: DatabaseManager.MaintenanceCommitConflictError.concurrentChunkMutation) {
            _ = try db.replaceFileChunksInPlace(
                fileID: "doc-v2",
                newChunks: [ChunkRecord(fileID: "doc-v2", chatID: chatID, messageID: 9999, tdFileID: "td-9999", partIndex: 0, plainSize: 4096, storedSize: 4096)],
                newChunkSize: 10_000,
                newSHA256: "s2",
                isEncrypted: true,
                encryptionVersion: 1,
                fileSaltHex: "bb22",
                clearExternalFlag: true,
                expectedOldMessageIDs: Set([1234]) // mismatch!
            )
        }

        // 3. If user moved `doc-v2` to Trash while maintenance was in-flight, commit MUST abort with `.fileMissingOrTrashed`!
        try db.softDeleteFile(id: "doc-v2")
        #expect(throws: DatabaseManager.MaintenanceCommitConflictError.fileMissingOrTrashed) {
            _ = try db.replaceFileChunksInPlace(
                fileID: "doc-v2",
                newChunks: [ChunkRecord(fileID: "doc-v2", chatID: chatID, messageID: 9999, tdFileID: "td-9999", partIndex: 0, plainSize: 4096, storedSize: 4096)],
                newChunkSize: 10_000,
                newSHA256: "s2",
                isEncrypted: true,
                encryptionVersion: 1,
                fileSaltHex: "bb22",
                clearExternalFlag: true,
                expectedOldMessageIDs: Set([7002])
            )
        }

        // 4. Permanently deleting an external file records its tombstone in `fetchCrawlerExclusionSets` so 60s crawler never resurrects it!
        let extID = "ext-\(chatID)-55501"
        _ = try db.saveFile(
            FileRecord(id: extID, name: "TelegramPhoto.jpg", size: 900, chunkSize: 10_000, storageChatID: chatID, isExternal: true),
            chunks: [ChunkRecord(fileID: extID, chatID: chatID, messageID: 55501, tdFileID: "td-ext", partIndex: 0, plainSize: 900, storedSize: 900)]
        )
        _ = try db.permanentlyDeleteFileWithVersions(id: extID)
        let exclusions = try db.fetchCrawlerExclusionSets(storageChatID: chatID)
        #expect(exclusions.tombstonedFileIDs.contains(extID))

        // 5. `.reformatStorage` idempotency helper accurately skips already-normalized files
        let normalized = FileRecord(id: "norm", name: "clean.bin", size: 1024, chunkSize: 10_000, sha256: "ok", storageChatID: chatID, isEncrypted: true, isExternal: false)
        let opts = MaintenanceOptions(includeExternal: true, includeLegacyOrNoSHA: true, includeWrongChunkSize: true, targetChunkSize: 10_000, applyEncryption: true)
        #expect(StorageMaintenancePolicy.isAlreadyNormalizedForReformat(file: normalized, chunkCount: 1, options: opts) == true)
    }
}

