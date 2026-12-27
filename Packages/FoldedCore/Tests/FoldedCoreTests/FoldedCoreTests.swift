import CryptoKit
import Foundation
import Testing
@testable import FoldedCore

@Suite("FoldedCore Unit Tests")
struct FoldedCoreTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("CryptoEngine: streaming encrypt, full decrypt, random-access Range decrypt, tamper detection")
    func testCryptoEngineRoundTripAndRange() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create 2.6 MiB deterministic payload spanning 3 blocks (1 MiB each)
        let plainSize = 2_650_000
        var sourceData = Data(count: plainSize)
        sourceData.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in 0..<plainSize {
                ptr[i] = UInt8((i * 31 + 17) & 0xFF)
            }
        }
        let plainURL = dir.appendingPathComponent("source.bin")
        try sourceData.write(to: plainURL)

        let masterKey = CryptoEngine.generateMasterKey()
        let fileSalt = CryptoEngine.generateFileSalt()
        let encURL = dir.appendingPathComponent("chunk0.flde")

        let encResult = try CryptoEngine.encryptChunkSlice(
            inputURL: plainURL,
            plainOffset: 0,
            plainLength: UInt64(plainSize),
            outputURL: encURL,
            masterKey: masterKey,
            fileSalt: fileSalt,
            partIndex: 0
        )

        // Header(64) + 2,650,000 + 3 * 16(GCM tags) = 2,650,112
        #expect(encResult.storedSize == Int64(64 + plainSize + 3 * 16))

        // Full streaming decrypt
        let decURL = dir.appendingPathComponent("decrypted.bin")
        FileManager.default.createFile(atPath: decURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: decURL)
        let decryptedCount = try CryptoEngine.decryptChunkFile(
            encryptedURL: encURL,
            into: outHandle,
            masterKey: masterKey
        )
        try outHandle.close()
        #expect(decryptedCount == UInt64(plainSize))
        let decryptedData = try Data(contentsOf: decURL)
        #expect(decryptedData == sourceData)

        // Random-access Range crossing block boundary (block 0 -> block 1 -> block 2)
        let rangeStart: UInt64 = 1_048_000
        let rangeEnd: UInt64 = 2_100_000
        let slice = try CryptoEngine.decryptPlainRange(
            rangeStart..<rangeEnd,
            fromEncryptedFile: encURL,
            masterKey: masterKey
        )
        #expect(slice == sourceData[Int(rangeStart)..<Int(rangeEnd)])

        // Wrong key must fail authentication
        let wrongKey = CryptoEngine.generateMasterKey()
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.decryptPlainRange(0..<1024, fromEncryptedFile: encURL, masterKey: wrongKey)
        }

        // Bit flip tamper detection
        var tampered = try Data(contentsOf: encURL)
        tampered[200] ^= 0x01
        let tamperedURL = dir.appendingPathComponent("tampered.flde")
        try tampered.write(to: tamperedURL)
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.decryptPlainRange(0..<1024, fromEncryptedFile: tamperedURL, masterKey: masterKey)
        }
    }

    @Test("KeychainVault: PBKDF2 derivation and Recovery Key round-trip")
    func testRecoveryKeyAndPBKDF2() throws {
        let key = CryptoEngine.generateMasterKey()
        let exported = KeychainVault.exportRecoveryKey(key)
        #expect(exported.contains("-"))
        let imported = try KeychainVault.importRecoveryKey(exported)
        #expect(key.withUnsafeBytes { Data($0) } == imported.withUnsafeBytes { Data($0) })

        let salt = CryptoEngine.generateFileSalt()
        let k1 = try KeychainVault.deriveKey(passphrase: "correct-horse-battery", salt: salt, rounds: 100_000)
        let k2 = try KeychainVault.deriveKey(passphrase: "correct-horse-battery", salt: salt, rounds: 100_000)
        #expect(k1.withUnsafeBytes { Data($0) } == k2.withUnsafeBytes { Data($0) })
    }

    @Test("StreamChunker: multi-chunk split + E2EE + reassembly + SHA-256 verification")
    func testStreamChunkerMultiPart() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let totalSize = 350_000
        let originalData = CryptoEngine.generateRandomBytes(count: totalSize)
        let sourceURL = dir.appendingPathComponent("big.bin")
        try originalData.write(to: sourceURL)
        let expectedSHA = try StreamChunker.computeSHA256(of: sourceURL)

        let plan = StreamChunker.planChunks(totalSize: Int64(totalSize), maxChunkSize: 100_000)
        #expect(plan.count == 4)
        #expect(plan[3].plainSize == 50_000)

        let masterKey = CryptoEngine.generateMasterKey()
        let fileSalt = CryptoEngine.generateFileSalt()
        let tmpDir = dir.appendingPathComponent("chunks")

        var chunkFiles: [(Int, URL)] = []
        for item in plan {
            let prepared = try StreamChunker.prepareChunk(
                sourceURL: sourceURL,
                fileID: "file-123",
                plan: item,
                tempDirectory: tmpDir,
                masterKey: masterKey,
                fileSalt: fileSalt
            )
            chunkFiles.append((prepared.partIndex, prepared.tempFileURL))
        }

        let reassembledURL = dir.appendingPathComponent("restored.bin")
        try StreamChunker.reassemble(
            chunkFiles: chunkFiles,
            destinationURL: reassembledURL,
            isEncrypted: true,
            masterKey: masterKey,
            expectedPlainSHA256: expectedSHA
        )

        let restoredData = try Data(contentsOf: reassembledURL)
        #expect(restoredData == originalData)
    }

    @Test("DatabaseManager: folders, files, versions, FTS5 OCR search, notes, incremental seq")
    func testDatabaseManagerFullLifecycle() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("test.sqlite"))
        let seq0 = try db.currentChangeSequence()
        #expect(seq0 == 0)

        let folder = try db.saveFolder(FolderRecord(name: "Projects"))
        let subfolder = try db.saveFolder(FolderRecord(name: "SwiftApp", parentID: folder.id))
        let breadcrumbs = try db.folderPath(for: subfolder.id)
        #expect(breadcrumbs.map(\.name) == ["Projects", "SwiftApp"])

        let fileV1 = FileRecord(
            name: "receipt.png",
            size: 12_345,
            chunkSize: ChunkConstants.standardMaxChunkBytes,
            folderID: subfolder.id,
            storageChatID: 777
        )
        let chunkV1 = ChunkRecord(
            fileID: fileV1.id,
            chatID: 777,
            messageID: 101,
            partIndex: 0,
            plainSize: 12_345,
            storedSize: 12_425
        )
        try db.saveFile(fileV1, chunks: [chunkV1])
        try db.updateFileOCRText(fileID: fileV1.id, text: "Кофемашина MacBook Pro чек 4500")

        // FTS5 search matches OCR Russian + English text
        let ocrHits = try db.search(query: "кофемашина")
        #expect(ocrHits.count == 1)
        #expect(ocrHits[0].entityID == fileV1.id)

        // Versioning
        let fileV2 = FileRecord(
            name: "receipt.png",
            size: 15_000,
            chunkSize: ChunkConstants.standardMaxChunkBytes,
            folderID: subfolder.id,
            storageChatID: 777
        )
        let chunkV2 = ChunkRecord(
            fileID: fileV2.id,
            chatID: 777,
            messageID: 102,
            partIndex: 0,
            plainSize: 15_000,
            storedSize: 15_080
        )
        let savedV2 = try db.saveNewFileVersion(existingFileID: fileV1.id, newFile: fileV2, chunks: [chunkV2])
        #expect(savedV2.versionNumber == 2)

        let versions = try db.getFileVersions(fileID: savedV2.id)
        #expect(versions.count == 2)
        #expect(versions.first?.versionNumber == 2)

        let currentList = try db.listFiles(folderID: subfolder.id)
        #expect(currentList.count == 1)
        #expect(currentList[0].id == savedV2.id)

        // Restore v1
        let restoredV1 = try db.restoreFileVersion(versionID: fileV1.id)
        #expect(restoredV1?.isCurrentVersion == true)

        // Incremental changes since seq0
        let batch = try db.fetchChanges(since: seq0)
        #expect(batch.folders.count == 2)
        #expect(batch.files.count >= 1)
        #expect(batch.latestSeq > seq0)

        // Notes + attachment
        let note = NoteRecord(chatID: 777, messageID: 201, title: "Идеи", content: "Нативный Swift клиент")
        try db.saveNote(note)
        try db.attachFile(fileV1.id, toNote: note.id)
        let attached = try db.fetchAttachedFiles(noteID: note.id)
        #expect(attached.count == 1)
        let noteSearch = try db.search(query: "нативный")
        #expect(noteSearch.contains { $0.entityID == note.id })
    }

    @Test("ManifestCodec: compressed v2 round-trip")
    func testManifestV2RoundTrip() throws {
        let folder = FolderRecord(name: "Docs")
        let file = FileRecord(name: "plan.pdf", size: 2048, chunkSize: 1_900_000_000, folderID: folder.id, storageChatID: 999)
        let chunk = ChunkRecord(fileID: file.id, chatID: 999, messageID: 42, partIndex: 0, plainSize: 2048, storedSize: 2048)
        let manifest = FoldedManifestV2(
            storageChatID: 999,
            folders: [folder],
            files: [file],
            chunks: [chunk],
            notes: [],
            noteAttachments: []
        )
        let encoded = try ManifestCodec.encodeCompressed(manifest)
        let decoded = try ManifestCodec.decodeCompressed(encoded)
        #expect(decoded == manifest)
    }

    @Test("AppGroupIPC: sandbox-safe SQLite + DarwinNotification RPC with progress")
    func testAppGroupIPC() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("ipc_test.sqlite"))
        let server = AppGroupIPCServer(database: db) { request, reportProgress in
            switch request {
            case .ping:
                return .pong(isAuthenticated: true)
            case .fetchFile(_, let dest):
                reportProgress(40, 100)
                try? await Task.sleep(for: .milliseconds(90))
                reportProgress(100, 100)
                return .fileReady(filePath: dest)
            default:
                return .ok
            }
        }
        server.start()
        defer { server.stop() }

        let client = AppGroupIPCClient(database: db)
        let pong = try await client.send(.ping)
        if case .pong(let authed) = pong {
            #expect(authed == true)
        } else {
            Issue.record("Expected pong")
        }

        let fetch = try await client.send(.fetchFile(fileID: "f1", destinationPath: "/tmp/video.mp4"))
        if case .fileReady(let path) = fetch {
            #expect(path == "/tmp/video.mp4")
        } else {
            Issue.record("Expected fileReady")
        }
    }

    @Test("AppGroupIPC: POSIX flock liveness check detects stopped host immediately without hanging")
    func testAppGroupIPCHostLivenessLock() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try DatabaseManager(url: dir.appendingPathComponent("liveness.sqlite"))
        let lockURL = dir.appendingPathComponent("host_running.lock")

        let client = AppGroupIPCClient(database: db, hostLockURL: lockURL)
        #expect(client.isHostRunning == false)

        // When host is not running, send() must fail immediately with .hostNotRunning
        do {
            _ = try await client.send(.ping)
            Issue.record("Expected IPCError.hostNotRunning")
        } catch IPCError.hostNotRunning {
            // Expected!
        }

        let server = AppGroupIPCServer(database: db, hostLockURL: lockURL) { _, _ in
            return .pong(isAuthenticated: true)
        }
        server.start()
        #expect(client.isHostRunning == true)

        let reply = try await client.send(.ping)
        if case .pong(let authed) = reply {
            #expect(authed == true)
        } else {
            Issue.record("Expected pong while server is running")
        }

        server.stop()
        #expect(client.isHostRunning == false)
    }

    @Test("DatabaseManager: v3 cleanup migration deletes junk files and child chunks cleanly without FK violation")
    func testV3CleanupMigrationNoFKError() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("mig.sqlite")

        // Create DB (runs v1..v3), insert a junk external file + chunk + cache row, rewind v3, and reopen
        let db1 = try DatabaseManager(url: dbURL)
        let junkFile = FileRecord(
            id: "junk-1",
            name: "FOLDED_abc123.dat",
            size: 1024,
            chunkSize: 1024,
            storageChatID: 1,
            isExternal: true
        )
        let junkChunk = ChunkRecord(fileID: junkFile.id, chatID: 1, messageID: 55, partIndex: 0, plainSize: 1024, storedSize: 1024)
        try db1.saveFile(junkFile, chunks: [junkChunk])
        try db1.upsertCacheEntry(FileCacheRecord(fileID: junkFile.id, pathOnDisk: "/tmp/x", sizeBytes: 1024))
        try db1.dbPool.write { db in
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v3_cleanup_external_chunks'")
        }

        // Reopen triggers v3_cleanup_external_chunks against existing child rows — must succeed with 0 FK errors
        let db2 = try DatabaseManager(url: dbURL)
        #expect(try db2.fetchFile(id: junkFile.id) == nil)
        #expect(try db2.fetchChunks(fileID: junkFile.id).isEmpty)
    }

    @Test("DatabaseManager: duplicate file/folder, folder stats, and safe Telegram chunk refcounting on permanent delete")
    func testDuplicateAndSafeChunkDelete() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(url: dir.appendingPathComponent("dup.sqlite"))

        let folder = try db.saveFolder(FolderRecord(name: "Photos", parentID: nil))
        let original = FileRecord(name: "vacation.jpg", size: 4096, chunkSize: 4096, sha256: "abc", folderID: folder.id, storageChatID: 777)
        let chunk = ChunkRecord(fileID: original.id, chatID: 777, messageID: 9001, partIndex: 0, plainSize: 4096, storedSize: 4096)
        try db.saveFile(original, chunks: [chunk])

        // Duplicate file in same folder -> unique localized copy name, shares Telegram message 9001
        let copyWord = L10n.tr("filename.copyWord")
        let dupFile = try #require(try db.duplicateFile(id: original.id, intoFolderID: folder.id))
        #expect(dupFile.name == "vacation (\(copyWord)).jpg")
        let stats = try db.fetchFolderStats(folderID: folder.id)
        #expect(stats.fileCount == 2)
        #expect(stats.totalBytes == 8192)

        // Permanently deleting the original MUST NOT return message 9001 for Telegram deletion while dupFile still references it!
        let chunksToDelete1 = try db.permanentlyDeleteFileWithVersions(id: original.id)
        #expect(chunksToDelete1.isEmpty)

        // Deleting the last remaining copy MUST return message 9001 for Telegram cleanup
        let chunksToDelete2 = try db.permanentlyDeleteFileWithVersions(id: dupFile.id)
        #expect(chunksToDelete2.count == 1)
        #expect(chunksToDelete2.first?.messageID == 9001)
    }

    @Test("DatabaseManager: recursive folder trash, restore, FTS cleanup, and permanent delete without ghost files")
    func testRecursiveFolderTrashRestoreAndPermanentDelete() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(url: dir.appendingPathComponent("rec.sqlite"))

        let parent = try db.saveFolder(FolderRecord(name: "Projects", parentID: nil))
        let child = try db.saveFolder(FolderRecord(name: "Nested", parentID: parent.id))
        let deepFile = FileRecord(name: "blueprint.pdf", size: 2048, chunkSize: 2048, sha256: "xyz", folderID: child.id, storageChatID: 100)
        let chunk = ChunkRecord(fileID: deepFile.id, chatID: 100, messageID: 5555, partIndex: 0, plainSize: 2048, storedSize: 2048)
        try db.saveFile(deepFile, chunks: [chunk])

        // 1. Soft-delete parent: child folder AND deep file must vanish from active lists and FTS search
        try db.softDeleteFolder(id: parent.id)
        #expect(try db.listFolders(parentID: nil).isEmpty)
        #expect(try db.listFiles(category: .all).isEmpty)
        #expect(try db.search(query: "blueprint").isEmpty)
        #expect(try db.fetchFolder(id: child.id)?.deletedAt != nil)
        #expect(try db.fetchFile(id: deepFile.id)?.deletedAt != nil)

        // 2. Restore parent: entire subtree & FTS must come back
        try db.restoreFolder(id: parent.id)
        #expect(try db.listFolders(parentID: nil).count == 1)
        #expect(try db.listFiles(folderID: child.id).count == 1)
        #expect(try db.search(query: "blueprint").count == 1)

        // 3. Permanently delete parent: must delete deepFile too (NOT orphan it into root!) and return Telegram chunk 5555
        let res = try db.permanentlyDeleteFolder(id: parent.id)
        #expect(res.deletedFileIDs.contains(deepFile.id))
        #expect(res.unreferencedChunks.count == 1)
        #expect(res.unreferencedChunks.first?.messageID == 5555)
        #expect(try db.listFiles(folderID: nil).isEmpty)
        #expect(try db.fetchFile(id: deepFile.id) == nil)
    }

    @Test("DatabaseManager: moveFolder rejects cycles into self or descendant")
    func testMoveFolderCycleProtection() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(url: dir.appendingPathComponent("cycle.sqlite"))

        let a = try db.saveFolder(FolderRecord(name: "A", parentID: nil))
        let b = try db.saveFolder(FolderRecord(name: "B", parentID: a.id))
        let c = try db.saveFolder(FolderRecord(name: "C", parentID: b.id))

        #expect(try db.moveFolder(id: a.id, newParentID: a.id) == nil)
        #expect(try db.moveFolder(id: a.id, newParentID: c.id) == nil)
        #expect(try db.fetchFolder(id: a.id)?.parentID == nil)
    }

    @Test("DatabaseManager: manifest import sorts folders topologically, protects newer local edits, and filters junk")
    func testManifestImportTopologicalOrderAndConflictSafety() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(url: dir.appendingPathComponent("imp.sqlite"))

        // Pre-seed a newer local file that must NOT be clobbered by a stale manifest
        let localFile = FileRecord(id: "f-local", name: "NewLocalName.txt", size: 10, chunkSize: 10, storageChatID: 1, updatedAt: 2000)
        try db.saveFile(localFile, chunks: [])
        // Save with explicit future timestamp so local is strictly newer than manifest's updatedAt=1000
        try db.dbPool.write { raw in
            try raw.execute(sql: "UPDATE files SET updated_at = 5000 WHERE id = 'f-local'")
        }

        let parent = FolderRecord(id: "p1", name: "Parent", parentID: nil, updatedAt: 1000)
        let child = FolderRecord(id: "c1", name: "Child", parentID: "p1", updatedAt: 1000)
        let staleRemoteFile = FileRecord(id: "f-local", name: "OldRemoteName.txt", size: 10, chunkSize: 10, storageChatID: 1, updatedAt: 1000)
        let junkFile = FileRecord(id: "f-junk", name: "FOLDED_12345.dat", size: 10, chunkSize: 10, storageChatID: 1, isExternal: true, updatedAt: 1000)
        let nestedFile = FileRecord(id: "f-nested", name: "pic.jpg", size: 100, chunkSize: 100, folderID: "c1", storageChatID: 1, updatedAt: 1000)
        let note = NoteRecord(id: "n1", chatID: 1, messageID: 10, title: "Pinned", content: "- [ ] Task", isPinned: true, updatedAt: 1000)

        // Intentionally pass child BEFORE parent!
        try db.importManifestSnapshot(
            folders: [child, parent],
            files: [staleRemoteFile, junkFile, nestedFile],
            chunks: [],
            notes: [note],
            attachments: []
        )

        #expect(try db.fetchFolder(id: "p1") != nil)
        #expect(try db.fetchFolder(id: "c1")?.parentID == "p1")
        #expect(try db.fetchFile(id: "f-local")?.name == "NewLocalName.txt")
        #expect(try db.fetchFile(id: "f-junk") == nil)
        #expect(try db.fetchFile(id: "f-nested")?.folderID == "c1")
        #expect(try db.listNotes().first?.isPinned == true)
    }

    @Test("CryptoEngine: zero-byte file round-trip and malformed zero-blockSize header rejection")
    func testCryptoZeroByteAndMalformedHeader() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Zero-byte empty file encrypt & decrypt cleanly
        let emptyURL = dir.appendingPathComponent("empty.txt")
        let encURL = dir.appendingPathComponent("empty.flde")
        let decURL = dir.appendingPathComponent("empty_dec.txt")
        FileManager.default.createFile(atPath: emptyURL.path, contents: Data())
        FileManager.default.createFile(atPath: decURL.path, contents: Data())

        let key = CryptoEngine.generateMasterKey()
        let salt = CryptoEngine.generateFileSalt()
        let enc = try CryptoEngine.encryptChunkSlice(
            inputURL: emptyURL,
            plainOffset: 0,
            plainLength: 0,
            outputURL: encURL,
            masterKey: key,
            fileSalt: salt,
            partIndex: 0
        )
        #expect(enc.storedSize == Int64(EncryptedChunkHeader.headerSize))
        let outHandle = try FileHandle(forWritingTo: decURL)
        defer { try? outHandle.close() }
        let decLen = try CryptoEngine.decryptChunkFile(encryptedURL: encURL, into: outHandle, masterKey: key)
        #expect(decLen == 0)

        // 2. Malformed header with blockSize == 0 must throw instead of dividing by zero
        var badHeader = Data()
        badHeader.append(contentsOf: EncryptedChunkHeader.magic)
        badHeader.appendBigEndian(UInt32(1)) // version
        badHeader.appendBigEndian(UInt32(0)) // INVALID blockSize = 0
        badHeader.appendBigEndian(UInt32(0)) // partIndex
        badHeader.appendBigEndian(UInt64(1024)) // plainLength
        badHeader.append(salt)
        badHeader.append(Data(count: 8))
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader.parse(badHeader)
        }
    }
}
